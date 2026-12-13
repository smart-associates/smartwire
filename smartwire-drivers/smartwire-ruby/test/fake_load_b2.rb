# frozen_string_literal: true

# A loopback fake appliance for the offline tests of the bulk load (batch
# B2). It answers the statements of SmartWire::Load as NPS does (measured
# live on NPS 7.2 and 11.2 by the Python, Go and Rust B2 runs):
# - the version, identifier_case and CURRENT_SCHEMA reads, and the catalog
#   'columns' query from its own tables;
# - BEGIN, COMMIT, ROLLBACK (a ROLLBACK restores the tables of BEGIN),
#   CREATE TABLE and DROP TABLE;
# - the INSERT ... SELECT * FROM EXTERNAL: it asks for the file ('l'),
#   reads the blocks to DONE, decodes the records with the escape rules
#   of bulk-load.json, and sends the .nzlog file ('e') into LOGDIR. A record
#   with a field "BAD" is a bad row. When the bad rows reach MAXERRORS (not
#   0) it sends 'x', 'e', 'E' and 'Z' (parser abort); else the tag
#   "INSERT 0 <good rows>" and 'Z'.
# fake.insert_hook = ->(sql, sock, fake) { ... true } takes over an INSERT
# (return true when it answered).
require_relative 'fake_nps_816'

def text_cols(*names)
  msg('T', [names.size].pack('s>') + names.map { |n| "#{n}\0" + [25, -1, -1].pack('l> s> l>') + "\0" }.join)
end

def text_row(*vals)
  n = vals.size
  bm = Array.new((n + 7) / 8, 0)
  vals.each_with_index { |v, i| bm[i / 8] |= (0x80 >> (i % 8)) unless v.nil? }
  msg('D', bm.pack('C*') + vals.compact.map { |v| [v.to_s.bytesize + 4].pack('l>') + v.to_s.b }.join)
end

CAT_COLS = %w[DATABASE SCHEMA RELATION RELATION_TYPE ATTNUM ATTNAME FORMAT_TYPE ATTNOTNULL COLDEFAULT DESCRIPTION
              ATTTYPID ATTCOLLENG].freeze

class FakeLoad
  attr_reader :nps, :tables, :files, :frames, :inserts
  attr_accessor :server_case, :schema, :insert_hook, :version_text, :log_body_hook

  def initialize
    @tables = {}
    @files = []    # the data that each INSERT read from the client
    @frames = []   # the 12-byte error frames that the client sent
    @inserts = []  # the INSERT texts
    @server_case = 'UPPERCASE'
    @schema = 'ADMIN'
    @version_text = 'Release 11.2.1.10 [Build 1]'
    @snapshot = nil
    @nps = FakeNps.new { |sql, sock, f| answer(sql, sock, f) }
  end

  def port = @nps.port
  def seen = @nps.seen
  def close = @nps.close
  def statements = seen.reject { |s| s.start_with?('set ') }.map { |s| s.dup.force_encoding(Encoding::UTF_8) }

  def add_table(schema, name, cols, type: 'TABLE')
    @tables["#{schema}.#{name}"] = { type: type, cols: cols, rows: [] }
  end

  def rows_of(schema, name) = @tables.fetch("#{schema}.#{name}")[:rows]

  def answer(sql, sock, f)
    sql = sql.dup.force_encoding(Encoding::UTF_8) # the driver sends UTF-8 text
    case sql
    when 'SELECT version() AS version' then sock.write(text_cols('VERSION') + text_row(@version_text) + done + ready)
    when 'SELECT identifier_case' then sock.write(text_cols('IDENTIFIER_CASE') + text_row(@server_case) + done + ready)
    when 'SELECT CURRENT_SCHEMA' then sock.write(text_cols('CURRENT_SCHEMA') + text_row(@schema) + done + ready)
    when /\ABEGIN\z/i
      @snapshot = Marshal.load(Marshal.dump(@tables))
      sock.write(done('BEGIN') + ready)
    when /\ACOMMIT\z/i
      @snapshot = nil
      sock.write(done('COMMIT') + ready)
    when /\AROLLBACK\z/i
      @tables = @snapshot if @snapshot
      @snapshot = nil
      sock.write(done('ROLLBACK') + ready)
    when /FROM _v_relation_column WHERE schema = '((?:[^']|'')*)' AND name = '((?:[^']|'')*)'/
      s, t = Regexp.last_match.captures # gsub below resets the match data
      columns(s.gsub("''", "'"), t.gsub("''", "'"), sock)
    when /\ACREATE TABLE "((?:[^"]|"")*)"\."((?:[^"]|"")*)" \((.*)\) DISTRIBUTE ON RANDOM\z/m
      s, t, body = Regexp.last_match.captures
      cols = body.scan(/"((?:[^"]|"")*)" ([A-Z ]+(?:\(\d+(?:,\d+)?\))?)/).map { |n, ty| [n.gsub('""', '"'), ty] }
      add_table(s.gsub('""', '"'), t.gsub('""', '"'), cols)
      sock.write(done('CREATE TABLE') + ready)
    when /\ADROP TABLE "((?:[^"]|"")*)"\."((?:[^"]|"")*)"\z/
      s, t = Regexp.last_match.captures
      @tables.delete("#{s.gsub('""', '"')}.#{t.gsub('""', '"')}")
      sock.write(done('DROP TABLE') + ready)
    when /\AINSERT INTO /
      @inserts << sql
      return if @insert_hook&.call(sql, sock, self)

      insert(sql, sock)
    when /\Aselect 7\z/i then sock.write(text_cols('X') + text_row('7') + done + ready)
    else
      sock.write(msg('E', "ERROR:  fake: unknown statement\n\0") + ready)
    end
  end

  def columns(schema, name, sock)
    out = text_cols(*CAT_COLS)
    tbl = @tables["#{schema}.#{name}"]
    tbl&.dig(:cols)&.each_with_index do |(n, ty), i|
      out += text_row('D', schema, name, tbl[:type], (i + 1).to_s, n, ty, 'f', nil, nil, '0', '0')
    end
    sock.write(out + done + ready)
  end

  # The 'l' exchange: ask for path, read the blocks. Returns the data, or
  # nil when the client sent the error frame.
  def read_file(sock, path)
    sock.write('l'.b + "\0\0\0\0".b + "\0\0\0\0".b + path.b + "\0" + [1].pack('N'))
    sock.read(4)
    sock.write([0].pack('N') + [65_536].pack('N'))
    data = +''.b
    loop do
      status = sock.read(4).unpack1('N')
      case status
      when 1 then data << sock.read(sock.read(4).unpack1('N'))
      when 3 then return data
      else
        @frames << ([status].pack('N') + sock.read(8))
        return nil
      end
    end
  end

  def log_frame(dir, name, body, kind = 1)
    d = dir + "\0"
    'e'.b + "\0\0\0\0".b + [d.bytesize].pack('N') + d.b + name.b + "\0" + [kind].pack('N') +
      (body.empty? ? '' : [body.bytesize].pack('N') + body.b) + [0].pack('N')
  end

  def x_frame = 'x'.b + "\0\0\0\0".b + "\0\0\0\0".b

  # Split the data file into records of fields (escape_rules): nil for
  # the bare null marker, the text with its escapes removed otherwise.
  def self.records(data)
    recs = []
    fields = []
    raw = +''.b
    i = 0
    while i < data.bytesize
      b = data.byteslice(i)
      if b == '\\'
        raw << data.byteslice(i, 2)
        i += 2
        next
      end
      if b == '|' || b == "\n"
        fields << raw
        raw = +''.b
        if b == "\n"
          recs << fields
          fields = []
        end
        i += 1
        next
      end
      raw << b
      i += 1
    end
    recs.map { |r| r.map { |f| f == '\\N' ? nil : f.gsub(/\\(.)/mn) { Regexp.last_match(1) } } }
  end

  def insert(sql, sock)
    m = sql.match(/\AINSERT INTO "((?:[^"]|"")*)"\."((?:[^"]|"")*)" \((.*?)\) SELECT \* FROM EXTERNAL '((?:[^']|'')*)'/m)
    path = m[4].gsub("''", "'")
    logdir = sql[/LOGDIR '((?:[^']|'')*)'/, 1].gsub("''", "'")
    maxerr = sql[/MAXERRORS (\d+)/, 1].to_i
    data = read_file(sock, path)
    if data.nil?
      sock.write(x_frame + log_frame(logdir, 'LOAD', '') + msg('E', "ERROR:  Transaction rolled back by client\n\0") + ready)
      return
    end
    @files << data
    tbl = @tables.fetch("#{m[1].gsub('""', '"')}.#{m[2].gsub('""', '"')}")
    names = m[3].scan(/"((?:[^"]|"")*)"/).flatten.map { |n| n.gsub('""', '"') }
    types = names.map { |n| tbl[:cols].find { |c, _t| c == n }[1] }
    good = []
    bad = []
    FakeLoad.records(data).each_with_index do |rec, k|
      # A record with the wrong field count is a bad row, as on the server
      # (an escape that is missing splits a field).
      if rec.size != types.size
        bad << [k + 1, [rec.size, types.size].min, types[[rec.size, types.size].min - 1]]
        next
      end
      row = rec.each_with_index.map do |v, j|
        next v if v.nil?

        types[j].match?(/\A(NCHAR|NVARCHAR|NATIONAL|JSON)/) ? v.force_encoding('UTF-8') : v.force_encoding('ISO-8859-15').encode('UTF-8')
      end
      if (j = row.index('BAD'))
        bad << [k + 1, j + 1, types[j]]
      else
        good << names.zip(row).to_h
      end
    end
    log = bad.map.with_index { |(k, j, t), n| "  #{n + 1}: #{k}(#{k * 7}) [#{j}, #{t}] bad value, \"BAD\"[|]\n" }.join
    log = "Found bad records\n\n#{log}" unless log.empty?
    log = @log_body_hook.call(log) if @log_body_hook
    if maxerr.positive? && bad.size >= maxerr
      sock.write(x_frame + log_frame(logdir, 'LOAD', log) +
                 msg('E', "ERROR:  External Table : count of bad input rows reached maxerrors limit\n\0") + ready)
      return
    end
    tbl[:rows].concat(good)
    sock.write(log_frame(logdir, 'LOAD', log) + done("INSERT 0 #{good.size}") + ready)
  end
end

def connect_load(fake, **kw) = SmartWire::Client.connect(host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p', **kw)

def outcome
  [:ok, yield]
rescue Exception => e # rubocop:disable Lint/RescueException
  [:err, e]
end
