# frozen_string_literal: true

require 'json'
require 'tmpdir'
require 'fileutils'
require 'bigdecimal'
require 'date'

# Bulk load for NPS: load_rows and load_csv (CATALOG-AND-LOAD.md section 7).
#
#   res = client.load_rows('orders', [[1, 'a'], [2, 'b']], columns: %w[id name])
#   res.inserted   # from the command tag of the INSERT
#   res.rejected   # sent - inserted
#   client.load_csv('orders', '/data/orders.csv')
#
# Both load through ONE external-table statement
# "INSERT INTO t SELECT * FROM EXTERNAL '<file>' (...) USING (...)" from a
# private temporary client file, with the driver's REMOTESOURCE 'odbc'
# exchange, so the load works on NPS 7.2 and NPS 11.2.
#
# Every rule is DATA: lib/smartwire/bulk-load.json, a byte-equal copy of
# smartwire-drivers/bulk-load.json (the gate packaging/bulk_load.py compares
# the copies). The SQL text, the USING options, the type of a new column,
# the CSV reading of a value, the encoding of a column and the escape of a
# value come from the file. The only list in this file is the map from a
# Ruby value to a kind (Load.value_kind).
#
# Rules:
# - Names follow the SQL rules (contract section 5.1). A plain table,
#   schema or column name folds to the identifier_case of the server
#   ('orders' loads ORDERS), through Catalog.fold_name, the one fold
#   function of the driver. A name in double quotes keeps its case. The
#   SQL quotes every resolved name.
# - inserted comes from the command tag of the INSERT, never from the
#   number of rows sent. rejected is sent - inserted, and bad_rows lists the
#   bad rows that the server logged.
# - max_errors: 0 (the default): one bad row fails the whole load. n: up to
#   n bad rows are left out, and the result counts and names them. A row is
#   never dropped in silence.
# - The load runs in the caller's transaction. With autocommit false (or an
#   open transaction) the helper never commits. Under autocommit the helper
#   runs CREATE TABLE and the INSERT in one transaction of its own. A table
#   that the helper created does not stay after a failed load.
# - The temporary directory (mode 0700) and file (mode 0600) are deleted in
#   every case, after the answer of the statement is read to its end. With
#   local_data_dir set they are inside it. During the INSERT the driver
#   serves exactly that file, takes the server's log files only into that
#   directory, and refuses every other file and every unload.
module SmartWire
  class Error
    # (B2) The bad rows that the server logged for a failed load, when the
    # error is a server error of the load and not a BadRowsError: Array of
    # Hash (row, line, column, type, reason), or nil.
    attr_accessor :bad_rows
  end

  # (B2) A call of the load that cannot run: a bad argument, a name that
  # the load refuses, two names for one column, a row of the wrong shape.
  # Nothing is sent to the server.
  class LoadArgumentError < Error; end

  # (B2) bulk-load.json cannot be read, has a value that this reader does
  # not know, or has no rule for a case (for example no type rule for the
  # values of a new column).
  class LoadRulesError < Error; end

  # (B2) A value of a row cannot load (its type, a character that the
  # column cannot hold, a refused value). The message names the row and the
  # column, never the value. Nothing is sent to the server.
  class LoadValueError < Error; end

  # (B2) The server refused rows of the load: the logged bad rows are more
  # than max_errors, so nothing is inserted. bad_rows lists the rows that the
  # server logged (Hash: row, line for CSV, column, type, reason); sent is
  # the number of rows that the helper sent. The message names the row, the
  # line, the column and its type only: the server reason can quote the
  # field, so it stays in bad_rows.
  class BadRowsError < Error
    attr_reader :sent

    def initialize(message, bad_rows, sent)
      super(message)
      self.bad_rows = bad_rows
      @sent = sent
    end
  end

  # (B2) The result of a load. table is "SCHEMA"."TABLE"; sent is the number
  # of rows written to the file; inserted comes from the INSERT command tag;
  # rejected = sent - inserted; created is true when the helper created the
  # table; bad_rows lists the rows that the server logged as bad.
  LoadResult = Struct.new(:table, :sent, :inserted, :rejected, :created, :bad_rows, keyword_init: true) do
    def to_s = "#<SmartWire::LoadResult #{table} sent=#{sent} inserted=#{inserted} rejected=#{rejected} created=#{created}>"
    alias_method :inspect, :to_s
  end

  class << self
    # (B2) An optional Logger (any object with info and debug) for the
    # bulk load: one INFO line per load with the counts, and a DEBUG line
    # with the server reason of each bad row (it can quote the field). nil
    # (the default): no INFO and DEBUG lines. A WARNING goes to $stderr
    # with Kernel#warn, as for every WARNING of the driver, and never holds
    # a value of a row.
    attr_accessor :logger
  end

  module Load
    FILE = File.expand_path('bulk-load.json', __dir__)
    SUPPORTED_FILE_VERSION = 1
    CREATE_VALUES = %w[if_missing never].freeze
    # The Ruby encoding of each encoding name of column_encodings, and
    # 'binary' for bytes. Another name is an error of the file (RULE KEYS).
    ENCODINGS = { 'latin9' => Encoding::ISO_8859_15, 'utf-8' => Encoding::UTF_8,
                  'ascii' => Encoding::US_ASCII, 'binary' => nil }.freeze
    FLOAT_FORMS = %w[positional shortest].freeze
    # A column type that a caller gives in columns: goes into the SQL text:
    # words, and an optional (n) or (n,m). Nothing else.
    SQL_TYPE_RE = /\A[A-Za-z][A-Za-z0-9_]*(?: [A-Za-z][A-Za-z0-9_]*)*(?:\(\s*[0-9]+\s*(?:,\s*[0-9]+\s*)?\))?\z/.freeze
    TAG_RE = /\AINSERT [0-9]+ ([0-9]+)\z/.freeze
    PLACEHOLDER_RE = /\{([a-z_]+)\}/.freeze
    # A line of the "Found bad records" list of an .nzlog file:
    #   1: 6(16) [3, DATE] month greater than 12, "2024-13-45"[|]
    BAD_RE = /\A\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([^\]]*)\]\s*(.*)\z/.freeze
    DOC_LOCK = Mutex.new
    DOCS = {} # rubocop:disable Style/MutableConstant

    module_function

    # ---- the file ---------------------------------------------------------------

    # The parsed bulk-load file. The shipped file loads once per process. A
    # file that cannot be read or holds a value that this reader does not
    # know raises LoadRulesError.
    def document(path = FILE)
      DOC_LOCK.synchronize { DOCS[path] ||= read_document(path) }
    end

    def read_document(path)
      doc = JSON.parse(File.read(path, encoding: 'UTF-8'))
      check_document(doc, path)
      deep_freeze(doc)
    rescue SystemCallError, JSON::ParserError, EncodingError => e
      raise LoadRulesError, "cannot read #{path}: #{e.message}"
    end

    def deep_freeze(obj)
      case obj
      when Hash then obj.each_value { |v| deep_freeze(v) }
      when Array then obj.each { |v| deep_freeze(v) }
      end
      obj.freeze
    end

    # The structure that this reader relies on, and (RULE KEYS) every value
    # that changes the behaviour: a value that this reader does not know is
    # an error at load time, never a silent default.
    def check_document(doc, path)
      unless doc.is_a?(Hash) && doc['version'] == SUPPORTED_FILE_VERSION
        raise LoadRulesError, "#{path}: file version #{doc.is_a?(Hash) ? doc['version'].inspect : '?'} is not " \
                              "supported (this driver reads version #{SUPPORTED_FILE_VERSION})"
      end
      %w[statements using_options kind_merge type_rules text_rules column_encodings float_text_rules
         value_refusals target_relation_types].each do |name|
        raise LoadRulesError, "#{path}: '#{name}' must be a list" unless doc[name].is_a?(Array)
      end
      %w[escape_rules csv_rules].each do |name|
        raise LoadRulesError, "#{path}: '#{name}' must be an object" unless doc[name].is_a?(Hash)
      end
      kinds = KINDS
      # (B2, RULE KEYS AND is_active) The strict value check applies to the
      # active rows. A row with is_active false may name a value that this
      # driver does not implement yet: the team keeps unused rows, switched
      # off. active() never reads such a row.
      on = ->(rows) { rows.select { |r| r.is_a?(Hash) && r['is_active'] == true } }
      on.call(doc['text_rules']).each do |r|
        raise LoadRulesError, "#{path}: text_rules: the kind #{r['kind'].inspect} cannot come from CSV text" unless TEXT_CHECKS.key?(r['kind'])
      end
      on.call(doc['type_rules']).each do |r|
        raise LoadRulesError, "#{path}: type_rules: unknown kind #{r['kind'].inspect}" unless kinds.include?(r['kind'])
      end
      on.call(doc['kind_merge']).each do |r|
        unless r['kinds'].is_a?(Array) && (r['kinds'] + [r['result']]).all? { |k| kinds.include?(k) }
          raise LoadRulesError, "#{path}: kind_merge: unknown kind in #{r.inspect}"
        end
      end
      raise LoadRulesError, "#{path}: null_kind #{doc['null_kind'].inspect} is not a kind" unless kinds.include?(doc['null_kind'])
      on.call(doc['column_encodings']).each do |r|
        unless ENCODINGS.key?(r['encoding'])
          raise LoadRulesError, "#{path}: column_encodings: this driver does not know the encoding #{r['encoding'].inspect}"
        end
      end
      on.call(doc['float_text_rules']).each do |r|
        raise LoadRulesError, "#{path}: float_text_rules: unknown form #{r['form'].inspect}" unless FLOAT_FORMS.include?(r['form'])
      end
      check_rule_values(doc, path, on)
      check_csv_rules(doc['csv_rules'], path, kinds)
      check_escape_rules(doc['escape_rules'], path)
      doc
    end

    # (B2, contract 7.5 rule 11, RULE KEYS) The stats that a type rule can
    # test and name, and the placeholders of a USING option value. A name
    # that this reader does not fill is a LoadRulesError when the file is
    # read, never a KeyError or a wrong type during a load.
    LIMIT_STATS = %w[min_value max_value precision scale max_chars max_bytes].freeze
    LIMIT_KEYS = %w[stat min max].freeze
    OPTION_PLACEHOLDERS = %w[maxerrors logdir].freeze

    def check_rule_values(doc, path, on)
      on.call(doc['type_rules']).each do |r|
        (r['limits'] || []).each do |lim|
          unless lim.is_a?(Hash) && LIMIT_STATS.include?(lim['stat']) && (lim.keys - LIMIT_KEYS).empty?
            raise LoadRulesError, "#{path}: type_rules has the limit #{lim.inspect} (known stats: " \
                                  "#{LIMIT_STATS.join(', ')}; keys stat, min, max)"
          end
        end
        r['template'].to_s.scan(PLACEHOLDER_RE).flatten.each do |name|
          raise LoadRulesError, "#{path}: type_rules has the template placeholder {#{name}}" unless LIMIT_STATS.include?(name)
        end
      end
      on.call(doc['using_options']).each do |r|
        r['value'].to_s.scan(PLACEHOLDER_RE).flatten.each do |name|
          raise LoadRulesError, "#{path}: using_options has the placeholder {#{name}}" unless OPTION_PLACEHOLDERS.include?(name)
        end
      end
      on.call(doc['value_refusals']).each do |r|
        next if [true, false].include?(r['ignore_case'])

        raise LoadRulesError, "#{path}: value_refusals.ignore_case must be true or false (row #{r['rule_order'].inspect})"
      end
    end

    CSV_KEYS = %w[encoding strip_bom unquoted_empty quoted_empty record_ends skip_empty_lines conflict_kind about].freeze
    EMPTY_VALUES = %w[null empty_string].freeze
    RECORD_ENDS = ["\r\n", "\n", "\r"].sort.freeze

    def check_csv_rules(r, path, kinds)
      unknown = r.keys - CSV_KEYS
      raise LoadRulesError, "#{path}: csv_rules: this driver does not know the keys #{unknown.join(', ')}" unless unknown.empty?

      bad = []
      bad << "encoding #{r['encoding'].inspect} (this reader reads utf-8)" unless r['encoding'] == 'utf-8'
      bad << 'strip_bom must be true or false' unless [true, false].include?(r['strip_bom'])
      bad << 'skip_empty_lines must be true or false' unless [true, false].include?(r['skip_empty_lines'])
      %w[unquoted_empty quoted_empty].each do |k|
        bad << "#{k} #{r[k].inspect} (null or empty_string)" unless EMPTY_VALUES.include?(r[k])
      end
      bad << "record_ends #{r['record_ends'].inspect} (this reader ends a record at CR LF, LF and CR)" unless
        r['record_ends'].is_a?(Array) && r['record_ends'].sort == RECORD_ENDS
      bad << "conflict_kind #{r['conflict_kind'].inspect} is not a kind" unless kinds.include?(r['conflict_kind'])
      raise LoadRulesError, "#{path}: csv_rules: #{bad.join('; ')}" unless bad.empty?
    end

    ESCAPE_KEYS = %w[delimiter escape null_marker record_end escaped_characters refused_characters about proof].freeze

    def check_escape_rules(r, path)
      unknown = r.keys - ESCAPE_KEYS
      raise LoadRulesError, "#{path}: escape_rules: this driver does not know the keys #{unknown.join(', ')}" unless unknown.empty?

      ok = %w[delimiter escape null_marker record_end].all? { |k| r[k].is_a?(String) && !r[k].empty? && r[k].ascii_only? } &&
           %w[escaped_characters refused_characters].all? { |k| r[k].is_a?(Array) && r[k].all? { |c| c.is_a?(String) && c.length == 1 } } &&
           r['escaped_characters'].all?(&:ascii_only?)
      raise LoadRulesError, "#{path}: escape_rules: a value is missing or is not one ASCII character" unless ok
      # (B2, rule 11) The escape character is exactly one character.
      raise LoadRulesError, "#{path}: escape_rules.escape must be exactly 1 character" unless r['escape'].length == 1
    end

    def in_range?(row, version)
      lo = row['min_nps']
      hi = row['max_nps']
      if lo
        b = Catalog.parse_version(lo)
        return false if (version.first(b.size) <=> b).negative?
      end
      if hi
        b = Catalog.parse_version(hi)
        return false if (version.first(b.size) <=> b).positive?
      end
      true
    end

    # The active rows in the version range, in rule_order.
    def active(rows, version)
      rows.select { |r| r['is_active'] == true && in_range?(r, version) }.sort_by { |r| r['rule_order'] }
    end

    def statement(doc, key, version, values)
      row = active(doc['statements'], version).find { |r| r['key'] == key }
      raise LoadRulesError, "bulk-load.json has no active statement #{key.inspect} for NPS #{version.join('.')}" unless row

      row['sql'].gsub(PLACEHOLDER_RE) do
        values.fetch(Regexp.last_match(1)) { raise LoadRulesError, "statement #{key.inspect}: unknown placeholder {#{Regexp.last_match(1)}}" }
      end
    end

    def first_match(rows, version, field, text, what)
      active(rows, version).find { |r| Regexp.new(r[field], Regexp::MULTILINE).match?(text) } ||
        raise(LoadRulesError, "bulk-load.json has no active #{what} row for the type #{text}")
    end

    # The first active row for each option, in rule_order.
    def using_options(doc, version, values)
      seen = {}
      active(doc['using_options'], version).each_with_object([]) do |r, out|
        next if seen[r['option']]

        seen[r['option']] = true
        value = r['value'].gsub(PLACEHOLDER_RE) do
          values.fetch(Regexp.last_match(1)) { raise LoadRulesError, "using_options: unknown placeholder {#{Regexp.last_match(1)}}" }
        end
        out << "#{r['option']} #{value}"
      end.join(' ')
    end

    # ---- names ------------------------------------------------------------------

    def check_name(what, name)
      name = name.to_s if name.is_a?(Symbol)
      unless name.is_a?(String) && !name.empty? && !name.include?("\0")
        raise LoadArgumentError, "#{what} must be a non-empty name with no NUL character (got #{name.inspect})"
      end

      name
    end

    # The name as NPS stores it. ONE parser: Catalog.fold_name (through fold)
    # trims the blanks around a name, folds a plain name and reads a name in
    # double quotes. The load is stricter than the catalog on four inputs and
    # refuses them BEFORE the call, as LoadArgumentError: a plain name with
    # a '.' (sales.orders: give schema:, or quote the name when the dot is
    # part of it), an empty quoted name (""), a plain name with a double quote
    # inside (a"b, abc"), and a quoted name that is not complete (a lone
    # quote).
    def resolve_name(what, name, fold)
      name = check_name(what, name)
      text = Catalog.trim_name(name)
      if text.start_with?('"')
        inner = text.length >= 2 && text.end_with?('"') ? text[1...-1] : nil
        if inner.nil? || inner.gsub('""', '').include?('"')
          raise LoadArgumentError, "#{what} #{name.inspect}: a quoted name must start and end with a double quote, " \
                                   'with "" for a double quote inside'
        end
        raise LoadArgumentError, "#{what} #{name.inspect}: a quoted name must not be empty" if inner.empty?
      elsif text.include?('"')
        raise LoadArgumentError, "#{what} #{name.inspect}: a plain name must not hold a double quote; write the name " \
                                 'in double quotes, with "" for a double quote inside'
      elsif text.include?('.')
        raise LoadArgumentError, "#{what} #{name.inspect}: a plain name must not hold a dot; give the schema in " \
                                 'schema:, or write the name in double quotes when the dot is part of it'
      elsif text.empty?
        raise LoadArgumentError, "#{what} #{name.inspect}: the name is empty"
      end
      fold.call(name)
    end

    def ident(name) = Catalog.quote_ident(name)
    def literal(text) = Catalog.quote_literal(text)

    # nil, or [[name, TYPE or nil]] from names and [name, type] pairs.
    def parse_columns(columns)
      return nil if columns.nil?
      raise LoadArgumentError, 'columns must be an Array of names or [name, type] pairs' unless columns.is_a?(Array)

      out = columns.map do |item|
        name, type = if item.is_a?(String) || item.is_a?(Symbol) then [item, nil]
                     elsif item.is_a?(Array) && item.size == 2 && (item[1].nil? || item[1].is_a?(String)) then item
                     else raise LoadArgumentError, "columns: #{item.inspect} is not a name or a [name, type] pair"
                     end
        name = check_name('a column name', name)
        if type
          type = type.split.join(' ')
          unless SQL_TYPE_RE.match?(type)
            raise LoadArgumentError, "columns: #{type.inspect} is not a column type such as INTEGER, NUMERIC(12,2) or NVARCHAR(40)"
          end

          type = type.upcase
        end
        [name, type]
      end
      raise LoadArgumentError, 'columns must not be empty' if out.empty?

      out
    end

    # ---- value kinds ------------------------------------------------------------

    KINDS = %w[integer float decimal boolean date timestamp time text bytes].freeze

    # The kind of a Ruby value (bulk-load.json value_kinds), or nil for nil.
    # The only list of types in this file. Another type raises
    # LoadArgumentError. A Time and a DateTime load their wall clock, as
    # the driver binds them (NPS TIMESTAMP has no zone). Bytes are a
    # SmartWire::Blob, as for a bound value.
    def value_kind(value)
      case value
      when nil then nil
      when true, false then 'boolean'
      when Integer then 'integer'
      when BigDecimal then 'decimal'
      when Float then 'float'
      when Time, DateTime then 'timestamp'
      when Date then 'date'
      when Blob then 'bytes'
      when String then 'text'
      else
        raise LoadArgumentError, "a #{value.class} value cannot load; give Integer, Float, BigDecimal, true/false, " \
                                 'Date, Time, DateTime, String or SmartWire::Blob'
      end
    end

    # The text form of a Ruby value (value_kinds), or the bytes for the kind
    # bytes. ValueRefused says why a value cannot load (never the value).
    class ValueRefused < StandardError; end

    def value_text(value, kind, float_form)
      case kind
      when 'boolean' then value ? '1' : '0'
      when 'integer' then value.to_s
      when 'decimal'
        raise ValueRefused, 'a NaN or infinite BigDecimal cannot load' unless value.finite?

        decimal_text(value)
      when 'float'
        if float_form == 'positional'
          raise ValueRefused, 'NaN or infinity cannot load into a NUMERIC column' unless value.finite?

          decimal_text(BigDecimal(value.to_s))
        elsif value.nan? then 'nan'
        elsif value.infinite? then value.positive? ? 'inf' : '-inf'
        else value.to_s
        end
      when 'timestamp'
        t = value.is_a?(DateTime) ? value.gregorian : value
        if value.is_a?(Time) && (value.nsec % 1000).nonzero?
          raise ValueRefused, 'a timestamp with nanoseconds: NPS keeps microseconds'
        end
        # (review of PR #1121) A DateTime with a fraction below a microsecond
        # is refused the same way: the driver never cuts a value.
        if value.is_a?(DateTime) && (value.sec_fraction * 1_000_000).denominator != 1
          raise ValueRefused, 'a timestamp with nanoseconds: NPS keeps microseconds'
        end

        check_year(t.year)
        frac = t.is_a?(Time) ? t.usec : (t.sec_fraction * 1_000_000).to_i
        base = t.strftime('%Y-%m-%d %H:%M:%S')
        frac.zero? ? base : "#{base}.#{format('%06d', frac)}"
      when 'date'
        g = value.gregorian
        check_year(g.year)
        g.strftime('%Y-%m-%d')
      when 'bytes' then value
      else value
      end
    end

    # The text as UTF-8. ValueRefused for text that is not valid in its
    # encoding: never a replaced character.
    def utf8_text(value)
      t = value.encoding == Encoding::UTF_8 ? value : value.encode(Encoding::UTF_8)
      raise ValueRefused, 'the text is not valid in its encoding' unless t.valid_encoding?

      t
    rescue EncodingError
      raise ValueRefused, 'the text cannot convert to UTF-8'
    end

    def check_year(year)
      # (review of PR #1121) The text names no part of the value.
      raise ValueRefused, 'the year is outside 1..9999' unless year.between?(1, 9999)
    end

    # Positional digits, no exponent, no ".0" for a whole number.
    def decimal_text(dec) = dec.to_s('F').sub(/\.0\z/, '')

    # CSV: after a text_rules pattern matches, the value must also convert
    # to its kind; else the next rule is tried ("2024-13-45" is text).
    TEXT_CHECKS = {
      'integer' => ->(t) { Integer(t, 10) },
      'decimal' => ->(t) { BigDecimal(t) },
      'float' => ->(t) { Float(t) },
      'boolean' => ->(t) { { '1' => 1, '0' => 0 }.fetch(t) },
      'date' => ->(t) { Date.strptime(t, '%Y-%m-%d') },
      'timestamp' => ->(t) { clock_check(t[11..]) && Date.strptime(t[0, 10], '%Y-%m-%d') },
      'time' => ->(t) { clock_check(t) },
      'text' => ->(t) { t }
    }.freeze

    def clock_check(t)
      h, m, s = t[0, 8].split(':').map { |x| Integer(x, 10) }
      raise ArgumentError, 'not a time' unless h.between?(0, 23) && m.between?(0, 59) && s.between?(0, 59)

      true
    end

    TextRules = Struct.new(:rules) do
      def kind(text)
        rules.each do |re, kind|
          next unless re.match?(text)

          begin
            TEXT_CHECKS.fetch(kind).call(text)
          rescue ArgumentError, TypeError, KeyError, Date::Error, FloatDomainError
            next
          end
          return kind
        end
        raise LoadRulesError, 'text_rules: no rule reads a value of the file'
      end
    end

    def text_rules(doc, version)
      # A full match: \A..\z, and '.' matches every character (MULTILINE in Ruby).
      TextRules.new(active(doc['text_rules'], version).map do |r|
        pat = r['pattern'].sub(/\A\^/, '').sub(/\$\z/, '')
        [Regexp.new("\\A(?:#{pat})\\z", Regexp::MULTILINE), r['kind']]
      end)
    end

    # ---- columns ----------------------------------------------------------------

    # One loaded column: its name, its SQL type, how its values are written,
    # and (for a new column) the statistics of its values.
    class Col
      attr_accessor :name, :key, :sql_type, :kinds, :min_value, :max_value, :int_digits, :scale, :max_chars,
                    :max_bytes, :encoding, :float_form, :refusals

      def initialize(name, sql_type)
        @name = name
        @key = name # the name that the caller gave (a key of a Hash row)
        @sql_type = sql_type
        @kinds = {}
        @min_value = @max_value = nil
        @int_digits = @scale = @max_chars = @max_bytes = 0
        @refusals = []
      end

      # Collect the kind and the statistics of one value (pass 1).
      def observe(kind, value, csv_text = nil)
        @kinds[kind] = true
        # load_csv: a conflict of kinds makes the column text, so the length
        # of every value counts.
        @max_chars = [@max_chars, csv_text.length].max if csv_text
        case kind
        when 'integer'
          v = csv_text ? Integer(csv_text, 10) : value
          @min_value = @min_value.nil? ? v : [@min_value, v].min
          @max_value = @max_value.nil? ? v : [@max_value, v].max
          @int_digits = [@int_digits, v.abs.to_s.length].max
        when 'decimal'
          digits = csv_text ? csv_text.sub(/\A[+-]/, '') : Load.decimal_text(value.abs)
          whole, frac = digits.split('.', 2)
          @int_digits = [@int_digits, whole.sub(/\A0+/, '').length].max
          @scale = [@scale, frac.to_s.length].max
        when 'text' then @max_chars = [@max_chars, value.length].max
        when 'bytes' then @max_bytes = [@max_bytes, value.bytesize].max
        end
      end

      def stats
        { 'min_value' => @min_value, 'max_value' => @max_value, 'precision' => [1, @int_digits + @scale].max,
          'scale' => @scale, 'max_chars' => [1, @max_chars].max, 'max_bytes' => [1, @max_bytes].max }
      end

      # The write rules of the column type (column_encodings,
      # float_text_rules, value_refusals).
      def bind_rules(doc, version)
        t = @sql_type.upcase
        @encoding = Load.first_match(doc['column_encodings'], version, 'format_type_pattern', t, 'column_encodings')['encoding']
        @float_form = Load.first_match(doc['float_text_rules'], version, 'format_type_pattern', t, 'float_text_rules')['form']
        @refusals = Load.active(doc['value_refusals'], version).select { |r| Regexp.new(r['format_type_pattern'], Regexp::MULTILINE).match?(t) }.map do |r|
          opts = Regexp::MULTILINE | (r['ignore_case'] ? Regexp::IGNORECASE : 0)
          pat = r['text_pattern'].sub(/\A\^/, '').sub(/\$\z/, '')
          [Regexp.new("\\A(?:#{pat})\\z", opts), r['reason']]
        end
      end
    end

    def merge_kind(doc, version, col, conflict_kind, label)
      kinds = col.kinds.keys.sort
      return doc['null_kind'] if kinds.empty?

      kind = kinds.first
      kinds.drop(1).each do |other|
        row = active(doc['kind_merge'], version).find { |r| r['kinds'].sort == [kind, other].sort }
        unless row
          if conflict_kind.nil?
            raise LoadArgumentError, "#{label}: column #{col.name} holds #{kind} and #{other} values; give its type in columns:"
          end

          return conflict_kind
        end
        kind = row['result']
      end
      kind
    end

    VALUE_STATS = %w[min_value max_value].freeze

    def type_for(doc, version, col, kind, label)
      stats = col.stats
      active(doc['type_rules'], version).each do |row|
        next unless row['kind'] == kind

        ok = row['limits'].all? do |lim|
          v = stats[lim['stat']]
          !v.nil? && !(lim.key?('min') && v < lim['min']) && !(lim.key?('max') && v > lim['max'])
        end
        return row['template'].gsub(PLACEHOLDER_RE) { stats.fetch(Regexp.last_match(1)).to_s } if ok
      end
      # (B2, TYPE-RULE MESSAGE) The text names the limits only: min_value
      # and max_value are values of the column, and a message never holds a
      # row value (LOG PRIVACY).
      shown = stats.reject { |k, _| VALUE_STATS.include?(k) }
      raise LoadRulesError, "#{label}: no type rule of bulk-load.json fits the #{kind} values of column #{col.name} " \
                            "(#{shown.sort.map { |k, v| "#{k}=#{v}" }.join(', ')}); give its type in columns:"
    end

    # ---- the writer -------------------------------------------------------------

    # Escapes and encodes the fields of one record (escape_rules).
    class Writer
      attr_reader :delim, :record_end

      def initialize(rules)
        @null = rules['null_marker'].b
        @delim = rules['delimiter'].b
        @record_end = rules['record_end'].b
        @escape = rules['escape']
        chars = rules['escaped_characters'].map { |c| Regexp.escape(c) }.join
        @text_re = Regexp.new("[#{chars}]")
        @bytes_re = Regexp.new("[#{chars}]".b, Regexp::NOENCODING)
        @refused = rules['refused_characters']
      end

      # The bytes of one field. value is nil, a String (text) or a Blob
      # (bytes). ValueRefused says why the value cannot load.
      def field(col, value)
        return @null if value.nil?

        if col.encoding == 'binary'
          raise ValueRefused, "the column type #{col.sql_type} takes bytes (SmartWire::Blob), not text" unless value.is_a?(Blob)

          bytes = value.b
          @refused.each do |c|
            raise ValueRefused, format('the byte 0x%02x cannot load (the server refuses it)', c.ord) if bytes.include?(c.b)
          end
          return bytes.gsub(@bytes_re) { "#{@escape}#{Regexp.last_match(0)}".b }
        end
        raise ValueRefused, "bytes cannot load into the column type #{col.sql_type}" if value.is_a?(Blob)

        text = utf8(value)
        @refused.each do |c|
          raise ValueRefused, format('the character U+%04X cannot load (the server refuses it)', c.ord) if text.include?(c)
        end
        col.refusals.each do |re, reason|
          raise ValueRefused, "the value cannot load into #{col.sql_type}: #{reason}" if re.match?(text)
        end
        escaped = text.gsub(@text_re) { "#{@escape}#{Regexp.last_match(0)}" }
        encode(escaped, col)
      end

      def utf8(value) = Load.utf8_text(value)

      # Never replace a character: the caller must see the value. The error
      # names the position of the character, not the character.
      def encode(text, col)
        target = ENCODINGS.fetch(col.encoding)
        text.encode(target).b
      rescue Encoding::UndefinedConversionError
        pos = text.each_char.find_index do |ch|
          ch.encode(target)
          false
        rescue EncodingError
          true
        end
        raise ValueRefused, "#{col.encoding.upcase} cannot hold the character at position #{pos.to_i + 1} of the value"
      end
    end

    # ---- CSV reader -------------------------------------------------------------

    # Yields [line number, fields] of a CSV file (csv_rules). A field is nil
    # for an unquoted empty field and '' for a quoted empty field (by
    # unquoted_empty and quoted_empty). A record ends at CR LF, LF or CR.
    def csv_records(path, delimiter, quote, rules, &blk)
      return enum_for(:csv_records, path, delimiter, quote, rules) unless blk

      begin
        handle = File.open(path, 'rb')
      rescue SystemCallError => e
        raise LoadArgumentError, "load_csv: cannot open #{path.inspect}: #{e.message}"
      end
      begin
        CsvParser.new(path, delimiter, quote, rules, blk).run(handle)
      ensure
        handle.close
      end
    end

    # The state machine of csv_records. cur_line is the line of the next
    # character; a record ends at CR LF, LF or CR outside a quoted field.
    class CsvParser
      def initialize(path, delimiter, quote, rules, blk)
        @path = path
        @delim = delimiter
        @quote = quote
        @rules = rules
        @blk = blk
        @unq_empty = rules['unquoted_empty'] == 'null' ? nil : ''
        @q_empty = rules['quoted_empty'] == 'null' ? nil : ''
        @fields = []
        @buf = +''
        @state = :start
        @was_quoted = false
        @cur_line = 1
        @rec_line = 1
      end

      def run(handle)
        first = true
        handle.each_line("\n") do |raw|
          raw.force_encoding(Encoding::UTF_8)
          raise LoadArgumentError, "load_csv: line #{@cur_line} of #{@path.inspect} is not UTF-8" unless raw.valid_encoding?

          raw = raw.delete_prefix("\uFEFF") if first && @rules['strip_bom']
          first = false
          body = raw.chomp
          if record_start? && (@quote.nil? || !raw.include?(@quote)) && !body.include?("\r")
            # The fast path: a whole record on one line, no quote, no CR inside.
            @rec_line = @cur_line
            if body.empty?
              @blk.call(@rec_line, [@unq_empty]) unless @rules['skip_empty_lines']
            else
              @blk.call(@rec_line, body.split(@delim, -1).map { |f| value(f, false) })
            end
            @cur_line += 1
            next
          end
          chars(raw)
        end
        raise LoadArgumentError, "load_csv: the quoted field that starts on line #{@rec_line} has no closing quote" if @state == :quoted
        return if record_start?

        @fields << value(@buf, @was_quoted)
        @blk.call(@rec_line, @fields)
      end

      private

      def record_start? = @state == :start && @fields.empty? && @buf.empty? && !@was_quoted

      def value(text, quoted) = text.empty? ? (quoted ? @q_empty : @unq_empty) : text

      def chars(raw)
        i = 0
        n = raw.length
        while i < n
          ch = raw[i]
          i += 1
          @rec_line = @cur_line if record_start?
          if @state == :quoted
            if ch == @quote
              @state = :after_quote
            else
              @buf << ch
              if ch == "\r" && raw[i] == "\n"
                @buf << "\n"
                i += 1
              end
              @cur_line += 1 if ch == "\r" || ch == "\n"
            end
            next
          end
          if @state == :after_quote && ch == @quote
            @buf << ch # "" inside a quoted field
            @state = :quoted
            next
          end
          if ch == @delim
            @fields << value(@buf, @was_quoted)
            @buf = +''
            @was_quoted = false
            @state = :start
            next
          end
          if ch == "\r" || ch == "\n"
            i += 1 if ch == "\r" && raw[i] == "\n"
            if record_start?
              @blk.call(@rec_line, [@unq_empty]) unless @rules['skip_empty_lines']
            else
              @fields << value(@buf, @was_quoted)
              @blk.call(@rec_line, @fields)
              @fields = []
              @buf = +''
              @was_quoted = false
              @state = :start
            end
            @cur_line += 1
            next
          end
          if @state == :after_quote
            # The character is data: the message names the line only.
            raise LoadArgumentError, "load_csv: line #{@cur_line}: a character follows a closing quote (only the " \
                                     'delimiter or a record end may follow it)'
          end
          if @state == :start && ch == @quote
            @state = :quoted
            @was_quoted = true
            next
          end
          @state = :unquoted
          @buf << ch
        end
      end
    end

    # (SPARSE CSV LINE MAP) The CSV line of each record of the file, with no
    # entry per record: only the records where the distance between the
    # record number and its line changes (after a skipped empty line or a
    # quoted line break) are kept. 200 million rows cost nothing.
    class LineMap
      def initialize
        @breaks = [] # [record, line - record], record ascending
      end

      def add(record, line)
        delta = line - record
        @breaks << [record, delta] if @breaks.empty? || @breaks.last[1] != delta
      end

      def line(record)
        i = @breaks.bsearch_index { |r, _d| r > record }
        b = i.nil? ? @breaks.last : (i.zero? ? nil : @breaks[i - 1])
        b && record + b[1]
      end

      def size = @breaks.size
    end

    # ---- the load ---------------------------------------------------------------

    def check_common(table, schema, create, max_errors)
      check_name('table', table)
      check_name('schema', schema) unless schema.nil?
      unless CREATE_VALUES.include?(create.to_s)
        raise LoadArgumentError, "create must be one of #{CREATE_VALUES.join(', ')} (got #{create.inspect})"
      end
      return if max_errors.is_a?(Integer) && max_errors >= 0

      raise LoadArgumentError, "max_errors must be an Integer of 0 or more (got #{max_errors.inspect})"
    end

    # A SmartWire::Client from a Client or an active pool lease.
    def client_of(conn)
      conn = conn.__send__(:live_client) if conn.instance_of?(Pool::Lease)
      raise LoadArgumentError, "the connection must be a SmartWire::Client or a pool lease, not #{conn.class}" unless conn.instance_of?(Client)
      raise Error, 'connection is closed' if conn.closed?

      conn
    end

    # [schema, [[name, FORMAT_TYPE]] or nil when the table does not exist].
    # The columns come from the catalog 'columns' query.
    def resolve(conn, doc, version, table, schema)
      if schema.nil?
        res = conn.query(statement(doc, 'current_schema', version, {}))
        value = res&.rows&.first&.first
        raise Error, "load: the server gave no current schema (#{value.inspect})" unless value.is_a?(String) && !value.empty?

        schema = value
      end
      rows = begin
        conn.catalog.query('columns', schema: schema, relation: table)
      rescue ObjectNotFoundError
        return [schema, nil]
      end
      kind = rows.first[:relation_type]
      unless doc['target_relation_types'].include?(kind)
        raise LoadArgumentError, "load: #{schema}.#{table} is a #{kind}, not a table"
      end

      [schema, rows.map { |r| [r[:attname], r[:format_type].to_s.upcase] }]
    end

    # The Col list in load order. names is nil when only the table or
    # columns: can give them.
    def plan(label, names, given, existing, schema, table)
      given_types = given ? given.to_h : {}
      names = given.map(&:first) if given
      seen = {}
      (names || []).each do |n|
        raise LoadArgumentError, "#{label}: the column #{n.inspect} is given twice" if seen[n]

        seen[n] = true
      end
      if existing
        by_name = existing.to_h
        names ||= existing.map(&:first)
        return names.map do |n|
          unless by_name.key?(n)
            raise LoadArgumentError, "#{label}: #{schema}.#{table} has no column #{n.inspect} (a plain name folds to " \
                                     "the case of the server; the columns are #{existing.map(&:first).join(', ')})"
          end

          Col.new(n, by_name[n]) # the type of the table decides, also when columns: gives one
        end
      end
      if names.nil?
        raise LoadArgumentError, "#{label}: #{schema}.#{table} does not exist, and the rows give no column names: pass columns:"
      end

      names.map { |n| Col.new(n, given_types[n]) }
    end

    def bad_rows_of(work, cols, line_map)
      Dir.children(work).sort.each_with_object([]) do |name, bad|
        next unless name.end_with?('.nzlog') || name.include?('.nzlog.')

        File.foreach(File.join(work, name), mode: 'rb') do |line|
          line = line.force_encoding(Encoding::UTF_8).scrub.chomp
          m = BAD_RE.match(line) or next
          row = m[1].to_i
          colno = m[2].to_i
          item = { row: row, column: colno.between?(1, cols.size) ? cols[colno - 1].name : colno,
                   type: m[3].strip, reason: m[4].strip }
          item[:line] = line_map.line(row) if line_map
          bad << item
        end
      end
    rescue SystemCallError => e
      warn "smartwire: WARNING - the load cannot read the log of its work directory (#{e.class}); the bad rows are not named"
      []
    end

    # The bad rows for a message or a WARNING: row, line, column and type
    # only. The server reason can quote the field: it stays in bad_rows and
    # goes to the DEBUG log (LOG PRIVACY, EXCEPTION PRIVACY).
    def describe_bad(bad)
      shown = bad.first(10).map do |b|
        "row #{b[:row]}#{b[:line] ? " line #{b[:line]}" : ''} (column #{b[:column]}, #{b[:type]})"
      end.join('; ')
      bad.size > 10 ? "#{shown}; and #{bad.size - 10} more" : shown
    end

    def debug_bad(label, bad)
      log = SmartWire.logger or return
      bad.each { |b| log.debug("#{label}: bad row #{b[:row]} column #{b[:column]}: #{b[:reason]}") }
    end

    # The end of a message that tells where the rows of a failed load are.
    def kept(own_tx)
      own_tx ? '; the load is rolled back' : '; the INSERT ran in your open transaction: call rollback'
    end

    # A table that the helper created in the caller's transaction must not
    # stay after a failed load.
    def drop_created(conn, sql, qualified, label)
      return if conn.closed? # the server rolls back the transaction of a closed session

      if conn.transaction_failed?
        warn "smartwire: WARNING - #{label}: the load failed and the transaction is aborted; rollback removes " \
             "the table #{qualified} that the load created (it cannot commit)"
        return
      end
      return unless conn.in_transaction?

      conn.query(sql)
    rescue Error, IOError, SystemCallError => e
      warn "smartwire: WARNING - #{label}: DROP TABLE #{qualified} after the failed load failed (#{e.class}); rollback removes it"
    end

    # The common load. pass1(cols) collects the statistics of every value
    # and returns the number of rows; pass2(cols, writer, out) writes the
    # records and returns the count. Returns LoadResult.
    def run(conn, label, table, schema, create, max_errors, given, names, pass1, pass2, conflict_kind, line_map)
      conn = client_of(conn)
      doc = document
      cat = conn.catalog
      version = cat.server_version
      # Contract section 5.1: one fold for catalog and load. An unknown
      # identifier_case raises CatalogError before any CREATE or INSERT.
      server_case = nil
      fold = lambda do |n|
        server_case ||= cat.identifier_case unless Catalog.quoted_name?(n)
        Catalog.fold_name(Catalog.document, server_case, n)
      end
      table = resolve_name('table', table, fold)
      schema = resolve_name('schema', schema, fold) unless schema.nil?
      given_by = {}
      column = lambda do |n|
        r = resolve_name('a column name', n, fold)
        if given_by.key?(r) && given_by[r] != n
          raise LoadArgumentError, "#{label}: the column names #{given_by[r].inspect} and #{n.inspect} are the same name #{ident(r)}"
        end

        given_by[r] = n
        r
      end
      if given
        given = given.map { |n, t| [column.call(n), t] }
      elsif names
        names = names.map { |n| column.call(n) }
      end
      plan(label, names, given, nil, schema, table) if names || given # duplicates go before any read
      schema, existing = resolve(conn, doc, version, table, schema)
      if existing.nil? && create.to_s == 'never'
        raise ObjectNotFoundError, "#{label}: the table #{schema}.#{table} does not exist and create is never"
      end

      cols = plan(label, names, given, existing, schema, table)
      cols.each { |c| c.key = given_by.fetch(c.name, c.name) }
      qualified = "#{ident(schema)}.#{ident(table)}"
      create_sql = nil
      if existing.nil?
        if cols.any? { |c| c.sql_type.nil? }
          seen = pass1.call(cols) # every value of the file or of the rows, never a sample
          if seen.zero?
            c = cols.find { |x| x.sql_type.nil? }
            raise LoadArgumentError, "#{label}: the load has no row, so column #{c.name} has no value to take its " \
                                     "type from; give its type in columns:, for example [#{c.key.inspect}, 'INTEGER']"
          end
          cols.each do |col|
            next unless col.sql_type.nil?

            col.sql_type = type_for(doc, version, col, merge_kind(doc, version, col, conflict_kind, label), label)
          end
        end
        create_sql = statement(doc, 'create_table', version,
                               'table' => qualified, 'columns' => cols.map { |c| "#{ident(c.name)} #{c.sql_type}" }.join(', '))
      end
      cols.each { |c| c.bind_rules(doc, version) }
      writer = Writer.new(doc['escape_rules'])
      with_work_dir(conn, label) do |work|
        data = File.join(work, 'rows.txt')
        sent = write_file(data, label) { |out| pass2.call(cols, writer, out) }
        execute(conn, doc, version, label, qualified, cols, create_sql, data, work, sent, max_errors, line_map)
      end
    end

    # A private directory (mode 0700), inside local_data_dir when it is set
    # (so the containment checks of the driver pass unchanged), deleted in
    # every case after the block. The block runs the statement and reads
    # its answer to the end (also the drain after a cancel), so the server
    # never writes into a directory that is gone. A failed delete is a
    # WARNING.
    def with_work_dir(conn, label)
      root = conn.instance_variable_get(:@local_data_dir)
      parent = root.nil? || root.empty? ? Dir.tmpdir : SmartWire.real_plain(root)
      work = begin
        SmartWire.real_plain(Dir.mktmpdir('smartwire-load-', parent))
      rescue SystemCallError, ArgumentError => e
        raise Error, "#{label}: cannot create the temporary directory: #{e.message}"
      end
      begin
        yield work
      ensure
        begin
          FileUtils.remove_entry(work)
        rescue SystemCallError => e
          warn "smartwire: WARNING - #{label}: cannot remove the temporary directory #{work.inspect}: #{e.message}"
        end
      end
    end

    NOFOLLOW = File.const_defined?(:NOFOLLOW) ? File::NOFOLLOW : 0

    def write_file(path, label)
      f = begin
        File.open(path, File::WRONLY | File::CREAT | File::EXCL | NOFOLLOW | File::BINARY, 0o600)
      rescue SystemCallError => e
        raise Error, "#{label}: cannot create the data file: #{e.message}"
      end
      begin
        out = BufferedOut.new(f)
        n = yield out
        out.flush
        n
      rescue SystemCallError, IOError => e
        raise Error, "#{label}: cannot write the data file: #{e.message}"
      ensure
        f.close
      end
    end

    # One write call per 64 KiB, not one per record.
    class BufferedOut
      def initialize(io)
        @io = io
        @buf = +''.b
      end

      def <<(bytes)
        @buf << bytes
        flush if @buf.bytesize >= 65_536
        self
      end

      def flush
        @io.write(@buf) unless @buf.empty?
        @buf = +''.b
      end
    end

    def execute(conn, doc, version, label, qualified, cols, create_sql, data, work, sent, max_errors, line_map)
      insert_sql = statement(doc, 'insert', version,
                             'table' => qualified,
                             'target_columns' => cols.map { |c| ident(c.name) }.join(', '),
                             'file' => literal(data),
                             'external_columns' => cols.map { |c| "#{ident(c.name)} #{c.sql_type}" }.join(', '),
                             'options' => using_options(doc, version, 'maxerrors' => (max_errors + 1).to_s,
                                                                      'logdir' => literal(work)))
      # Under autocommit, with no open transaction, the helper owns one
      # transaction for CREATE TABLE and the INSERT: a failure leaves neither
      # a table nor rows. Else it runs in the caller's transaction and never
      # commits.
      own_tx = conn.autocommit && !conn.in_transaction?
      created = false
      insert_tried = false
      inserted = 0
      bad = []
      body = lambda do
        if create_sql
          conn.query(create_sql)
          created = true
        end
        next if sent.zero?

        insert_tried = true
        conn.__send__(:ext_expect, data)
        begin
          conn.query(insert_sql)
        rescue Error => e
          conn.__send__(:ext_expect_end)
          bad = bad_rows_of(work, cols, line_map)
          debug_bad(label, bad)
          # ERROR CODE rule: the bad-rows error only when the logged bad rows
          # are more than max_errors: then MAXERRORS failed the statement. Any
          # other failure (a cancel, a timeout, a lost disk) keeps the server
          # error and its SQLSTATE, with the bad rows attached.
          if bad.size > max_errors
            err = BadRowsError.new("#{label}: the server refused #{bad.size} of #{sent} rows, and max_errors is " \
                                   "#{max_errors}, so nothing is loaded: #{describe_bad(bad)}#{kept(own_tx)}", bad, sent)
            err.sqlstate = e.sqlstate
            raise err
          end
          e.bad_rows = bad unless bad.empty?
          raise
        end
        served = conn.__send__(:ext_expect_end)
        # A count from a file that the driver did not send is no proof of a load.
        raise Error, "#{label}: the server did not read the client file of the load#{kept(own_tx)}" unless served

        tag = conn.status_message.to_s
        m = TAG_RE.match(tag)
        raise Error, "#{label}: the INSERT gave the command tag #{tag.inspect}, not 'INSERT 0 <rows>'#{kept(own_tx)}" unless m

        inserted = m[1].to_i
        raise Error, "#{label}: the server inserted #{inserted} rows, but #{sent} were sent#{kept(own_tx)}" if inserted > sent

        bad = bad_rows_of(work, cols, line_map)
        debug_bad(label, bad)
        if sent - inserted > max_errors
          # MAXERRORS should have failed the statement; a load never drops a
          # row in silence.
          raise BadRowsError.new("#{label}: the server inserted #{inserted} of #{sent} rows, and max_errors is " \
                                 "#{max_errors}: #{bad.empty? ? 'no bad row is logged' : describe_bad(bad)}#{kept(own_tx)}",
                                 bad, sent)
        end
      ensure
        conn.__send__(:ext_expect_end)
      end
      begin
        own_tx ? conn.transaction { body.call } : body.call
      rescue Exception # rubocop:disable Lint/RescueException
        # (rule 18) The INSERT may have run in the caller's transaction, and
        # the driver fails the load on its own check (log outside the work
        # directory, count above the rows sent, MAXERRORS ignored, file never
        # read). The server did not fail the transaction, so the driver does:
        # COMMIT must throw, and only ROLLBACK may run.
        drop_created(conn, statement(doc, 'drop_table', version, 'table' => qualified), qualified, label) if created && !own_tx
        # The DROP runs first: after the mark, only ROLLBACK may run.
        conn.__send__(:mark_tx_failed) if insert_tried && !own_tx && !conn.closed?
        raise
      end
      result = LoadResult.new(table: qualified, sent: sent, inserted: inserted, rejected: sent - inserted,
                              created: created, bad_rows: bad)
      SmartWire.logger&.info("#{label}: #{qualified}: #{sent} rows sent, #{inserted} inserted, #{result.rejected} rejected")
      if result.rejected.positive?
        warn "smartwire: WARNING - #{label}: #{qualified}: #{result.rejected} rows rejected (max_errors #{max_errors}): " \
             "#{bad.empty? ? 'no bad row is logged' : describe_bad(bad)}"
      end
      result
    end

    def row_error(label, where, col, why)
      LoadValueError.new("#{label}: #{where}, column #{col}: #{why}")
    end

    # ---- load_rows --------------------------------------------------------------

    # Load rows from memory into a table (CATALOG-AND-LOAD.md 7.1). See
    # Client#load_rows.
    def load_rows(conn, table, rows, columns: nil, schema: nil, create: 'if_missing', max_errors: 0)
      label = 'load_rows'
      check_common(table, schema, create, max_errors)
      given = parse_columns(columns)
      if rows.nil? || rows.is_a?(String) || rows.is_a?(Hash) || !rows.respond_to?(:each)
        raise LoadArgumentError, 'load_rows: rows must be an Array of rows'
      end

      rows = rows.to_a
      mapping = !rows.empty? && rows.first.is_a?(Hash)
      names = nil
      if mapping
        keys = rows.first.keys
        if keys.map(&:to_s).uniq.size != keys.size
          raise LoadArgumentError, 'load_rows: row 1 has two keys with the same text (a String and a Symbol)'
        end

        names = keys.map(&:to_s) unless given
      end

      values_of = lambda do |k, row, cols|
        if mapping
          raise LoadArgumentError, "load_rows: row #{k} is not a Hash like row 1" unless row.is_a?(Hash)

          by = row.transform_keys(&:to_s)
          if by.size != row.size || by.keys.sort != cols.map { |c| c.key.to_s }.sort
            # An extra key would be a value that the load drops.
            raise LoadArgumentError, "load_rows: row #{k} has the keys #{row.keys.map(&:to_s).sort.inspect}, and the " \
                                     "loaded columns are #{cols.map { |c| c.key.to_s }.inspect}"
          end
          next cols.map { |c| by[c.key.to_s] }
        end
        raise LoadArgumentError, "load_rows: row #{k} is not an Array" unless row.is_a?(Array)
        if row.size != cols.size
          raise LoadArgumentError, "load_rows: row #{k} has #{row.size} values, and #{cols.size} columns are loaded"
        end

        row
      end
      kind_of = lambda do |k, col, value|
        value_kind(value)
      rescue LoadArgumentError => e
        raise row_error(label, "row #{k}", col.name, e.message)
      end
      pass1 = lambda do |cols|
        rows.each_with_index do |row, i|
          cols.zip(values_of.call(i + 1, row, cols)).each do |col, value|
            kind = kind_of.call(i + 1, col, value)
            col.observe(kind, kind == 'text' ? utf8_text(value) : value) if kind
          rescue ValueRefused => e
            raise row_error(label, "row #{i + 1}", col.name, e.message)
          end
        end
        rows.size
      end
      pass2 = lambda do |cols, writer, out|
        rows.each_with_index do |row, i|
          fields = cols.zip(values_of.call(i + 1, row, cols)).map do |col, value|
            kind = kind_of.call(i + 1, col, value)
            writer.field(col, kind.nil? ? nil : value_text(value, kind, col.float_form))
          rescue ValueRefused => e
            raise row_error(label, "row #{i + 1}", col.name, e.message)
          end
          out << fields.join(writer.delim) << writer.record_end
        end
        rows.size
      end
      run(conn, label, table, schema, create, max_errors, given, names, pass1, pass2, nil, nil)
    end

    # ---- load_csv ---------------------------------------------------------------

    # Load a CSV file into a table (CATALOG-AND-LOAD.md 7.1). See
    # Client#load_csv.
    def load_csv(conn, table, path, header: true, delimiter: ',', quote: '"', columns: nil, schema: nil,
                 create: 'if_missing', max_errors: 0)
      label = 'load_csv'
      check_common(table, schema, create, max_errors)
      given = parse_columns(columns)
      path = path.to_path if path.respond_to?(:to_path)
      raise LoadArgumentError, 'load_csv: path must be a file name' unless path.is_a?(String) && !path.empty?

      [['delimiter', delimiter, false], ['quote', quote, true]].each do |what, ch, may_be_nil|
        next if ch.nil? && may_be_nil
        next if ch.is_a?(String) && ch.length == 1 && !["\r", "\n"].include?(ch)

        raise LoadArgumentError, "load_csv: #{what} must be one character, not CR or LF (got #{ch.inspect})"
      end
      raise LoadArgumentError, 'load_csv: the quote and the delimiter must differ' if quote == delimiter

      doc = document
      rules = doc['csv_rules']
      records = lambda do |&blk|
        first = true
        csv_records(path, delimiter, quote, rules) do |line, fields|
          (first = false; next) if header && first
          blk.call(line, fields)
        end
      end
      names = nil
      if header
        first = csv_records(path, delimiter, quote, rules).first
        raise LoadArgumentError, "load_csv: #{path.inspect} has no header line" if first.nil?

        unless given
          names = first[1]
          if names.any? { |n| n.nil? || n.empty? }
            raise LoadArgumentError, "load_csv: the header on line #{first[0]} has an empty name"
          end
        end
      end
      line_map = LineMap.new
      checked = lambda do |line, fields, cols|
        return fields if fields.size == cols.size

        raise LoadArgumentError, "load_csv: line #{line} has #{fields.size} fields, and #{cols.size} columns are loaded"
      end
      reader = nil
      pass1 = lambda do |cols|
        reader ||= text_rules(doc, conn_version(conn))
        n = 0
        records.call do |line, fields|
          n += 1
          cols.zip(checked.call(line, fields, cols)).each do |col, text|
            col.observe(reader.kind(text), text, text) unless text.nil?
          end
        end
        n
      end
      pass2 = lambda do |cols, writer, out|
        n = 0
        records.call do |line, fields|
          row = cols.zip(checked.call(line, fields, cols)).map do |col, text|
            writer.field(col, text)
          rescue ValueRefused => e
            raise row_error(label, "row #{n + 1} (line #{line})", col.name, e.message)
          end
          out << row.join(writer.delim) << writer.record_end
          n += 1
          line_map.add(n, line)
        end
        n
      end
      run(conn, label, table, schema, create, max_errors, given, names, pass1, pass2, rules['conflict_kind'], line_map)
    end

    def conn_version(conn) = client_of(conn).catalog.server_version
  end

  class Client
    # (B2) Load rows from memory into a table (CATALOG-AND-LOAD.md 7.1) with
    # one external-table INSERT. See SmartWire::Load and the README.
    #
    #   c.load_rows('orders', [[1, 'a'], [2, 'b']], columns: %w[id name])
    #   c.load_rows('orders', [{ 'id' => 1, 'name' => 'a' }])
    #
    # rows: Arrays, or Hashes (the keys of the first row name the columns;
    # every row must have exactly these keys). columns: names, or [name,
    # type] pairs; for a new table a pair gives the type, a bare name takes
    # the type from the type rules of bulk-load.json (every value counts).
    # For an existing table the table's types decide. schema: nil is the
    # current schema. create: 'if_missing' (default) or 'never'.
    # max_errors: the number of bad rows that the load may leave out
    # (default 0: one bad row fails the load). Returns SmartWire::LoadResult.
    def load_rows(table, rows, **opts) = Load.load_rows(self, table, rows, **opts)

    # (B2) Load a UTF-8 CSV file into a table (CATALOG-AND-LOAD.md 7.1).
    #
    #   c.load_csv('orders', '/data/orders.csv')
    #
    # header: true (default): the first record names the columns; columns:
    # replaces those names. An unquoted empty field is NULL and a quoted
    # empty field ("") is the empty string. For a new table the type of each
    # column comes from the text rules and the type rules of bulk-load.json:
    # the helper reads EVERY row of the file before it decides. The values
    # go to the server as their CSV text. A bad row names its CSV line.
    def load_csv(table, path, **opts) = Load.load_csv(self, table, path, **opts)
  end
end
