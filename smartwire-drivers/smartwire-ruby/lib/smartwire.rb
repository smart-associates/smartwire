# smartwire.rb — Smart Associates pure-Ruby driver for IBM Netezza (NPS).
#
# Implements the NPS wire protocol over a plain TCPSocket (upgraded in place
# by OpenSSL::SSL::SSLSocket when the appliance negotiates TLS), using ONLY
# the Ruby standard library — no gems, no ODBC, no native client packages.
#
# Ported from Smart Associates' fully-debugged JDBC/Rust/.NET/Perl drivers
# and verified live against NPS 7.2 (CP_VERSION 3, MD5 auth) and NPS 11.2
# (CP_VERSION 5, SHA-256 auth). Every framing rule was confirmed by raw wire
# capture — see the program's PROTOCOL.md for the byte-level spec.
#
#   require 'smartwire'
#   c = SmartWire::Client.connect(host: 'nps-host', database: 'DEVELOPMENT',
#                               user: 'admin', password: 'secret')
#   res = c.query('SELECT id, name FROM customers')
#   res.rows.each { |r| puts r.inspect }        # values are Strings, nil = NULL
#   c.query_params('SELECT * FROM t WHERE name = ?', ["O'Brien"])
#   n = c.do('UPDATE t SET active = false')     # affected-row count

require 'socket'
require 'timeout'
require 'date' # (#487) DateTime parameters in literal
require 'digest'
require 'openssl'
require 'fiber' # (#816) Fiber.current on Ruby before 3.1
require 'fcntl' # (#656) clear O_NONBLOCK after a FIFO open
require 'io/wait' # (#983) IO#wait_readable: a wait that a Fiber scheduler sees
require_relative 'smartwire/version' # SmartWire::VERSION, the gem version
require_relative 'smartwire/kerberos'

module SmartWire
  # The one error type: the server's message (or a clear client-side one)
  # verbatim — never a generic wrapper hiding the actual problem.
  class Error < StandardError
    # (#237, #817) The SQLSTATE of this error, or nil. NPS sends no SQLSTATE
    # on the wire (only the text "ERROR:  ..."). The driver sets one for its
    # own transaction errors below. For a server error the first active row
    # of error-rules.json that matches the text gives it (see
    # SmartWire.error_rule); a text that matches no row gives nil. The
    # message stays the server text: the code is a separate attribute, so a
    # caller that matches the text sees no change.
    def sqlstate = @sqlstate
    attr_writer :sqlstate
    # (#817) The rule_order of the error-rules.json row that gave #sqlstate,
    # or nil.
    attr_accessor :sqlstate_rule

    # (#237) Client#query_multi: the results of the statements before the
    # one that failed (the server ran them). nil for other errors.
    attr_accessor :results
  end

  # (#237) A statement failed inside the open transaction. NPS then ignores
  # every later statement of the transaction (tag "*ABORT STATE*", no error),
  # so the driver refuses them before the send. Send ROLLBACK to end it.
  class TransactionAbortedError < Error
    def sqlstate = '25P02'
  end

  # (#237) COMMIT did not commit: a statement of the transaction failed, or
  # the COMMIT itself failed, and the transaction is rolled back. NPS answers
  # such a COMMIT with the tag "COMMIT", so without this error the caller
  # reads success while the data is gone.
  class TransactionRolledBackError < Error
    def sqlstate = '40000'
  end

  # (#252) The connection was lost after a COMMIT went out and before its
  # answer arrived. The server may have committed or not: the caller must
  # read the data again before a retry. A retry on a guess can store the
  # rows twice, and "rolled back" on a guess can lose them.
  class CommitOutcomeUnknownError < Error
    def sqlstate = '08007'
  end

  # (#252) The server closed the connection (EOF on a read). A subclass of
  # Error, so callers that rescue Error see no change. The driver uses it to
  # tell a lost link from a protocol error.
  class ConnectionLostError < Error
  end

  # (#298) The connect_timeout deadline ended the handshake. A subclass of
  # Error, so callers see no change. The driver uses it to let the deadline
  # pass through code that otherwise reads a failed read as "no more text".
  class ConnectTimeoutError < Error
  end

  # (#816) The timeout: of Client#each_row ended the statement: the driver
  # waited that long for the server. Only the time that the driver waits for
  # the server counts, never the time that the caller's block uses. The
  # driver cancelled the statement and read its answer to the end, so the
  # connection stays usable.
  class QueryTimeoutError < Error
    def sqlstate = '57014'
  end

  # (#1026) The timeout expired and the driver sent a cancel, but the
  # statement COMPLETED before the cancel took effect: the server sent its
  # tags and 'Z' and no error. It was not cancelled: in autocommit its work
  # is committed, in a transaction the work is in that transaction. The
  # rows that came after the timeout were read and dropped. Not a
  # QueryTimeoutError (57014): a caller that retries a "cancelled" INSERT
  # would store the row twice. Error#results holds the results read before
  # the timeout.
  # (#1026) SQLSTATE 01000 (warning): the statement succeeded, so the code
  # is from the warning class, never 57014 (cancelled). The state of the
  # work (committed, rolled back, open transaction) is in the message.
  class CompletedAfterTimeoutError < Error
    def sqlstate = '01000'
  end

  # (#950) The bytes of a CHAR, VARCHAR or VARFIXEDCHAR value are not valid
  # in the char_varchar_encoding of the connection (only utf8 can fail).
  # The message names the column. The driver read the whole answer before
  # it raised, so the connection stays usable.
  class CharDecodeError < Error
    def sqlstate = '22021'
  end

  # (#983) A value that typed: true cannot convert (the server text does not
  # parse as its type). The driver read the whole answer before it raised.
  class ValueDecodeError < Error
    def sqlstate = '22P02'
  end

  # (#983) Binary data for a parameter: it binds as the hex literal X'..',
  # which NPS stores in VARBINARY as the same bytes. A plain String binds as
  # text. The value is a String with the bytes.
  class Blob < String
    def initialize(bytes = '')
      super(bytes.to_s.b)
    end
  end

  # (#983) OIDs that typed: true converts. Every other type stays a String:
  # TIME, TIMETZ and INTERVAL have no exact Ruby class.
  INTEGER_OIDS = [20, 21, 23, 2500].freeze
  FLOAT_OIDS = [700, 701].freeze
  NUMERIC_OID = 1700
  BOOL_OID = 16
  DATE_OID = 1082
  # NPS sends a TIMESTAMP column as OID 1184 (live 7.2 and 11.2), with no
  # zone in the text; 1114 is the PostgreSQL OID. Both mean TIMESTAMP.
  TIMESTAMP_OIDS = [1114, 1184].freeze
  DATE_RE = /\A(\d{4,})-(\d\d)-(\d\d)( BC)?\z/.freeze
  TIMESTAMP_RE = /\A(\d{4,})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)(?:\.(\d{1,6}))?( BC)?\z/.freeze
  FLOAT_WORDS = { 'NaN' => Float::NAN, 'Infinity' => Float::INFINITY, '-Infinity' => -Float::INFINITY }.freeze

  # (#983) The Ruby value of the server text of one value (typed: true).
  # Integer for the integer types; BigDecimal for NUMERIC (every digit);
  # Float for REAL and DOUBLE; true or false; Date for DATE and a UTC Time
  # for TIMESTAMP, both in the proleptic Gregorian calendar as NPS (Ruby's
  # default calendar is Julian before 1582) and with year 0 for 1 BC. A
  # TIMESTAMP has no zone: the Time is UTC with the same wall clock, because
  # a local Time cannot hold a wall clock in a daylight-saving gap. Text
  # that does not parse raises ValueDecodeError: a guess would be wrong
  # data with no sign.
  def self.cast_value(text, oid)
    return text if text.nil?

    case oid
    when *INTEGER_OIDS then Integer(text, 10)
    when NUMERIC_OID
      raise ArgumentError unless text.match?(/\A[+-]?(\d+(\.\d*)?|\.\d+)\z/)

      require 'bigdecimal'
      BigDecimal(text)
    when *FLOAT_OIDS then FLOAT_WORDS.fetch(text) { Float(text) }
    when BOOL_OID then { 'true' => true, 'false' => false }.fetch(text) { raise ArgumentError }
    when DATE_OID
      m = DATE_RE.match(text) or raise ArgumentError
      require 'date'
      Date.new(astro_year(m[1], m[4]), m[2].to_i, m[3].to_i, Date::GREGORIAN)
    when *TIMESTAMP_OIDS
      m = TIMESTAMP_RE.match(text) or raise ArgumentError
      h, mi, sec = m[4].to_i, m[5].to_i, m[6].to_i
      raise ArgumentError if h > 23 || mi > 59 || sec > 59

      usec = m[7] ? m[7].ljust(6, '0').to_i : 0
      y, mo, d = astro_year(m[1], m[8]), m[2].to_i, m[3].to_i
      raise ArgumentError unless mo.between?(1, 12) && d.between?(1, 31)

      t = Time.utc(y, mo, d, h, mi, sec + Rational(usec, 1_000_000))
      raise ArgumentError unless t.month == mo && t.day == d # Time.utc rolls 02-30 over

      t
    else text
    end
  rescue ArgumentError, TypeError, Date::Error
    raise ValueDecodeError, "the server text #{text.to_s[0, 60].inspect} of type OID #{oid} does not parse as its type"
  end

  # (#983) The text of a date or timestamp for NPS: year 0 and below get
  # the BC form ("0044-03-15 BC" for Ruby year -43).
  def self.bc_text(year, rest)
    year <= 0 ? "#{format('%04d', 1 - year)}#{rest} BC" : "#{format('%04d', year)}#{rest}"
  end

  # (#983) NPS writes 1 BC as "0001 ... BC"; Ruby counts it as year 0.
  def self.astro_year(digits, bc) = bc ? 1 - digits.to_i : digits.to_i

  # (#1000) The text of a decode fault: the column (number and name), the
  # first bad byte and its offset. kind names the type ('an NVARCHAR', ...).
  def self.utf8_fault(bytes, i, names, kind)
    b = bytes.b
    at = 0
    b.dup.force_encoding(Encoding::UTF_8).each_char do |ch|
      break unless ch.valid_encoding?

      at += ch.bytesize
    end
    name = names && names[i] ? " (#{names[i].name})" : ''
    "column #{i + 1}#{name}: the bytes of #{kind} value are not valid UTF-8 " \
      "(byte 0x#{format('%02X', b.getbyte(at))} at offset #{at})"
  end

  # (#1000) bytes as a UTF-8 String, or CharDecodeError (SQLSTATE 22021)
  # that names the column. NPS sends NCHAR, NVARCHAR and every value of a
  # text row as UTF-8 (the session is nz_encoding utf8), but not JSON, JSONB
  # and JSONPATH (#1063, json_text). A value with invalid bytes must never
  # reach the caller as data in silence.
  # copy: false tags bytes in place: only for a String that the caller made
  # for this one call (a slice of a record).
  def self.utf8_text(bytes, i, names, kind, copy: true)
    s = (copy ? bytes.dup : bytes).force_encoding(Encoding::UTF_8)
    return s if s.valid_encoding?

    raise CharDecodeError, utf8_fault(bytes, i, names, kind)
  end

  # (#950) One value of the connect option char_varchar_encoding: the
  # canonical name and the Ruby encoding of the stored bytes.
  CharVarcharEncoding = Struct.new(:name, :encoding) do
    def to_s = name
  end

  # (#950) The accepted spellings: the same as the Python driver accepts. The
  # match ignores case. NPS stores CHAR and VARCHAR in the database encoding
  # (LATIN9 by default) and does not convert them for the session, so the
  # driver must know the encoding to give the right characters.
  CHAR_VARCHAR_ENCODINGS = begin
    l9 = CharVarcharEncoding.new('latin9', Encoding::ISO_8859_15).freeze
    l1 = CharVarcharEncoding.new('latin1', Encoding::ISO_8859_1).freeze
    u8 = CharVarcharEncoding.new('utf8', Encoding::UTF_8).freeze
    { 'latin9' => l9, 'latin-9' => l9, 'iso-8859-15' => l9,
      'latin1' => l1, 'latin' => l1, 'iso-8859-1' => l1,
      'utf8' => u8, 'utf-8' => u8 }.freeze
  end

  # (#950) The CharVarcharEncoding of an option value (String or Symbol).
  # An unknown value raises Error: a silent fall back to LATIN9 would give
  # wrong characters with no sign.
  def self.char_varchar_encoding(value)
    key = value.to_s.downcase if value.is_a?(String) || value.is_a?(Symbol)
    found = CHAR_VARCHAR_ENCODINGS[key]
    return found if found

    raise Error, "invalid char_varchar_encoding #{value.inspect}; allowed values: latin9 (default), latin-9, " \
                 'iso-8859-15, latin1, latin, iso-8859-1, utf8, utf-8; no connection was opened'
  end

  # (#1063, docs/session-settings.md 9.11) The connect option json_encoding:
  # :auto, :utf8 or :latin9. NPS 11.2 has no fixed wire encoding for JSON,
  # JSONB and JSONPATH: a value whose characters all exist in LATIN9 comes
  # as LATIN9 bytes, every other value as UTF-8 bytes, and the wire has no
  # marker. An unknown value raises: a silent default would give wrong
  # characters with no sign.
  JSON_ENCODINGS = { 'auto' => :auto, 'utf8' => :utf8, 'utf-8' => :utf8,
                     'latin9' => :latin9, 'latin-9' => :latin9, 'iso-8859-15' => :latin9 }.freeze

  def self.json_encoding(value)
    key = value.to_s.downcase if value.is_a?(String) || value.is_a?(Symbol)
    found = JSON_ENCODINGS[key]
    return found if found

    raise Error, "invalid json_encoding #{value.inspect}; allowed values: auto (default), utf8, utf-8, latin9, " \
                 'latin-9, iso-8859-15; no connection was opened'
  end

  # (#1063) The bytes of one JSON, JSONB or JSONPATH value as a UTF-8
  # String. mode :auto (or nil): UTF-8, and bytes that are not valid UTF-8
  # are LATIN9; this never raises. Limit of the server: LATIN9 bytes that
  # are also valid UTF-8 (0xC3 0xA9) read as the UTF-8 character.
  # :latin9 forces LATIN9. :utf8 forces UTF-8: invalid bytes raise
  # CharDecodeError (SQLSTATE 22021).
  def self.json_text(bytes, mode, i, names)
    unless mode == :latin9
      s = bytes.dup.force_encoding(Encoding::UTF_8)
      return s if s.valid_encoding?

      if mode == :utf8
        raise CharDecodeError, "#{utf8_fault(bytes, i, names, 'a JSON, JSONB or JSONPATH')}; " \
                               'set json_encoding to auto or latin9'
      end
    end
    # LATIN9 maps every byte to one character: this cannot fail.
    bytes.dup.force_encoding(Encoding::ISO_8859_15).encode(Encoding::UTF_8)
  end

  # The password token of NPS MD5 and SHA-256 login: base64 of the
  # digest with no '=' padding. Array#pack('m0') is core Ruby and gives the
  # same text as Base64.strict_encode64. The base64 gem is not a default gem
  # from Ruby 3.4, and the gem smartwire must not need it.
  def self.password_token(digest)
    [digest].pack('m0').delete('=')
  end

  # (#817) The rows of error-rules.json: a copy of the table of the sync
  # Python driver (a drift test keeps the two files the same). NPS sends no
  # SQLSTATE, so these rows map the server text to one. Data, not code: a
  # new row changes the result with no change here. Active rows only, in
  # rule_order. A caller can add a row at run time (then keep the order).
  # A missing or broken file fails the require: an empty table
  # would make every server error read as "no SQLSTATE".
  ERROR_RULES = begin
    require 'json'
    JSON.parse(File.read(File.join(__dir__, 'smartwire', 'error-rules.json')))['rules']
        .select { |r| r['is_active'] }.sort_by { |r| r['rule_order'] }
  end

  # (#817) The first active rule whose 'match' is a case-insensitive
  # substring of the server text, or nil.
  def self.error_rule(text)
    t = text.to_s.downcase
    ERROR_RULES.find { |r| t.include?(r['match'].downcase) }
  end

  # (#817) Set the SQLSTATE of err from the server text. Returns err.
  def self.tag_sqlstate(err, server_text)
    rule = error_rule(server_text)
    if rule && err.sqlstate.nil?
      err.sqlstate = rule['sqlstate']
      err.sqlstate_rule = rule['rule_order']
    end
    err
  end

  # The end of a -- comment: the first CR or LF. NPS ends the comment at a
  # bare CR too (live on NPS 7.2 and 11.2: "SELECT 1 AS a --x" CR ", 2 AS b"
  # gives two columns). Every SQL scanner of the driver uses this rule: a
  # scan that waits for LF reads the code after a CR as comment, and a bound
  # value after it could leave its literal. LINE_END_B is for binary text.
  LINE_END = /[\r\n]/.freeze
  LINE_END_B = Regexp.new('[\r\n]'.b, Regexp::NOENCODING).freeze

  # (B2) A path in its plain form: the Windows verbatim prefix goes
  # (\\?\C:\x gives C:\x, \\?\UNC\srv\share gives \\srv\share). The bulk load
  # puts its work directory into the SQL text, and the server cannot read
  # a verbatim path there. No other path starts with the prefix.
  def self.plain_path(path)
    return "\\\\#{path[8..]}" if path.start_with?('\\\\?\\UNC\\')
    return path[4..] if path.start_with?('\\\\?\\')

    path
  end

  # (B2) The canonical path, in its plain form: the verbatim prefix goes
  # BEFORE the resolve and again after it, so a '..' inside a \\?\ path is
  # normalised before any inside-root check, and every check compares
  # plain paths. A server-sent path is checked only in this form.
  def self.real_plain(path)
    plain_path(File.realpath(plain_path(path.to_s)))
  end

  # (#252) Index just after the /* */ comment that starts at byte i of the
  # binary string s, or nil when it does not end. NPS nests block comments
  # ("/* a /* b */ c */" is one comment), so the scan counts the depth: the
  # first "*/" does not end an outer comment.
  def self.skip_block_comment(s, i)
    depth = 0
    n = s.bytesize
    while i < n
      if s.getbyte(i) == 47 && s.getbyte(i + 1) == 42 # /*
        depth += 1
        i += 2
      elsif s.getbyte(i) == 42 && s.getbyte(i + 1) == 47 # */
        depth -= 1
        i += 2
        return i if depth.zero?
      else
        i += 1
      end
    end
    nil
  end

  # (#252) The first word (upper case) of each statement of a SQL text, in
  # order. Empty statements give no entry; a statement that starts with no
  # word gives ''. The driver counts COMMIT and ROLLBACK statements with it,
  # to tie the tags of the answer to them. The scan must never invent a
  # statement, so ';' splits only outside '...' literals (doubled quotes; a
  # backslash is no escape on NPS), "..." identifiers, -- comments, nested
  # /* */ comments, and a BEGIN_PROC ... END_PROC body of CREATE [OR
  # REPLACE] PROCEDURE. Returns nil when the scan is not sure: an
  # unterminated literal or comment, a body with no END_PROC, or BEGIN_PROC
  # in any other statement. The caller then uses a smaller rule.
  def self.statement_heads(sql)
    words = statement_words(sql)
    words&.map(&:first)
  end

  # (#488) The first words (at most 4, upper case; '' for a literal) of each
  # statement, with the split rules of statement_heads. nil when unsure.
  # (B2) After the first word, a "quoted" name counts as its content in
  # upper case (SET "datestyle" gives SET, DATESTYLE).
  def self.statement_words(sql)
    s = sql.to_s.b
    n = s.bytesize
    heads = []
    words = [] # the first words of the current statement (at most 4)
    in_proc = false
    i = 0
    while i < n
      c = s.getbyte(i)
      if [39, 34].include?(c) # ' or "
        k = i + 1
        loop do
          k = s.index(c.chr, k)
          return nil if k.nil?

          if s.getbyte(k + 1) == c
            k += 2
            next
          end
          break
        end
        if words.empty?
          words << ''
        elsif c == 34 && words.size < 4
          # (B2) A quoted name after the first word counts by its content,
          # in upper case, "" as one quote: NPS takes SET "DATESTYLE" and
          # SET "datestyle" (live, NPS 7.2 and 11.2), so the guard must see
          # the name. The first word of a statement stays '' (no keyword).
          words << s.byteslice(i + 1, k - i - 1).gsub('""'.b, '"'.b).upcase
        end
        i = k + 1
      elsif c == 45 && s.getbyte(i + 1) == 45 # --
        # NPS ends a -- comment at the first CR or LF (live, NPS 7.2 and
        # 11.2). A scan that waits for LF reads code after a CR as comment.
        k = s.index(LINE_END_B, i)
        i = k.nil? ? n : k + 1
      elsif c == 47 && s.getbyte(i + 1) == 42 # /*
        i = skip_block_comment(s, i) or return nil
      elsif c == 59 # ;
        unless in_proc
          heads << words unless words.empty?
          words = []
        end
        i += 1
      elsif (c | 0x20).between?(97, 122) || c == 95 || c >= 128 # a word
        j = i + 1
        j += 1 while j < n && (w = s.getbyte(j)) && ((w | 0x20).between?(97, 122) || w == 95 || w == 36 ||
                                                     w.between?(48, 57) || w >= 128)
        word = s.byteslice(i, j - i).upcase
        if word == 'BEGIN_PROC' && !in_proc
          head = words.first(4)
          head = [head[0], *head[3..]] if head[1] == 'OR' && head[2] == 'REPLACE'
          return nil unless head[0] == 'CREATE' && head[1] == 'PROCEDURE'

          in_proc = true
        elsif word == 'END_PROC' && in_proc
          in_proc = false
        end
        words << word if words.size < 4
        i = j
      else
        words << '' if words.empty? && ![32, 9, 10, 13, 12, 11].include?(c)
        i += 1
      end
    end
    return nil if in_proc

    heads << words unless words.empty?
    heads
  end

  # (#488) The driver sets DateStyle ISO at connect and parses ISO date text
  # only. A SQL SET DATESTYLE changes the text of every later DATE and
  # TIMESTAMP. The driver refuses it before the send.
  DATESTYLE_REFUSED = 'SET DATESTYLE is refused: the driver reads DATE and TIMESTAMP text in the ISO ' \
                      'style only, and another DateStyle makes it decode dates wrongly (#488); format ' \
                      'a date in SQL with TO_CHAR'

  # (#488) True when a statement of sql is SET [SESSION | LOCAL] DATESTYLE.
  # When the split is not sure, any such text counts: the check can only
  # refuse too much, never too little.
  DATESTYLE_FALLBACK = /\bSET\s+(?:(?:SESSION|LOCAL)\s+)?(?:DATESTYLE\b|"DATESTYLE")/i.freeze

  def self.sets_datestyle?(sql)
    words = statement_words(sql)
    if words.nil?
      # (B2, DATESTYLE GUARD WITH COMMENTS) In the unsure fallback a comment
      # is a blank too: SET/**/DATESTYLE and SET --x<LF>"DATESTYLE" count.
      # The driver checks the text as it is AND with the comments blanked,
      # so a '--' inside a literal cannot hide a real SET: the check can
      # only refuse more.
      text = sql.to_s.b
      return true if text.match?(DATESTYLE_FALLBACK)

      return blank_comments(text).match?(DATESTYLE_FALLBACK)
    end

    words.any? do |w|
      w[0] == 'SET' && (w[1] == 'DATESTYLE' || (%w[SESSION LOCAL].include?(w[1]) && w[2] == 'DATESTYLE'))
    end
  end

  # (B2) The text with every comment replaced by one blank: /* */ nests on
  # NPS, and a -- comment ends at the first CR or LF. Only for the unsure
  # fallback of sets_datestyle?: it ignores literals on purpose.
  def self.blank_comments(text)
    out = +''
    i = 0
    n = text.bytesize
    while i < n
      if text.byteslice(i, 2) == '--'
        j = text.index(LINE_END_B, i) || n
        out << ' '
        i = j
      elsif text.byteslice(i, 2) == '/*'
        depth = 0
        while i < n
          two = text.byteslice(i, 2)
          if two == '/*'
            depth += 1
            i += 2
          elsif two == '*/'
            depth -= 1
            i += 2
            break if depth.zero?
          else
            i += 1
          end
        end
        out << ' '
      else
        out << text.byteslice(i, 1)
        i += 1
      end
    end
    out
  end

  # (#1026 S-C) The first keywords of the statements that cannot change the
  # session. CREATE and ALTER have extra checks in changes_session?. The
  # list is the one of the .NET driver (#982).
  SESSION_SAFE_KEYWORDS = %w[SELECT WITH INSERT UPDATE DELETE TRUNCATE BEGIN START COMMIT END ROLLBACK
                             ABORT SHOW EXPLAIN DROP GRANT REVOKE COMMENT GROOM GENERATE].freeze
  TEMP_WORDS = %w[TEMP TEMPORARY GLOBAL LOCAL].freeze

  # (#1026 S-C) True when a statement of sql can change the session on the
  # server. A SmartWire::Pool drops such a connection at checkin, because a
  # checkin cannot undo it and the next user would inherit it. This is an
  # allowlist and it fails closed, as the .NET driver (#982): a statement
  # is clean only when its first keyword is in SESSION_SAFE_KEYWORDS, or it
  # is a CREATE that is not CREATE TEMP / TEMPORARY / GLOBAL / LOCAL, or an
  # ALTER that is not ALTER SESSION. SET, RESET, CALL, EXEC, EXECUTE and an
  # unknown or new keyword are changes. A SELECT or WITH with INTO TEMP
  # makes a temp table (measured on NPS 7.2 and 11.2), so it is a change
  # too. A text that the split is not sure of is a change. Why fail closed:
  # a false change costs one new session, a false "clean" gives the next
  # user a changed session and wrong data with no error. Limit: a
  # procedure called in a SELECT (SELECT my_proc()) is not seen; call
  # Client#mark_session_dirty after it.
  def self.changes_session?(sql)
    words = statement_words(sql)
    return true if words.nil?

    words.any? do |w|
      case w[0]
      when 'CREATE' then w[1].nil? || TEMP_WORDS.include?(w[1])
      when 'ALTER' then w[1].nil? || w[1] == 'SESSION'
      when 'SELECT', 'WITH' then into_temp?(sql)
      else !SESSION_SAFE_KEYWORDS.include?(w[0])
      end
    end
  end

  # (#1026 S-C) True when sql has the word INTO, outside quotes and
  # comments, followed by TEMP, TEMPORARY, GLOBAL or LOCAL (comments between
  # the two words are skipped). The whole text is scanned: it can only find
  # too much, never too little.
  def self.into_temp?(sql)
    s = sql.to_s.b
    n = s.bytesize
    i = 0
    after_into = false
    while i < n
      c = s.getbyte(i)
      if (c | 0x20).between?(97, 122) || c == 95 || c >= 128
        j = i + 1
        j += 1 while j < n && (w = s.getbyte(j)) && ((w | 0x20).between?(97, 122) || w == 95 || w == 36 ||
                                                     w.between?(48, 57) || w >= 128)
        word = s.byteslice(i, j - i).upcase
        return true if after_into && TEMP_WORDS.include?(word)

        after_into = word == 'INTO'
        i = j
      elsif [39, 34].include?(c) # a literal or a quoted identifier
        k = i + 1
        k += (s.getbyte(k) == c ? 2 : 1) while k < n && !(s.getbyte(k) == c && s.getbyte(k + 1) != c)
        after_into = false
        i = k + 1
      elsif c == 45 && s.getbyte(i + 1) == 45 # --
        # NPS ends a -- comment at the first CR or LF (live, NPS 7.2 and
        # 11.2). A scan that waits for LF reads code after a CR as comment.
        k = s.index(LINE_END_B, i)
        i = k.nil? ? n : k + 1
      elsif c == 47 && s.getbyte(i + 1) == 42 # /*
        i = skip_block_comment(s, i) || n
      else
        after_into = false unless [32, 9, 10, 13, 12, 11].include?(c)
        i += 1
      end
    end
    false
  end

  # (#983) Wait until io (a socket, or an SSLSocket by its TCP socket) is
  # ready to read (dir :read) or write, at most timeout seconds. Truthy
  # when ready, nil at the timeout. IO.select does not call the hook of a
  # Fiber scheduler on Ruby 3.0 (measured), so one wait blocked every fiber
  # of the thread; IO#wait_readable and #wait_writable call io_wait. With
  # no scheduler they wait like IO.select.
  def self.wait_ready(io, dir, timeout)
    io = io.to_io
    dir == :read ? io.wait_readable(timeout) : io.wait_writable(timeout)
  end

  # #134: true when a TLS session with this protocol and OpenSSL cipher name
  # has forward secrecy. TLS 1.3 always has it. Below TLS 1.3, only an
  # ephemeral (EC)DHE key exchange has it; RSA key exchange (for example
  # AES256-SHA256) and plain PSK do not.
  def self.forward_secret?(protocol, cipher)
    return true if protocol.to_s == 'TLSv1.3'

    cipher.to_s.match?(/\A(?:ECDHE|DHE|EDH)-/)
  end

  Column = Struct.new(:name, :oid)

  # A decoded result set: columns (name+oid) and rows of Strings (nil = NULL).
  class Result
    attr_reader :columns, :rows
    # (#237) The command tag of the statement ("SELECT", "INSERT 0 5", ...),
    # or nil when the server sent none, and the affected-row count from the
    # tag (-1 when the tag carries none).
    attr_accessor :tag, :update_count

    def initialize
      @columns = []
      @rows = []
      @tag = nil
      @update_count = -1
      @row_set = false
    end

    # (#237) True when the statement returned a row description (a SELECT,
    # also with 0 rows). DDL and DML results have no row set.
    def row_set? = @row_set

    def mark_row_set! = (@row_set = true)

    # Column index by case-insensitive name (unquoted identifiers fold to
    # upper case on NPS, so this is what callers expect).
    def column_index(name)
      @columns.index { |c| c.name.casecmp?(name) }
    end
  end

  # (#944) The index after the /* */ comment that starts at character i of
  # the text sql, or nil when it does not end. NPS nests block comments
  # ("/* a /* b */ c */" is one comment), so the scan counts the depth. This
  # is the same rule as skip_block_comment, for a text that is indexed by
  # characters.
  def self.block_comment_end(sql, i)
    depth = 1
    j = i + 2
    while j <= sql.length
      open = sql.index('/*', j)
      close = sql.index('*/', j)
      return nil if close.nil?

      if open && open < close
        depth += 1
        j = open + 2
      else
        depth -= 1
        return close + 2 if depth.zero?

        j = close + 2
      end
    end
    nil
  end

  # (#944) The indexes of the code characters of a SQL text: each non-blank
  # character outside comments. A literal or a quoted identifier counts once,
  # at its opening quote ('...' and "..." with doubled-quote escapes). -- and
  # nested /* */ comments are skipped. An unterminated literal, identifier or
  # block comment raises Error. The catalog uses it to find a ';' that would
  # start a second statement. only: a character; then only the positions of
  # that character are kept (placeholder_positions uses it for '?').
  def self.code_positions(sql, only: nil)
    pos = []
    i = 0
    n = sql.length
    while i < n
      c = sql[i]
      if c == "'" || c == '"'
        j = i + 1
        loop do
          k = sql.index(c, j)
          if k.nil?
            kind = c == "'" ? 'string literal' : 'quoted identifier'
            raise Error, "unterminated #{kind} at offset #{i}"
          end
          if k + 1 < n && sql[k + 1] == c
            j = k + 2
            next
          end
          pos << i if only.nil? || only == c
          i = k + 1
          break
        end
      elsif c == '-' && sql[i + 1] == '-'
        # NPS ends a -- comment at the first CR or LF (live, NPS 7.2 and
        # 11.2: "SELECT 1 AS a --x" CR ", 2 AS b" gives two columns).
        k = sql.index(LINE_END, i)
        i = k.nil? ? n : k + 1
      elsif c == '/' && sql[i + 1] == '*'
        # NPS nests /* */ comments (live, NPS 7.2 and 11.2): count the depth.
        k = block_comment_end(sql, i)
        raise Error, "unterminated /* comment at offset #{i}" if k.nil?

        i = k
      else
        pos << i if only ? only == c : !c.match?(/\s/)
        i += 1
      end
    end
    pos
  end

  # Indexes of each '?' outside '...' literals, "..." identifiers (both
  # with doubled-quote escapes), -- comments and /* */ comments (#80). An
  # unterminated literal, identifier or block comment raises Error. A /*
  # inside a comment opens a nested comment, as on NPS, so "/* a /* ? */ ? */"
  # holds no placeholder.
  def self.placeholder_positions(sql)
    code_positions(sql, only: '?')
  end

  # (#816) The result of Client#each_row without a block: the rows of one
  # SELECT, read from the socket as the caller asks for them. #next gives
  # one row and raises StopIteration at the end. #each (and every
  # Enumerable method, such as first(10)) reads the rows; when it ends
  # before the last row, the stream is closed. #close ends the stream before
  # the last row: the driver reads the rest (no cancel), so the
  # connection stays usable. Call #close when you stop early with #next:
  # until then the connection is busy. Client#close also closes it.
  class RowStream
    include Enumerable

    # guard: (#1026 S-B) the SmartWire::Pool::Lease that made the stream, or
    # nil. After the checkin of that lease the stream refuses: the
    # connection belongs to the next caller.
    def initialize(client, sql, timeout, guard: nil)
      @client = client
      @guard = guard
      @state = :new # :new, :open, :done, :closed, :lost, :superseded
      @reading = false
      @enum = Enumerator.new do |y|
        client.send(:stream_rows, sql, timeout, self) { |row| y << row }
      end
    end

    # The Columns of the row set (nil before the first row arrives).
    def columns = @client.stream_columns

    LOST = 'the connection was closed before the end of the stream'
    SUPERSEDED = 'a later statement on the connection ended this row stream before its end; ' \
                 'the driver read and dropped the rest of the rows'

    def next
      # (#816) A stream that something else ended is never a normal end of
      # rows: the caller did not get every row.
      raise ConnectionLostError, LOST if @state == :lost
      raise Error, SUPERSEDED if @state == :superseded
      raise Error, 'the row stream is closed' if @state == :closed
      raise Error, Pool::Lease::STALE if @guard&.checked_in?

      @state = :open
      @reading = true
      begin
        @enum.next
      ensure
        @reading = false
      end
    rescue StopIteration
      @state = :done
      raise
    rescue Exception # rubocop:disable Lint/RescueException
      # An error ends the stream: the driver drained the answer, or closed
      # the connection when that failed.
      @state = :done if %i[new open].include?(@state)
      raise
    end

    def each(&blk)
      return enum_for(:each) unless blk

      done = false
      loop { blk.call(self.next) } # loop ends at StopIteration
      done = true
      self
    ensure
      close unless done
    end

    # End the stream. A no-op when it has not started or has ended. The
    # driver reads the rest of the answer from the socket and drops it (no
    # cancel). It does not resume the suspended reader, so any thread may
    # call close. When the rest does not arrive (drain_seconds without
    # data), the driver closes the connection and raises
    # ConnectionLostError: an open transaction is then lost.
    def close
      if @state == :open
        @state = :closed
        @client.send(:close_stream, self)
      end
      @state = :closed if %i[new open done].include?(@state)
      nil
    end

    def closed? = !%i[new open].include?(@state)

    # True while a thread reads a row through #next.
    def reading? = @reading

    private

    def mark_ended(state)
      @state = state if %i[new open].include?(@state)
    end
  end

  # (#983) A SQL template with '?' placeholders, checked once. NPS has no
  # server-side prepare on the simple-query channel: each call binds the
  # values on the client with the same literal rules as query_params (#80,
  # #93, #487), then sends the text. Made by Client#prepare.
  class Statement
    attr_reader :sql, :param_count

    # via: (#1026 S-B) the SmartWire::Pool::Lease that made the statement,
    # or nil. Every call goes through it, so after the checkin of the lease
    # the statement refuses and sends nothing.
    def initialize(client, sql, via: nil)
      raise Error, "SQL text must be a String, got #{sql.class}: nothing was sent" unless sql.is_a?(String)
      raise Error, 'empty SQL statement: nothing was sent to the server' if sql.strip.empty?

      @client = client
      @via = via
      @sql = sql.dup.freeze
      @positions = SmartWire.placeholder_positions(@sql).freeze # raises for a bad template
      @param_count = @positions.size
    end

    def query(*params) = target.query(render(params))
    def query_multi(*params) = target.query_multi(render(params))
    def do(*params) = target.do(render(params))

    def each_row(*params, timeout: nil, &blk) = target.each_row(render(params), timeout: timeout, &blk)

    # One count per set; see Client#execute_batch.
    def execute_batch(param_sets) = target.execute_batch(@sql, param_sets)

    # The SQL text with the values bound. It sends nothing.
    def render(params) = @client.send(:render_at, @sql, @positions, params)

    private

    # The lease when the statement came from one (it refuses after the
    # checkin), else the client.
    def target
      raise Error, Pool::Lease::STALE if @via&.checked_in?

      @via || @client
    end
  end

  class Client
    # ---- HSV2 handshake opcodes / auth codes / the master key --------------
    HSV2_CLIENT_BEGIN  = 1
    HSV2_DB            = 2
    HSV2_USER          = 3
    HSV2_REMOTE_PID    = 6
    HSV2_CLIENT_TYPE   = 8
    HSV2_PROTOCOL      = 9
    HSV2_SSL_NEGOTIATE = 11
    HSV2_SSL_CONNECT   = 12
    HSV2_64BIT_VARLENA = 17
    HSV2_CLIENT_DONE   = 1000
    CP_VERSION_5       = 5

    # THE MASTER KEY (verified live NPS 7.2 + 11.2): announce as a "blessed"
    # client type and the appliance treats us as trusted on EVERY generation
    # — external tables, describes and decoding all work through one code
    # path. This driver announces ODBC (2); use REMOTESOURCE 'odbc' in SQL.
    CLIENT_TYPE_ODBC = 2

    AUTH_REQ_OK = 0
    AUTH_REQ_PASSWORD = 3
    AUTH_REQ_MD5 = 5
    AUTH_REQ_SHA256 = 6
    # Kerberos: code 2 is the legacy krb5_sendauth exchange (the path THIS
    # driver actually takes — it announces CLIENT_TYPE_ODBC, same as the C
    # reference driver, and the live matrix puts ODBC on code 2); code 7 is
    # the PostgreSQL-style GSS-API exchange, implemented for completeness
    # in case a differently configured appliance offers it instead. See
    # netezza/kerberos.rb and #kerberos_sendauth/#kerberos_gss below.
    AUTH_REQ_KRB5 = 2
    # Largest external-table block size the client accepts (#44); matches C.
    EXT_MAX_BLOCK_SIZE = 16 * 1024 * 1024
    AUTH_REQ_GSS = 7
    AUTH_REQ_GSS_CONTINUE = 8

    # external-table block protocol statuses
    EXTAB_SOCK_DATA  = 1
    EXTAB_SOCK_ERROR = 2
    EXTAB_SOCK_DONE  = 3
    # (#292) The EXTAB_ERROR answer to a load request: exactly 12 bytes, the
    # int32 status and two strings of 2 bytes, each with an int16 length.
    # Live NPS 11.2 and 7.2 (raw wire capture): the server reads exactly 8
    # bytes after the status. A longer frame (the old status + message + file
    # name) made the server read byte 13 as a new command ("FATAL 1:  Socket
    # command type g unknown") and end the session. With these 12 bytes the
    # server sends 'x', the log-file exchange 'e', 'E' "Transaction rolled
    # back by client" and 'Z', and the session stays usable. The server never
    # shows the two strings, so the local reason (the file, errno, a policy
    # refusal) stays in the local error and nothing about the client file
    # system goes on the wire (#51).
    EXT_LOAD_ERROR_FRAME = [EXTAB_SOCK_ERROR, 2].pack('Nn') + 'ER' + [2].pack('n') + 'OR'

    # dbos field type codes (the DBOS engine enum, not PG OIDs)
    SW_DOUBLE = 2; SW_INT = 3; SW_FLOAT = 4; SW_DATE = 6; SW_NUMERIC = 7
    SW_TIME = 8; SW_TIMESTAMP = 9; SW_INTERVAL = 10; SW_TIMETZ = 11
    SW_BOOL = 12; SW_INT1 = 13; SW_BINARY = 14; SW_CHAR = 15; SW_VARCHAR = 16
    SW_UNKNOWN = 18; SW_INT2 = 19; SW_INT8 = 20; SW_VARFIXEDCHAR = 21
    SW_GEOMETRY = 22; SW_VARBINARY = 23; SW_NCHAR = 25; SW_NVARCHAR = 26
    SW_JSON = 30; SW_JSONB = 31; SW_JSONPATH = 32
    # (#1063) The type OIDs of JSON, JSONB and JSONPATH in a row
    # description (live NPS 11.2.1.10; NPS 7.2 has no JSON types).
    JSON_OIDS = [2652, 2653, 2654].freeze

    # Affected-row count of the last call: the total of its INSERT, UPDATE and
    # DELETE statements (#635); with none of them, the count from the last
    # command tag ("INSERT 0 5"); -1 if none.
    attr_reader :last_update_count
    # (#1121) The command tag of the last statement of the last call that
    # completed, for example "INSERT 0 5" or "SELECT", or nil. Each call
    # starts again at nil. When a later statement of a SQL text fails, the
    # value keeps the tag of the last statement that completed before it; when
    # the first one fails, it is nil. Result#tag holds the tag of each result.
    attr_reader :status_message
    # (#298) What a Timeout or an Interrupt during COMMIT left behind: :rolled_back,
    # :unknown or :committed. nil when the last interrupt was not during COMMIT.
    attr_reader :last_commit_outcome
    attr_reader :host, :database, :user

    # (B2) The identifier_case of the server for the session of this
    # connection, or nil before the first read. Catalog#identifier_case
    # reads and sets it; the leases of a pool share it through the Client.
    attr_accessor :smartwire_identifier_case

    # (#656) false (default): an unload refuses a file that exists already.
    # true: an unload replaces it. A log file is never replaced.
    attr_accessor :unload_overwrite

    # (#656) false (default). true: an unload to a taken name writes
    # NAME.YYYYMMDD-HHMMSS (then .2, .3). unload_overwrite wins when both are on.
    attr_accessor :unload_timestamp

    # security_level: 0 prefer unsecured (default), 1 only unsecured,
    # 2 prefer TLS, 3 only TLS.
    #
    # kerberos: true authenticates from the caller's Kerberos ticket cache
    # (kinit) instead of a password — password is ignored in this mode. An
    # explicit opt-in: a caller who did not pass kerberos: true gets a
    # clear error if the server offers a Kerberos auth code anyway (never
    # a silent GSSAPI attempt behind a supplied password), and a caller
    # who did gets a clear error if the server does not offer one (e.g.
    # this user is not Kerberos-mapped on this appliance). Kerberos is a
    # RUNTIME capability only (fiddle against the system
    # libgssapi_krb5.so.2) — it is never required to install or use this
    # driver for password auth.
    # ssl_verify (GH #3): 'none' (default), 'ca' or 'full'.
    #   none -- encrypt without verifying the certificate
    #   ca   -- validate the chain against ssl_root_cert, or the system trust
    #           store when that is not given
    #   full -- 'ca' plus hostname/IP checking
    # ssl_root_cert: PEM file holding the appliance certificate or its CA;
    # setting it implies ssl_verify: 'ca' (never 'full').
    #
    # The default is 'none' for COMPATIBILITY, not preference: appliances ship
    # certificates that no trust store contains and which are, in the field,
    # long expired, so verifying by default would break every working
    # security_level 2/3 connection the moment someone upgraded this driver.
    # Unverified TLS gives confidentiality against a passive observer but NO
    # protection against an active man-in-the-middle, so it warns once per
    # process. Three-way rather than a boolean because a stock appliance
    # certificate cannot satisfy hostname checking, so a boolean 'verify' would
    # offer a secure mode that is impossible to use.
    # local_data_dir (GH #5): confine external-table local file I/O to this
    # directory. nil (the default) leaves behaviour unchanged. Honest threat
    # model: the path arrives in the appliance's external-table handshake, echoed
    # from the caller's OWN DATAOBJECT clause, so under the normal trust model it
    # is not attacker-controlled and this is NOT a live vulnerability. It is
    # defence-in-depth against a COMPROMISED OR SPOOFED appliance — a real
    # scenario precisely because certificate verification is off by default,
    # which lets a man-in-the-middle choose these paths.
    # require_forward_secrecy (#134): false (the default) connects to a TLS
    # session without forward secrecy (TLS 1.2 with RSA key exchange, which
    # NPS 7.2 negotiates) and writes ONE warning per connection to $stderr.
    # true closes such a session before any authentication byte is sent and
    # raises SmartWire::Error. The option also needs a TLS session: with it,
    # security_level 0 (prefer unsecured) asks for TLS as level 2 does, level
    # 1 (only unsecured) is refused before any network I/O, and a server that
    # declines TLS ('N') is refused before any authentication byte.
    #
    # tcp_keepalive (#257): true (default) turns on TCP keepalive. NPS sends
    # no signal when a connection dies, and the OS default waits 2 hours
    # (Linux) before the first probe. tcp_keepalive_idle (default 60 s),
    # tcp_keepalive_interval (15 s) and tcp_keepalive_count (4) find a dead
    # peer in about 2 minutes. false leaves the socket at the OS defaults.
    # Ruby sets only what the platform has: TCP_KEEPIDLE (TCP_KEEPALIVE on
    # macOS), TCP_KEEPINTVL, TCP_KEEPCNT. A missing option gives one WARNING.
    #
    # on_connect (#1121, CATALOG-AND-LOAD.md section 6): a Proc that gets the
    # new Client after the login and the session settings, and before
    # connect returns, for example to set the session up. When it raises, the
    # driver closes the connection and the error goes to the caller. It must
    # not leave a transaction open: with autocommit false, call commit in it,
    # or connect raises Error and closes the connection. The statements of
    # on_connect are part of the connect: they do not count as a session
    # change for a SmartWire::Pool.
    #
    # connect_timeout (#271): seconds for the whole handshake (TCP connect,
    # TLS, login, authentication), default 30. nil means no deadline. A
    # server that stops in the middle of the handshake then fails the connect
    # instead of blocking it for ever. The deadline ends with connect: the
    # statements later follow the timeout and cancel rules of #query.
    def self.connect(host:, database:, user:, password: nil, port: 5480, security_level: 0,
                     kerberos: false, ssl_verify: 'none', ssl_root_cert: nil,
                     local_data_dir: nil, require_forward_secrecy: false, unload_overwrite: false, unload_timestamp: false,
                     connect_timeout: DEFAULT_CONNECT_TIMEOUT, tcp_keepalive: true,
                     tcp_keepalive_idle: 60, tcp_keepalive_interval: 15, tcp_keepalive_count: 4,
                     drain_seconds: DEFAULT_STREAM_DRAIN_SECONDS, char_varchar_encoding: 'latin9',
                     json_encoding: 'auto', autocommit: true, on_notice: nil, typed: false, session: nil,
                     on_connect: nil)
      # (#748) A port outside 1..65535 reaches the OS wrapped (70000 became
      # 4464) or as a raw SocketError, so the login went to another service.
      # Refuse it here, before any network I/O. A String is refused too.
      unless port.is_a?(Integer) && port.between?(1, 65_535)
        raise Error, "port must be an Integer from 1 to 65535, got #{port.inspect}; nothing was sent"
      end

      # (#257) Refuse a bad value before any network I/O.
      [[:tcp_keepalive_idle, tcp_keepalive_idle, 32_767], [:tcp_keepalive_interval, tcp_keepalive_interval, 32_767],
       [:tcp_keepalive_count, tcp_keepalive_count, 127]].each do |name, v, top|
        next if v.is_a?(Integer) && v.between?(1, top)

        raise Error, "#{name} must be an Integer from 1 to #{top}, got #{v.inspect}"
      end
      # (#450) A URL or a config file gives a string. Accept the same words
      # as every driver, in any case, and refuse anything else.
      tcp_keepalive = case tcp_keepalive.is_a?(String) ? tcp_keepalive.strip.downcase : tcp_keepalive
                      when true, 'true', '1', 'yes', 'on' then true
                      when false, 'false', '0', 'no', 'off' then false
                      else raise Error, "tcp_keepalive must be true or false, got #{tcp_keepalive.inspect}"
                      end
      unless connect_timeout.nil? || (connect_timeout.is_a?(Numeric) && connect_timeout.positive?)
        raise Error, "connect_timeout must be a positive number of seconds or nil, got #{connect_timeout.inspect}"
      end

      # (#816) Owner decision: the no-data limit of the drain after an early
      # end of a stream is a connection option, default 60 s.
      unless drain_seconds.is_a?(Numeric) && drain_seconds.positive?
        raise Error, "drain_seconds must be a positive number of seconds, got #{drain_seconds.inspect}"
      end
      # (#950) An unknown value raises here, before any network I/O.
      char_enc = SmartWire.char_varchar_encoding(char_varchar_encoding)
      json_enc = SmartWire.json_encoding(json_encoding) # (#1063) the same: before any network I/O
      # (#983) Only true or false: a String such as 'false' is truthy in Ruby
      # and would turn a wanted transaction into autocommit in silence.
      unless [true, false].include?(autocommit)
        raise Error, "autocommit must be true or false, got #{autocommit.inspect}; nothing was sent"
      end
      raise Error, "typed must be true or false, got #{typed.inspect}; nothing was sent" unless [true, false].include?(typed)
      unless on_notice.nil? || on_notice.respond_to?(:call)
        raise Error, "on_notice must respond to call (a Proc), got #{on_notice.class}; nothing was sent"
      end
      # (#1121) CATALOG-AND-LOAD.md section 6: a wrong on_connect is refused
      # before any network I/O.
      unless on_connect.nil? || on_connect.respond_to?(:call)
        raise Error, "on_connect must respond to call (a Proc that takes the connection), got #{on_connect.class}; " \
                     'no connection was opened'
      end

      # (#983) Session settings (#102): resolve and check them all before any
      # network I/O. A bad name, value or file raises Session::SettingError.
      resolved = Session.resolve(host, port, database, session)

      client = new
      client.instance_variable_set(:@char_enc, char_enc)
      client.instance_variable_set(:@json_enc, json_enc)
      client.unload_overwrite = unload_overwrite == true
      client.unload_timestamp = unload_timestamp == true
      client.instance_variable_set(:@stream_drain_seconds, drain_seconds)
      client.instance_variable_set(:@notice_handler, on_notice)
      client.typed = typed
      client.instance_variable_set(:@keepalive,
                                   tcp_keepalive ? [tcp_keepalive_idle, tcp_keepalive_interval, tcp_keepalive_count] : nil)
      client.send(:do_connect, host, port, database, user, password, security_level, kerberos,
               ssl_verify, ssl_root_cert, local_data_dir, require_forward_secrecy, connect_timeout)
      # (#983) Apply the session settings after login, in rule_order. A
      # failed SET fails the connect and closes the connection: a setting
      # is never skipped. The driver statements of the connect and these
      # SETs always run in autocommit.
      begin
        client.send(:apply_session, resolved)
      rescue Exception # rubocop:disable Lint/RescueException
        client.send(:close_quietly)
        raise
      end
      client.instance_variable_set(:@autocommit, autocommit)
      # (#1026) The SET statements of the connect are the session that every
      # user of the connection expects: they do not count as a change.
      client.instance_variable_set(:@session_changed, false)
      client.send(:run_on_connect, on_connect) if on_connect
      # The tags of the connect belong to no call of the caller.
      client.instance_variable_set(:@status_message, nil)
      client
    end

    # (#983) The query_timeout of the connection in seconds (0 = no limit).
    # The session setting query_timeout gives the default. It counts the
    # time that the driver waits for the server during a statement. When it
    # is used up, the driver cancels the statement, reads the answer to its
    # end and raises QueryTimeoutError (57014); the connection stays usable.
    # The timeout: of each_row replaces it for that call.
    attr_reader :query_timeout

    def query_timeout=(seconds)
      unless seconds.is_a?(Numeric) && !seconds.negative? && seconds.finite?
        raise Error, "query_timeout must be 0 (no limit) or a positive number of seconds, got #{seconds.inspect}"
      end

      @query_timeout = seconds
    end

    # (#983) The query_timeout that the session settings gave (0 = none).
    # SmartWire::Pool puts it back at checkin.
    def session_query_timeout = @session_query_timeout || 0

    # (#983) [[setting name, value, source]] of the session settings that
    # this connection applied (or uses on the client, as query_timeout).
    def session_settings = @session_settings.map(&:dup)

    DEFAULT_CONNECT_TIMEOUT = 30
    DEFAULT_STREAM_DRAIN_SECONDS = 60

    # (#816) drain_seconds (connect option, default 60): after an early end
    # of a stream (break, an exception in the block, RowStream#close), the
    # driver reads the rest of the answer and drops it. When the server
    # sends nothing for this many seconds (the limit restarts at each
    # message), the driver closes the connection. A slow server that keeps
    # sending never hits it. Client.drain_seconds (class setting) is a
    # different limit: the drain after a cancel (#188).
    def drain_seconds = @stream_drain_seconds || DEFAULT_STREAM_DRAIN_SECONDS

    # (#950) The canonical name of the char_varchar_encoding of this
    # connection: 'latin9', 'latin1' or 'utf8'.
    def char_varchar_encoding = (@char_enc || CHAR_VARCHAR_ENCODINGS['latin9']).name

    # (#1017) The catalog API and the DDL reconstruction on this connection:
    # client.catalog.tables(schema: 'ADMIN'), client.catalog.ddl(:table, ...).
    # See SmartWire::Catalog. Every query comes from catalog-queries.json.
    def catalog = (@catalog ||= Catalog.new(self))

    # (#1063) The json_encoding of this connection: 'auto', 'utf8' or 'latin9'.
    def json_encoding = (@json_enc || :auto).to_s
    # Ruby 3.0 raises Errno::ETIMEDOUT for a TCP connect_timeout; Ruby 3.2
    # and later raise IO::TimeoutError.
    TCP_TIMEOUT_ERRORS = [Errno::ETIMEDOUT, (IO::TimeoutError if defined?(IO::TimeoutError))].compact.freeze

    private_class_method :new

    # #188: cancel state. Set here, not in do_connect, so every instance has it.
    def initialize
      @cancel_mutex = Mutex.new
      @cancel_cv = ConditionVariable.new
      @cancel_inflight = 0
      # (9.10.1) A held cancel: the run it is for, when and at which received
      # byte count it was asked, and whether cancel() asked for it.
      @hold_run = nil
      @hold_at = nil
      @hold_rx = 0
      @hold_read = 0.0  # seconds the reader has spent reading since the hold
      @hold_public = false
      @send_busy = false # one cancel send at a time (9.10.1 step 5)
      @cancel_out_run = 0 # the run for which a cancel went out (EOF read)
      @reader_blocked = false # the reader waits on the server, no byte buffered
      @ext_sending = false # an external-table load sends its file
      @rx_total = 0 # bytes received on the session
      @running = 0 # number of the running statement; 0 when idle
      @stmt_seq = 0
      @backend_pid = @backend_key = nil
      @peer = nil         # [ip, port] of the connected socket: the cancel dials it
      @query_thread = nil
      @resend_at = nil    # drain: when to send the CancelRequest once more
      @rbuf = +''.b
      @rpos = 0
      @busy = false
      @in_tx = false     # (#237) a transaction is open, by the tags
      @tx_failed = false # (#237) a statement in it failed
      @autocommit = true # (#983) false: the driver sends BEGIN before a statement
      @notices = []      # (#983) the notices of the last call
      @query_timeout = 0 # (#983) seconds; 0 = no limit
      @session_settings = [].freeze
      @notice_handler = nil
    end

    # #188: the NPS CancelRequest code (PostgreSQL CancelRequest), the deadline
    # of the cancel connection, and the deadline of the drain after a cancel.
    CANCEL_REQUEST_CODE = 80_877_102
    # (#1024) The client version that the driver announces at login.
    CLIENT_VERSION = 'Release 12.0.5.0'
    CANCEL_SECONDS = 5

    class << self
      # Seconds that the driver reads the answer of a cancelled statement
      # before it closes the connection (#188). Default 10. Tests lower it.
      attr_accessor :drain_seconds
      # (9.10.1) The wall-clock bound of a held cancel, in seconds. Default
      # 30 (the contract). Tests lower it.
      attr_accessor :cancel_hold_seconds
    end
    self.drain_seconds = 10
    self.cancel_hold_seconds = 30.0

    # ---- query channel ------------------------------------------------------

    # Run a SQL statement. Returns a Result for row-returning statements,
    # nil for DDL/DML (check #last_update_count).
    #
    # Rules (#237, the same as the C driver after #153):
    # - Empty or blank SQL raises Error and sends nothing.
    # - After a statement fails inside a transaction, every statement except
    #   ROLLBACK raises TransactionAbortedError (SQLSTATE 25P02) and is not
    #   sent. COMMIT then sends ROLLBACK in its place and raises
    #   TransactionRolledBackError (SQLSTATE 40000). A COMMIT that the server
    #   answers with an error also ends with ROLLBACK and that error.
    # - A multi-statement text gives the ONE row set it returns, or nil when
    #   no statement returns rows. (#487) When two or more statements return
    #   rows, the call raises Error and Error#results holds every result in
    #   order: one return value cannot carry them, and a silent drop of a row
    #   set reads as a complete answer. The server ran all the statements.
    #   Use #query_multi to read the result of every statement. If any
    #   statement fails, the call raises the first error.
    #
    # Timeout and interrupt (#188): an asynchronous exception (Timeout::Error
    # from Timeout.timeout, Interrupt, Thread#raise) reaches the driver only
    # while a read or write blocks. The driver reads each server message
    # whole into its buffer before it parses it, so such an exception arrives
    # at a message boundary. The driver then does not close the socket (NPS
    # 7.2 restarts when a client closes mid-query). It sends the cancel
    # request, reads the answer to ReadyForQuery within drain_seconds, rolls
    # back a transaction that the cancelled BEGIN or COMMIT left open, and
    # raises the original exception. Only if the drain fails does it close
    # the connection. In an external-table exchange the position is not
    # known, so there the driver closes at once.
    def query(sql)
      raise Error, DATESTYLE_REFUSED if SmartWire.sets_datestyle?(sql)

      results = execute(sql)
      sets = results.select(&:row_set?)
      if sets.size > 1
        e = Error.new("the SQL text gave #{sets.size} row sets and query returns one; " \
                      'the server ran every statement; Error#results holds all results ' \
                      '(use query_multi to read them)')
        e.results = results
        raise e
      end
      sets.first
    end

    # (#237) Run a SQL text and return one Result per statement, in order
    # (an empty Array when the text has no statement, for example only a
    # comment). Each Result carries #tag and #update_count; DDL and DML give
    # a Result with no columns. NPS runs nothing after a failed statement: the
    # call raises that error, and Error#results holds the results of the
    # statements before it (with autocommit, those are committed). The rules
    # of #query for empty SQL and failed transactions apply.
    def query_multi(sql)
      raise Error, DATESTYLE_REFUSED if SmartWire.sets_datestyle?(sql)

      execute(sql)
    end

    # ---- transactions (#983) ------------------------------------------------
    # NPS sends no transaction status. The driver follows the transaction
    # from the command tags (#237): BEGIN opens it, COMMIT and ROLLBACK end
    # it, also when they come from SQL text. After a statement fails inside
    # a transaction, every statement except ROLLBACK raises
    # TransactionAbortedError (25P02) and is not sent, and #commit rolls
    # back and raises TransactionRolledBackError (40000), as the Python and
    # JDBC drivers do (#140). NPS has no SAVEPOINT, so there are no nested
    # transactions.

    # (#983) false (the default): every value is a String (nil is NULL), as
    # before. true: SmartWire.cast_value converts the values of each row
    # (Integer, BigDecimal, Float, true/false, Date, Time; see README).
    attr_reader :typed

    def typed=(value)
      raise Error, "typed must be true or false, got #{value.inspect}" unless [true, false].include?(value)

      @typed = value
    end

    # (#983) true (the default): each statement commits on its own. false:
    # the driver sends BEGIN before the first statement, and the statements
    # run in one transaction until #commit or #rollback.
    attr_reader :autocommit

    # (#983) Setting true while a transaction is open commits it first (as
    # JDBC setAutoCommit). When that commit raises, autocommit stays false.
    def autocommit=(value)
      raise Error, "autocommit must be true or false, got #{value.inspect}" unless [true, false].include?(value)

      refuse_in_tx_block('setting autocommit')

      commit if value && !@autocommit && @in_tx
      @autocommit = value
    end

    # (#983) true after #close, or after the driver closed a broken link.
    def closed? = @s.nil?

    # (#1026) true when a statement after the connect can have changed the
    # session on the server (see SmartWire.changes_session?: SET, RESET,
    # ALTER SESSION, CREATE TEMP, SELECT ... INTO TEMP, CALL, EXEC, an
    # unknown keyword). SmartWire::Pool drops such a connection at checkin.
    # A change inside a procedure called in a SELECT is not seen: call
    # #mark_session_dirty after it.
    def session_changed? = @session_changed == true

    # (#1026 S-C) Mark the session of this connection as changed, so that
    # SmartWire::Pool closes it at checkin and never gives it to the next
    # caller. Call it after a statement that changes the session in a way
    # that the driver cannot see, for example SELECT my_proc() where the
    # procedure runs SET or CREATE TEMP TABLE. Works through a pool lease.
    def mark_session_dirty
      raise Error, 'mark_session_dirty: the connection is closed' unless @s

      @session_changed = true
      nil
    end

    # (#983) true while a transaction is open (by the server tags).
    def in_transaction? = @in_tx

    # (#983) true when a statement failed inside the open transaction: only
    # #rollback (or a COMMIT, which rolls back and raises 40000) ends it.
    def transaction_failed? = @in_tx && @tx_failed

    # (rule 18) The driver fails the open transaction when its own check fails a load.
    def mark_tx_failed
      @tx_failed = true if @in_tx
    end

    # (#983) The notices (Strings such as "NOTICE:  ...") of the last call,
    # at most 100. Each call starts a new list.
    def notices = @notices.dup

    # (#983) Give each notice to the block (or Proc) as it arrives, or stop
    # with nil. The block runs inside the read of the answer: keep it short.
    # An error in it is logged as a WARNING and the statement goes on.
    def on_notice(handler = nil, &blk)
      h = blk || handler
      raise Error, "on_notice needs a block, a Proc or nil, got #{h.class}" unless h.nil? || h.respond_to?(:call)

      @notice_handler = h
    end

    # (#983) Send BEGIN. A transaction that is open already raises Error and
    # sends nothing: NPS has no nested transactions.
    def begin_transaction
      raise Error, 'connection is closed' unless @s
      raise Error, 'a transaction is open already (NPS has no nested transactions); nothing was sent' if @in_tx

      execute('BEGIN')
      raise Error, "BEGIN did not open a transaction (last transaction tag #{@tx_tag.inspect})" unless @in_tx

      nil
    end

    # (#983) Commit the open transaction. With no open transaction it sends
    # nothing. A failed transaction is rolled back and raises
    # TransactionRolledBackError (40000). A COMMIT that the server rolls back
    # raises 40000; a link lost during the COMMIT raises
    # CommitOutcomeUnknownError (08007) (#252, #282).
    def commit
      raise Error, 'connection is closed' unless @s

      refuse_in_tx_block('commit')
      settle_claimed
      return nil unless @in_tx

      execute('COMMIT')
      # Only this answer's own COMMIT tag is a commit: never success one
      # answer behind.
      return nil if !@in_tx && @tx_tag == 'COMMIT'

      raise Error, "COMMIT did not end the transaction (last transaction tag #{@tx_tag.inspect})"
    end

    # (#983) Roll back the open transaction, also a failed one. With no open
    # transaction it sends nothing.
    def rollback
      raise Error, 'connection is closed' unless @s

      refuse_in_tx_block('rollback')
      settle_claimed
      return nil unless @in_tx

      execute('ROLLBACK')
      return nil if !@in_tx && @tx_tag == 'ROLLBACK'

      raise Error, "ROLLBACK was not confirmed by the server (last transaction tag #{@tx_tag.inspect}); " \
                   'the transaction state is unknown'
    end

    # (#983) Run the block in a transaction and return its value.
    #
    #   c.transaction { |conn| conn.do('INSERT ...'); conn.do('UPDATE ...') }
    #
    # The block returns normally: COMMIT (a failed transaction raises 40000).
    # The block raises, or leaves early (break, return, throw): ROLLBACK, and
    # the exception goes on. An early exit is not a success, so the work is
    # never committed by accident. A transaction that is open already raises
    # Error and sends nothing (NPS has no SAVEPOINT): this holds for a nested
    # call, and for a transaction that autocommit false opened before the
    # block (the COMMIT at the end of the block would commit that work too).
    # (#1121) Inside the block, #commit, #rollback, an #autocommit= call and
    # COMMIT or ROLLBACK in the SQL text raise Error and send nothing: only
    # the end of the block ends the transaction. A statement of the block
    # that failed and was rescued makes the end of the block raise
    # TransactionRolledBackError (NPS rolled the transaction back).
    def transaction
      raise ArgumentError, 'transaction needs a block' unless block_given?
      raise Error, 'a transaction is open already: NPS has no nested transactions; nothing was sent' if @in_tx

      begin_transaction
      done = false
      @tx_block = true
      begin
        value = yield self
        done = true
      ensure
        @tx_block = false # the end of the block is the only place that commits or rolls back
        rollback_after_block unless done
      end
      commit
      value
    end

    # (#816) Run a SELECT and give its rows one at a time, as the driver
    # reads them from the socket. Memory stays flat: the driver keeps no
    # row after the block returns. #query keeps every row in memory.
    #
    #   n = c.each_row('SELECT id, name FROM big') { |row| out << row }
    #   c.stream_columns            # the Columns of the row set
    #   s = c.each_row('SELECT ...') # no block: a RowStream (Enumerable)
    #   s.next; s.first(10); s.close
    #
    # With a block it returns the number of rows. Without a block it returns
    # a RowStream: #next gives one row (StopIteration at the end), #each and
    # the Enumerable methods read the rows, and #close ends the stream.
    #
    # timeout: seconds that the driver may WAIT FOR THE SERVER during the
    # statement, in total (nil = no limit). The time that the block uses is
    # not counted, so a slow consumer never times out. When the time is
    # used, the driver cancels the statement, reads the answer to the end
    # and raises QueryTimeoutError (SQLSTATE 57014).
    #
    # Early end: a break, an exception in the block, or RowStream#close
    # before the last row. The driver never sends a cancel for an early end,
    # in or out of a transaction: it reads the rest of the rows and drops
    # them. It never closes the socket in the middle of an answer (NPS 7.2
    # restarts, #188). The connection stays usable. When the server sends
    # nothing for drain_seconds, the driver closes the connection. To stop
    # a long statement, call Client#cancel or use timeout:.
    #
    # Busy: while a stream is open, every other statement on this
    # connection raises Error ("busy") and sends nothing. End the stream
    # first (leave the block, read to the end, or RowStream#close).
    # Client#close closes an open RowStream first. A text that gives two
    # row sets raises Error at the second one (use query_multi).
    def each_row(sql, timeout: nil, &blk)
      return RowStream.new(self, sql, timeout) unless blk

      stream_rows(sql, timeout, nil, &blk)
    end

    # (#816) The Columns of the row set that the open or last stream read.
    attr_reader :stream_columns

    private

    BUSY_MSG = 'busy: a row stream (each_row) is open on this connection; end it first ' \
               '(leave the block, read to the end, or RowStream#close); nothing was sent'

    # (#816) Before a new statement: an open RowStream that no thread reads
    # (its owner stopped calling #next, or dropped it) is ended here: the
    # driver reads the rest of its answer from the socket and drops it, and
    # the stream raises at its next #next. A stream in use (inside the
    # each_row block, or a #next that runs) gives the busy error, and
    # nothing is sent.
    def settle_open_stream
      return unless @streaming
      raise Error, BUSY_MSG unless @open_stream && !@open_stream.reading? && !@stream_fiber.equal?(Fiber.current)

      @open_stream.send(:mark_ended, :superseded)
      end_open_stream(@open_stream)
    end

    # (#1026 S-A) Read the rest of an abandoned RowStream under the claim of
    # this caller, and give the claim back. A stream in use gives "busy".
    def settle_claimed = with_owner { nil }

    # (#1026 S-A) RowStream#close: read the rest of this stream under a claim,
    # so that no other caller reads the socket at the same time.
    def close_stream(stream)
      return unless @streaming && @open_stream.equal?(stream)

      with_owner { nil }
    end

    # (#816) Read the rest of the answer of an open RowStream from the socket
    # and drop it. No cancel (owner decision). The suspended reader is never
    # resumed (a fiber cannot resume in another thread). The stream sits at
    # a message boundary: it stopped after a whole row. Then the statement
    # ends here. When the rest does not arrive, close and raise.
    def end_open_stream(stream)
      return unless @streaming && @open_stream.equal?(stream)

      reader = @stream_fiber
      @drain_exc = @handler_exc = nil
      begin
        ok = begin
          !(@busy && @s) || drain_until(nil, idle: drain_seconds)
        rescue Error, IOError, SystemCallError, OpenSSL::SSL::SSLError => e
          warn "smartwire: WARNING - the read of the rest of the stream failed (#{e.message})"
          false
        end
      ensure
        # (#1026 S-D) Also after a second interrupt that closed the socket.
        @streaming = false
        @stream_fiber = @open_stream = @wait_budget = nil
        finish_statement
        # (#1026) The suspended reader of the stream never resumes, so its
        # claim on the connection ends here. (#1026 S-A) Never another
        # caller's claim: a caller that took the claim over keeps it.
        @cancel_mutex.synchronize { @owner = nil if @owner.equal?(reader) }
      end
      close_quietly if !ok && @drain_exc # (#1026) the kept exception goes first
      raise_drain_exc
      return if ok

      stream_lost!
    end

    # (#816) The rest of a stream did not arrive: close, and say so. A
    # silent success here would hide a lost transaction.
    def stream_lost!
      warn 'smartwire: WARNING - the rest of the stream did not arrive within ' \
           "#{drain_seconds} s of a message (drain_seconds); closing the connection"
      close_quietly
      raise ConnectionLostError, "the rest of the stream did not arrive within drain_seconds (#{drain_seconds} s) " \
                                 'of a message; the connection is closed. The server may still run the statement, ' \
                                 'and it rolls back an open transaction'
    end

    # (#816) The body of each_row. stream is the RowStream that runs it, or nil.
    def stream_rows(sql, timeout, stream, &blk)
      raise Error, DATESTYLE_REFUSED if SmartWire.sets_datestyle?(sql)
      unless timeout.nil? || (timeout.is_a?(Numeric) && !timeout.negative? && timeout.finite?)
        raise Error, "timeout must be 0 (no limit), a positive number of seconds or nil, got #{timeout.inspect}"
      end
      # (#983) nil: the query_timeout of the connection; 0: no limit.
      timeout = @query_timeout if timeout.nil?
      timeout = nil unless timeout.to_f.positive?

      # (#1026) Claim before any stream state changes: a second caller must
      # not overwrite the state of the running statement.
      with_owner { stream_owned(sql, timeout, stream, &blk) }
    end

    def stream_owned(sql, timeout, stream, &blk)
      count = 0
      begin
        @streaming = true
        @stream_fiber = Fiber.current
        @open_stream = stream
        @stream_columns = nil
        @wait_budget = timeout&.to_f
        execute(sql, lambda { |row|
          count += 1
          blk.call(row)
        })
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, NoMethodError => e
        # (#816) A transport fault, or a close from another thread, in the
        # middle of the stream: one driver error type, and the connection
        # is marked closed. Never a normal end of rows. A NoMethodError
        # counts only when the socket is gone (a close in another thread).
        raise if @stream_stopped # the caller's own exception, the answer is drained
        raise if e.is_a?(NoMethodError) && @s
        close_quietly
        raise ConnectionLostError, "#{RowStream::LOST} (#{e.class}: #{e.message})"
      ensure
        @streaming = false
        @stream_fiber = @open_stream = @wait_budget = nil
      end
      count
    end

    # (#1026) A second caller (another thread or fiber, or a call from
    # inside the on_notice handler) while a statement runs: refused, and
    # nothing of the running statement changes. Before, its statement went
    # out in the middle of the first answer, so each caller read the other
    # caller's answer.
    BUSY_OTHER = 'busy: another statement runs on this connection (in another thread or fiber, or the ' \
                 'statement that called this on_notice handler); a Client runs one statement at a time: ' \
                 'use one Client (or one SmartWire::Pool lease) per thread or fiber; nothing was sent'

    # (#1026) Run the block as the one caller of this connection. The claim
    # and its release cannot be split by an asynchronous exception: the
    # claim runs masked, and the ensure that releases it is already active.
    # (#1026 S-A) A RowStream that no thread reads holds the claim through
    # its suspended reader. The caller takes that claim over in the same
    # step, and only then reads the rest of the stream (settle_open_stream).
    # Before, the drain ran before the claim, so two callers could both
    # pass while the stream was open, and the second read the answer of
    # the first.
    def with_owner
      claimed = false
      begin
        Thread.handle_interrupt(Object => :never) do
          @cancel_mutex.synchronize do
            raise Error, (@streaming ? BUSY_MSG : BUSY_OTHER) if @owner && !abandoned_stream_owner?

            @owner = Fiber.current
          end
          claimed = true
        end
        settle_open_stream
        yield
      ensure
        if claimed
          Thread.handle_interrupt(Object => :never) do
            @cancel_mutex.synchronize { @owner = nil if @owner.equal?(Fiber.current) }
          end
        end
      end
    end

    # (#1026 S-A) Under the claim lock: the claim belongs to the suspended
    # reader of an open RowStream that no thread reads now.
    def abandoned_stream_owner?
      @streaming && (st = @open_stream) && !st.reading? && @owner.equal?(@stream_fiber) &&
        !@stream_fiber.equal?(Fiber.current)
    end

    def execute(sql, sink = nil)
      raise Error, 'connection is closed' unless @s # (#29) a load error ends the session
      # (#816) A second statement while a stream is open would interleave two
      # answers on one socket: with_owner refuses it or, for a stream that no
      # thread reads, reads its rest first. (#1026) stream_rows (the only
      # caller with a sink) holds the claim.
      return with_owner { execute_owned(sql, sink) } if sink.nil?

      execute_owned(sql, sink)
    end

    def execute_owned(sql, sink)
      if @tx_block
        ends = tx_end_statements(sql)
        if (ends[:commits] + ends[:rollbacks]).positive?
          raise Error, 'COMMIT or ROLLBACK in the SQL text inside Client#transaction: the block commits or ' \
                       'rolls back at its end; nothing was sent'
        end
      end
      @notices = [] # (#983) each call starts a new list
      # (#1026) Mark the change before the send: a SET that fails or is
      # interrupted can still have changed the session.
      @session_changed = true if !@session_changed && SmartWire.changes_session?(sql)
      # (#983) query_timeout: the server-wait budget of this call. each_row
      # sets its own budget (stream_rows) before it calls here.
      unless sink
        limit = @query_timeout.to_f
        @wait_budget = limit.positive? ? limit : nil
      end
      if @wait_budget && !(@backend_pid && @backend_key)
        # s.9.6.1: a timeout that cannot be enforced is never ignored.
        @wait_budget = nil unless sink
        raise Error, 'query_timeout is set but the server sent no cancel key, so the driver cannot enforce it; ' \
                     'nothing was sent'
      end

      Thread.handle_interrupt(Object => :on_blocking) do
        @cancel_mutex.synchronize do
          @running = (@stmt_seq += 1)
          @query_thread = Thread.current
          @public_cancel_at = nil # (#1026) only a cancel of THIS statement counts
        end
        implicit_begin(sql) if !@autocommit && !@in_tx && !tx_control?(sql)
        run_query(sql, sink)
      ensure
        @wait_budget = nil unless sink
        finish_statement(late: true)
        Thread.handle_interrupt(Object => :never) do
          late_public_cancel
        ensure
          @cancel_mutex.synchronize do
            @late_reader = nil
            @cancel_cv.broadcast # (#1026 S-E) a close that waits goes on
          end
        end
      end
    end

    # (#1026 S2) Client#cancel from another thread can reach the server just
    # after the 'Z' of the statement. Live NPS 7.2 and 11.2: in a
    # transaction the server then aborts it and sends 'E' and 'Z'. Read
    # them now (finish_statement has waited for every cancel send), or the
    # NEXT statement reads them as its own answer.
    def late_public_cancel
      at = @cancel_mutex.synchronize { @public_cancel_at.tap { @public_cancel_at = nil } }
      return unless at && @s && !@busy && @in_tx

      @last_cancel_at = at
      @drain_exc = @handler_exc = nil
      failed_before = @tx_failed
      close_quietly unless read_late_cancel_error
      raise_drain_exc
      # (9.10.1) The cancel crossed the complete answer and the server aborted
      # the transaction: raise 57014 (the connection stays open). An error
      # that the statement raised already goes on.
      raise late_cancel_error if @s && @tx_failed && !failed_before && $!.nil?
    rescue *DRIVER_ERRORS => e
      raise if e.equal?(@late_cancel_err)
      warn "smartwire: WARNING - the read after a late cancel failed (#{e.message}); closing the connection"
      close_quietly
    end

    def late_cancel_error
      why = 'reached the server after the statement had completed, and the server aborted the open ' \
            'transaction: roll back (SQLSTATE 57014)'
      # The held cancel of a query timeout raises the timeout error.
      @late_cancel_err = if @budget_out_at then QueryTimeoutError.new("query timeout: the cancel of the query timeout #{why}")
                         else Error.new("Client#cancel #{why}").tap { |e| e.sqlstate = '57014' }
                         end
    end

    # (9.10.1) A late 'E' of a cancel that arrived after the late read: read
    # it and its 'Z' before the next statement, never as its answer. It
    # marks the transaction failed, so the statement raises 25P02 and a
    # COMMIT raises 40000. The connection stays open.
    def absorb_late_error
      return unless @in_tx && @s && @cancel_sent_at

      @rbuf ||= +''.b
      @rpos ||= 0
      if @rbuf.bytesize == @rpos
        chunk = @s.read_nonblock(65_536, exception: false)
        return unless chunk.is_a?(String)

        @rbuf << chunk
        took(chunk.bytesize)
      end
      return unless @rbuf.byteslice(@rpos, 1) == 'E'

      @busy = true
      @cancel_sent_at = nil
      if drain_until(mono + CANCEL_SECONDS)
        warn 'smartwire: WARNING - a late answer to a cancel was read before the statement: the server ' \
             'aborted the open transaction (roll back)'
      else
        close_quietly
        raise ConnectionLostError, 'the late answer to a cancel did not end; the connection is closed'
      end
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil # the send reports the broken link
    end

    # (#983) Run the SET statements of the resolved session settings, and
    # take query_timeout. The error names the setting, the server text and
    # the source.
    def apply_session(resolved)
      @session_settings = resolved.map { |row, checked, _lit, source| [row['name'], checked, source].freeze }.freeze
      resolved.each do |row, checked, _lit, _source|
        self.query_timeout = checked if row['apply'] == 'client' && Session.normalise(row['name']) == 'query_timeout'
      end
      @session_query_timeout = @query_timeout
      Session.statements(resolved).each do |row, sql, _checked, source|
        execute(sql)
      rescue Error => e
        raise Session::SettingError, "session setting '#{row['name']}' failed (from #{source}): #{e.message}"
      end
    end

    # (#983) The row with each value converted (typed: true), or the
    # ValueDecodeError (with the column) for the caller to raise at 'Z',
    # after the rest of the answer is read: a raise in mid-answer would
    # leave the answer on the socket.
    def typed_row(row, columns)
      row.each_with_index.map { |v, i| SmartWire.cast_value(v, columns[i].oid) }
    rescue ValueDecodeError => e
      i = row.each_index.find do |k|
        SmartWire.cast_value(row[k], columns[k].oid)
        false
      rescue ValueDecodeError
        true
      end
      ValueDecodeError.new("column #{i.to_i + 1} (#{columns[i.to_i]&.name}): #{e.message}")
    end

    # (#983) autocommit = false: open the transaction before the statement,
    # as the Python driver (#146) and JDBC do. The state follows the server
    # tags, so after a COMMIT or ROLLBACK the next statement opens a new one.
    def implicit_begin(sql)
      raise Error, "SQL text must be a String, got #{sql.class}: nothing was sent" unless sql.is_a?(String)
      raise Error, 'empty SQL statement: nothing was sent to the server' if sql.strip.empty?
      refuse_nul(sql) # (#1026) before the BEGIN: nothing of the call goes out

      run_query('BEGIN')
      return if @in_tx

      raise Error, "BEGIN did not open a transaction (last transaction tag #{@tx_tag.inspect}); " \
                   'the statement was not sent'
    end

    # (#983) A text that starts a transaction or ends one gets no implicit BEGIN.
    TX_CONTROL = %w[BEGIN START COMMIT ROLLBACK ABORT END].freeze
    def tx_control?(sql)
      sql.is_a?(String) && TX_CONTROL.any? { |kw| first_keyword?(sql, kw) }
    end

    # (#983) Keep a notice of this call (at most MAX_NOTICES, at most
    # MAX_NOTICE_CHARS characters: the oldest go first) and give it to the
    # on_notice handler. A handler error must not stop the read of the
    # answer: the rest of the answer would stay on the socket and the next
    # statement would read it. The driver logs the error as a WARNING.
    MAX_NOTICES = 100
    MAX_NOTICE_CHARS = 1 << 20
    # (#1026) in_drain: the drain after a cancel or an early end runs it.
    # There an exception that is not a StandardError is kept for the end
    # of the drain (raise_drain_exc), so the drain reads on to 'Z'.
    def add_notice(text, in_drain: false)
      text = text[-MAX_NOTICE_CHARS..] if text.length > MAX_NOTICE_CHARS
      @notices << text
      @notices.shift while @notices.size > MAX_NOTICES
      total = @notices.sum(&:length)
      total -= @notices.shift.length while total > MAX_NOTICE_CHARS && @notices.size > 1
      return unless (h = @notice_handler)

      return call_handler_in_drain(h, text) if in_drain

      begin
        @in_handler = true
        h.call(text)
      rescue StandardError => e
        warn "smartwire: WARNING - the on_notice handler raised #{e.class}: #{e.message}; the statement goes on"
      ensure
        @in_handler = false
      end
    end

    # (#1026 S-F) The handler inside a drain runs in its own fiber. There a
    # throw finds no catch and becomes UncaughtThrowError, which the driver
    # can hold. Before, a throw (it is no exception) left the drain in the
    # middle of the answer, and the driver closed the socket under the
    # running statement with a wrong WARNING. The drain reads on to 'Z';
    # raise_drain_exc then throws again or raises. A blocking fiber: under
    # a Fiber scheduler a wait in the handler must not switch back into
    # the drain.
    def call_handler_in_drain(handler, text)
      @in_handler = true
      kept = Fiber.new(blocking: true) do
        handler.call(text)
        nil
      rescue UncaughtThrowError => e
        e # a throw: kept (UncaughtThrowError is a StandardError)
      rescue StandardError => e
        warn "smartwire: WARNING - the on_notice handler raised #{e.class}: #{e.message}; the statement goes on"
        nil
      rescue Exception => e # rubocop:disable Lint/RescueException
        e # UncaughtThrowError for a throw, or Interrupt, Timeout and others
      end.resume
      @handler_exc ||= kept if kept
      nil
    ensure
      @in_handler = false
    end

    public

    # Ask the server to stop the statement that runs on this connection
    # (#188). Safe to call from another thread. It sends the NPS
    # CancelRequest in plaintext on a new connection (NPS has no TLS on that
    # connection; the request carries only the backend pid and key) and waits
    # until the server closes that connection, at most 5 s. The running
    # statement then fails with "Query was cancelled." (or "Current
    # transaction block is aborted ..." inside an NZPLSQL procedure).
    # Returns true when the server took the request, or when the driver
    # holds it (below); false otherwise. When no statement runs, it sends
    # nothing and returns false, so a cancel can never stop the NEXT
    # statement: the end of every statement also waits (at most 5 s) until
    # each cancel request in flight has finished.
    #
    # (docs/session-settings.md 9.10.1) A cancel that reaches NPS after the
    # 'Z' of the statement, inside a transaction, aborts that transaction.
    # So the driver sends at once only when the reader waits on the server
    # (no byte buffered), an external-table load sends its file, or a
    # cancel for this statement went out already. Otherwise it holds the
    # cancel while the reader takes the bytes that have arrived. It sends
    # the held cancel when a 5 ms probe finds no byte, after 8 MiB or 1 s
    # of reading with no 'Z', at cancel_hold_seconds (30 s) of wall-clock
    # time, or before any close of the socket. A 'Z' voids it.
    def cancel
      return false unless @backend_pid && @backend_key && @peer

      run = @cancel_mutex.synchronize { @running }
      return false if run.zero?

      cancel_run(run)
    end

    private

    # A cancel for the statement with the number run only: send it at once,
    # or hold it (9.10.1). False when that statement runs no more.
    def cancel_run(run)
      @cancel_mutex.synchronize do
        return false unless @running == run

        return true if @send_busy # a send for this statement runs now (9.10.1 step 5)

        unless @reader_blocked || @ext_sending || @cancel_out_run == run
          start_hold(run, public: true)
          return true
        end
        @send_busy = true
        @cancel_inflight += 1
      end
      sent = false
      begin
        sent = send_cancel_request
      ensure
        release_send(run, sent, true)
      end
      sent
    end

    # ---- 9.10.1: the held cancel ----------------------------------------
    HOLD_PROBE = 0.005       # a probe read finds no byte within 5 ms
    HOLD_BYTES = 8 << 20     # 8 MiB read after the cancel moment with no 'Z'
    HOLD_READ_SECONDS = 1.0  # 1 s spent reading after the cancel moment

    # Under @cancel_mutex. Hold a cancel for run (one hold per run). A timer
    # sends it at cancel_hold_seconds, also when the caller stopped reading.
    def start_hold(run, public:)
      return if @hold_run == run

      # The reader reads these with no lock: set @hold_run last.
      @hold_at = mono
      @hold_rx = @rx_total
      @hold_read = 0.0
      @hold_public = public
      @hold_run = run
      limit = self.class.cancel_hold_seconds
      Thread.new do
        @cancel_mutex.synchronize do
          deadline = mono + limit
          while @hold_run == run && (left = deadline - mono).positive?
            @cancel_cv.wait(@cancel_mutex, left)
          end
        end
        send_held_cancel(run)
      end
    end

    def hold_pending?
      @hold_run && @hold_run == @running && !@send_busy
    end

    # Send the held cancel of run (the current run when nil), once. A
    # failed send is a WARNING (send_cancel_request), and the statement
    # runs on (9.9.3).
    def send_held_cancel(run = nil)
      @cancel_mutex.synchronize do
        run ||= @running
        return false unless @hold_run && @hold_run == run && @running == run && !@send_busy

        @send_busy = true
        @cancel_inflight += 1
      end
      sent = false
      begin
        sent = send_cancel_request
      ensure
        # A held cancel can cross the complete answer (the 30 s bound), also
        # the held cancel of a timeout: the statement reads its late answer
        # before the call returns.
        release_send(run, sent, true)
      end
      sent
    end

    # The end of one cancel send. public: the late answer of this cancel is
    # read before the call returns (late_public_cancel, #1026 S2).
    def release_send(run, sent, public)
      @cancel_mutex.synchronize do
        if sent
          @cancel_out_run = run
          @cancel_sent_at = mono
          @public_cancel_at = mono if public
        end
        @hold_run = nil if @hold_run == run # sent or failed: the hold is over
        @send_busy = false
        @cancel_inflight -= 1
        @cancel_cv.broadcast
      end
    end

    # The reader has read a 'Z': a held cancel is void (9.10.1 step 3).
    def void_hold
      @cancel_mutex.synchronize do
        next unless @hold_run

        @hold_run = nil
        @cancel_cv.broadcast
      end
    end

    # The reader took bytes: count them, and send a held cancel after 8 MiB
    # or 1 s of reading with no 'Z'.
    def took(n)
      @rx_total = (@rx_total || 0) + n # nil: an instance made with allocate (tests)
      return unless @hold_run

      send_held_cancel if @rx_total - @hold_rx >= HOLD_BYTES || @hold_read + hold_read_now >= HOLD_READ_SECONDS
    end

    # The seconds of the current read that count for the held cancel: from
    # the hold moment, never the wait on the server before it.
    def hold_read_now
      t0 = @read_t0
      at = @hold_at
      t0 && at ? [mono - [t0, at].max, 0.0].max : 0.0
    end

    # Before the reader blocks on the server. With a held cancel: a probe of
    # 5 ms; a byte in that time means "read on" (truthy). Otherwise send the
    # held cancel, then the reader blocks. The blocked state lets cancel()
    # send at once.
    def probe_before_wait(dir)
      return false unless @hold_run && hold_pending?
      return :data if SmartWire.wait_ready(@s, dir, HOLD_PROBE)

      send_held_cancel
      false
    end

    # A wait of the reader on the server, marked for cancel().
    def reader_wait(dir, timeout)
      return SmartWire.wait_ready(@s, dir, timeout) unless @cancel_mutex # an instance made with allocate (tests)
      return :data unless mark_blocked(dir)

      begin
        SmartWire.wait_ready(@s, dir, timeout)
      ensure
        Thread.handle_interrupt(Object => :never) { @cancel_mutex.synchronize { @reader_blocked = false } }
      end
    end

    # Mark that the reader waits on the server. False when bytes arrived in
    # the probe of a held cancel (read on; nothing is marked). The mark and
    # the test for a held cancel are one step under the lock: a cancel()
    # between the probe and the mark starts a hold, and the reader probes
    # again. Without that, the reader blocked with the hold pending, and
    # the cancel went out only at the 30 s bound.
    def mark_blocked(dir)
      loop do
        return false if probe_before_wait(dir)
        return true unless @cancel_mutex.synchronize { hold_pending?.tap { |held| @reader_blocked = true unless held } }
      end
    end

    # Before a close of a socket in the middle of an answer: send the held
    # cancel first (9.10.1, last rule).
    def send_held_before_close
      send_held_cancel if @hold_run && @s
    rescue StandardError
      nil
    end

    ABORTED_MSG = 'the transaction is aborted because an earlier statement failed; ' \
                  'roll back (SQLSTATE 25P02)'

    # Runs one SQL text and returns one Result per statement (#237). Every
    # CommandComplete 'C' closes one statement (live NPS 7.2 and 11.2:
    # "SELECT 1; SELECT 2" gives P T D C P T D C Z).
    def run_query(sql, sink = nil)
      ext_unl_drop
      begin
        results = run_query_body(sql, sink)
      rescue Exception => e # rubocop:disable Lint/RescueException
        # (#862) The statement failed: remove the file that it created.
        note = ext_unl_cleanup
        add_note_to(e, note) if note
        raise
      end
      ext_unl_drop # a success keeps the file
      results
    end

    # (#862) Remember a file that this statement created by an exclusive
    # create (a regular file, not a FIFO, not the null device).
    def ext_unl_record(f, path)
      st = f.stat
      return unless st.file?

      # The kernel path of the OPENED file (Linux): its parent is the real
      # directory, so a swap of a path component later cannot redirect the
      # removal. The directory is held open and the name is looked up in it
      # through /proc/self/fd/N. Without /proc, the name as given is used.
      real = begin
        File.readlink("/proc/self/fd/#{f.fileno}")
      rescue SystemCallError
        File.expand_path(path)
      end
      dir = File.open(File.dirname(real), File::RDONLY)
      ext_unl_drop
      @unl_created = { dir: dir, dirpath: File.dirname(real), name: File.basename(real), dev: st.dev, ino: st.ino,
                       proc: File.directory?("/proc/self/fd/#{dir.fileno}") }
    rescue SystemCallError
      nil
    end

    def ext_unl_drop
      @unl_created&.fetch(:dir)&.close
      @unl_created = nil
    rescue IOError
      @unl_created = nil
    end

    # (#862) The statement failed. Remove the file that it created, so that
    # the caller can run the same unload again: a partial file must not stay
    # behind as if it were a good result. The name is removed only when it
    # still points at the created file (device and inode of lstat, no link
    # followed). Returns a note when the removal failed (also a WARNING).
    def ext_unl_cleanup
      c = @unl_created
      return nil unless c

      if Gem.win_platform?
        # Windows: File::Stat gives no usable inode, so the driver cannot prove
        # that the name still holds the file that it created. It removes nothing.
        ext_unl_drop
        note = "the driver cannot remove the partial unload file #{c[:name].inspect} on Windows; " \
               'remove it before you run the unload again'
        warn "smartwire: WARNING - #{note}"
        return note
      end

      begin
        ext_unl_remove(c)
      ensure
        ext_unl_drop
      end
    end

    def ext_unl_remove(c)
      # Check and delete in the directory that holds the file, not through a
      # path that a swapped parent could redirect. Residual limit: between the
      # check and the unlink another process with write access to that
      # directory can swap the name; there is no unlink by inode.
      path = c[:proc] ? "/proc/self/fd/#{c[:dir].fileno}/#{c[:name]}" : File.join(c[:dirpath], c[:name])
      begin
        st = File.lstat(path)
        File.unlink(path) if st.file? && !st.symlink? && st.dev == c[:dev] && st.ino == c[:ino]
        nil
      rescue Errno::ENOENT
        nil
      rescue SystemCallError => e
        note = "the driver could not remove the partial unload file #{path.inspect}: #{e.message}"
        warn "smartwire: WARNING - #{note}"
        note
      end
    end

    # The original error stays the error: the note goes at the end of its text.
    def add_note_to(err, note)
      text = "#{err.message} (#{note})"
      err.define_singleton_method(:to_s) { text }
      err.define_singleton_method(:message) { text }
    end

    # (#1026) NPS reads the simple-query text up to the first NUL byte and
    # reads the bytes after it as a NEW message, so "x\0P....DROP TABLE t"
    # runs a second statement. literal refuses a NUL in a bound value; this
    # check covers every SQL text, also one that a caller or an ORM built.
    def refuse_nul(sql)
      return unless sql.b.include?("\0")

      raise Error, 'the SQL text contains a NUL byte: NPS ends the statement at a NUL and would read the rest ' \
                   'as another statement; nothing was sent'
    end

    def run_query_body(sql, sink = nil)
      driver_error = false
      @stream_stopped = false # (#816) the stream ended early and was drained
      streamed = false        # (#816) a row set of this call went to the sink
      unload_file = nil
      sent = false     # (#252) the whole statement text went out
      e_seen = false   # (#252) the server answered with an error
      verdict = nil    # (#252) a COMMIT that the server rolled back: 40000
      ignored = nil    # (#282) a "COMMIT ignored" notice of the current statement
      raise Error, "SQL text must be a String, got #{sql.class}: nothing was sent" unless sql.is_a?(String)

      # (#237) NPS answers an empty or blank text with EmptyQueryResponse.
      # That is never what the caller meant (an empty variable, a bad split),
      # so refuse it here and send nothing, as the C driver does.
      raise Error, 'empty SQL statement: nothing was sent to the server' if sql.strip.empty?
      refuse_nul(sql)

      # (#271) An external-table refusal belongs to the statement that made
      # it. When that statement ended with a server error, the refusal stayed
      # set, and the NEXT statement (which ran, and in autocommit committed)
      # raised it. A caller that retried then stored the row twice.
      @ext_refused = nil
      stop_load_guard
      @ext_load_failed = false
      @ext_parser_abort = false
      @load_expired = nil

      # (#237) In a failed transaction the server ignores every statement and
      # still answers with a tag, and it answers COMMIT with "COMMIT" while it
      # rolls back. So refuse the statement here, and make COMMIT a ROLLBACK
      # that raises: nothing may read as committed. ROLLBACK passes.
      absorb_late_error # (9.10.1) a late 'E' is never the answer of this statement
      refuse_in_failed_tx(sql) if @tx_failed && !first_keyword?(sql, 'ROLLBACK')

      @busy = true # until this statement's 'Z' is read (#188)
      @interrupted = false
      @drain_exc = @handler_exc = nil # (#1026) an exception that a drain keeps until its end
      @drain_events = nil # (#1026 M-A) what the drain after a cancel read
      @completed_after_timeout = false # (#1026 M-A) set by timeout_outcome!
      @cancels_sent = 0 # (#1026) the cancels that went out for this statement
      @budget_out_at = nil # (9.10.1) the timeout moment of a held timeout cancel
      @last_cancel_at = nil
      # ['P'][0xFFFFFFFF marker][sql][NUL] — the simple-query message
      @s.write("P\xFF\xFF\xFF\xFF".b + sql.b + "\0")
      @s.flush
      # (#252) Only now can the server run a COMMIT of this text. A write
      # that fails leaves no whole message on the server, so that COMMIT did
      # not run: never "outcome unknown" for it.
      sent = true
      ends = tx_end_statements(sql)
      tx_tags = Hash.new(0) # COMMIT and ROLLBACK tags of this answer
      ntags = 0

      results = []
      res = nil # the result of the statement being read; nil between statements
      pending = nil # an error that this call raises at 'Z'
      @last_update_count = -1
      @status_message = nil # (#1121) set by each statement that completes
      # (#635) The count of one call is the TOTAL of its INSERT, UPDATE and
      # DELETE statements (owner rule, as the Go driver). Before, it was the
      # count of the last statement: "insert 3; update 2; select 1" gave -1.
      # nil = no such statement: the last statement count stays.
      dml_total = nil
      @dbos = nil # descriptor is per-statement
      @tx_tag = nil
      was_tx = @in_tx # (#716) the transaction state before this text

      loop do
        r = next_message_type(sql)
        read_n(4) # 4-byte marker follows every control byte
        case r
        when 'Z' # ReadyForQuery: length (always 0) + empty body
          read_body
          @busy = false
          void_hold # (9.10.1) the answer is complete: a held cancel is void
          @last_update_count = dml_total if dml_total
          # (#298) A "COMMIT ignored" notice that came AFTER its COMMIT tag is
          # still set here. The COMMIT tag already read as success, so the
          # notice decides now: the server ignored the COMMIT and rolled back.
          verdict ||= commit_ignored_error(ignored) if ignored && tx_tags['COMMIT'].positive?
          results << res if res && !pending && !verdict # rows but no tag (not seen live)
          # (#252) The rolled-back COMMIT is the first thing the caller must
          # know: it decides whether the data is stored.
          if verdict
            verdict.results = results
            raise verdict
          end
          # GH #5: the server is ready again, so the connection is back in sync
          # and a recorded containment refusal can now be surfaced as this
          # statement's failure.
          if @ext_refused
            why = @ext_refused
            @ext_refused = nil
            raise Error, why
          end
          if @ext_parser_abort
            # An 'x' with no 'E' after it: the load did not finish, and no
            # tag of this answer may read as its success.
            @ext_parser_abort = false
            raise Error, 'external table: the server aborted the load (parser abort)'
          end
          if pending
            pending.results = results
            raise pending
          end
          return results
        when 'I'
          # (#237) EmptyQueryResponse. Live NPS 7.2 and 11.2 frame it like
          # every other message: marker, int32 length 1, one NUL byte, and
          # then 'Z' follows. The old code returned here and left the body and
          # the 'Z' in the stream, so the connection fell out of step. It
          # gives no result.
          read_body
        when 'T' # row descriptor
          body = read_body
          pos = 2
          n = body[0, 2].unpack1('s>')
          if sink && streamed
            # (#816) each_row gives ONE row set: the caller cannot tell the
            # rows of two sets apart. Read the rest of the answer, then raise.
            stop_stream(sql)
            raise Error, 'each_row reads one row set, and the SQL text gave a second one; ' \
                         'the rest of the answer was read and dropped (use query_multi)'
          end
          streamed = true if sink
          res = Result.new
          res.mark_row_set!
          @stream_columns = res.columns if sink
          n.times do
            z = body.index("\0", pos)
            name = body[pos...z]
            pos = z + 1
            oid = body[pos, 4].unpack1('l>')
            pos += 4 + 2 + 4 + 1 # oid, typlen, atttypmod, format
            res.columns << Column.new(name.force_encoding('UTF-8'), oid)
          end
        when 'D' # PG-style row: null bitmap (MSB first) + len-prefixed values
          body = read_body
          raise Error, "'D' before 'T'" unless res
          # (#1000) After a decode error, read the rest of the answer and drop
          # it, as the 'Y' path does (#950): the error goes to the caller at 'Z'.
          # (#983) The same for a typed value that does not parse.
          next if pending.is_a?(CharDecodeError) || pending.is_a?(ValueDecodeError)

          n = res.columns.size
          bm = body[0, (n + 7) / 8]
          pos = bm.size
          row = Array.new(n)
          n.times do |i|
            present = (bm.getbyte(i / 8) >> (7 - i % 8)) & 1
            next if present.zero?
            incl = body[pos, 4].unpack1('l>')
            pos += 4
            # On our UTF-8 session every 'D'-format value is UTF-8. (#1000)
            # Invalid bytes raise CharDecodeError at 'Z', never data.
            # (#1063) Not JSON, JSONB and JSONPATH: the server sends their
            # stored bytes, LATIN9 or UTF-8 (live 11.2: 'é'::VARCHAR comes
            # as c3a9 here, '{"a":"é"}'::JSON as e9).
            begin
              raw = body[pos, incl - 4]
              text = if JSON_OIDS.include?(res.columns[i].oid) then SmartWire.json_text(raw, @json_enc, i, res.columns)
                     else SmartWire.utf8_text(raw, i, res.columns, 'a text-format')
                     end
            rescue CharDecodeError => e
              pending ||= e
              row = nil
              break
            end
            row[i] = text_row_value(text, res.columns[i].oid)
            pos += incl - 4
          end
          next unless row

          if @typed
            row = typed_row(row, res.columns)
            (pending ||= row; next) if row.is_a?(ValueDecodeError)
          end
          sink ? deliver(sink, row, sql) : res.rows << row
        when 'X' # dbos tuple descriptor (real-table scans)
          @dbos = DbosDesc.parse(read_body)
        when 'Y' # dbos data tuple
          body = read_body
          raise Error, "'Y' before 'T'" unless res
          raise Error, "'Y' before 'X'" unless @dbos
          # (#950) After a CHAR or VARCHAR decode error, read the rest of the
          # answer and drop it: a close in mid-answer restarts NPS 7.2 (#188),
          # and a raise here would leave the answer on the socket. The error
          # goes to the caller at 'Z'.
          next if pending.is_a?(CharDecodeError) || pending.is_a?(ValueDecodeError)

          begin
            row = @dbos.decode_tuple(body, res.columns.size, @char_enc, res.columns, @json_enc)
          rescue CharDecodeError => e
            pending ||= e
            next
          end
          if @typed
            row = typed_row(row, res.columns)
            (pending ||= row; next) if row.is_a?(ValueDecodeError)
          end
          sink ? deliver(sink, row, sql) : res.rows << row
        when 'C' # CommandComplete: tag like "INSERT 0 5"
          ext_unl_drop # (#862) this statement is complete: its file is a result, not a partial file
          tag = read_body
          note_tx_tag(tag)
          parse_command_tag(tag)
          text = tag.split("\0").first.to_s.strip
          ntags += 1
          up = text.upcase
          tx_tags[up] += 1 if %w[COMMIT ROLLBACK].include?(up)
          # (#282) The notice belongs to this statement only.
          notice = ignored
          ignored = nil
          if (v = tag_verdict(sql, up, notice, ends, tx_tags, ntags))
            verdict ||= v
            res = nil
            @dbos = nil
            next
          end
          if text == '*ABORT STATE*'
            # (#237) The server ignored this statement because the
            # transaction is aborted. It must never read as success. Normally
            # refused before the send; this catches a failed transaction that
            # the driver did not see. Read on to 'Z', then raise.
            pending ||= TransactionAbortedError.new("the server ignored the statement: #{ABORTED_MSG}")
            res = nil
            next
          end
          res ||= Result.new
          res.tag = text
          @status_message = text
          res.update_count = @last_update_count
          dml_total = (dml_total || 0) + [@last_update_count, 0].max if %w[INSERT UPDATE DELETE].include?(up.split.first)
          results << res unless pending || verdict
          res = nil
          @dbos = nil # the next statement sends its own descriptor
        when 'E'
          # Server error. Drain to ReadyForQuery BEFORE raising, or the
          # connection desyncs one message per statement (found live). NPS
          # runs no statement after a failed one ("SELECT 1; SELECT 1/0;
          # SELECT 3" gives T D C E Z), so the error ends the call.
          emsg = read_body.split("\0").first.to_s.strip
          e_seen = true
          @ext_parser_abort = false # the server text names the cause of an earlier 'x'
          ignored = nil # (#282) the notice was not for a COMMIT tag
          @tx_failed = true if @in_tx # (#237) NPS aborts the transaction
          drain_to_ready
          # (#252) A COMMIT earlier in this text was rolled back: report that
          # first, the later error is a consequence.
          if verdict
            verdict.results = results
            raise verdict
          end
          end_failed_commit(sql, emsg) # raises when this was a COMMIT in a transaction
          if @ext_load_failed && @ext_refused
            # (#292) The server ended the statement we failed on purpose: give
            # the local reason first and the server text after it.
            err = Error.new("#{@ext_refused}; server: #{emsg}")
            @ext_refused = nil
          else
            err = batch_note(emsg, sql, results, was_tx)
          end
          SmartWire.tag_sqlstate(err, emsg) # (#817) the code beside the unchanged text
          err.results = results
          raise err
        when 'N' # notice
          text = read_body.split("\0").first.to_s.strip
          # (#983) The caller gets every notice. (#1026) The handler runs in
          # the middle of the answer. An exception that is not a
          # StandardError (Interrupt, the exception of Timeout.timeout,
          # Fiber#raise) or a throw leaves it: then cancel and drain to 'Z'
          # as for an interrupt in a read (#188), and the exception goes on.
          # Before, the driver closed the socket under the running statement.
          notice_ok = false
          begin
            add_notice(text)
            notice_ok = true
          ensure
            unless notice_ok
              @interrupted = $!.is_a?(Exception) ? $! : true
              Thread.handle_interrupt(Object => :never) { cancel_and_drain(sql) }
            end
          end
          # (#282) Keep a "COMMIT ignored" notice until the tag of its
          # statement arrives (any case: match it case-insensitively).
          ignored = text if text.match?(/commit ignored/i)
        when 'P', 'L' # portal / log
          read_body
        # ---- external-table data channel (REMOTESOURCE 'odbc') -------------
        when 'u'
          unload_file = ext_unload_init
        when 'U'
          raise Error, "'U' before 'u'" unless unload_file
          ext_unload_data(unload_file)
          unload_file = nil
        when 'l'
          # (9.10.1) While the load sends its file, cancel() sends at once.
          @cancel_mutex.synchronize { @ext_sending = true }
          begin
            ext_load_file
          ensure
            @cancel_mutex.synchronize { @ext_sending = false }
          end
        when 'x'
          read_n(4)
          # (#292) After our EXTAB_ERROR frame the server answers 'x', the log
          # exchange 'e', 'E' and 'Z'. The server sends the same frames when
          # the bad rows of a load reach MAXERRORS (live NPS 11.2, batch B2).
          # Read on to 'Z' in both cases: the call fails with the server's
          # 'E' (or at 'Z' when no 'E' comes), and the connection stays in
          # step. Before, a raise here closed the socket mid-answer, and a
          # close mid-query restarts NPS 7.2 (#188).
          @ext_parser_abort = true unless @ext_load_failed
        when 'e'
          ext_receive_log_file
        else
          raise Error, format('unexpected message type 0x%02x', r.ord)
        end
      end
    rescue *DRIVER_ERRORS => e
      # (#816) The stream ended early and the answer was drained: the
      # exception is the caller's own (or ours), never a broken link.
      raise if @stream_stopped

      driver_error = true
      raise if e.equal?(verdict)

      # (#1026 M-A) A timeout cancel: the drain read the rest of the answer.
      # Its tags and notices get the rules of the main loop.
      ntags, ignored, verdict = fold_drain(sql, ends, tx_tags, ntags, ignored, verdict) if @drain_events && ends
      # (#282) The server said that it ignored the COMMIT, then the link was
      # lost before the tag: the server rolled back.
      verdict ||= commit_ignored_error(ignored) if ignored && link_lost?(e)
      # (#252) A rolled-back COMMIT stays the answer, also when the link is
      # lost or a drain fails after it.
      if verdict
        verdict.results = results
        raise verdict
      end
      if e.is_a?(QueryTimeoutError) && @completed_after_timeout
        # (#1026 S1, M-A) The statement completed before the cancel took
        # effect. "Committed" only from a clean COMMIT tag: a COMMIT with no
        # tag or with a "COMMIT ignored" notice goes on to the ensure below,
        # which raises 08007 or 40000.
        @completed_after_timeout = false
        unless commit_unsettled?(ends, tx_tags, ignored)
          err = completed_after_timeout_error(@drained_tags || [])
          err.results = results
          raise err
        end
      end
      if @load_expired && @ext_refused
        # (#292) The load guard closed the socket: say why.
        why = @ext_refused
        @ext_refused = nil
        err = Error.new("#{why}; the server did not end the statement within #{@load_expired} s " \
                        'after two cancels; the connection is closed')
        err.results = results
        raise err
      end
      if @ext_load_failed && @ext_refused && link_lost?(e)
        # (#292) The link was lost after our EXTAB_ERROR frame (a server that
        # closes, or a reset): never lose the local reason.
        why = @ext_refused
        @ext_refused = nil
        err = Error.new("#{why}; the connection was lost before the server answered (#{e.message})")
        err.results = results
        raise err
      end
      return results if sent && !e_seen && link_lost?(e) && commit_outcome_after_loss(sql, e, ends, tx_tags, ntags)

      # (#252) The statements before the break ran: a COMMIT among them is
      # committed. Give their results to the caller, as for a server error.
      e.results ||= results if sent && e.is_a?(Error) && results
      raise
    ensure
      stop_load_guard
      unload_file&.close # never leak the handle on an error path
      # #188: the statement did not reach 'Z' and was not drained. Either a
      # driver or transport error (the stream is broken: rule F), or an
      # interrupt at a position that is not a message boundary (an
      # external-table exchange, a partial write). The stream is out of step.
      if @busy && @s
        warn(if driver_error
               'smartwire: WARNING - driver error during the statement; closing the connection'
             else
               'smartwire: WARNING - interrupted inside an external-table exchange; ' \
               'closing the connection'
             end)
        close_quietly
      end
      # (#298) A Timeout or an Interrupt ended the statement (cancel and drain
      # ran in next_message_type). Say what the caller needs to know about a
      # COMMIT: the Timeout alone hides it.
      if @interrupted
        why = @interrupted
        @interrupted = false
        @last_commit_outcome = nil
        # (#1026 M-A) The drain after an interrupt read the rest of the
        # answer: its tags and notices count with the rules of the main loop.
        ntags, ignored, verdict = fold_drain(sql, ends, tx_tags, ntags, ignored, verdict) if @drain_events && ends
        err = interrupted_commit_error(ends, tx_tags, verdict, ignored)
        if err
          @last_commit_outcome = err.is_a?(TransactionRolledBackError) ? :rolled_back : :unknown
          # An Interrupt (Ctrl-C) must stay an Interrupt: the caller stops the
          # program. Record the outcome instead of replacing the exception.
          # (#1026 S-D) A second interrupt that ended the drain stays too.
          raise err unless why.is_a?(Interrupt) || $!.is_a?(SignalException)

          warn "smartwire: WARNING - interrupted during COMMIT; last_commit_outcome=#{@last_commit_outcome}"
        elsif ends && ends[:commits].positive?
          @last_commit_outcome = :committed
        end
      end
    end

    # (#298) The error for a COMMIT that a Timeout or an Interrupt cut short,
    # or nil to keep the interrupt as it is. Owner decision: when the ROLLBACK
    # tag or the "COMMIT ignored" notice arrived, the server rolled back (40000).
    # When no COMMIT tag arrived either, the server may have committed (08007).
    # When the COMMIT tag arrived, the work is committed: keep the interrupt.
    def interrupted_commit_error(ends, tx_tags, verdict, ignored)
      return nil if ends.nil? || ends[:commits].zero?
      return verdict if verdict
      return commit_ignored_error(ignored) if ignored

      return nil unless tx_tags['COMMIT'] < ends[:commits]

      warn 'smartwire: WARNING - the statement was interrupted during COMMIT; the commit outcome is unknown'
      CommitOutcomeUnknownError.new(
        'commit outcome unknown: the statement was interrupted (timeout) before the server answered COMMIT; the server may have committed the transaction. Read the data again before ' \
        'you retry (SQLSTATE 08007)'
      )
    end

    # #188: buffer the next message whole, then return its type byte. A
    # standard message ([type][4-byte marker][int32 length][body]) is read
    # into the buffer before any of it is parsed, so an asynchronous
    # exception (delivered only while a read blocks) leaves the stream at a
    # message boundary. Then: cancel and drain, and the exception goes on to
    # the caller. It is handled in ensure, not rescue: Timeout.timeout of the
    # timeout gem 0.1 unwinds with throw, which no rescue clause sees.
    # Driver and transport errors propagate unchanged.
    STANDARD_TYPES = 'ZCTDXYNPLEIK'
    # The exceptions that the driver and its transport raise. Every other
    # exception during a statement is treated as an interrupt (#188).
    DRIVER_ERRORS = [Error, IOError, SystemCallError, OpenSSL::SSL::SSLError].freeze
    MAX_MESSAGE = 1 << 30
    def next_message_type(sql)
      done = false # the ensure below treats an exit with done false as an interrupt
      # A close from another thread (or a failed drain) ended the connection
      # in mid-answer. Rows that the read-ahead buffered must not end the
      # statement as if nothing happened: the caller gets the lost-connection
      # error, as it did when each message was read from the socket.
      unless @s
        done = true
        raise ConnectionLostError, 'connection closed before the end of the answer'
      end
      # Fast path: a whole standard message is in the buffer already (a read
      # of 64 KiB holds hundreds of rows). Nothing waits, so the clock, the
      # timeout flag and the fill calls of the slow path have no work here.
      # @read_t0 is for the wait on the server: the slow path sets it again
      # before the next wait.
      if (buf = @rbuf) && (avail = buf.bytesize - @rpos) >= 9 &&
         STANDARD_TYPES.include?(t = buf.byteslice(@rpos, 1))
        len = buf.byteslice(@rpos + 5, 4).unpack1('l>')
        if len.between?(0, MAX_MESSAGE) && avail >= 9 + len
          @rpos += 1
          done = true
          return t
        end
      end
      @read_t0 = mono # (9.10.1) the reading time of a held cancel
      @budget_on = true # (#816) only these waits count for the each_row timeout
      fill(1)
      if STANDARD_TYPES.include?(@rbuf.byteslice(@rpos, 1))
        fill(9)
        len = @rbuf.byteslice(@rpos + 5, 4).unpack1('l>')
        fill(9 + len) if len.between?(0, MAX_MESSAGE)
      end
      @budget_on = false
      done = true
      read_byte # buffered: does not block
    rescue QueryTimeoutError
      # (#816) The server did not answer within the timeout of each_row. The
      # stream is at a message boundary: cancel, read the answer to 'Z', and
      # raise 57014. The connection stays usable.
      done = true
      @wait_budget = nil
      @budget_on = false
      # (#1026, 9.9.3) A cancel that cannot be sent: the statement runs on.
      # No drain deadline starts, nothing reports a timeout, and the driver
      # reads the answer as normal. Before, it closed the socket after
      # drain_seconds, under a statement that still ran, and said 57014.
      # (#1026 S2) The answer can be complete now: it landed as the time ran
      # out. Then no cancel (in a transaction NPS would abort it) and no
      # timeout: read the answer as normal.
      # (9.10.1) Not when the held cancel of this timeout went out already:
      # the server's "Query was cancelled." is then the answer to the
      # timeout, and the drain reads it.
      retry if !timeout_cancel_out? && answer_end_buffered?
      sent = @backend_pid && @backend_key && @peer && (cancel_already_out? || send_cancel_counted)
      unless sent || @drain_exc
        warn 'smartwire: WARNING - the query timeout expired, but the cancel request could not be sent; ' \
             'the statement runs on and the driver reads its answer'
        retry
      end
      # (#983) Tell run_query that a timeout ended the statement, so that a
      # COMMIT among it gets its outcome (40000 or 08007), as for #298.
      @interrupted = $!
      Thread.handle_interrupt(Object => :never) { cancel_and_drain(sql, sent: sent, timeout: true) }
      timeout_outcome!
      raise
    rescue *DRIVER_ERRORS
      # Only the driver's own errors (and transport errors) skip the drain.
      # Any other exception, also a StandardError such as Timeout::Error or
      # a custom Timeout.timeout class, is an interrupt: cancel and drain.
      done = true
      raise
    ensure
      @hold_read += hold_read_now if @hold_run
      @read_t0 = nil
      @budget_on = false
      # (#298) Tell run_query that this statement ended by an interrupt, so it
      # can name the COMMIT outcome after the drain.
      @interrupted = ($!.is_a?(Exception) ? $! : true) unless done
      # A second interrupt waits until the drain has ended (F2 addendum 3).
      # (#1026 S2) sql nil: drain_to_ready reads the 'Z' after the server's
      # 'E'. The statement has ended, so a cancel could only hit the idle
      # session (and abort its transaction): read the 'Z' with no cancel.
      Thread.handle_interrupt(Object => :never) { cancel_and_drain(sql, sent: sql.nil? ? :ended : false) } unless done
    end

    # (9.10.1) The timeout moment of this statement has passed, and its held
    # cancel went out (8 MiB, 1 s or the wall-clock bound).
    def timeout_cancel_out?
      @budget_out_at && @cancel_mutex.synchronize { @cancel_out_run == @running && @running.nonzero? }
    end

    # (#1026) After the drain of a timeout cancel. When a late cancel
    # aborted the transaction (S2), the QueryTimeoutError gets a note. When
    # the statement completed (S1), mark it: run_query_body then applies
    # the COMMIT rules of the main loop to the drained tags (M-A) and
    # raises 40000, 08007 or CompletedAfterTimeoutError. Before, this
    # method raised "committed" for a COMMIT that the server rolled back.
    def timeout_outcome!
      return unless @s && !@busy

      if @late_abort
        add_note_to($!, 'the statement completed, but the cancel reached the server after it and the server ' \
                        'aborted the open transaction: roll back') if $!.is_a?(Error)
        return
      end
      @completed_after_timeout = true if @drain_completed
    end

    # #188: the statement has ended. Wait (at most 5 s) until every cancel
    # request from another thread has finished, so it cannot reach the next
    # statement.
    # late: (#1026 S-E) the late-cancel read follows (late_public_cancel).
    # In the same step as the end of the statement, mark that read, so that
    # Client#close from another thread waits for it and never closes the
    # socket under it.
    def finish_statement(late: false)
      @cancel_mutex.synchronize do
        @running = 0
        @hold_run = nil # (9.10.1) a held cancel of an ended statement is never sent
        @late_reader = Fiber.current if late
        @query_thread = nil
        @cancel_cv.broadcast
        deadline = mono + CANCEL_SECONDS
        while @cancel_inflight.positive? && (left = deadline - mono).positive?
          @cancel_cv.wait(@cancel_mutex, left)
        end
      end
    end

    # (#816) Give one row to the caller's block. The block may take any
    # time: no driver deadline runs meanwhile. An asynchronous exception
    # (Timeout, Interrupt) may reach the block at once. When the block does
    # not return (a break, an exception, RowStream#close), stop_stream reads
    # the rest of the answer before the exception goes on.
    def deliver(sink, row, sql)
      ok = false
      Thread.handle_interrupt(Object => :immediate) { sink.call(row) }
      ok = true
    ensure
      unless ok
        @stream_stopped = true
        Thread.handle_interrupt(Object => :never) { stop_stream(sql, original: true) }
      end
    end

    # (#816) End a stream early and keep the connection in step. Owner
    # decision: an early end NEVER sends a cancel, in or out of a
    # transaction (a cancel aborts a transaction, and a cancel that arrives
    # late can hit the next statement). The driver reads the rest of the
    # answer and drops it. Never close the socket in the middle of an answer
    # (NPS 7.2 restarts, #188). The deadline restarts at each message, so a
    # server that sends goes on, and a server that sends nothing for
    # drain_seconds ends with a close. The deadline wakes the socket wait.
    # Only Client#cancel and the each_row timeout send a cancel.
    # original: (#1026) true when an exception or a throw of the caller is
    # in flight (deliver): it goes on, and a drain exception is dropped.
    def stop_stream(_sql, original: false)
      @stream_stopped = true
      @wait_budget = nil
      return unless @busy && @s

      @drain_exc = @handler_exc = nil
      ok = begin
        drain_until(nil, idle: drain_seconds)
      rescue Error, IOError, SystemCallError, OpenSSL::SSL::SSLError => e
        warn "smartwire: WARNING - the read of the rest of the stream failed (#{e.message})"
        false
      end
      close_quietly if !ok && @drain_exc # (#1026) the kept exception goes first
      raise_drain_exc(original: original)
      stream_lost! unless ok
    end

    # (#252) The COMMIT and ROLLBACK statements of a SQL text:
    # {commits:, rollbacks:, count:} where count is the number of statements,
    # or nil when the scan is not sure. Then only the first statement counts.
    # A text that does not contain the words is not scanned (a large INSERT
    # text costs nothing).
    def tx_end_statements(sql)
      return { commits: 0, rollbacks: 0, count: nil } unless sql.match?(/commit|rollback/i)

      heads = SmartWire.statement_heads(sql)
      if heads.nil?
        return { commits: first_keyword?(sql, 'COMMIT') ? 1 : 0,
                 rollbacks: first_keyword?(sql, 'ROLLBACK') ? 1 : 0, count: nil }
      end

      { commits: heads.count('COMMIT'), rollbacks: heads.count('ROLLBACK'), count: heads.size }
    end

    # (#252) True when this ROLLBACK tag answers a COMMIT. Each COMMIT or
    # ROLLBACK statement gets exactly one tag COMMIT or ROLLBACK, so more
    # ROLLBACK tags than ROLLBACK statements means that the server rolled a
    # COMMIT back. When the scan is not sure, only the first tag of a text
    # that starts with COMMIT counts. The rule can miss a case, never invent
    # one.
    def commit_rolled_back?(sql, ends, tx_tags, ntags)
      return false if ends[:commits].zero?
      return ntags == 1 && first_keyword?(sql, 'COMMIT') if ends[:count].nil?

      tx_tags['ROLLBACK'] > ends[:rollbacks]
    end

    # (#252, #282) The verdict of one tag: 40000 for a COMMIT tag after a
    # "COMMIT ignored" notice, or for a ROLLBACK tag that answers a COMMIT.
    # nil otherwise. The main loop and the drain after a cancel use this
    # one rule (#1026 M-A), so a timeout cannot turn a rollback into
    # "committed".
    def tag_verdict(sql, up, notice, ends, tx_tags, ntags)
      # (#282) Live NPS 7.2 and 11.2 answer the COMMIT of a transaction that
      # the server aborted with this notice and the tag COMMIT, and roll
      # back. The tag alone reads as success; the notice decides.
      return commit_ignored_error(notice) if up == 'COMMIT' && notice
      # (#252) The server answered a COMMIT with ROLLBACK: it aborted the
      # transaction on its own side. That is never success.
      return unless up == 'ROLLBACK' && commit_rolled_back?(sql, ends, tx_tags, ntags)

      TransactionRolledBackError.new('the transaction was rolled back, not committed: the server answered ' \
                                     'COMMIT with ROLLBACK (SQLSTATE 40000)')
    end

    # (#1026 M-A) Add the messages that the drain after a cancel read (tags,
    # notices, 'E', 'Z') to the counts of the statement, with the rules of
    # the main loop. Returns the new [ntags, ignored, verdict].
    def fold_drain(sql, ends, tx_tags, ntags, ignored, verdict)
      events = @drain_events
      @drain_events = nil
      return [ntags, ignored, verdict] unless events

      @drained_tags = events.filter_map { |kind, text| text if kind == 'C' } # for the S1 message

      events.each do |kind, text|
        case kind
        when 'N' then ignored = text if text.match?(/commit ignored/i)
        when 'E' then ignored = nil
        when 'Z' then verdict ||= commit_ignored_error(ignored) if ignored && tx_tags['COMMIT'].positive?
        when 'C'
          up = text.upcase
          ntags += 1
          tx_tags[up] += 1 if %w[COMMIT ROLLBACK].include?(up)
          notice = ignored
          ignored = nil
          verdict ||= tag_verdict(sql, up, notice, ends, tx_tags, ntags)
        end
      end
      [ntags, ignored, verdict]
    end

    # (#1026 M-A) True when a COMMIT of the text has no clean COMMIT tag:
    # the outcome is then 40000 (a "COMMIT ignored" notice) or 08007
    # (no tag), never "committed".
    def commit_unsettled?(ends, tx_tags, ignored)
      return false if ends.nil? || ends[:commits].zero?

      !ignored.nil? || tx_tags['COMMIT'] < ends[:commits]
    end

    # (#1026 S1, M-A) The statement completed before the cancel took effect.
    # The state comes from the tags of this statement, never from a guess:
    # "in autocommit" only when autocommit is on.
    def completed_after_timeout_error(tags)
      state = if @in_tx then 'its work is in the open transaction (not committed yet)'
              elsif @tx_tag == 'ROLLBACK' then 'the transaction is rolled back: its work is not stored'
              elsif @tx_tag == 'COMMIT' then 'the transaction is committed'
              elsif @autocommit then 'no transaction is open: in autocommit its work is committed'
              else 'no transaction is open'
              end
      tag_text = tags.empty? ? '' : " (#{tags.join(', ')})"
      CompletedAfterTimeoutError.new(
        "the query timeout expired and the driver sent a cancel, but the statement completed#{tag_text} before " \
        "the cancel took effect; it was NOT cancelled: #{state}. The rows after the timeout were not kept"
      )
    end

    # (#282) 40000 for a COMMIT that the server ignored; the notice text
    # goes into the message.
    def commit_ignored_error(notice)
      TransactionRolledBackError.new('the transaction was rolled back, not committed: the server ignored ' \
                                     "COMMIT (SQLSTATE 40000): #{notice.sub(/\ANOTICE:\s*/, '')}")
    end

    # (#252) The link broke: the server closed it, or the socket failed. A
    # protocol error (an unknown message) is not a lost link.
    def link_lost?(e)
      e.is_a?(ConnectionLostError) || e.is_a?(IOError) || e.is_a?(SystemCallError) ||
        e.is_a?(OpenSSL::SSL::SSLError)
    end

    # (#252) The link was lost after the text went out. A COMMIT with no tag
    # yet may have committed on the server: raise CommitOutcomeUnknownError.
    # When the tag of every statement arrived, the work is done: return true
    # (the caller returns the results). Otherwise return false (the caller
    # raises the original error).
    def commit_outcome_after_loss(sql, e, ends, tx_tags, ntags)
      return false if ends.nil? || ends[:commits].zero?

      # (#298) Count COMMIT tags against COMMIT statements only. A later
      # ROLLBACK that lost its tag does not make a COMMIT that the server
      # already answered "unknown": the COMMIT tag says it is done.
      if tx_tags['COMMIT'] < ends[:commits]
        warn "smartwire: WARNING - the connection was lost during COMMIT (#{e.message}); " \
             'the commit outcome is unknown'
        raise CommitOutcomeUnknownError,
              "commit outcome unknown: the connection was lost before the server answered COMMIT (#{e.message}); " \
              'the server may have committed the transaction. Read the data again before you retry ' \
              '(SQLSTATE 08007)'
      end
      return false unless ends[:count] && ntags >= ends[:count]
      # (#298) Every tag arrived, but a transaction is still open ("COMMIT;
      # BEGIN"). The lost link rolled that transaction back, and the caller
      # would find a closed connection after a "success". Raise instead.
      return false if @in_tx

      warn "smartwire: WARNING - the connection was lost after the server answered COMMIT (#{e.message}); " \
           'the transaction is committed'
      true
    end

    # (#716) A plain "value too large" from statement 3 of a text hides that
    # statements 1-2 ran, and whether they are stored. Name the failed
    # statement, the rows of the earlier ones and the commit state. Say
    # "committed" only when it is certain: autocommit before the text and
    # now, and no transaction word in the text. A COMMIT that the server
    # rolled back, a guard error, a lost link or a text that cannot be
    # split never reach here with a claim: the plain error stays.
    def batch_note(emsg, sql, results, was_tx)
      plain = Error.new(emsg)
      n = results.size
      return plain if n.zero? || @in_batch # (#983) execute_batch names the set itself

      heads = SmartWire.statement_heads(sql)
      return plain if heads.nil? || heads.size < n + 1
      return plain if heads.any? { |h| %w[COMMIT ROLLBACK ABORT END].include?(h) }

      has_begin = heads.any? { |h| %w[BEGIN START].include?(h) }
      state =
        if @in_tx && (was_tx || has_begin)
          @tx_failed ? 'not committed, the transaction is aborted: send ROLLBACK' : 'not committed, the transaction is open'
        elsif !@in_tx && !was_tx && !has_begin
          'committed'
        end
      return plain unless state

      rows = results.sum { |r| r.update_count.to_i.positive? ? r.update_count : 0 }
      Error.new("#{emsg}; statement #{n + 1} failed; statement#{n > 1 ? "s 1-#{n}" : ' 1'} ran " \
                "(#{rows} row#{'s' unless rows == 1}) and #{n > 1 ? 'are' : 'is'} #{state}")
    end

    def note_tx_tag(tag)
      t = tag.split("\0").first.to_s.strip.upcase
      @tx_tag = t if %w[BEGIN COMMIT ROLLBACK].include?(t)
      # (#237) NPS sends ReadyForQuery with an EMPTY body (no
      # transaction-status byte), so the driver follows the transaction from
      # the tags, in stream order: "BEGIN; SELECT 1/0" ends with an open,
      # failed transaction. BEGIN WORK, COMMIT WORK and ROLLBACK WORK give
      # the bare tags.
      case t
      when 'BEGIN' then @in_tx = true; @tx_failed = false
      when 'COMMIT', 'ROLLBACK' then @in_tx = false; @tx_failed = false
      when '*ABORT STATE*' then @in_tx = true; @tx_failed = true
      end
    end

    # (#237) True when the first keyword of the SQL text, after blanks, ';',
    # -- comments and /* */ comments, is kw (any case). Used only to let
    # ROLLBACK through, and to turn COMMIT into ROLLBACK, in a failed
    # transaction: the server decides everything else.
    # (#252) NPS nests /* */ comments: "/* a /* b */ COMMIT */ ROLLBACK" is a
    # ROLLBACK. The scan skips the whole nested comment, so it never reads a
    # word inside it as the first keyword.
    def first_keyword?(sql, kw)
      s = sql.to_s.b
      i = 0
      loop do
        i += 1 while i < s.bytesize && (s[i] =~ /\s/ || s[i] == ';')
        if s[i, 2] == '--'
          nl = s.index(LINE_END_B, i) # a -- comment ends at CR or LF, as on NPS
          return false if nl.nil?

          i = nl + 1
        elsif s[i, 2] == '/*'
          i = SmartWire.skip_block_comment(s, i)
          return false if i.nil?
        else
          break
        end
      end
      !!(s[i..] =~ /\A#{kw}(?![A-Za-z0-9_$])/i)
    end

    # (#1121) Run the on_connect Proc of Client.connect. A half set-up session
    # must never reach the caller: any failure closes the connection (a failed
    # close is only logged) and goes on. The first statement of the caller
    # would join a transaction that on_connect left open, and a pool would
    # roll the setup back.
    def run_on_connect(handler)
      handler.call(self)
      if @in_tx
        raise Error, 'on_connect left a transaction open: call commit or rollback in on_connect'
      end

      @session_changed = false # the setup is part of the connect (#1026)
    rescue Exception # rubocop:disable Lint/RescueException
      close_quietly
      raise
    end

    # (#1121) Inside Client#transaction only the end of the block commits or
    # rolls back. An early COMMIT would make the rest of the block a second
    # transaction, and an exception after it could no longer undo the
    # committed part.
    def refuse_in_tx_block(what)
      return unless @tx_block

      raise Error, "#{what} inside Client#transaction: the block commits or rolls back at its end; nothing was sent"
    end

    # (#983) The block of #transaction did not end normally. Roll back when
    # the connection still can. A failed ROLLBACK must not hide the error of
    # the block: log it as a WARNING. A closed connection needs nothing: the
    # server rolled back when the session ended.
    def rollback_after_block
      return unless @s && @in_tx

      rollback
    rescue Exception => e # rubocop:disable Lint/RescueException
      warn "smartwire: WARNING - the ROLLBACK after the transaction block failed (#{e.class}: #{e.message})"
    end

    # (#237) A statement in a failed transaction. COMMIT: send ROLLBACK in
    # its place and raise 40000. Any other statement: raise 25P02. Nothing is
    # sent for that statement.
    def refuse_in_failed_tx(sql)
      raise TransactionAbortedError, ABORTED_MSG unless first_keyword?(sql, 'COMMIT')

      begin
        run_query('ROLLBACK')
      rescue Error => e
        raise TransactionRolledBackError, 'COMMIT refused: the transaction failed, and the ROLLBACK ' \
                                          "sent in its place failed too: #{e.message}"
      end
      raise TransactionRolledBackError, 'the transaction was rolled back, not committed: ' \
                                        'a statement in it failed (SQLSTATE 40000)'
    end

    # (#237) The server answered a COMMIT with an error while the
    # transaction is open by the tags. NPS (like PostgreSQL) ends the
    # transaction there; send ROLLBACK, as JDBC #140 and C #153 do, so client
    # and server agree that it is over, and raise 40000. Returns when the
    # statement was not such a COMMIT.
    def end_failed_commit(sql, emsg)
      return unless @in_tx && @s && first_keyword?(sql, 'COMMIT')

      note = ''
      begin
        run_query('ROLLBACK')
      rescue Error => e
        note = " (the ROLLBACK failed: #{e.message})"
      end
      @in_tx = @tx_failed = false
      raise TransactionRolledBackError, "#{emsg}; the transaction is rolled back#{note}"
    end

    def mono = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def send_cancel_request
      # ONE deadline for the dial and the EOF read.
      deadline = mono + CANCEL_SECONDS
      # The connected peer address, not a new DNS lookup: a lookup has no
      # deadline, and round-robin DNS can reach another server.
      sock = Socket.tcp(@peer[0], @peer[1], connect_timeout: CANCEL_SECONDS)
      begin
        sock.write([16, CANCEL_REQUEST_CODE, @backend_pid, @backend_key].pack('l>4'))
        # Read to EOF: the server closes this connection after it has applied
        # the cancel. Without this wait a late cancel can stop the NEXT
        # statement of this session.
        loop do
          left = deadline - mono
          if left <= 0
            warn 'smartwire: WARNING - the server did not close the cancel connection ' \
                 "within #{CANCEL_SECONDS} s"
            return false
          end
          case sock.read_nonblock(512, exception: false)
          when :wait_readable then SmartWire.wait_ready(sock, :read, left)
          when nil then return true
          end
        end
      ensure
        sock.close
      end
    rescue SystemCallError, IOError, SocketError => e
      warn "smartwire: WARNING - the cancel request failed: #{e.message}"
      false
    end

    # #188: 1. cancel request; 2. read the answer to 'Z' within ONE deadline;
    # at half of it, send the cancel request once more (a first cancel can be
    # lost: sent before the query started, or ignored); 3. roll back a
    # transaction that the cancelled BEGIN or COMMIT left open; 4. close the
    # connection only if 2 or 3 fails.
    # (#1026, 9.10.3) Only a cancel that really went out (EOF read) starts
    # the deadline. When the send fails, the statement runs on: the driver
    # warns, reads on with no deadline, and sends the cancel again every
    # half deadline until one goes out. Before, a failed send still started
    # the deadline, and the driver closed the socket under a running query.
    # sent: true when the caller sent the first cancel already.
    # timeout: true for the query timeout of the driver (S1 below), false
    # for an interrupt of the caller (Timeout.timeout, Interrupt, Thread#raise).
    # Every caller has an exception or a throw in flight (the interrupt,
    # the timeout, the exception of the on_notice handler): that ORIGINAL
    # goes on, never an exception of the on_notice handler that the drain
    # kept (#1026 S-F).
    def cancel_and_drain(sql, sent: false, timeout: false)
      cancel_and_drain_body(sql, sent, timeout)
      raise_drain_exc(original: true)
    end

    # (#1026) Raise what the drain kept, after the drain read on to 'Z' (or
    # its deadline). Two kinds:
    # - @drain_exc: an exception from outside that reached a wait of the
    #   drain (Fiber#raise: handle_interrupt does not hold it back, so
    #   Async::Task#stop arrives here). It always goes on: a stop request
    #   must not be lost.
    # - @handler_exc: (#1026 S-F) an exception or a throw of the on_notice
    #   handler during the drain. original: true when the exception or throw
    #   that started the drain is in flight: that original goes on, and the
    #   kept one is logged and dropped. Otherwise it goes on now: a throw is
    #   thrown again with its tag and value.
    def raise_drain_exc(original: false)
      e = @drain_exc
      h = @handler_exc
      @drain_exc = @handler_exc = nil
      if h && (e || original)
        warn "smartwire: WARNING - the on_notice handler gave #{h.class} during the drain (#{h.message}); " \
             'it was dropped: the exception that started the drain goes on'
        h = nil
      end
      raise e if e
      return unless h

      throw h.tag, h.value if h.is_a?(UncaughtThrowError)
      raise h
    end

    # (#1026) send_cancel_request inside a drain: an exception other than a
    # transport error is kept for raise_drain_exc and counts as a failed send.
    def send_cancel_shielded
      send_cancel_request
    rescue Exception => e # rubocop:disable Lint/RescueException
      @drain_exc ||= e
      false
    end

    # (#1026) A cancel send that counts: the late-answer check (S2) needs the
    # number of cancels and the time of the last one.
    # (9.10.1 step 5) Only one cancel send runs for one statement: wait for
    # a send in flight (a held cancel, cancel()) to end first.
    def send_cancel_counted
      run = @running
      claimed = false
      3.times do
        claimed = @cancel_mutex.synchronize do
          if @send_busy
            @cancel_cv.wait(@cancel_mutex, CANCEL_SECONDS)
            false
          else
            @send_busy = true
            @cancel_inflight += 1
            true
          end
        end
        break if claimed
      end
      return false unless claimed

      sent = false
      begin
        sent = send_cancel_shielded
      ensure
        release_send(run, sent, false)
      end
      return false unless sent

      @cancels_sent = (@cancels_sent || 0) + 1
      @last_cancel_at = mono
      true
    end

    # (9.10.1) A held cancel of this statement went out already (its timer,
    # or the 8 MiB / 1 s bound): count it, and send no second one. The
    # timeout drain reads its late answer itself (S2), so the late read of
    # a public cancel is not needed.
    def cancel_already_out?
      at = @cancel_mutex.synchronize do
        deadline = mono + CANCEL_SECONDS
        while @send_busy && (left = deadline - mono).positive?
          @cancel_cv.wait(@cancel_mutex, left)
        end
        next nil unless @cancel_out_run == @running && @running.nonzero?

        @public_cancel_at = nil
        @cancel_sent_at
      end
      return false unless at

      @cancels_sent = (@cancels_sent || 0) + 1
      @last_cancel_at = at
      true
    end

    # (#1026 S2) Read the bytes that the server has sent already (at most
    # 1 MiB, no wait) into the buffer, and say whether the buffer holds the
    # whole answer up to and including its 'Z'. Every read goes through
    # this buffer, so a read ahead loses nothing. A message whose framing
    # is not standard (an external-table exchange) gives false.
    def answer_end_buffered?
      return false unless @s

      got = 0
      while got < (1 << 20)
        chunk = @s.read_nonblock(65_536, exception: false)
        break unless chunk.is_a?(String)

        @rbuf << chunk
        got += chunk.bytesize
      end
      pos = @rpos
      while pos + 9 <= @rbuf.bytesize
        t = @rbuf.byteslice(pos, 1)
        return false unless STANDARD_TYPES.include?(t)

        len = @rbuf.byteslice(pos + 5, 4).unpack1('l>')
        return false unless len.between?(0, MAX_MESSAGE)
        return false if pos + 9 + len > @rbuf.bytesize
        return true if t == 'Z'

        pos += 9 + len
      end
      false
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      false # the next read reports the broken link
    end

    # (#1026 S2, 9.10.1) Wait at most 0.5 s after the last cancel for the
    # late 'E' of a cancel that hit the idle transaction. True when the
    # stream is in step (no late answer, or the late 'E' and 'Z' were
    # read); false when that read failed. A later 'E' is read before the
    # next statement (absorb_late_error).
    LATE_CANCEL_WAIT = 0.5
    def read_late_cancel_error
      until_t = @last_cancel_at + LATE_CANCEL_WAIT
      while @rbuf.bytesize == @rpos
        left = until_t - mono
        return true unless left.positive?

        case (chunk = @s.read_nonblock(65_536, exception: false))
        when :wait_readable then drain_wait(:read, left)
        when :wait_writable then drain_wait(:write, left)
        when nil then return false
        else @rbuf << chunk
        end
      end
      return true unless @rbuf.byteslice(@rpos, 1) == 'E'

      @busy = true # the late answer runs to its own 'Z'
      ok = drain_until(mono + CANCEL_SECONDS) # its 'E' marks the transaction failed (#237)
      warn 'smartwire: WARNING - the cancel reached the server after the statement had ended; the server ' \
           'aborted the open transaction (roll back)' if ok
      ok
    end

    # (#1026) A wait of the drain. An exception that is not a driver or
    # transport error (Fiber#raise) is kept, and the drain reads on: a raise
    # out of the drain left the answer on the socket, and the driver then
    # closed the socket under the running statement (NPS 7.2 restarts).
    # (#1026 S-D) A SECOND interrupt (Ctrl-C again, Thread#raise of an
    # Interrupt or another SignalException) reaches the wait at once, also
    # inside the masked drain. The user asks to stop now: the driver closes
    # the socket and the interrupt goes on. The drain has no hard ceiling
    # (a close under a running query restarts NPS 7.2, #188), so this is the
    # one way out of a drain that waits for a slow server.
    def drain_wait(dir, left)
      # (9.10.1) A held cancel: probe, then send. Then the drain waits on
      # the server, and cancel() sends at once. Before, a cancel() during
      # the drain of an early stream end was held until the 30 s bound,
      # because only the main reader set this mark.
      return :data unless mark_blocked(dir)

      begin
        Thread.handle_interrupt(SignalException => :immediate) { SmartWire.wait_ready(@s, dir, left) }
      ensure
        Thread.handle_interrupt(Object => :never) { @cancel_mutex.synchronize { @reader_blocked = false } }
      end
    rescue *DRIVER_ERRORS
      raise
    rescue SignalException => e
      warn "smartwire: WARNING - a second interrupt (#{e.class}) during the drain; closing the connection " \
           'under the running statement'
      close_quietly
      raise
    rescue Exception => e # rubocop:disable Lint/RescueException
      @drain_exc ||= e
      nil
    end

    def cancel_and_drain_body(sql, sent, timeout)
      @cancel_deadline = @resend_at = nil
      @drain_e = false
      @drain_completed = @late_abort = false
      @cancels_sent ||= 0
      can = @backend_pid && @backend_key && @peer
      if sent == :ended || (sent != true && answer_end_buffered?)
        # (#1026 S2) The answer is complete or the statement has ended:
        # never a cancel now. Read the rest within one deadline.
        @cancel_deadline = mono + self.class.drain_seconds
      elsif sent == true || (can && send_cancel_counted)
        cancel_went_out
      elsif can
        warn 'smartwire: WARNING - the cancel request could not be sent; the statement runs on, and the driver ' \
             "reads its answer and sends the cancel again every #{self.class.drain_seconds / 2.0} s"
        @resend_at = mono + (self.class.drain_seconds / 2.0)
      else
        warn 'smartwire: WARNING - the server sent no cancel key, so the driver cannot cancel the statement; ' \
             'it reads the answer to its end'
      end
      # (#1026 M-A) Log only the answer of the statement: the late-cancel
      # read and the ROLLBACK below are not part of it.
      @drain_log = []
      begin
        ok = drain_until(:cancel)
      ensure
        @drain_events = (@drain_events || []) + @drain_log
        @drain_log = nil
      end
      @cancel_deadline = @resend_at = nil
      # (#1026 S1) 'Z' and no 'E': the statement completed, the cancel did
      # not stop it.
      @drain_completed = ok && !@drain_e
      # (#1026 S2) A cancel that reached the server after the statement's 'Z'.
      # Live NPS 7.2 and 11.2: in a transaction the server then aborts it
      # and sends 'E' "Query was cancelled." and 'Z' (within 10 ms). Read
      # them here, or the NEXT statement reads them as its own answer.
      if ok && @in_tx && @last_cancel_at && (!@drain_e || @cancels_sent > 1)
        failed_before = @tx_failed
        ok = read_late_cancel_error
        @late_abort = @tx_failed && !failed_before
      end
      # (#1026 S1) After the driver's own query timeout, a statement that
      # completed left a known state, and CompletedAfterTimeoutError tells the
      # caller that its work is in the open transaction: never roll it back.
      # After an interrupt the caller abandons the call, so the #188 rule
      # stays: a cancel that hit BEGIN or COMMIT ends with ROLLBACK.
      if ok && rollback_needed?(sql) && !(timeout && @drain_completed && !@late_abort)
        @s.write("P\xFF\xFF\xFF\xFFROLLBACK\0".b)
        @s.flush
        ok = drain_until(mono + CANCEL_SECONDS)
      end
      return if ok

      warn 'smartwire: WARNING - the cancelled statement did not end within ' \
           "#{self.class.drain_seconds} s; closing the connection"
      close_quietly
    rescue Error, IOError, SystemCallError, OpenSSL::SSL::SSLError => e
      warn "smartwire: WARNING - drain after cancel failed (#{e.message}); closing the connection"
      close_quietly
    end

    # (#1026) The first cancel that really went out: the drain deadline
    # starts now, and the cancel goes once more at half of it.
    def cancel_went_out
      now = mono
      @cancel_deadline = now + self.class.drain_seconds
      @resend_at = now + (self.class.drain_seconds / 2.0)
    end

    # (#1026) The time to send the cancel again has come. Before the first
    # real send: try again, and again at each half deadline until one goes
    # out. After it: this is the one extra send of step 3.
    def cancel_tick
      @resend_at = nil
      # (#1026) Read first: when the 'Z' is in, a cancel would only hit the
      # idle session (S2). The drain then reads the 'Z' from the buffer.
      return if answer_end_buffered?

      first = @cancel_deadline.nil?
      if send_cancel_counted
        cancel_went_out if first
      elsif first
        @resend_at = mono + (self.class.drain_seconds / 2.0)
      end
    end

    # A transaction is open after the drain when this statement opened it
    # (tag BEGIN, no COMMIT or ROLLBACK after it), or when it was a COMMIT
    # that did not complete: the transaction is then aborted but still open.
    def rollback_needed?(sql)
      return true if @tx_tag == 'BEGIN'

      # (#298) first_keyword? skips blanks, ';' and (nested) comments, so
      # "/* x */ COMMIT" counts as a COMMIT here, as it does everywhere else.
      first_keyword?(sql, 'COMMIT') && !%w[COMMIT ROLLBACK].include?(@tx_tag)
    end

    # Read standard messages ([type][4-byte marker][int32 length][body]) to
    # ReadyForQuery. True at 'Z'; false at the deadline, at EOF, or at a
    # message whose framing is not standard (external table). deadline
    # :cancel is the cancel deadline, which starts at the first cancel that
    # went out (nil until then: no limit, #1026).
    def drain_until(deadline, idle: nil)
      loop do
        deadline = mono + idle if idle # (#816) a per-message deadline
        r = read_n_until(1, deadline)
        return false if r.nil?
        # (B2, cancel cleanup) A cancel or a timeout during a load: the server
        # can still send the frames of the external-table exchange ('l', 'x',
        # the log file 'e', an unload 'u'/'U') before its 'E' and 'Z'. Read
        # them to their end: a close mid-answer restarts NPS 7.2 (#188).
        if EXT_FRAME_TYPES.include?(r)
          return false unless drain_ext_frame(r, deadline)

          next
        end
        return false unless 'ZCTDXYNPLEIK'.include?(r)

        hdr = read_n_until(8, deadline) or return false
        len = hdr[4, 4].unpack1('l>')
        return false if len.negative? || len > (1 << 30)

        body = read_n_until(len, deadline) or return false
        note_tx_tag(body) if r == 'C'
        # (#1026 M-A) The drain after a cancel logs what it read, so that
        # run_query_body applies the COMMIT rules of the main loop to it.
        @drain_log << [r, body.split("\0").first.to_s.strip] if @drain_log && 'CNEZ'.include?(r)
        add_notice(body.split("\0").first.to_s.strip, in_drain: true) if r == 'N' # (#983) also while a drain runs
        # (#237) The cancelled statement failed: inside a transaction, NPS
        # has aborted the transaction. Later statements must raise 25P02 and
        # COMMIT must raise 40000, never read as success.
        @tx_failed = true if r == 'E' && @in_tx
        @drain_e = true if r == 'E' # (#1026) the drain read the server's error
        if r == 'Z'
          @busy = false
          void_hold # (9.10.1)
          return true
        end
      end
    end

    # The frame types of the external-table exchange (not length-framed).
    EXT_FRAME_TYPES = 'xeluU'

    # (B2, cancel cleanup) Read one external-table frame in the drain after
    # a cancel or a timeout, with the drain deadline. Nothing is written to
    # a client file: the statement is cancelled. A load request ('l') gets
    # the EXTAB_SOCK_ERROR frame (#292), so the server ends the statement;
    # an unload ('u') gets the open ack and its data ('U') is read and
    # dropped. A log file ('e') is read and dropped: a log problem is never
    # an error (#513). False at the deadline, at EOF or at a frame that is
    # too large: the caller then closes the connection.
    def drain_ext_frame(type, deadline)
      read_n_until(4, deadline) or return false # marker
      case type
      when 'x'
        read_n_until(4, deadline) or return false
      when 'e'
        len = drain_i32(deadline) or return false
        return false unless len.between?(0, MAX_EXT_NAME)

        read_n_until(len, deadline) or return false # the directory
        drain_cname(deadline) or return false
        read_n_until(4, deadline) or return false # the log kind
        loop do
          n = drain_i32(deadline) or return false
          break if n.zero?
          return false unless n.between?(1, MAX_MESSAGE)

          read_n_until(n, deadline) or return false
        end
      when 'l'
        read_n_until(4, deadline) or return false # pad
        drain_cname(deadline) or return false
        read_n_until(4, deadline) or return false # host version
        @s.write([1].pack('N'))
        @s.flush
        read_n_until(8, deadline) or return false # format, block size
        @s.write(EXT_LOAD_ERROR_FRAME)
        @s.flush
      when 'u'
        read_n_until(26, deadline) or return false
        len = drain_i32(deadline) or return false
        return false unless len.between?(0, MAX_EXT_NAME)

        read_n_until(len, deadline) or return false
        @s.write("\0\0\0\0") # the ack: the data goes nowhere
        @s.flush
      when 'U'
        read_n_until(4, deadline) or return false # pad
        loop do
          case drain_i32(deadline)
          when nil then return false
          when EXTAB_SOCK_DATA
            n = drain_i32(deadline) or return false
            return false unless n.between?(0, MAX_MESSAGE)

            read_n_until(n, deadline) or return false
          when EXTAB_SOCK_ERROR
            2.times do
              m = read_n_until(2, deadline) or return false
              read_n_until(m.unpack1('n'), deadline) or return false
            end
            break
          else break # DONE, or an unknown status ends the stream (as ext_unload_data)
          end
        end
      end
      true
    end

    def drain_i32(deadline)
      b = read_n_until(4, deadline)
      b && b.unpack1('l>')
    end

    # A NUL-terminated name of the external-table exchange, capped (#115).
    def drain_cname(deadline)
      MAX_EXT_NAME.times do
        b = read_n_until(1, deadline) or return false
        return true if b == "\0"
      end
      false
    end

    DRAIN_CHUNK = 65_536
    def read_n_until(n, deadline)
      while @rbuf.bytesize - @rpos < n
        if @resend_at && mono >= @resend_at
          cancel_tick
          next # (#1026) cancel_tick can read ahead: test the need again
        end
        dl = deadline == :cancel ? @cancel_deadline : deadline
        left = dl && dl - mono
        return nil if left && left <= 0

        left = [left, @resend_at - mono].compact.min if @resend_at
        left = 0 if left&.negative?

        # Drop the bytes that are read already, as fill does. Without this
        # the buffer kept the whole drained answer, and each append copied
        # it (take shares the tail of the buffer): the drain of a 20 MiB
        # answer did not end in 90 s, so the drain deadline closed the
        # socket under the running statement.
        if @rpos.positive?
          @rbuf = @rbuf.byteslice(@rpos, @rbuf.bytesize - @rpos)
          @rpos = 0
        end
        # Read ahead (every read goes through this buffer): one system call
        # for many small messages.
        want = [n - (@rbuf.bytesize - @rpos), DRAIN_CHUNK].max
        case (chunk = @s.read_nonblock(want, exception: false))
        when :wait_readable then drain_wait(:read, left)
        when :wait_writable then drain_wait(:write, left)
        when nil then return nil
        else
          @rbuf << chunk
          took(chunk.bytesize)
        end
      end
      take(n)
    end

    def close_quietly
      send_held_before_close if @busy # (9.10.1) a held cancel goes before the close
      @s&.close
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    ensure
      @s = nil
      # The server rolls back an open transaction when the session ends.
      @in_tx = @tx_failed = false
    end

    public

    # DDL/DML helper: the affected-row count (0 when the tag carries none).
    # For a multi-statement text this is the TOTAL of the INSERT, UPDATE and
    # DELETE statements (#635); with none of them, the count of the last
    # statement. Use #query_multi for the count of each statement.
    def do(sql)
      query(sql)
      [last_update_count, 0].max
    end

    # (#1121) A procedure name: NAME or SCHEMA.NAME, each part a plain name or
    # a name in double quotes (a quote doubled, no NUL). Nothing else may reach
    # the SQL text of call_procedure.
    PROC_NAME_PART = /(?:[A-Za-z_][A-Za-z0-9_$]*|"(?:[^"\0]|"")+")/.freeze
    PROC_NAME = /\A#{PROC_NAME_PART}(?:\.#{PROC_NAME_PART})?\z/.freeze

    # (#1121) CATALOG-AND-LOAD.md section 6: run the stored procedure name with
    # CALL name(?, ...) and the params as bound values (the literal rules of
    # #query_params). name is NAME or SCHEMA.NAME; a part in double quotes
    # keeps its case. The name goes into the SQL text, so it must be a name and
    # nothing more: "p(); DROP TABLE t" raises Error before the send. NPS has no
    # OUT parameters. Returns the Result of the CALL (the value that the
    # procedure returns is its row set), or nil when it gave no row set.
    #
    #   c.call_procedure('ADMIN.ADD_ONE', 41).rows   # => [['42']]
    def call_procedure(name, *params)
      unless name.is_a?(String) && PROC_NAME.match?(name)
        raise Error, "call_procedure: #{name.inspect} is not a procedure name (NAME or SCHEMA.NAME; a quoted " \
                     'part may hold any character except NUL); nothing was sent'
      end

      query_params("CALL #{name}(#{(['?'] * params.size).join(', ')})", params)
    end

    # Injection-safe '?' parameter binding by client-side interpolation
    # (NPS's simple-query channel has no server-side binds). Strings are
    # single-quoted with every quote doubled — on NPS a backslash is a
    # literal character, so quote-doubling is the complete defence.
    # Placeholders inside string literals, quoted identifiers and comments
    # in the template are untouched (#80).
    def query_params(sql, params)
      query(render_params(sql, params))
    end

    # Render '?' placeholders as literals (#80). Public for tests.
    def render_params(sql, params)
      render_at(sql, SmartWire.placeholder_positions(sql), params)
    end

    # (#983) Run sql once with each Array of parameters in param_sets, and
    # return one affected-row count per set (-1 when the tag has none).
    #
    #   c.execute_batch('INSERT INTO t VALUES (?, ?)', [[1, 'a'], [2, 'b']])  # => [1, 1]
    #
    # Under autocommit, a batch of two or more INSERT, UPDATE or DELETE sets
    # runs in ONE transaction and commits once, as the Python driver (#835):
    # a commit per row is slow on NPS. A failed set then rolls back every
    # set, and the error says "no set is committed". Inside an open
    # transaction (or with autocommit false) the driver opens none: a failed
    # set fails that transaction (#237). The error names the failed set.
    #
    # The values bind with the literal rules of query_params. The sets go in
    # chunks (at most BATCH_CHUNK_SETS statements or about BATCH_CHUNK_BYTES
    # bytes) of statements in one SQL text. The template must be ONE
    # statement; a trailing ';' and a trailing -- comment are taken off, so
    # no set can hide the next one. Before each send the driver checks that
    # the chunk splits into one statement per set.
    def execute_batch(sql, param_sets)
      raise Error, 'connection is closed' unless @s
      raise Error, "SQL text must be a String, got #{sql.class}: nothing was sent" unless sql.is_a?(String)
      raise Error, 'empty SQL statement: nothing was sent to the server' if sql.strip.empty?
      raise Error, "param_sets must be an Array of Arrays, got #{param_sets.class}" unless param_sets.respond_to?(:to_a)

      sets = param_sets.to_a
      bad = sets.index { |p| !p.is_a?(Array) }
      raise Error, "set #{bad + 1} must be an Array of parameters, got #{sets[bad].class}; nothing was sent" if bad

      tpl = batch_template(sql)
      positions = SmartWire.placeholder_positions(tpl)
      return [] if sets.empty?

      settle_claimed
      own_tx = sets.size > 1 && @autocommit && !@in_tx &&
               BATCH_TX_KEYWORDS.include?(SmartWire.statement_heads(tpl)&.first)
      begin_transaction if own_tx
      counts = []
      @in_batch = true
      begin
        sets.each_slice(BATCH_CHUNK_SETS).each do |slice|
          texts = []
          slice.each do |params|
            texts << render_at(tpl, positions, params)
          rescue Error => e
            raise batch_error(e, counts.size + texts.size + 1, sets.size, own_tx)
          end
          batch_chunks(texts) { |part| counts.concat(batch_send(part, counts.size, sets.size, own_tx)) }
        end
      ensure
        @in_batch = false
      end
      commit if own_tx
      counts
    rescue Exception # rubocop:disable Lint/RescueException
      rollback_after_block if own_tx
      raise
    end

    # (#983) Client#prepare: a Statement for sql. A bad template (an
    # unterminated literal or comment) raises here, before any send.
    def prepare(sql) = Statement.new(self, sql)

    private

    BATCH_CHUNK_SETS = 1000
    BATCH_CHUNK_BYTES = 1 << 20
    BATCH_TX_KEYWORDS = %w[INSERT UPDATE DELETE].freeze

    # (#983) The template without a trailing ';', blanks or -- comment. A
    # cut is kept only when the rest still scans (a '--' inside a literal
    # leaves an unterminated literal there, so that cut is not made). The
    # template must then be exactly one statement.
    def batch_template(sql)
      t = sql
      loop do
        u = t.rstrip.sub(/;\z/, '')
        k = u.rindex('--')
        # The comment runs to the end only when no CR or LF follows: NPS
        # ends a -- comment at either, and the code after it must stay.
        if k && !u[k..].match?(LINE_END)
          cut = u[0...k]
          u = cut if SmartWire.statement_words(cut)
        end
        break if u == t

        t = u
      end
      heads = SmartWire.statement_heads(t)
      return t if heads && heads.size == 1

      raise Error, "execute_batch takes one statement, the template has #{heads ? heads.size : 'an unknown number of'} " \
                   'statements; nothing was sent'
    end

    # (#983) Split the rendered texts of a slice by size.
    def batch_chunks(texts)
      part = []
      bytes = 0
      texts.each do |t|
        if part.any? && bytes + t.bytesize > BATCH_CHUNK_BYTES
          yield part
          part = []
          bytes = 0
        end
        part << t
        bytes += t.bytesize + 3
      end
      yield part if part.any?
    end

    # (#983) Send one chunk and give its counts. The client-side split check
    # comes first: when the chunk does not split into one statement per set,
    # nothing of it is sent.
    def batch_send(texts, done, total, own_tx)
      text = texts.join("\n;\n")
      heads = SmartWire.statement_heads(text)
      unless heads && heads.size == texts.size
        raise batch_error(Error.new("the SQL text of #{texts.size} sets splits into #{heads ? heads.size : 'an unknown number of'} " \
                                    'statements; nothing of this chunk was sent'), done + 1, total, own_tx)
      end
      begin
        res = query_multi(text)
      rescue Error => e
        raise batch_error(e, done + (e.results&.size || 0) + 1, total, own_tx)
      end
      return res.map(&:update_count) if res.size == texts.size

      raise batch_error(Error.new("the server gave #{res.size} results for #{texts.size} sets"), done + 1, total, own_tx)
    end

    # (#983) Name the failed set and what became of the others. The class
    # and the SQLSTATE of the error stay.
    def batch_error(err, k, total, own_tx)
      state =
        if own_tx then 'the batch transaction is rolled back, no set is committed'
        elsif @in_tx then "sets before it ran in the open transaction#{@tx_failed ? ', which is now failed: roll back' : ''}"
        elsif k > 1 then "sets 1-#{k - 1} are committed"
        else 'no set ran'
        end
      add_note_to(err, "execute_batch: set #{k} of #{total} failed; #{state}")
      err
    end

    # Bind params at the placeholder positions of sql (#80, #983).
    def render_at(sql, positions, params)
      raise Error, "parameters must be an Array, got #{params.class}" unless params.is_a?(Array)

      out = +''
      prev = 0
      p = 0
      positions.each do |i|
        raise Error, "parameter #{p + 1} not supplied" if p >= params.size
        out << sql[prev...i] << literal(params[p])
        p += 1
        prev = i + 1
      end
      out << sql[prev..]
      raise Error, "#{params.size} parameters supplied but #{p} placeholders" if p != params.size
      out
    end

    public

    # Close the connection. When a statement runs in another thread (#188,
    # F2 addendum 4), close first cancels it and waits until that thread has
    # drained the answer to 'Z'. It sends the cancel again at half of
    # drain_seconds and closes under the statement only at the full deadline:
    # a close under a running query restarts an NPS 7.2 system.
    def close
      # A close from the on_notice handler comes in the middle of the answer
      # of the statement that called the handler. The handler runs inside
      # the reader, so the driver cannot read that answer to its end first,
      # and a close under a running query restarts NPS 7.2 (#188). Before,
      # the socket closed there, and the statement then failed with a raw
      # NoMethodError.
      if @in_handler && @busy
        raise Error, 'close inside the on_notice handler: the statement that called the handler still runs; ' \
                     'close after it has ended; nothing was closed'
      end
      if @streaming
        # (#816) Never close the socket in the middle of a stream (#188).
        # Inside the each_row block the stream cannot end here: leave the
        # block. An open RowStream outside its block is closed (drained) first.
        raise Error, 'close inside the each_row block: leave the block first (break); nothing was closed' if @stream_fiber.equal?(Fiber.current)

        # An open RowStream that no thread reads: drain it on the socket
        # (from any thread), then close. A failed drain already closed.
        if @open_stream && !@open_stream.reading?
          @open_stream.send(:mark_ended, :lost)
          begin
            # (#1026 S-A) Take the claim of the stream over, then drain it.
            settle_claimed
          rescue ConnectionLostError
            nil # the connection is closed, which is what close asked for
          rescue Error
            nil # another caller runs a statement now: wait for it below
          end
        end
      end
      wait_other_statement
      close_quietly # (9.10.1) sends a held cancel before the close
      nil
    end

    private

    # (#1026 S-E) Under the claim lock: a statement of another thread runs,
    # or its late-cancel read runs (a close under that read raised a raw
    # IOError in the other thread).
    # (#1026 S-G) Another fiber of the same thread counts too: under a Fiber
    # scheduler, a close from fiber B closed the socket under the read of
    # fiber A and deadlocked. Now it cancels and waits, as for a thread.
    def statement_elsewhere?
      return true if @late_reader && !@late_reader.equal?(Fiber.current)
      return false unless @running.nonzero?

      (@query_thread && @query_thread != Thread.current) || (@owner && !@owner.equal?(Fiber.current))
    end

    def wait_other_statement
      return unless @cancel_mutex # an instance built without initialize (tests)

      other = @cancel_mutex.synchronize { statement_elsewhere? }
      return unless other

      start = mono
      limit = self.class.drain_seconds
      cancel
      resent = false
      @cancel_mutex.synchronize do
        while statement_elsewhere? && (left = start + limit - mono).positive?
          if !resent && mono - start >= limit / 2.0
            resent = true
            @cancel_mutex.unlock
            begin
              cancel
            ensure
              @cancel_mutex.lock
            end
            next
          end
          wait_for = resent ? left : [left, start + (limit / 2.0) - mono].min
          @cancel_cv.wait(@cancel_mutex, wait_for) if wait_for.positive?
        end
        return unless statement_elsewhere?
      end
      warn 'smartwire: WARNING - the statement in another thread did not end within ' \
           "#{limit} s after the cancel; closing the connection"
    end

    public

    private

    # ---- connect ------------------------------------------------------------

    # True when the caller asked for certificate verification (#63).
    # (#257) Turn on TCP keepalive and set idle, interval and count. A
    # failure here never fails the connect: the link works without tuning.
    # It logs one WARNING that names each option the platform cannot set.
    KEEPALIVE_OPTIONS = [[:tcp_keepalive_idle, %i[TCP_KEEPIDLE TCP_KEEPALIVE]],
                         [:tcp_keepalive_interval, %i[TCP_KEEPINTVL]],
                         [:tcp_keepalive_count, %i[TCP_KEEPCNT]]].freeze

    def apply_keepalive(sock)
      return unless @keepalive

      sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_KEEPALIVE, true)
      missing = []
      KEEPALIVE_OPTIONS.zip(@keepalive).each do |(name, consts), value|
        const = consts.find { |k| Socket.const_defined?(k) }
        if const.nil?
          missing << name
          next
        end
        begin
          sock.setsockopt(Socket::IPPROTO_TCP, Socket.const_get(const), value)
        rescue SystemCallError, IOError => e
          warn "smartwire: WARNING - TCP keepalive: cannot set #{name} (#{e.message})"
        end
      end
      return if missing.empty?

      warn "smartwire: WARNING - TCP keepalive: this platform cannot set #{missing.join(', ')}; " \
           'the OS default applies'
    rescue SystemCallError, IOError => e
      warn "smartwire: WARNING - TCP keepalive: cannot turn it on (#{e.message})"
    end

    def tls_verification_requested?
      mode = (@ssl_verify || 'none').to_s.strip.downcase
      mode != 'none' || !@ssl_root_cert.nil?
    end

    def do_connect(host, port, database, user, password, security_level, kerberos,
                   ssl_verify = 'none', ssl_root_cert = nil, local_data_dir = nil,
                   require_forward_secrecy = false, connect_timeout = nil)
      # (#271) One deadline for every read of the handshake (see fill).
      @connect_timeout = connect_timeout
      @kdc_secs = 0.0
      @io_deadline = connect_timeout && (mono + connect_timeout)
      connect_handshake(host, port, database, user, password, security_level, kerberos,
                        ssl_verify, ssl_root_cert, local_data_dir, require_forward_secrecy)
    rescue Exception # rubocop:disable Lint/RescueException
      # (#298) A failed connect left the socket open until the garbage
      # collector ran it: the caller has no client object to close. Close it
      # here and raise again. No statement of the caller has run yet (only
      # the handshake and the two session SET statements), so closing cannot
      # lose any work. Any exception counts, an interrupt too.
      close_quietly
      raise
    ensure
      @io_deadline = nil
    end

    def connect_handshake(host, port, database, user, password, security_level, kerberos,
                          ssl_verify, ssl_root_cert, local_data_dir, require_forward_secrecy)
      @ssl_verify = ssl_verify
      @require_forward_secrecy = require_forward_secrecy ? true : false
      @ssl_root_cert = ssl_root_cert
      @local_data_dir = local_data_dir
      @ext_refused = nil
      @host = host
      @database = database
      @user = user
      @last_update_count = -1
      @port = port
      # (#238) The server knows levels 0..3 only. It answers a higher level
      # with a raw 'E', and a negative level was sent as a huge unsigned
      # number that the server took as 0 (cleartext). Refuse every other
      # value here, before any network I/O. Integer only: 2.0 or '2' is a
      # caller error, never a level.
      unless security_level.is_a?(Integer) && security_level.between?(0, 3)
        raise Error, "security_level must be an Integer from 0 to 3 (0 prefer unsecured, 1 only " \
                     "unsecured, 2 prefer TLS, 3 only TLS), got #{security_level.inspect}"
      end
      if @require_forward_secrecy
        # #134: the option needs TLS. Level 1 never asks for it: refuse before
        # any I/O. Level 0 asks for TLS like level 2 (prefer secured).
        raise Error, FS_NEEDS_TLS if security_level == 1

        security_level = 2 if security_level.zero?
      end
      # (#752) A certificate check (ssl_verify ca/full or ssl_root_cert) needs
      # a TLS session. Level 1 never asks for TLS, so the two options
      # contradict each other: refuse before any network I/O. Before, the
      # server answered 'N' and the error blamed an on-path attacker. Level 0
      # asks for TLS like level 2, or the server answers 'N' to level 0 even
      # when it offers TLS.
      if tls_verification_requested?
        if security_level == 1
          raise Error, 'ssl_verify or ssl_root_cert needs TLS, but security_level=1 allows only ' \
                       'cleartext; use security_level 2 or 3, or remove the certificate setting. ' \
                       'No connection was opened.'
        end
        security_level = 2 if security_level.zero?
      end
      begin
        @s = if @io_deadline
               TCPSocket.new(host, port, connect_timeout: [@io_deadline - mono, 0.001].max)
             else
               TCPSocket.new(host, port)
             end
      rescue *TCP_TIMEOUT_ERRORS => e
        raise Error, "connect: no TCP connection to #{host}:#{port} within connect_timeout " \
                     "#{@connect_timeout} s (#{e.message})"
      end
      @s.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
      apply_keepalive(@s)
      @peer = [@s.remote_address.ip_address, @s.remote_address.ip_port] # #188

      # 1. version negotiation: propose 6, walk down on 'M' + ASCII digit
      version = 6
      send_msg([HSV2_CLIENT_BEGIN, version].pack('n n'))
      hs_version = loop do
        case (r = read_byte)
        when 'N' then break version
        when 'M'
          version = read_byte.ord - '0'.ord
          send_msg([HSV2_CLIENT_BEGIN, version].pack('n n'))
        when 'E' then raise SmartWire.tag_sqlstate(Error.new("version negotiation: authentication failed: #{read_error_body} (frame 'E')"), @last_error_text)
        else raise Error, format('version negotiation: byte 0x%02x', r.ord)
        end
      end

      # 2. database (string payloads are NUL-terminated)
      send_msg([HSV2_DB].pack('n') + database.b + "\0")
      expect_n('send_database')

      # 3. secure session: 'S' = server will do TLS (send SSL_CONNECT then
      # upgrade the socket in place); 'N' = proceed in the clear.
      send_msg([HSV2_SSL_NEGOTIATE, security_level].pack('n N'))
      case (sec = read_byte)
      when 'N' # unsecured session -- unless the caller demanded TLS: the
        # answer byte is CLEARTEXT, so an on-path attacker can flip 'S' to
        # 'N' and strip the encryption. Level 3 = "only secured session".
        # Certificate verification requested (ssl_verify ca/full or
        # ssl_root_cert) is also a TLS requirement (#63), as in C/Rust/Go.
        if @require_forward_secrecy # (#134) cleartext has no forward secrecy
          begin
            @s.close
          rescue IOError, SystemCallError
            nil
          end
          @s = nil
          raise Error, FS_NEEDS_TLS
        end
        if security_level >= 3
          raise Error, "server (or an on-path attacker) refused TLS ('N') " \
                       'but security_level 3 requires a secured session; ' \
                       'refusing to continue in cleartext'
        end
        if tls_verification_requested?
          raise Error, "server (or an on-path attacker) refused TLS ('N') " \
                       'but certificate verification was requested (ssl_verify ' \
                       "#{@ssl_verify.inspect}, ssl_root_cert #{@ssl_root_cert.inspect}); " \
                       'refusing to continue in cleartext'
        end
      when 'S'
        send_msg([HSV2_SSL_CONNECT, 0].pack('n N'))
        upgrade_tls
      when 'E'
        raise SmartWire.tag_sqlstate(Error.new("secure_session: authentication failed: #{read_error_body} (frame 'E', security_level #{security_level})"), @last_error_text)
      else
        raise Error, format('secure_session: byte 0x%02x (security_level %d)', sec.ord, security_level)
      end

      # 4. HSV2 handshake
      send_msg([HSV2_USER].pack('n') + user.b + "\0")
      expect_n('USER')
      send_msg([HSV2_PROTOCOL, 3, 5].pack('n n n'))
      expect_n('PROTOCOL')
      send_msg([HSV2_REMOTE_PID, Process.pid].pack('n N'))
      expect_n('REMOTE_PID')
      send_msg([HSV2_CLIENT_TYPE, CLIENT_TYPE_ODBC].pack('n n'))
      expect_n('CLIENT_TYPE')
      if hs_version == CP_VERSION_5
        send_msg([HSV2_64BIT_VARLENA, 1].pack('n n'))
        expect_n('64BIT_VARLENA')
      end
      send_msg([HSV2_CLIENT_DONE].pack('n') + "\0") # no ack follows

      # 5. authenticate: 'R' + int32 code; MD5/SHA-256 of salt||password,
      # base64 with trailing '=' stripped.
      t = read_byte
      t = read_byte if t == 'N'
      raise SmartWire.tag_sqlstate(Error.new("auth: authentication failed: #{read_error_body} (frame 'E')"), @last_error_text) if t == 'E'
      raise Error, "auth: expected 'R' got #{t.inspect}" unless t == 'R'
      case (code = read_i32)
      when AUTH_REQ_KRB5, AUTH_REQ_GSS
        # Kerberos-mapped user. Never silently fall back to a supplied
        # password when the server demanded a ticket — and never
        # silently attempt GSSAPI when the caller didn't ask for it.
        unless kerberos
          # #786: NPS sends this code also when the user name does not exist,
          # so the text must not send a mistyped name to Kerberos only.
          raise Error, "the server asks for Kerberos login for user '#{user}' " \
                       "(authentication code #{code}). NPS sends this code also when the user name " \
                       'does not exist: check the user name, or connect with Kerberos ' \
                       '(pass kerberos: true to SmartWire::Client.connect)'
        end
        code == AUTH_REQ_KRB5 ? kerberos_sendauth : kerberos_gss
        # Both exchanges consume their own 'R'+AUTH_OK on success; the
        # post-auth drain loop below resumes exactly as it does for
        # password auth.
      when AUTH_REQ_OK # nothing
        raise Error, "kerberos: true was requested but the server offered auth code #{code} " \
                     "for user '#{user}' — this user is not Kerberos-mapped on this appliance" if kerberos
      when AUTH_REQ_PASSWORD
        if kerberos
          raise Error, "kerberos: true was requested but the server offered password auth code #{code} " \
                       "for user '#{user}' — this user is not Kerberos-mapped on this appliance"
        end
        raise Error, "server requires a password for user '#{user}'" unless password
        send_msg(password.b + "\0")
      when AUTH_REQ_MD5, AUTH_REQ_SHA256
        if kerberos
          raise Error, "kerberos: true was requested but the server offered password auth code #{code} " \
                       "for user '#{user}' — this user is not Kerberos-mapped on this appliance"
        end
        raise Error, "server requires a password for user '#{user}'" unless password
        salt = read_n(2)
        digest = code == AUTH_REQ_MD5 ? Digest::MD5.digest(salt + password) \
                                      : Digest::SHA256.digest(salt + password)
        send_msg(SmartWire.password_token(digest) + "\0")
      else
        raise Error, "unsupported auth code #{code}"
      end
      # consume the auth response stream up to ReadyForQuery
      loop do
        r = read_byte
        read_n(8) unless %w[R N E].include?(r)
        case r
        when 'R' then read_n(4)
        when 'K' then @backend_pid, @backend_key = read_n(8).unpack('l>l>') # #188
        when 'Z' then break
        when 'E'
          # (#238) Read the whole 'E' in its real form. The old code split the
          # framed form at its first NUL (a marker byte) and reported an empty
          # reason, so a wrong database name read as "authentication failed: ".
          raise SmartWire.tag_sqlstate(Error.new("authentication failed for user '#{user}' on database '#{database}': " \
                                                 "#{read_error_body}"), @last_error_text)
        end
      end

      # 6. session bootstrap: UTF-8 for frontend-computed text (dbos tuples
      # keep the stored encoding — see decode paths) + ISO dates. (#271) These
      # are statements: the #188 rules apply, not the handshake deadline.
      @io_deadline = nil
      # (#1024, owner decision 2026-12-11) Announce the client version first.
      # NPS 11.2 refuses JSON, JSONB and JSONPATH to a client that does not
      # announce Release 11.2 or later (live: "Client does not support JSON
      # datatype"). The Go driver sends the same text; NPS 7.2 accepts it.
      execute("set client_version = '#{CLIENT_VERSION}'")
      query("set nz_encoding to 'utf8'")
      execute("set DateStyle to 'ISO'") # (#488) the driver's own SET passes
      self
    end

    # Upgrade the socket to TLS in place. Verification is controlled by
    # ssl_verify/ssl_root_cert (GH #3) and is OFF by default — see .connect.
    # #179: TLS 1.2 is the floor and the OpenSSL security level is 1, never 0.
    # The static-RSA AES suites stay in the list: NPS 7.2 negotiates
    # AES256-SHA256. A rack that offers only TLS 1.0 is refused with the fix.
    # The security level governs PARAMETER STRENGTH, not whether the
    # certificate is checked.
    TLS_CIPHERS = 'DEFAULT:AES256-GCM-SHA384:AES128-GCM-SHA256:AES256-SHA256:AES128-SHA256:' \
                  'AES256-SHA:AES128-SHA@SECLEVEL=1'
    TLS_FLOOR_FIX = 'set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart'
    # Only a real version refusal names the fix. "wrong version number" and
    # "record layer failure" mean the server sent non-TLS bytes after 'S' (a
    # plaintext 'E' frame, a proxy, the wrong port), not an old TLS version.
    TLS_VERSION_FAILURE = /protocol version|unsupported protocol|version too low|no protocols available/i
    TLS_NOT_TLS = /wrong version number|record layer failure|packet length too long|http request/i
    TLS_NOT_TLS_TEXT = 'the server answered with non-TLS bytes after accepting TLS; check the host and port'

    def upgrade_tls
      mode = (@ssl_verify || 'none').to_s.strip.downcase
      # Naming a certificate to trust and then not verifying against it is never
      # what anyone means, so a root cert on its own implies 'ca'.
      mode = 'ca' if mode == 'none' && @ssl_root_cert
      unless %w[none ca full].include?(mode)
        raise Error, "ssl_verify must be none, ca or full (got #{@ssl_verify.inspect}). " \
                     "Use 'ca' with ssl_root_cert for a self-signed appliance certificate; " \
                     "'full' also checks the hostname and cannot pass against a stock " \
                     'appliance certificate.'
      end

      ctx = OpenSSL::SSL::SSLContext.new
      ctx.min_version = OpenSSL::SSL::TLS1_2_VERSION
      ctx.ciphers = TLS_CIPHERS
      if mode == 'none'
        ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
        warn_unverified_tls_once
      else
        ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
        ctx.verify_hostname = (mode == 'full')
        if @ssl_root_cert
          begin
            store = OpenSSL::X509::Store.new
            store.add_file(@ssl_root_cert)
            # Treat the pinned certificate as a trust ANCHOR in its own right.
            # Appliance certificates are not necessarily self-signed (one
            # measured is a leaf CN=PSPL issued by CN=NTZA, sent with no
            # intermediate), so without this the chain cannot be built to
            # anything trusted and pinning what the appliance actually presented
            # fails. Same reason the C/Rust ports set X509_V_FLAG_PARTIAL_CHAIN.
            if defined?(OpenSSL::X509::V_FLAG_PARTIAL_CHAIN)
              store.flags = OpenSSL::X509::V_FLAG_PARTIAL_CHAIN
            end
            ctx.cert_store = store
          rescue OpenSSL::OpenSSLError, SystemCallError => e
            raise Error, "ssl_root_cert=#{@ssl_root_cert.inspect} could not be loaded " \
                         "as a PEM certificate: #{e.message}"
          end
        else
          ctx.cert_store = OpenSSL::X509::Store.new.tap(&:set_default_paths)
        end
      end
      ssl = OpenSSL::SSL::SSLSocket.new(@s, ctx)
      ssl.hostname = @host # SNI, harmless and helps middleboxes
      ssl.sync_close = true
      begin
        tls_connect(ssl)
      rescue OpenSSL::SSL::SSLError => e
        raise Error, "TLS handshake failed: #{TLS_NOT_TLS_TEXT} (#{e.message})." if e.message.match?(TLS_NOT_TLS)
        if e.message.match?(TLS_VERSION_FAILURE)
          raise Error, "TLS handshake failed: the server offers no TLS 1.2 or later (#{e.message}). " \
                       "This driver needs TLS 1.2: on the appliance, #{TLS_FLOOR_FIX}."
        end
        raise e if mode == 'none'

        raise Error, "TLS certificate verification failed for #{@host} " \
                     "(ssl_verify=#{mode}): #{e.message}. Appliances ship certificates " \
                     'that no system trust store contains — pass ssl_root_cert pointing ' \
                     'at the appliance certificate (copy it from ' \
                     '<data-dir>/security/server-cert.pem). A stock appliance certificate ' \
                     'has no subjectAltName and is long expired, so neither ca nor full ' \
                     'can pass against one until it is rotated.'
      end
      check_forward_secrecy(ssl)
      @s = ssl
    end

    # (#271) The TLS handshake under the connect deadline: a server that
    # stops in the middle of it fails the connect.
    def tls_connect(ssl)
      return ssl.connect unless @io_deadline

      loop do
        case ssl.connect_nonblock(exception: false)
        when :wait_readable then wait_io(ssl, :read)
        when :wait_writable then wait_io(ssl, :write)
        else return ssl
        end
      end
    end

    # (#271) Wait until io is ready, at most until the connect deadline.
    def wait_io(io, dir)
      left = @io_deadline - mono
      ready = left.positive? && SmartWire.wait_ready(io, dir, left)
      return if ready

      sock = @s
      @s = nil
      begin
        sock&.close # nothing runs on the server yet: no statement, no #188 risk
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
        nil
      end
      # (#298) Name the real cause. The Kerberos steps run outside the
      # deadline reads, and a slow KDC (or a wrong clock) uses the budget
      # before the server gets a chance to answer. Blaming the server then
      # sends the operator to the wrong machine.
      kdc = @kdc_secs.to_f
      if kdc.positive? && @connect_timeout && kdc >= @connect_timeout / 2.0
        raise ConnectTimeoutError,
              "connect: the connect_timeout #{@connect_timeout} s ended after the Kerberos exchange with the KDC " \
              "used #{kdc.round(1)} s of it (check the KDC, the network to it and the clock); the server was " \
              'left too little time to answer'
      end
      raise ConnectTimeoutError,
            "connect: the server did not complete the handshake within connect_timeout #{@connect_timeout} s"
    end

    # #134: TLS 1.3 is always forward secret; TLS 1.2 is not when the key
    # exchange is RSA (NPS 7.2 picks AES256-SHA256). A recorded session of that
    # kind can be decrypted later by anyone who gets the server's RSA key.
    # The check runs after the TLS handshake and before the first HSV2_USER
    # frame, so a refusal sends no user name, password or Kerberos token.
    FS_NEEDS_TLS = 'require_forward_secrecy needs a TLS session, but the server declined TLS ' \
                   '(or the security level allows cleartext); the connection was closed before ' \
                   'authentication.'

    def check_forward_secrecy(ssl)
      protocol = ssl.ssl_version.to_s
      cipher = ssl.cipher&.first.to_s
      return if SmartWire.forward_secret?(protocol, cipher)

      if @require_forward_secrecy
        begin
          ssl.close # sync_close: closes the TCP socket too
        rescue StandardError
          nil
        end
        @s = nil
        raise Error, "TLS session has no forward secrecy (protocol #{protocol}, cipher #{cipher}); " \
                     'require_forward_secrecy refuses it, so the connection was closed before ' \
                     'authentication.'
      end
      warn "smartwire: WARNING - TLS session without forward secrecy (#{protocol} #{cipher}): " \
           "a recorded session can be decrypted later with the server's RSA key; " \
           'set require_forward_secrecy to refuse such sessions'
    end

    # Once per PROCESS, not per connection: a pool opening hundreds of
    # connections must not bury the log, but the operator must still be told the
    # channel is unauthenticated.
    def warn_unverified_tls_once
      return if self.class.instance_variable_get(:@tls_warned)

      self.class.instance_variable_set(:@tls_warned, true)
      $stderr.puts 'smartwire: WARNING - TLS is encrypting this connection but NOT ' \
                   'verifying the server certificate, so it is not protected against ' \
                   "an active man-in-the-middle. Fix: ssl_verify: 'ca' with " \
                   'ssl_root_cert: <pem>, pinning the appliance certificate from ' \
                   '<data-dir>/security/server-cert.pem.'
    end

    # ---- low-level reads/writes (message envelope is BIG-endian) -----------

    def send_msg(payload)
      # wire = [int32 totalLen][payload]; totalLen counts its own 4 bytes
      @s.write([payload.bytesize + 4].pack('N') + payload)
      @s.flush
    end

    # Reads go through a buffer (#188): readpartial either returns bytes or
    # raises before it returns any, so an interrupt never loses a byte.
    TIMEOUT_MSG = 'query timeout: the query timeout expired (the server did not answer ' \
                  'within the timeout); the statement was cancelled (SQLSTATE 57014)'
    READ_AHEAD = 65_536

    def fill(n)
      @rbuf ||= +''.b # an instance made with allocate (tests) has no buffer yet
      @rpos ||= 0
      while @rbuf.bytesize - @rpos < n
        if @rpos.positive?
          @rbuf = @rbuf.byteslice(@rpos, @rbuf.bytesize - @rpos)
          @rpos = 0
        end
        begin
          # The handshake reads only the missing bytes: it must not take
          # bytes that belong to the TLS or GSS exchange that follows.
          want = n - (@rbuf.bytesize - @rpos)
          if @io_deadline
            # (#271) Handshake: read without a block past the deadline. Try
            # the read first: a TLS socket can hold decrypted bytes that
            # a wait on the socket does not see.
            case (chunk = @s.read_nonblock(want, exception: false))
            when :wait_readable then wait_io(@s, :read)
            when :wait_writable then wait_io(@s, :write)
            when nil then raise EOFError
            else @rbuf << chunk
            end
          elsif @wait_budget && @budget_on
            # (#816) each_row timeout: count only the time spent waiting
            # for the server. The caller's block runs outside this wait.
            want = [want, READ_AHEAD].max
            case (chunk = @s.read_nonblock(want, exception: false))
            when :wait_readable, :wait_writable
              t0 = mono
              dir = chunk == :wait_readable ? :read : :write
              # (9.10.1) The budget is used up and the reader did not wait
              # yet: a 5 ms probe first. A byte in that time is read (the
              # answer may end now); no byte means the reader waits on the
              # server, and the timeout cancels at once.
              ready = if @wait_budget.positive? then reader_wait(dir, @wait_budget)
                      else @cancel_out_run != @running && SmartWire.wait_ready(@s, dir, HOLD_PROBE)
                      end
              @wait_budget -= mono - t0
              if ready && !@wait_budget.positive? && !@budget_out_at
                # The timeout moment. Bytes arrive: hold the cancel (took
                # sends it after 8 MiB or 1 s of reading with no 'Z'). The
                # 30 s bound also holds when the caller stops reading.
                @budget_out_at = mono
                @cancel_mutex.synchronize { start_hold(@running, public: false) }
              end
              raise QueryTimeoutError, TIMEOUT_MSG unless ready
            when nil then raise EOFError
            else
              @rbuf << chunk
              took(chunk.bytesize)
              # The held cancel of the timeout went out (8 MiB, 1 s or the
              # 30 s bound) and the answer goes on: the timeout ends the
              # statement now. Without this, a server that sends with no
              # gap never reached the wait above, and the statement ended
              # with the server's "Query was cancelled.", not the timeout.
              raise QueryTimeoutError, TIMEOUT_MSG if @budget_out_at && @cancel_out_run == @running
            end
          else
            # (9.10.1) Read what has arrived; mark a wait on the server, so
            # that cancel() knows whether to send at once or hold.
            # Read what has arrived, up to READ_AHEAD bytes, not only the
            # bytes this one message needs: a row is three small messages
            # (type, length, body), and one system call for each of them cost
            # more than the decode of the row. Every reader of this socket
            # takes its bytes from @rbuf, so the extra bytes are not lost.
            want = [want, READ_AHEAD].max
            case (chunk = @s.read_nonblock(want, exception: false))
            when :wait_readable then reader_wait(:read, nil)
            when :wait_writable then reader_wait(:write, nil)
            when nil then raise EOFError
            else
              @rbuf << chunk
              took(chunk.bytesize)
            end
          end
        rescue EOFError
          # (#252) ConnectionLostError: the link is lost, not a protocol error.
          raise ConnectionLostError, (@rbuf.bytesize == @rpos ? 'connection closed by server' : 'connection closed mid-message')
        end
      end
    end

    def take(n)
      b = @rbuf.byteslice(@rpos, n)
      @rpos += n
      b
    end

    def read_byte
      fill(1)
      take(1)
    end

    def read_n(n)
      return +''.b if n <= 0
      return take(n) if @rbuf && @rbuf.bytesize - @rpos >= n # buffered: no wait

      fill(n)
      take(n)
    end

    def read_i32 = read_n(4).unpack1('l>')
    def read_body = read_n(read_i32)

    # (#665) The text row path (a query with no FROM) must give the value the
    # table path gives for the same type. NPS sends BOOLEAN as t/f and
    # VARBINARY (OID 2568, and 2569 for a hex literal) as the text X'00FF'.
    # A VARBINARY text in another form raises: wrong bytes must never look
    # like data.
    def text_row_value(text, oid)
      case oid
      when 16 then { 't' => 'true', 'f' => 'false' }.fetch(text, text)
      when 2568, 2569
        m = /\A[Xx]'((?:\h\h)*)'\z/.match(text)
        raise Error, "VARBINARY text is not X'..': #{text[0, 40].inspect}" unless m

        [m[1]].pack('H*')
      else text
      end
    end

    # ---- Kerberos -------------------------------------------------------
    # ★ THE TWO LENGTH CONVENTIONS. In the sendauth exchange below, each
    # int32 length counts ONLY the bytes that follow it. Every other
    # message on this socket (#send_msg, and the GSS token framing in
    # #kerberos_gss) uses a length that INCLUDES its own four bytes.
    # Confusing the two corrupts every length in the sendauth exchange
    # and hangs the server waiting for bytes that never arrive — kept as
    # two separate tiny helpers rather than one "clever" shared one so
    # that mistake can't happen by accident.
    def write_lp(payload)
      @s.write([payload.bytesize].pack('N') + payload)
      @s.flush
    end

    def read_lp
      n = read_i32
      # Auth tokens are small; a hostile server must not drive a huge
      # allocation (or a negative length) from a wire word — the C, Rust
      # and Python ports cap at 1 MB for the same reason.
      raise Error, "auth token length #{n} out of range" if n.negative? || n > (1 << 20)
      n.zero? ? ''.b : read_n(n)
    end

    # AUTH_REQ_KRB5 (code 2) — the legacy krb5_sendauth exchange this
    # driver actually takes. Idiomatic port of smartwire.c's
    # krb_auth_sendauth, byte-for-byte identical on the wire; see that
    # function's comments for the full narrative. Everything
    # Kerberos-side that can fail happens before the first byte goes out,
    # so a failure here never leaves a half-written token on the wire.
    # (#298) One GSS step. It may call the KDC and it has no deadline of its
    # own, so its time is added up: connect_timeout errors can then name a
    # slow KDC as the cause (see wait_io).
    def kdc_step(ctx, token)
      t0 = mono
      ctx.step(token)
    ensure
      @kdc_secs = @kdc_secs.to_f + (mono - t0)
    end

    def kerberos_sendauth
      ctx = SmartWire::Kerberos::Context.new(@host)
      begin
        token, = kdc_step(ctx, ''.b)
        ap_req = SmartWire::Kerberos.strip_gss(token)

        # Two SEPARATE length-prefixed fields, not one blob, both
        # carrying their trailing NUL inside the counted length (19 and
        # 8) — exactly what MIT's krb5_sendauth() puts on the wire.
        write_lp("KRB5_SENDAUTH_V1.0\0".b)
        write_lp("netezza\0".b)

        # ★ ONE ACK BYTE, easy to miss: the server answers the two
        # strings with a single byte (0 = accepted) before it will even
        # look at the AP-REQ. Skip it and every later read is one byte
        # out of phase — a nonsense AP-REP length, then a hang.
        ack = read_byte.ord
        if ack != 0
          raise Error, format('Kerberos: server rejected the sendauth handshake (ack byte 0x%02x) ' \
                               '— the appliance may not have Kerberos enabled for this database/user', ack)
        end

        write_lp(ap_req)

        status = read_i32
        if status != 0
          raise Error, "Kerberos: appliance rejected the AP-REQ (status #{status}) — the ticket is for " \
                       "the wrong service principal, or the appliance's keytab does not match the KDC"
        end

        ap_rep = read_lp
        if ap_rep.empty? || ap_rep.getbyte(0) != 0x6f
          got = ap_rep.empty? ? '0 bytes' : format('%d bytes starting 0x%02x', ap_rep.bytesize, ap_rep.getbyte(0))
          raise Error, "Kerberos: expected a bare AP-REP (tag 0x6f), got #{got}"
        end

        # Complete mutual auth (#42). The AP-REP is the proof that the
        # server holds the service key. A rogue acceptor can send any blob
        # tagged 0x6f, so a failed verification is FATAL: it never becomes
        # a warning, and the context must report complete AND mutual.
        begin
          _, complete, flags = kdc_step(ctx, SmartWire::Kerberos.wrap_gss(ap_rep))
        rescue SmartWire::Kerberos::Error => e
          raise Error, "Kerberos: AP-REP mutual-auth verification failed, the server is not " \
                       "authenticated: #{e.message}"
        end
        unless complete && (flags.to_i & SmartWire::Kerberos::GSS_C_MUTUAL_FLAG) != 0
          raise Error, 'Kerberos: the server did not complete mutual authentication, ' \
                       'refusing to continue'
        end
      ensure
        ctx.close
      end
    end

    # AUTH_REQ_GSS (code 7) — PostgreSQL-style GSS-API exchange. Not the
    # path this driver takes today (CLIENT_TYPE_ODBC gets code 2 on
    # NPS 7.2) but implemented so a differently configured appliance
    # offering it still authenticates. Tokens travel in NORMAL message
    # framing (length includes itself); server reply tokens come back
    # [int32 len][token] with the length EXCLUDING itself, after an
    # 'R' + AUTH_REQ_GSS_CONTINUE header.
    def kerberos_gss
      ctx = SmartWire::Kerberos::Context.new(@host)
      begin
        token, complete, flags = kdc_step(ctx, ''.b)
        send_msg(token)
        loop do
          tag = read_byte
          raise SmartWire.tag_sqlstate(Error.new("GSS auth: authentication failed: #{read_error_body} (frame 'E')"), @last_error_text) if tag == 'E'
          raise Error, format("GSS auth: expected 'R' continuation, got 0x%02x", tag.ord) unless tag == 'R'

          code = read_i32
          if code == AUTH_REQ_OK
            # (#42) AUTH_OK is accepted only after the GSS context is
            # complete with the mutual flag; a bare AUTH_OK proves nothing.
            unless complete && (flags.to_i & SmartWire::Kerberos::GSS_C_MUTUAL_FLAG) != 0
              raise Error, 'GSS auth: the server sent AUTH_OK but the Kerberos context is not ' \
                           'complete with mutual authentication, refusing to continue'
            end
            return
          end
          raise Error, "GSS auth: unexpected auth code #{code} (expected 8 or 0)" unless code == AUTH_REQ_GSS_CONTINUE

          token_in = read_lp
          token_out, complete, flags = kdc_step(ctx, token_in)
          send_msg(token_out) if token_out
        end
      ensure
        ctx.close
      end
    end

    # A handshake/auth step that expects a specific frame and gets 'E'
    # instead is being handed the server's own explanation of why — read
    # the ErrorResponse body and return it, instead of reporting only the
    # frame letter. Live case: GSS auth against a user pinned to AUTH LOCAL
    # surfaced only "expected 'R' continuation, got 0x45", hiding the
    # appliance's own message and costing four rounds of guessing before
    # the real cause (visible in that discarded text) was found by hand.
    # Reused at every handshake/auth "unexpected frame" site below.
    #
    # (#238) NPS sends this 'E' in three forms, so the reader peeks first:
    # - raw text up to a NUL, with no length (live: "EIncorrect request
    #   type\0" after SSL_NEGOTIATE, and the wrong-password answer);
    # - marker 0x00000000 or 0xFFFFFFFF, int32 length, text (live: after
    #   AUTH_OK, a wrong database name);
    # - int32 length, text (the form the GSS path is tested with).
    # The old code read every 'E' as the last form. On raw text it read four
    # text bytes as a length and blocked for ever (security_level 4 hung).
    # An empty text still says what failed: never "failed: " with nothing.
    MAX_ERROR_TEXT = 1 << 20
    def read_error_body
      text = read_handshake_error
      text = text.force_encoding('UTF-8').scrub.split("\0").first.to_s.strip
      @last_error_text = text # (#817) the server text that error-rules.json reads
      return text unless text.empty?

      'the server gave no reason (check the database name, the user name and the password)'
    end

    def read_handshake_error
      # (#271) Peek ONE byte. A raw text starts with a printable byte; the
      # two framed forms start with 0x00 (marker or int32 length) or 0xFF
      # (marker). The old code read 4 bytes first, so a raw "Ex\0" on a
      # socket that stays open blocked for ever.
      begin
        fill(1)
      rescue ConnectionLostError
        return +''.b # EOF right after 'E': no reason
      end
      return read_raw_error_text unless [0, 0xFF].include?(@rbuf.getbyte(@rpos))

      len = read_i32
      len = read_i32 if [0, -1].include?(len) # that was the marker
      raise Error, "error message length #{len} out of range" if len.negative? || len > MAX_ERROR_TEXT

      read_n(len)
    end

    def read_raw_error_text
      text = +''.b
      while text.bytesize < MAX_ERROR_TEXT
        b = begin
          read_byte
        rescue ConnectTimeoutError
          raise # (#298) the deadline is the cause: never read it as "no NUL"
        rescue Error
          break # the server closed after the text without a NUL
        end
        break if b == "\0"

        text << b
      end
      text
    end

    def expect_n(step)
      r = read_byte
      return if r == 'N'
      raise SmartWire.tag_sqlstate(Error.new("#{step}: authentication failed: #{read_error_body} (frame 'E')"), @last_error_text) if r == 'E'
      raise Error, format('%s: expected N got 0x%02x', step, r.ord)
    end

    # After a server error: consume the stream up to ReadyForQuery so the
    # connection stays usable for the next statement.
    def drain_to_ready
      loop do
        r = next_message_type(nil)
        read_n(4)
        # (rule 16) After an 'E' the server can still send the log file 'e'
        # and the parser abort 'x'. They have their own layouts, not a length
        # and a body: a read of them as a message desyncs the stream and the
        # call hangs. Read them to their end, write nothing, go on to 'Z'.
        if r == 'x'
          read_n(4)
          next
        elsif r == 'e'
          skip_log_frame
          next
        end
        read_body # (#237) 'I' has a length and a body too (live framing)
        if r == 'Z'
          @busy = false
          void_hold # (9.10.1)
          return
        end
      end
    end

    # Read the rest of a log file frame 'e' (after its type and marker) and
    # drop it: the directory, the name, the log kind and the chunks.
    def skip_log_frame
      len = read_i32
      raise Error, "external table: bad log directory length #{len}" unless len.between?(0, MAX_EXT_NAME)

      read_n(len)
      read_ext_cname
      read_n(4)
      loop do
        n = read_i32
        break if n.zero?
        raise Error, "external table: bad log chunk length #{n}" unless n.between?(1, MAX_MESSAGE)

        read_n(n)
      end
    end

    def parse_command_tag(tag)
      parts = tag.split("\0").first.to_s.split
      @last_update_count =
        if parts[0] == 'INSERT' && parts[2] then parts[2].to_i
        elsif %w[UPDATE DELETE].include?(parts[0]) && parts[1] then parts[1].to_i
        else -1
        end
    end

    # Render a bound parameter as a SQL literal. The simple-query wire
    # message is the SQL text followed by a single trailing NUL (see
    # send_msg's "P" frame), so the appliance reads the query as a
    # NUL-terminated string. A parameter value containing "\0" would
    # truncate the rendered SQL at that byte -- silently dropping
    # everything after it, including the closing quote and any trailing
    # predicate an application relies on for authorization (e.g.
    # "... AND owner_id = '<param>' AND deleted = false"). That is a
    # NUL-truncation injection vector, not merely data corruption, so it
    # is refused rather than passed through.
    def literal(v)
      case v
      when nil then 'NULL'
      # (#487) Time#to_s and DateTime#to_s drop the fraction of a second, and
      # the server refuses the ISO "T" form of DateTime. Send the wall-clock
      # time with all six digits of microseconds. NPS TIMESTAMP has no zone,
      # so the offset is not sent (the server ignored it before too).
      when Time, DateTime
        # (#983) Year 0 and below are BC: NPS reads "0001-01-01 ... BC" for
        # Ruby year 0, and refuses a minus year.
        # (#1026) A DateTime (like a Date) holds Julian fields before 1582
        # (Date::ITALY), and NPS reads the fields as proleptic Gregorian:
        # the literal named another day. gregorian gives the fields of the
        # SAME day. A Time is always proleptic Gregorian.
        v = v.gregorian if v.is_a?(DateTime)
        "'#{SmartWire.bc_text(v.year, v.strftime('-%m-%d %H:%M:%S.%6N'))}'"
      when Date
        g = v.gregorian # (#1026) the Gregorian fields of the same day (see above)
        "'#{SmartWire.bc_text(g.year, g.strftime('-%m-%d'))}'" # (#983) also BC
      when Blob then "X'#{v.unpack1('H*')}'" # (#983) binary data as the hex literal
      when true then 'true'
      when false then 'false'
      when Integer then ' ' + v.to_s
      when Float
        # NaN and infinity have no SQL literal; to_s gives NaN / Infinity,
        # which the server reads as an identifier (#93).
        raise Error, "parameter value #{v} is not finite and has no SQL literal" unless v.finite?
        # #677: NPS reads a bare number as NUMERIC first. A float with 17
        # digits and a large or small exponent (1.2345678901234567e+38,
        # Float::MAX, Float::MIN) then fails with "make_const: numeric value
        # out of range". The cast sends the shortest round-trip text to the
        # float8 input, which reads it back bit for bit. JDBC does the same
        # (#268/#358). Float#to_s is the shortest text that round-trips.
        " CAST('#{v}' AS DOUBLE PRECISION)"
      when Numeric
        # Only a finite BigDecimal renders bare. Rational and Complex render
        # as expressions (1/3, 1+2i), so they are refused (#93).
        if defined?(BigDecimal) && v.is_a?(BigDecimal)
          raise Error, "parameter value #{v} is not finite and has no SQL literal" unless v.finite?
          ' ' + v.to_s('F')
        else
          raise Error, "parameter type #{v.class} has no SQL literal; convert it to Integer, Float or BigDecimal"
        end
      else
        s = v.to_s
        raise Error, "parameter value contains a NUL byte, which would truncate the query on the wire" if s.include?("\0")
        "'#{s.gsub("'", "''")}'"
      end
    end

    # ---- external tables ----------------------------------------------------
    # The appliance streams table data over THIS socket; the client
    # reads/writes the local file named in the SQL's DATAOBJECT clause.

    # ---- external-table path containment (GH #5) ---------------------------

    # Record a containment refusal without disturbing the wire.
    #
    # It cannot be raised where it happens: the external-table channel is
    # mid-conversation, and abandoning it leaves the connection one message out of
    # phase for every later statement (the same desync trap as surfacing a server
    # 'E' without draining to 'Z'). So the refusal is recorded, the protocol
    # carried to its normal end with the data discarded, and the statement failed
    # once the server is ready again.
    def ext_refuse(message)
      @ext_refused ||= message # keep the FIRST reason
      nil
    end

    # Resolve a server-supplied exttab path; nil when refused.
    #
    # Compares CANONICAL paths. A string-prefix test is worthless: it passes
    # '..', an absolute path, a symlink pointing out, and a sibling directory that
    # merely shares the prefix ('/allowedevil' vs '/allowed'). The path often does
    # not exist yet (an unload creates it), so the PARENT is resolved and the file
    # name re-attached.
    def checked_ext_path(candidate)
      return candidate if @local_data_dir.nil? || @local_data_dir.empty?

      root = begin
        SmartWire.real_plain(@local_data_dir)
      rescue SystemCallError => e
        return ext_refuse("external-table containment: local_data_dir " \
                          "#{@local_data_dir.inspect} cannot be resolved: #{e.message}")
      end
      # (B2) The server-sent path is checked only in its plain form.
      candidate = SmartWire.plain_path(candidate)
      # (#466) A relative name resolves against local_data_dir, not the
      # process working directory. All drivers use the same rule.
      candidate = File.join(root, candidate) unless candidate.start_with?(File::SEPARATOR) ||
                                                    File.absolute_path?(candidate)
      base = File.basename(candidate)
      if base.empty? || ['.', '..'].include?(base)
        return ext_refuse("external-table path refused: the server asked for " \
                          "#{candidate.inspect}, whose final component is not a file name")
      end
      parent = File.dirname(candidate)
      resolved = begin
        File.join(SmartWire.real_plain(parent), base)
      rescue SystemCallError => e
        return ext_refuse("external-table path refused: the server asked for " \
                          "#{candidate.inspect}, whose directory cannot be resolved: #{e.message}")
      end
      unless resolved == root || resolved.start_with?(root.chomp(File::SEPARATOR) + File::SEPARATOR)
        return ext_refuse(
          "external-table path refused: the server asked for #{candidate.inspect}, which " \
          "resolves to #{resolved.inspect}, outside the configured local_data_dir " \
          "#{root.inspect}. This is the GH #5 containment check; it fires when an appliance " \
          '(or something impersonating one) names a path outside the allowlist.'
        )
      end
      resolved
    end

    # (#51) Raised by open_ext_file when the OPENED file breaks the
    # local_data_dir rules. Internal: callers turn it into the refusal path.
    class ExtPathRefused < StandardError; end

    # (#656) The name exists already: an unload is refused, a log takes a fresh name.
    class ExtExists < ExtPathRefused; end

    # Open a path that checked_ext_path already approved. With local_data_dir
    # unset this is the plain open the driver always did. With it set:
    #   1. open the final component with O_NOFOLLOW, so a symlink there fails
    #      (ELOOP) instead of being followed;
    #   2. check the OPENED file, not the name: a FIFO is allowed, a regular
    #      file must have link count 1 (a hard link to a file outside the root
    #      has count 2 or more), anything else (device, socket) is refused;
    #   3. for a load, realpath of the opened name must still be inside the
    #      root (a rename between the check and the open).
    # The no-follow open flag, or 0 where the platform has none. Its own
    # method so a test can force the fallback.
    def ext_nofollow_flag
      File.const_defined?(:NOFOLLOW) ? File::NOFOLLOW : 0
    end

    # (#98) The path of an OPEN file from the kernel: Linux /proc/self/fd/N,
    # macOS fcntl F_GETPATH. nil when the platform has neither. Its own
    # method so a test can force the fallback.
    def ext_fd_real_path(f)
      begin
        return File.readlink("/proc/self/fd/#{f.fileno}")
      rescue SystemCallError, NotImplementedError
        nil
      end
      return nil unless RUBY_PLATFORM.include?('darwin')

      buf = "\0" * 1024
      begin
        f.fcntl(50, buf) # F_GETPATH
      rescue SystemCallError, NotImplementedError, ArgumentError
        return nil
      end
      buf.split("\0", 2).first
    end

    # (#98) On Linux, open path by a walk from the canonical root: each
    # directory through /proc/self/fd/<dir>/<component> with
    # O_NOFOLLOW, then the leaf the same way. A parent swapped for a symlink
    # fails with ELOOP or ENOTDIR before anything is created outside the
    # root. Returns nil where /proc is absent or the path is not below the
    # root (the caller then uses the plain open plus the fd-path check).
    def ext_walk_open(path, flags)
      return nil unless File.directory?('/proc/self/fd') && File.const_defined?(:NOFOLLOW)

      root = SmartWire.real_plain(@local_data_dir)
      prefix = root.chomp(File::SEPARATOR) + File::SEPARATOR
      return nil unless path.start_with?(prefix)

      comps = path[prefix.length..].split(File::SEPARATOR).reject(&:empty?)
      return nil if comps.empty? || comps.any? { |c| ['.', '..'].include?(c) }

      # Ruby has no File::DIRECTORY: O_NOFOLLOW refuses a symlink component
      # (ELOOP) and the stat refuses anything that is not a directory.
      dir = File.open(root, File::RDONLY | File::NOFOLLOW)
      begin
        comps[0..-2].each do |c|
          nxt = File.open("/proc/self/fd/#{dir.fileno}/#{c}", File::RDONLY | File::NOFOLLOW)
          dir.close
          dir = nxt
          raise Errno::ENOTDIR, c unless dir.stat.directory?
        end
        File.open("/proc/self/fd/#{dir.fileno}/#{comps[-1]}", flags | File::NOFOLLOW, 0o666)
      ensure
        dir.close
      end
    end

    # (#122) True when the real directory of path is not the real root. An
    # unresolvable directory counts as below, so the caller refuses.
    def ext_below_subdir?(path)
      SmartWire.real_plain(File.dirname(path)) != SmartWire.real_plain(@local_data_dir)
    rescue SystemCallError
      true
    end

    # (#656, owner decision) The server names an unload or log path. Refuse a
    # file that exists already: a silent replace could destroy any client file.
    # The message names the path and the option that allows the replace.
    def ext_exists_refusal(path)
      ExtExists.new("external-table write refused: the file #{path.inspect} exists already. " \
                         'The driver does not replace a file unless you set the unload_overwrite ' \
                         'option (connect(unload_overwrite: true) or client.unload_overwrite = true) (#656)')
    end

    # (#656) Create a write target with no local_data_dir. O_EXCL makes the
    # existence check and the create one atomic step, so no partial file
    # appears and an existing file keeps its data. A FIFO holds no data to
    # lose and stays allowed. replace = true restores the #466 truncate.
    # (#656) A FIFO with no reader would block the open for ever. Every write
    # open carries NONBLOCK: ENXIO then means "no reader", and the unload is
    # refused (the statement drains to 'Z'). NONBLOCK is cleared after the
    # open, so the writes block as normal.
    def ext_no_reader(path)
      ExtPathRefused.new("external-table write refused: the FIFO #{path.inspect} has no reader, " \
                         'so the unload cannot start. Start the reader first (#656)')
    end

    # (#656) NONBLOCK only where the platform can also clear it again.
    # (B2) Ruby on Windows defines File::NONBLOCK but has no Fcntl::F_GETFL
    # and no F_SETFL: the clear raised NameError, and every unload and every
    # log write failed on Windows. Windows has no FIFO, so the open needs no
    # NONBLOCK there: without both fcntl commands the flag is 0.
    EXT_NONBLOCK = if File.const_defined?(:NONBLOCK) && Fcntl.const_defined?(:F_GETFL) && Fcntl.const_defined?(:F_SETFL)
                     File::NONBLOCK
                   else
                     0
                   end

    def ext_clear_nonblock(f)
      # No NONBLOCK in the open (Windows): nothing to clear.
      return f if EXT_NONBLOCK.zero?

      f.fcntl(Fcntl::F_SETFL, f.fcntl(Fcntl::F_GETFL) & ~EXT_NONBLOCK)
      f
    end

    def ext_open_new(path, replace, log)
      # (#656, coordinator decision) Never follow a symlink, also with
      # unload_overwrite on: a replace may only hit a regular file. The file
      # is emptied after the stat, not by File::TRUNC in the open.
      nofollow = ext_nofollow_flag
      if nofollow.zero? && File.symlink?(path)
        raise ExtPathRefused, "external-table write refused: #{path.inspect} is a symbolic link; " \
                              'the driver never writes through a link, also with unload_overwrite (#656)'
      end
      f = begin
        ext_clear_nonblock(File.open(path, File::WRONLY | File::CREAT | EXT_NONBLOCK | nofollow |
                                         (replace ? 0 : File::EXCL), 0o666))
      rescue Errno::ENXIO
        raise ext_no_reader(path)
      rescue Errno::ELOOP
        raise ExtPathRefused, "external-table write refused: #{path.inspect} is a symbolic link; " \
                              'the driver never writes through a link, also with unload_overwrite (#656)'
      rescue Errno::EEXIST
        st = begin
          File.lstat(path)
        rescue SystemCallError
          nil
        end
        # (#656) A log never goes into an existing FIFO: the name counts as taken.
        raise ext_exists_refusal(path) unless st&.pipe? && !log

        # The name can change after the lstat: the OPENED file must be a FIFO.
        fifo = begin
          ext_clear_nonblock(File.open(path, File::WRONLY | EXT_NONBLOCK | nofollow))
        rescue Errno::ENXIO
          raise ext_no_reader(path)
        end
        unless fifo.stat.pipe?
          fifo.close
          raise ext_exists_refusal(path)
        end
        return fifo
      end
      st = f.stat
      return f if st.pipe?

      unless st.file?
        f.close
        raise ExtPathRefused, "external-table write refused: #{path.inspect} is not a regular file or a FIFO (#656)"
      end
      f.truncate(0) if replace
      f
    end

    # (B2) True when the stat of an open handle and the lstat of a name are
    # one file. On Linux and macOS dev and ino must both be equal. Ruby on
    # Windows gives dev 0 for an open handle (File#stat) and the drive
    # number for a name (File.lstat), with the same ino (the file index):
    # the dev compare refused every local_data_dir file on Windows. There a
    # handle dev of 0 is not compared; the ino must still be equal.
    def ext_same_file?(handle_st, name_st)
      return false unless handle_st.ino == name_st.ino
      return true if handle_st.dev == name_st.dev

      # (review of PR #1121) An inode of 0 proves nothing on Windows: Ruby
      # gives 0 when it cannot read the file index. Then the dev is not
      # skipped, and dev 0 against a drive number is two files.
      Gem.win_platform? && handle_st.dev.zero? && !handle_st.ino.zero?
    end

    # (B2) The opened handle (st) is the file of the name before the open
    # (pre, nil when no lstat was taken) and after it (post). pre and post
    # both come from lstat of the name, so their dev must be equal on every
    # platform: the Windows dev rule of ext_same_file? is only for a handle.
    def ext_unchanged?(st, post, pre)
      return false if post.symlink? || !ext_same_file?(st, post)
      return true if pre.nil?

      ext_same_file?(st, pre) && pre.dev == post.dev
    end

    def open_ext_file(path, write, inside_root_check, replace: false, log: false)
      if @local_data_dir.nil? || @local_data_dir.empty?
        unless write
          f = File.open(path, File::RDONLY)
          f.binmode
          return f
        end
        # (#656) A log file never follows a symlink: the server names it too.
        f = ext_open_new(path, replace, log)
        f.binmode
        return f
      end

      nofollow = ext_nofollow_flag
      # No no-follow open flag on this platform: never open blindly. lstat the
      # final component and refuse a symlink; after the open, the opened handle
      # must be the same file (dev + ino) as the name (checked below).
      pre = nil
      if nofollow.zero?
        pre = begin
          File.lstat(path)
        rescue Errno::ENOENT
          nil
        end
        if pre&.symlink?
          raise ExtPathRefused, "external-table path refused: #{path.inspect} is a symbolic link " \
                                'and local_data_dir forbids following links'
        end
      end
      # (#656) O_EXCL unless the caller allows a replace; O_EXCL also refuses
      # a symlink in the final component.
      flags = write ? (File::WRONLY | File::CREAT | EXT_NONBLOCK | (replace ? 0 : File::EXCL)) : File::RDONLY
      f = begin
        walked = begin
          ext_walk_open(path, flags | nofollow)
        rescue Errno::EEXIST
          st = begin
            File.lstat(path)
          rescue SystemCallError
            nil
          end
          raise ext_exists_refusal(path) unless st&.pipe? && !log # #656: a FIFO is taken for a log

          flags = File::WRONLY | EXT_NONBLOCK # a FIFO that exists: open it, the checks below still run
          w = ext_walk_open(path, flags | nofollow)
          # The name can change after the lstat: the OPENED file must be a FIFO.
          if w && !w.stat.pipe?
            w.close
            raise ext_exists_refusal(path)
          end
          w
        end
        # (#122) No walk (no /proc/self/fd, as on macOS): a write below a
        # subdirectory would be a name-based O_CREAT that follows a swapped
        # directory and creates the file outside the root. Refuse it; a file
        # directly in the root stays allowed.
        if walked.nil? && write && ext_below_subdir?(path)
          raise ExtPathRefused, "external-table path refused: #{path.inspect} is below a subdirectory " \
                                'of local_data_dir, and this platform has no safe descriptor walk for a ' \
                                'write there; write the file directly in local_data_dir'
        end
        walked || begin
          File.open(path, flags | nofollow, 0o666)
        rescue Errno::EEXIST
          st = begin
            File.lstat(path)
          rescue SystemCallError
            nil
          end
          raise ext_exists_refusal(path) unless st&.pipe? && !log # #656: a FIFO is taken for a log

          fifo = File.open(path, File::WRONLY | EXT_NONBLOCK | nofollow, 0o666)
          unless fifo.stat.pipe?
            fifo.close
            raise ext_exists_refusal(path)
          end
          fifo
        end
      rescue Errno::ENXIO
        raise ext_no_reader(path)
      rescue Errno::ELOOP, Errno::ENOTDIR
        raise ExtPathRefused, "external-table path refused: #{path.inspect} is a symbolic link " \
                              'and local_data_dir forbids following links'
      end
      ext_clear_nonblock(f) if write
      begin
        st = f.stat
        if nofollow.zero?
          post = File.lstat(path)
          unless ext_unchanged?(st, post, pre)
            raise ExtPathRefused, "external-table path refused: #{path.inspect} changed " \
                                  'between the check and the open (symbolic link or swapped file)'
          end
        end
        unless st.pipe? || (st.file? && st.nlink == 1)
          raise ExtPathRefused,
                "external-table path refused: #{path.inspect} is not a FIFO or a regular " \
                "file with link count 1 (hard link or special file, link count #{st.nlink}); " \
                'local_data_dir forbids it'
        end
        # (#98) The kernel path of the OPENED descriptor must be inside the
        # root, for a write as well as a load: a parent directory swapped for
        # a symlink after checked_ext_path shows here. Where the platform
        # gives no descriptor path, the name is resolved again (racy).
        root = SmartWire.real_plain(@local_data_dir)
        real = ext_fd_real_path(f) || (inside_root_check || write ? SmartWire.real_plain(path) : nil)
        real = SmartWire.plain_path(real) if real
        if real && !real.start_with?(root.chomp(File::SEPARATOR) + File::SEPARATOR)
          raise ExtPathRefused, "external-table path refused: #{path.inspect}: the opened file is " \
                                "#{real.inspect}, outside the configured local_data_dir #{root.inspect}"
        end
      rescue ExtPathRefused
        f.close
        raise
      rescue SystemCallError => e
        f.close
        raise ExtPathRefused, "external-table path refused: #{path.inspect}: #{e.message}"
      end
      # (#466) Truncate only after the checks: a refused file keeps its data.
      f.truncate(0) if write && f.stat.file?
      f.binmode
      f
    end

    # Unload/log open: a violation goes to the null device, as a containment
    # refusal does; the statement fails at ReadyForQuery.
    def open_ext_write(target, log: false)
      return File.open(File::NULL, 'ab') if target.nil?

      # (#656) Only an unload may replace a file, and only with unload_overwrite.
      begin
        replace = !log && @unload_overwrite == true
        f = open_ext_file(target, true, false, replace: replace, log: log)
        ext_unl_record(f, target) if !log && !replace
        f
      rescue ExtExists
        raise unless !log && @unload_timestamp == true && @unload_overwrite != true

        open_unload_timestamped(target)
      end
    rescue ExtPathRefused => e
      ext_refuse(e.message)
      File.open(File::NULL, 'ab')
    end

    # (#656, owner decision) The unload name is taken and unload_timestamp is
    # on: write NAME.YYYYMMDD-HHMMSS (local time), then .2, .3, ... Each try is
    # exclusive with no symlink follow (the same open as the first try). A
    # WARNING names the new file.
    def open_unload_timestamped(target)
      stamp = Time.now.strftime('%Y%m%d-%H%M%S')
      (1..1000).each do |n|
        cand = n == 1 ? "#{target}.#{stamp}" : "#{target}.#{stamp}.#{n}"
        begin
          # target passed checked_ext_path; a suffix keeps the same directory.
          f = open_ext_file(cand, true, false, replace: false)
          ext_unl_record(f, cand)
          warn "WARNING: smartwire: the unload file #{target.inspect} exists already; " \
               "the unload went to #{cand.inspect} (unload_timestamp, #656)"
          return f
        rescue ExtExists
          next
        end
      end
      raise ExtPathRefused, "external-table write refused: no free timestamped name after #{target.inspect} (#656)"
    end

    def ext_unload_init
      read_n(10)
      read_n(16)
      # path may arrive NUL-terminated with the NUL counted — strip it
      path = read_n(read_i32).split("\0").first.to_s.strip
      # Refused: keep speaking the protocol -- ack and stream as usual -- but send
      # the bytes to the null device so nothing lands outside the allowlist and no
      # temp litter is left. The statement fails at 'Z'.
      target = if @ext_expected_load
                 # (B2) A load from the driver's own temporary file writes no
                 # client file. A server that asks for an unload in that
                 # statement gets nothing written, and the load fails at 'Z'.
                 ext_refuse("external-table unload refused: the server asked to write #{path.inspect} during a " \
                            "load from the driver's own temporary file; that statement writes no client file")
               else
                 checked_ext_path(path)
               end
      f = open_ext_write(target)
      @s.write("\0\0\0\0") # ack: file open, start sending
      @s.flush
      f
    end

    def ext_unload_data(f)
      read_n(4) # leading pad, per reference implementation
      loop do
        case read_i32
        when EXTAB_SOCK_DATA then f.write(read_n(read_i32))
        when EXTAB_SOCK_DONE then break
        when EXTAB_SOCK_ERROR
          emsg = read_n(read_n(2).unpack1('n'))
          eobj = read_n(read_n(2).unpack1('n'))
          raise Error, "external table unload failed: #{emsg} (#{eobj})"
        else break # unknown status ends the stream (reference behaviour)
        end
      end
    ensure
      f.close
    end

    # (#115) Server-sent NUL-terminated external-table name, capped like the
    # Rust, C and JDBC drivers (#95). Past the cap the message is malformed:
    # close the connection, because the stream position is lost.
    MAX_EXT_NAME = 65_536
    def read_ext_cname
      name = +''
      while (b = read_byte) != "\0"
        name << b
        next if name.bytesize < MAX_EXT_NAME
        close
        raise Error, "malformed server message: external table file name longer than #{MAX_EXT_NAME} bytes; the connection is closed"
      end
      name
    end

    def ext_load_file
      read_n(4) # fixed pad
      name = read_ext_cname
      read_n(4) # host version
      @s.write([1].pack('N')) # client version = 1
      @s.flush
      read_n(4) # format (unused)
      block_size = read_i32
      # (#44) The server picks the block size. 0 or a negative value never
      # reaches EOF (a zero-length read looks like "short block" never), and a
      # huge one drives a huge read. Same range as the C driver: 1..16 MiB.
      # The version exchange is done, so answer with EXTAB_SOCK_ERROR.
      unless block_size.between?(1, EXT_MAX_BLOCK_SIZE)
        return ext_load_failed(name, Error.new("invalid block size #{block_size} from the server " \
                                               "(must be 1..#{EXT_MAX_BLOCK_SIZE})"))
      end
      if (expected = @ext_expected_load) && ext_real_path(name) != expected
        # (B2, CATALOG-AND-LOAD.md section 7) The load helper wrote exactly
        # one file for this statement. Any other file that the server names
        # is refused, also with no local_data_dir: a server must not read
        # other client files through the helper.
        return ext_load_failed(name, Error.new("external-table path refused: the load helper sent the file " \
                                               "#{expected.inspect}, and the server asked for #{name.inspect}"))
      end
      load_from = checked_ext_path(name)
      if load_from.nil?
        # A refusal is answered with EXTAB_SOCK_ERROR and a fixed message, never
        # DONE (DONE reads as an empty file) and never the detail (the resolved
        # path, the root or errno text would let a server probe the client's
        # file system). The detail stays in the local error.
        detail = @ext_refused
        @ext_refused = nil
        return ext_load_failed(name, Error.new(detail))
      end
      # A file that cannot be opened or read (#29) is answered with
      # EXTAB_SOCK_ERROR, never DONE (DONE reads as an empty file). The server
      # then ends the statement (#292) and the connection stays open.
      # Socket errors are NOT file errors: only the file calls are rescued.
      f = begin
        open_ext_file(load_from, false, true)
      rescue SystemCallError, IOError => e # ExtPathRefused is a StandardError
        return ext_load_failed(name, e)
      rescue ExtPathRefused => e
        return ext_load_failed(name, e)
      end
      begin
        loop do
          data = begin
            f.read(block_size) || ''
          rescue SystemCallError, IOError => e
            return ext_load_failed(name, e)
          end
          unless data.empty?
            @s.write([EXTAB_SOCK_DATA, data.bytesize].pack('N N') + data)
          end
          break if data.bytesize < block_size # short block = EOF
        end
      ensure
        f.close
      end
      @s.write([EXTAB_SOCK_DONE].pack('N'))
      @s.flush
      # (B2) The load helper checks that the server read its whole file.
      @ext_expected_served = true if expected
    end

    # (B2) The canonical path of a file that the server names, or nil when it
    # cannot be resolved (a missing file is never the expected file).
    def ext_real_path(name)
      SmartWire.real_plain(name)
    rescue SystemCallError, ArgumentError
      nil
    end

    # (B2) Before the INSERT of the bulk load (SmartWire::Load): during that
    # statement the server may read only the file path, and write its log
    # files only into the directory of the file (the LOGDIR of the
    # statement). Every other request fails the statement at 'Z'.
    # ext_expect_end ends it and returns true when the server read the
    # file to its end.
    def ext_expect(path)
      real = SmartWire.real_plain(path)
      @ext_expected_load = real
      @ext_expected_dir = File.dirname(real)
      @ext_expected_served = false
      nil
    end

    def ext_expect_end
      served = @ext_expected_served == true
      @ext_expected_load = @ext_expected_dir = nil
      @ext_expected_served = false
      served
    end

    # (B2) True when the file path is directly in the work directory of
    # ext_expect, after its directory part is resolved.
    def ext_in_expected_dir?(path)
      base = File.basename(path)
      return false if base.empty? || ['.', '..'].include?(base)

      SmartWire.real_plain(File.dirname(path)) == @ext_expected_dir
    rescue SystemCallError, ArgumentError
      false
    end

    # (#29, #292) The client file cannot be opened or read. Send the 12-byte
    # EXTAB_SOCK_ERROR frame (see EXT_LOAD_ERROR_FRAME) and return. Never send
    # DONE: that reads as an empty file. The local reason is kept in
    # @ext_refused and is raised when the statement ends, with the server text.
    # run_query reads the rest of the answer with the normal framing ('x', the
    # log exchange 'e', 'E', 'Z'), so the connection stays in step and open.
    # A close here would come while the server still runs the statement, and
    # that restarts NPS 7.2 (#188). The guard ends a server that never answers.
    def ext_load_failed(name, cause)
      @ext_refused = "external table load failed: #{cause.message} (file '#{name}')"
      @ext_load_failed = true
      @s.write(EXT_LOAD_ERROR_FRAME)
      @s.flush
      start_load_guard
      nil
    end

    # (#292) After the frame the server must end the statement itself. When
    # it does not, escalate as the drain of #188 does: a CancelRequest at half
    # of the drain deadline, another at the full deadline, and only then the
    # close. Every step is for statement `seq` only: when the statement
    # ended, the late thread sends nothing and closes nothing (#265).
    def start_load_guard
      stop_load_guard
      seq = @running
      return if seq.nil? || seq.zero?

      secs = self.class.drain_seconds
      @load_guard = Thread.new do
        sleep secs / 2.0
        cancel_statement(seq)
        sleep secs / 2.0
        cancel_statement(seq)
        @cancel_mutex.synchronize do
          # No yield between this check and the close.
          if @running == seq && @s
            @load_expired = secs
            warn 'smartwire: WARNING - the server did not end the failed external-table load ' \
                 "within #{secs} s after two cancels; closing the connection"
            (@s.respond_to?(:io) ? @s.io : @s).close rescue nil
          end
        end
      end
    end

    def stop_load_guard
      g = @load_guard
      @load_guard = nil
      g&.kill unless g.nil? || g == Thread.current
    end

    # A cancel for statement seq only. (9.10.1) It follows the rules of
    # cancel(): one send at a time, held while the reader takes bytes, and
    # the statement reads a late answer to it. Before, this send went out
    # with no check, also when the answer had just completed.
    def cancel_statement(seq)
      cancel_run(seq) if @backend_pid && @backend_key && @peer
    end

    # (#656, owner decision) A server-named log file opens exclusively and
    # never follows a symlink. When the name exists, the log goes to the
    # first free name (T.nzlog.2, T.nzlog.3, ...) and a WARNING names it:
    # never append, never replace, never discard.
    def open_log_fresh(target)
      return open_ext_write(target, log: true) if target.nil?

      (1..1000).each do |n|
        cand = n == 1 ? target : "#{target}.#{n}"
        begin
          f = open_ext_file(cand, true, false, replace: false, log: true)
          warn "WARNING: smartwire: the log file #{target.inspect} exists already; the log went to #{cand.inspect} (#656)" if n > 1
          return f
        rescue ExtExists
          next
        rescue ExtPathRefused => e
          ext_refuse(e.message)
          return File.open(File::NULL, 'ab')
        end
      end
      ext_refuse("external-table write refused: no free log file name after #{target.inspect}.1000 (#656)")
      File.open(File::NULL, 'ab')
    end

    def ext_receive_log_file
      dir = read_n(read_i32).split("\0").first.to_s.strip # NUL counted in len
      name = read_ext_cname
      suffix = { 1 => '.nzlog', 2 => '.nzbad', 3 => '.nzstats' }.fetch(read_i32, '.log')
      # A refusal must NOT return early: the log stream is already in flight and
      # abandoning it mid-message desyncs the connection. Drain to the terminator
      # either way and write nothing.
      log_path = File.join(dir, name + suffix)
      if @ext_expected_dir
        # (B2) During a load from the driver's own temporary file, the server
        # writes its log files only into the private work directory of that
        # file (the LOGDIR of the statement). Another path is refused: the
        # stream goes to the null device and the load fails at 'Z', so its
        # transaction rolls back.
        if ext_in_expected_dir?(log_path)
          log_path = File.join(@ext_expected_dir, File.basename(log_path))
          f = ext_open_work_log(log_path)
        else
          ext_refuse("external table: the server asked to write the log file #{log_path.inspect} outside the " \
                     "work directory #{@ext_expected_dir.inspect} of the load; the driver refuses it")
          f = File.open(File::NULL, 'ab')
        end
      else
        # (#519) The server sends the log AFTER the load has committed. Its
        # log directory (/tmp by default) lies outside local_data_dir, and a
        # containment refusal here failed a load whose rows were stored: a
        # retry loaded them twice. Write the same base name inside
        # local_data_dir. A log file is a courtesy: when it cannot be written,
        # skip it with a WARNING and never fail the load. (Go #333.)
        if @local_data_dir && !@local_data_dir.empty?
          log_path = File.join(@local_data_dir, File.basename(log_path))
        end
        f = ext_open_log(log_path)
      end
      begin
        loop do
          n = read_i32
          break if n.zero? # zero length = end of file stream
          data = read_n(n)
          begin
            f.write(data)
          rescue SystemCallError, IOError => e
            # (#513, B2) A log that cannot be written (disk full, directory
            # gone) is never an error and never stops the read before 'Z':
            # the rest of the log goes to the null device.
            warn "WARNING: smartwire: the server's log file #{log_path.inspect} was not written to its end: " \
                 "#{e.message}; the rest of the log is dropped"
            close_log_quietly(f)
            f = File.open(File::NULL, 'ab')
          end
        end
      ensure
        close_log_quietly(f)
      end
    end

    # The open of a server log file that is allowed. A failure to open it is
    # a WARNING, never a load failure (#519): the log goes to the null
    # device.
    def ext_open_log(log_path)
      prev = @ext_refused
      begin
        f = open_log_fresh(checked_ext_path(log_path))
      rescue SystemCallError, IOError => e
        @ext_refused ||= e.message
        f = File.open(File::NULL, 'ab')
      end
      if @ext_refused != prev
        warn "WARNING: smartwire: the server's log file #{log_path.inspect} was not written: #{@ext_refused}"
        @ext_refused = prev
      end
      f
    end

    # (B2, LOCAL_DATA_DIR LOGS OFF LINUX) A log file of the load goes into
    # the private work directory that the load helper just made (mode 0700).
    # The open is relative to that directory and needs no descriptor walk of
    # local_data_dir, so it works on Windows and macOS too: a new file
    # (CREATE + EXCL, mode 0600), no link follow; a taken name gets .2, .3.
    # A failure is a WARNING and the log goes to the null device (#513).
    def ext_open_work_log(log_path)
      flags = File::WRONLY | File::CREAT | File::EXCL | File::BINARY |
              (File.const_defined?(:NOFOLLOW) ? File::NOFOLLOW : 0)
      (1..1000).each do |n|
        cand = n == 1 ? log_path : "#{log_path}.#{n}"
        return File.open(cand, flags, 0o600)
      rescue Errno::EEXIST
        next
      end
      raise Errno::EEXIST, "no free log file name after #{log_path}"
    rescue SystemCallError, IOError => e
      warn "WARNING: smartwire: the server's log file #{log_path.inspect} was not written: #{e.message}"
      File.open(File::NULL, 'ab')
    end

    def close_log_quietly(f)
      f&.close
    rescue SystemCallError, IOError => e
      warn "WARNING: smartwire: the server's log file was not closed cleanly: #{e.message}"
    end
  end

  # ---- dbos tuple decoding ---------------------------------------------------
  # DBOS is the appliance's storage/execution engine. Its tuples are
  # LITTLE-endian (unlike the big-endian envelope): fixed-size fields at byte
  # offsets from record start; variable-size fields appended after
  # fixed_fields_size, each prefixed with a little-endian u16 that INCLUDES
  # its own two bytes, padded to even length. Null bitmap at record offset 2,
  # bit k = PHYSICAL field k, LSB-first per byte. CHAR/VARCHAR carry the
  # STORED encoding regardless of session nz_encoding: the connect option
  # char_varchar_encoding (#950, default LATIN9) decodes them. N-types are
  # UTF-8. JSON, JSONB and JSONPATH are UTF-8 or LATIN9 (#1063, json_encoding).
  class DbosDesc

    def self.parse(body)
      d = allocate
      w = body[0, 36].unpack('l>9')
      d.instance_variable_set(:@nulls_allowed, w[1])
      d.instance_variable_set(:@fixed_fields_size, w[6])
      num = w[8]
      d.instance_variable_set(:@num_fields, num)
      type = []; size = []; offset = []; phys = []; fixed = []
      pos = 36
      num.times do
        f = body[pos, 36].unpack('l>9')
        pos += 36
        # A Netezza row holds at most 64 KiB; the size drives CHAR padding (#56).
        raise Error, "malformed row descriptor: field size #{f[1]} out of range" unless (0..65536).cover?(f[1])
        type << f[0]; size << f[1]; offset << f[3]; phys << f[4]; fixed << (f[7] != 0)
      end
      # trailing DateStyle/EuroDates/DBcharset/EnableTime24 — skipped
      d.instance_variable_set(:@type, type)
      d.instance_variable_set(:@size, size)
      d.instance_variable_set(:@offset, offset)
      d.instance_variable_set(:@phys, phys)
      d.instance_variable_set(:@fixed, fixed)
      d
    end

    # vpos is an optional Array that holds the start of each varying field
    # already found in this record (vpos[k] is the start of varying field k).
    # decode_tuple passes one per record, so that a table with many varying
    # columns walks the record once, not once for each column.
    def field_pos(rec, i, vpos = nil)
      return @offset[i] if @fixed[i]
      idx = @offset[i] # offset holds the varying INDEX here
      # #72: bound the server-chosen index and make each step move forward
      # inside the record, as Perl _dbos_field_pos does (#59).
      raise Error, "malformed row: varying index #{idx} out of range" if idx < 0 || idx > @num_fields
      vpos ||= []
      vpos << @fixed_fields_size if vpos.empty?
      while vpos.size <= idx
        p = vpos.last
        raise Error, "malformed row: varying field at #{p} past record end #{rec.bytesize}" if p < 0 || p + 2 > rec.bytesize
        len = rec[p, 2].unpack1('v')
        raise Error, "malformed row: varying field length #{len} at #{p}" if len < 2
        vpos << p + (len.even? ? len : len + 1) # records pad to even
      end
      vpos[idx]
    end

    C = SmartWire::Client # bring the NZ_* type constants into scope

    # (#950) enc is the CharVarcharEncoding of the connection (nil: LATIN9).
    # names is the Array of Column of the row set, for the error text.
    # (#1063) json is the json_encoding of the connection (nil: :auto).
    def decode_tuple(body, cols, enc = nil, names = nil, json = nil)
      enc ||= CHAR_VARCHAR_ENCODINGS['latin9']
      rec_len = body[0, 4].unpack1('l>')
      rec = body[4, rec_len]
      row = Array.new(cols)
      vpos = []
      [cols, @num_fields].min.times do |i|
        ph = @phys[i]
        if @nulls_allowed != 0 && ((rec.getbyte(2 + ph / 8) >> (ph % 8)) & 1) == 1
          next # stays nil = SQL NULL
        end
        pos = field_pos(rec, i, vpos)
        flen = @size[i]
        row[i] =
          case @type[i]
          when C::SW_INT1 then rec[pos, 1].unpack1('c').to_s
          when C::SW_INT2 then rec[pos, 2].unpack1('s<').to_s
          when C::SW_INT then rec[pos, 4].unpack1('l<').to_s
          when C::SW_INT8 then rec[pos, 8].unpack1('q<').to_s
          when C::SW_DOUBLE then trim_float(rec[pos, 8].unpack1('E'))
          when C::SW_FLOAT then fmt_real(rec[pos, 4].unpack1('e'))
          when C::SW_BOOL then rec.getbyte(pos).zero? ? 'false' : 'true'
          when C::SW_CHAR then char_text(rec[pos, flen], enc, i, names)
          when C::SW_VARCHAR, C::SW_VARFIXEDCHAR
            len = rec[pos, 2].unpack1('v') - 2 # length includes itself
            s = char_text(rec[pos + 2, len], enc, i, names)
            s = s.ljust(flen) if @type[i] == C::SW_VARFIXEDCHAR
            s
          when C::SW_JSON, C::SW_JSONB, C::SW_JSONPATH
            # (#1063, 9.11) UTF-8, else LATIN9: NPS keeps the bytes of the
            # stored value and has no fixed encoding for these types.
            len = rec[pos, 2].unpack1('v') - 2
            SmartWire.json_text(rec[pos + 2, len], json, i, names)
          when C::SW_NCHAR, C::SW_NVARCHAR
            len = rec[pos, 2].unpack1('v') - 2
            # (#1000) NPS stores these types as UTF-8. Invalid bytes raise
            # CharDecodeError: a String with bad bytes would fail later, far
            # from the column that holds them, or reach the caller's data.
            s = SmartWire.utf8_text(rec[pos + 2, len], i, names, 'an NCHAR or NVARCHAR', copy: false)
            # (#486) The dbos size of NCHAR(n) is n, the character count
            # (live 7.2 and 11.2), not a byte count: pad to n characters.
            s = s.ljust(flen) if @type[i] == C::SW_NCHAR
            s
          when C::SW_BINARY, C::SW_VARBINARY, C::SW_GEOMETRY
            len = rec[pos, 2].unpack1('v') - 2
            rec[pos + 2, len] # raw bytes, unmodified
          when C::SW_DATE # int32 days since 2000-01-01
            day_text(rec[pos, 4].unpack1('l<'))
          when C::SW_TIME then fmt_time(rec[pos, 8].unpack1('q<'))
          when C::SW_TIMESTAMP # int64 µs since 2000-01-01
            us = rec[pos, 8].unpack1('q<')
            days, rem = us.divmod(86_400_000_000) # Ruby divmod floors: rem >= 0
            day_text(days, fmt_time(rem))
          when C::SW_INTERVAL # int64 µs + int32 months
            fmt_interval(rec[pos, 8].unpack1('q<'), rec[pos + 8, 4].unpack1('l<'))
          when C::SW_TIMETZ # int64 µs + int32 zone seconds (west positive)
            us = rec[pos, 8].unpack1('q<')
            zone = rec[pos + 8, 4].unpack1('l<')
            zh, zm = zone.abs / 3600, zone.abs % 3600 / 60
            fmt_time(us) + (zone <= 0 ? '+' : '-') + format('%02d', zh) +
              (zm.zero? ? '' : format(':%02d', zm))
          when C::SW_NUMERIC
            # size packs precision/scale; value is 1/2/4 little-endian 32-bit
            # words, MOST significant word first, two's complement. Ruby
            # integers are arbitrary precision, so assemble directly.
            prec = (@size[i] >> 8) & 0x7F
            scale = @size[i] & 0xFF
            if prec <= 9 # one word: a signed 32-bit integer
              fmt_decimal(rec[pos, 4].unpack1('l<'), scale)
            elsif prec <= 18 # two words, most significant first: one signed 64-bit integer
              hi, lo = rec[pos, 8].unpack('VV')
              acc = (hi << 32) | lo
              acc -= 1 << 64 if acc >= 1 << 63
              fmt_decimal(acc, scale)
            else
              acc = 0
              4.times do |w|
                word = rec[pos + w * 4, 4].unpack1('V')
                acc = w.zero? ? word : (acc << 32) | word
              end
              acc -= 1 << 128 if acc >= 1 << 127 # sign
              fmt_decimal(acc, scale)
            end
          else # SW_UNKNOWN and anything unhandled: varying text
            len = [rec[pos, 2].unpack1('v') - 2, 0].max
            SmartWire.utf8_text(rec[pos + 2, len], i, names, 'a', copy: false) # (#1000)
          end
      end
      row
    end

    private

    # (#950) The bytes of one CHAR or VARCHAR value as a UTF-8 String.
    # LATIN9 and LATIN1 map every byte to one character: Ruby transcodes
    # them. Under utf8, bytes that are not valid UTF-8 raise CharDecodeError:
    # a String with the bad bytes kept, scrubbed to U+FFFD or dropped would
    # give wrong data with no sign.
    #
    # bytes is a fresh String (a slice of the record): this method tags it
    # in place and returns it, with no copy. Text that is pure ASCII is the
    # same text in LATIN1, LATIN9 and UTF-8: it needs no transcoding, and
    # that is most text.
    def char_text(bytes, enc, i, names)
      s = bytes.force_encoding(enc.encoding)
      unless enc.encoding == Encoding::UTF_8
        return s.force_encoding(Encoding::UTF_8) if s.ascii_only?

        return s.encode(Encoding::UTF_8)
      end
      return s if s.valid_encoding?

      raise CharDecodeError, "#{SmartWire.utf8_fault(bytes, i, names, 'a CHAR or VARCHAR')}; " \
                             'set char_varchar_encoding to the encoding of the database'
    end

    def trim_float(f)
      s = f.to_s
      s.end_with?('.0') ? s[0..-3] : s
    end

    # (#486) REAL is a float4. Float#to_s prints the float8 that holds it
    # (0.1 gave 0.10000000149011612). Print the shortest text that reads
    # back as the same float4, as the server and the other drivers do.
    def fmt_real(f)
      return trim_float(f) unless f.finite?

      (1..9).each do |digits|
        t = Float(format("%.#{digits}g", f))
        return trim_float(t) if [t].pack('e').unpack1('e') == f
      end
      trim_float(f)
    end

    # (#486) Year 0 and below of the proleptic calendar are years BC: year 0
    # is 1 BC. The server writes "0044-03-15 BC"; a minus year such as
    # "-043-03-15" is not the server text and is one year off.
    def fmt_date(year, month, day, time = nil)
      bc = year <= 0
      s = format('%04d-%02d-%02d', bc ? 1 - year : year, month, day)
      s << ' ' << time if time
      bc ? "#{s} BC" : s
    end

    # (#486) The server text of an INTERVAL (the "postgres" style of NPS):
    # years, months and days each with their own sign, truncated toward
    # zero; a "+" marks a positive part after a negative one; the time part
    # comes last, and alone when every other part is zero. The old text
    # floored the parts ("-1 hour" gave "-1 days 23:00:00"), so the caller
    # had to add the parts up and could not parse it as the server text.
    def fmt_interval(us, months)
      day_us = 86_400_000_000
      parts = []
      before = false
      [[months.abs / 12 * (months <=> 0), 'year'], [months.abs % 12 * (months <=> 0), 'mon'],
       [us.abs / day_us * (us <=> 0), 'day']].each do |v, unit|
        next if v.zero?

        parts << "#{before && v.positive? ? '+' : ''}#{v} #{unit}#{v.abs == 1 ? '' : 's'}"
        before = v.negative?
      end
      rem = us.abs % day_us * (us <=> 0)
      if parts.empty? || !rem.zero?
        sign = rem.negative? ? '-' : (before ? '+' : '')
        parts << sign + fmt_time(rem.abs)
      end
      parts.join(' ')
    end

    POW10 = Array.new(39) { |k| 10**k }.freeze
    # Two-digit text of 0..99, for the time of day.
    TWO_DIGITS = Array.new(100) { |k| format('%02d', k).freeze }.freeze

    def fmt_decimal(v, scale)
      return v.to_s if scale.zero?

      ip, fp = v.abs.divmod(POW10[scale] || 10**scale)
      "#{'-' if v.negative?}#{ip}.#{fp.to_s.rjust(scale, '0')}"
    end

    def fmt_time(micros)
      s, frac = micros.divmod(1_000_000)
      hours = s / 3600
      t = if hours < 100
            "#{TWO_DIGITS[hours]}:#{TWO_DIGITS[s % 3600 / 60]}:#{TWO_DIGITS[s % 60]}"
          else
            format('%02d:%02d:%02d', hours, s % 3600 / 60, s % 60)
          end
      return t if frac.zero?

      digits = 6 # drop the trailing zeros of the fraction
      while (frac % 10).zero?
        frac /= 10
        digits -= 1
      end
      "#{t}.#{frac.to_s.rjust(digits, '0')}"
    end

    # (#486) Civil date from days since 2000-01-01 in the proleptic
    # Gregorian calendar (the days-to-civil algorithm of H. Hinnant). Integer
    # division floors in Ruby, which the algorithm needs for dates before
    # 0000-03-01. Year 0 and below are years BC (see fmt_date).
    def civil_from_days(days)
      z = days + 10_957 + 719_468 # shift the epoch to 0000-03-01
      era = z.div(146_097)
      doe = z - era * 146_097
      yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
      doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
      mp = (5 * doy + 2) / 153
      day = doy - (153 * mp + 2) / 5 + 1
      month = mp < 10 ? mp + 3 : mp - 9
      year = yoe + era * 400 + (month <= 2 ? 1 : 0)
      [year, month, day]
    end

    DAY_CACHE_MAX = 8192

    # The text of one date, with the time of a TIMESTAMP before the " BC"
    # suffix. A table has few distinct days; the text of each is built once.
    # The cache holds only (days => text) and the cap bounds the memory.
    def day_text(days, time = nil)
      @day_cache ||= {}
      base = (@day_cache[days] ||= begin
        @day_cache.clear if @day_cache.size >= DAY_CACHE_MAX
        fmt_date(*civil_from_days(days)).freeze
      end)
      return base unless time

      if base.end_with?(' BC')
        "#{base[0, base.bytesize - 3]} #{time} BC"
      else
        "#{base} #{time}"
      end
    end
  end
end

require_relative 'smartwire/pool' # (#983)
require_relative 'smartwire/session' # (#983)
require_relative 'smartwire/catalog' # (#1017)
require_relative 'smartwire/load' # (B2) bulk load: load_rows, load_csv
