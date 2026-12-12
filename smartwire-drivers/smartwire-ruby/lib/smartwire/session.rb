# frozen_string_literal: true

require 'json'

# (#983) Session settings (#102). The contract is docs/session-settings.md.
#
# lib/smartwire/session-settings.json is an exact copy of the shared catalog
# smartwire-drivers/session-settings.json (a test fails when they differ).
# A site file named by SMARTWIRE_SESSION_CATALOG replaces or adds rows. This
# module resolves the settings of one connection from the four sources
# (machine file < user file < SMARTWIRE_SESSION_* variables < the connect
# option session:), checks every value against its catalog row, and builds
# the SQL statements. It does no network I/O: Client.connect runs them.
module SmartWire
  module Session
    # A session setting that cannot be used: an unknown or inactive name, a
    # bad value, a bad file. Client.connect raises it before any network
    # I/O, except a failed SET (after login), which closes the connection.
    class SettingError < SmartWire::Error; end

    CATALOG_FILE = File.expand_path('session-settings.json', __dir__)
    ENV_CATALOG = 'SMARTWIRE_SESSION_CATALOG'
    ENV_MACHINE_FILE = 'SMARTWIRE_SESSION_MACHINE_FILE'
    ENV_USER_FILE = 'SMARTWIRE_SESSION_USER_FILE'
    ENV_PREFIX = 'SMARTWIRE_SESSION_'
    RESERVED_ENV = [ENV_CATALOG, ENV_MACHINE_FILE, ENV_USER_FILE].freeze

    # Client settings that this driver implements (s.9.1.2).
    CLIENT_SETTINGS = %w[query_timeout].freeze

    INT_RE = /\A[+-]?[0-9]+\z/.freeze
    NUMBER_RE = /\A[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?\z/.freeze
    OFFSET_RE = %r{(^[+\-0-9])|((^|/)(gmt|utc|ut|uct)[+\-]?[0-9])|[+]}i.freeze
    INT64 = (-(2**63)..(2**63 - 1)).freeze
    BOOL_TRUE = %w[true on 1 yes].freeze
    BOOL_FALSE = %w[false off 0 no].freeze
    TEMPLATE_START = /\A(SET |ALTER SESSION SET )/i.freeze
    TEMPLATE_BANNED = [';', "'", '"', '--', '/*'].freeze
    ENUM_WORD = /\A[A-Za-z0-9_]+\z/.freeze

    # The uid that must own the machine file and the site catalog. Tests
    # replace it.
    class << self
      attr_accessor :machine_file_owner_uid
    end
    self.machine_file_owner_uid = 0

    @lock = Mutex.new
    @shipped = nil   # the shipped rows, once per process (s.9.8)
    @site = {}       # {path => [stat key, rows]}: only the parse is cached (s.9.9.1)
    @zones = nil     # {lower-case name => canonical name}, once per process

    module_function

    # The one name function (section 3): trim, lower case, and '-', '.' and
    # spaces become '_'. Every lookup uses it on both sides.
    def normalise(name) = name.to_s.strip.downcase.tr('-. ', '___')

    def error(text) = SettingError.new(text)

    # ------------------------------------------------------------ catalog

    # The load-time rules of s.2 and s.9.1.2 to s.9.1.4.
    def check_rows(rows, label, path)
      raise error("the session catalog #{label} #{path} has no 'settings' list") unless rows.is_a?(Array)

      rows.each_with_index do |row, i|
        unless row.is_a?(Hash) && row['name'].is_a?(String) && %w[set client].include?(row['apply']) &&
               row['rule_order'].is_a?(Integer) && [true, false].include?(row['is_active']) &&
               (row['aliases'].nil? || row['aliases'].is_a?(Array))
          raise error("the session catalog #{label} #{path}: row #{i} needs name, rule_order, " \
                      "apply ('set' or 'client') and is_active")
        end
        name = row['name']
        bad = ->(why) { error("the session catalog #{label} #{path}: row '#{name}': #{why}") }
        if row['apply'] == 'client' && !CLIENT_SETTINGS.include?(normalise(name))
          raise error("session setting '#{name}': apply=client is not implemented by this driver " \
                      "(the session catalog #{label} #{path})")
        end
        tpl = row['sql_template']
        if row['apply'] == 'set' && (!tpl.nil? || row['is_active'])
          raise bad.call('sql_template must contain {value} exactly once') unless tpl.is_a?(String) && tpl.scan('{value}').size == 1
          raise bad.call('sql_template must start with SET or ALTER SESSION SET') unless tpl.match?(TEMPLATE_START)

          TEMPLATE_BANNED.each { |b| raise bad.call("sql_template must not contain #{b.inspect}") if tpl.include?(b) }
        end
        next unless row['type'] == 'enum'

        (row['allowed'] || []).each do |a|
          raise bad.call("allowed value #{a.inspect} is not a plain word ([A-Za-z0-9_]+)") unless a.is_a?(String) && a.match?(ENUM_WORD)
        end
      end
      rows
    end

    def parse_catalog(text, label, path)
      data = JSON.parse(text)
      check_rows(data.is_a?(Hash) ? data['settings'] : nil, label, path)
    rescue JSON::ParserError, EncodingError => e
      raise error("cannot read the session catalog #{label} #{path}: #{e.message}")
    end

    def shipped_rows
      @shipped ||= begin
        text = File.read(CATALOG_FILE, mode: 'r:UTF-8')
        parse_catalog(text, 'file', CATALOG_FILE).freeze
      rescue SystemCallError, IOError => e
        raise error("cannot read the session catalog file #{CATALOG_FILE}: #{e.message}")
      end
    end

    def stat_key(path)
      [path, File.dirname(File.expand_path(path))].map do |t|
        st = File.lstat(t)
        [st.size, st.mtime.to_r, st.ctime.to_r, st.ino, st.uid, st.mode]
      end
    rescue SystemCallError
      nil
    end

    # The trust check runs on every connect (s.9.9.1); only the parse is
    # cached, by path, size, times, owner and mode.
    def site_rows(path)
      label = "named by #{ENV_CATALOG}"
      text = read_checked(path, 'site catalog', 'machine')
      raise error("cannot read the session catalog #{label} #{path}: the file does not exist") if text.nil?

      key = stat_key(path)
      cached = @site[path]
      return cached[1] if key && cached && cached[0] == key

      rows = parse_catalog(text, label, path).freeze
      @site[path] = [key, rows]
      rows
    end

    def build_index(shipped, site)
      rows = {}
      shipped.each { |r| rows[normalise(r['name'])] = r }
      site.each { |r| rows[normalise(r['name'])] = r } # replace by the same normalised name only
      index = {}
      rows.each_value do |row|
        ([row['name']] + (row['aliases'] || [])).each do |n|
          key = normalise(n)
          other = index[key]
          if other && !other.equal?(row)
            raise error("the session catalog: the name '#{key}' is used by both '#{other['name']}' and '#{row['name']}'")
          end

          index[key] = row
        end
      end
      index
    end

    # A Hash from every normalised name and alias to its row.
    def load_catalog(env = ENV)
      @lock.synchronize do
        site = env[ENV_CATALOG]
        build_index(shipped_rows, site.nil? || site.empty? ? [] : site_rows(site))
      end
    end

    def lookup(index, name, source)
      row = index[normalise(name)]
      raise error("unknown session setting '#{name}' (from #{source})") if row.nil?
      raise error("session setting '#{name}' is not enabled: #{row['reason_excluded']} (from #{source})") unless row['is_active']

      row
    end

    # ------------------------------------------------------------ values

    # Every IANA zone that this client knows: the tzinfo gem when it loads,
    # else the TZif files of the system zone folder (as Python zoneinfo).
    # nil when the client has neither.
    ZONE_DIRS = ['/usr/share/zoneinfo', '/usr/lib/zoneinfo', '/usr/share/lib/zoneinfo', '/etc/zoneinfo'].freeze
    def available_timezones
      @zones ||= begin
        names = begin
          require 'tzinfo'
          TZInfo::Timezone.all_identifiers
        rescue LoadError, StandardError
          nil
        end
        names ||= zone_files
        names&.to_h { |z| [z.downcase, z] }&.freeze
      end
    end

    def zone_files
      dirs = [ENV['TZDIR'], *ZONE_DIRS].compact.reject(&:empty?)
      root = dirs.find { |d| File.directory?(d) }
      return nil if root.nil?

      Dir.glob('**/*', base: root).filter_map do |rel|
        next if rel.start_with?('posix/', 'right/') || %w[posixrules localtime].include?(rel)

        full = File.join(root, rel)
        next unless File.file?(full)

        rel if File.open(full, 'rb') { |f| f.read(4) } == 'TZif'
      rescue SystemCallError, IOError
        nil
      end
    end

    # Check value against the row; return [checked value, SQL literal]. The
    # literal is built from the checked value only (section 5).
    def to_literal(row, value, source)
      kind = row['type']
      name = row['name']
      bad = ->(why) { error("session setting '#{name}': #{why} (from #{source})") }

      raise bad.call("a #{kind} value is needed, not #{value.inspect}") if [true, false].include?(value) && kind != 'bool'
      if kind == 'string'
        raise bad.call("a string is needed, not #{value.inspect}") unless value.is_a?(String)

        text = value
      else
        text = value.to_s.strip
      end

      case kind
      when 'bool'
        flag = if [true, false].include?(value) then value
               elsif BOOL_TRUE.include?(text.downcase) then true
               elsif BOOL_FALSE.include?(text.downcase) then false
               else raise bad.call("#{value.inspect} is not true/false/on/off/1/0/yes/no")
               end
        [flag, flag ? 'TRUE' : 'FALSE']
      when 'int'
        raise bad.call("#{text.length} characters is too long for a number") if text.length > 64 # s.9.9.2
        raise bad.call("#{value.inspect} is not a decimal integer") unless text.match?(INT_RE)

        number = Integer(text, 10)
        raise bad.call("#{value.inspect} does not fit in a 64-bit integer") unless INT64.cover?(number)

        check_range(row, number, bad)
        [number, number.to_s]
      when 'number'
        raise bad.call("#{text.length} characters is too long for a number") if text.length > 64
        raise bad.call("#{value.inspect} is not a decimal number") unless text.match?(NUMBER_RE)

        number = Float(text)
        raise bad.call("#{value.inspect} is not a finite number") unless number.finite?

        check_range(row, number, bad)
        [number, number_literal(number)]
      when 'enum'
        hit = (row['allowed'] || []).find { |a| a.to_s.casecmp?(text) }
        raise bad.call("#{value.inspect} is not one of #{(row['allowed'] || []).join(', ')}") unless hit

        [hit.upcase, hit.upcase]
      when 'string'
        ch = text.each_char.find { |c| !c.between?(' ', '~') }
        raise bad.call("only printable ASCII (0x20..0x7E) is accepted, not #{ch.inspect}") if ch

        limit = row['max_length']
        raise bad.call("#{text.length} characters is more than the maximum #{limit}") if limit && text.length > limit

        [text, "'#{text.gsub("'", "''")}'"]
      when 'timezone'
        raise bad.call("#{value.inspect} is an offset; give an IANA zone name such as Europe/Warsaw") if text.match?(OFFSET_RE)

        canonical =
          case text.downcase
          when 'utc' then 'UTC'
          when 'etc/utc' then 'Etc/UTC'
          else
            zones = available_timezones
            if zones.nil?
              raise bad.call('the time zone cannot be checked: this client has no time zone database ' \
                             '(install the tzinfo and tzinfo-data gems, or the tzdata package)')
            end
            zones[text.downcase] or raise bad.call("#{value.inspect} is not a time zone name that this client knows")
          end
        [canonical, "'#{canonical}'"]
      else
        raise bad.call("the catalog type #{kind.inspect} is not supported by this driver")
      end
    rescue ArgumentError, FloatDomainError, RangeError
      raise bad.call("#{value.inspect} is not a valid #{kind}")
    end

    def check_range(row, number, bad)
      low = row['min']
      high = row['max']
      raise bad.call("#{number} is less than the minimum #{low}") if low && number < low
      raise bad.call("#{number} is more than the maximum #{high}") if high && number > high
    end

    # s.9.9.5: integer digits when integral and below 1e15, else the
    # scientific form of the shortest round-trip digits (1e15, 1.5e20, 1e-7).
    def number_literal(number)
      return number.to_i.to_s if number == number.to_i && number.abs < 1e15

      s = number.abs.to_s # Ruby gives the shortest round-trip digits
      mant, exp = s.split('e')
      point = mant.index('.') || mant.size
      digits = mant.delete('.')
      exp10 = exp.to_i + point - 1
      lead = digits.index(/[1-9]/)
      digits = digits[lead..]
      exp10 -= lead
      digits = digits.sub(/0+\z/, '')
      digits = '0' if digits.empty?
      m = digits.size > 1 ? "#{digits[0]}.#{digits[1..]}" : digits
      "#{number.negative? ? '-' : ''}#{m}e#{exp10}"
    end

    # ------------------------------------------------------------ sources

    def windows? = Gem.win_platform?

    # [machine file, user file]; nil for a file that is switched off or has
    # no base folder (s.9.4). Never a relative path.
    def default_paths(env = ENV)
      if windows?
        base = env['ProgramData'].to_s
        machine = base.empty? ? nil : File.join(base, 'SmartWire', 'session.conf')
        base = env['APPDATA'].to_s
        user = base.empty? ? nil : File.join(base, 'SmartWire', 'session.conf')
      else
        machine = '/etc/smartwire/session.conf'
        base = env['HOME'].to_s
        user = base.empty? ? nil : File.join(base, '.smartwire', 'session.conf')
      end
      machine = env[ENV_MACHINE_FILE].to_s.empty? ? nil : env[ENV_MACHINE_FILE] if env.key?(ENV_MACHINE_FILE)
      user = env[ENV_USER_FILE].to_s.empty? ? nil : env[ENV_USER_FILE] if env.key?(ENV_USER_FILE)
      [machine, user].each do |p|
        raise error("the session file path #{p.inspect} is not absolute") if p && !absolute?(p)
      end
      [machine, user]
    end

    def absolute?(path) = windows? ? path.match?(%r{\A([A-Za-z]:[\\/]|[\\/]{2})}) : path.start_with?('/')

    # Refuse a link (the file or its folder), open the file without
    # following a link, check it through the open descriptor, and read it.
    # The check and the read use one open file, so nobody can swap the file
    # between them. nil when the file does not exist.
    def read_checked(path, kind, trust = kind)
      begin
        lst = File.lstat(path)
      rescue Errno::ENOENT
        return nil
      rescue SystemCallError => e
        raise error("cannot read the #{kind} session file #{path}: #{e.message}")
      end
      # Windows: the owner and the ACL of the file and its folder must be
      # checked (s.4.1, s.9.5). This driver cannot read them yet, so it
      # refuses the file and never reads it unchecked (fail closed).
      if windows?
        raise error("the #{kind} session file #{path} is refused: this driver cannot check the owner and the " \
                    'ACL of a file on Windows; give the settings in SMARTWIRE_SESSION_* variables or the ' \
                    "connect option session:, or switch the file off (#{trust == 'user' ? ENV_USER_FILE : ENV_MACHINE_FILE}=)")
      end
      raise error("the #{kind} session file #{path} is refused: it is a symbolic link") if lst.symlink?

      folder = File.dirname(File.expand_path(path))
      begin
        raise error("the #{kind} session file #{path} is refused: its folder #{folder} is a symbolic link") if File.lstat(folder).symlink?
      rescue SystemCallError => e
        raise error("cannot read the folder of the #{kind} session file #{path}: #{e.message}")
      end
      flags = File::RDONLY
      flags |= File::NOFOLLOW if File.const_defined?(:NOFOLLOW)
      flags |= File::CLOEXEC if File.const_defined?(:CLOEXEC)
      begin
        File.open(path, flags) do |f|
          check_owner(path, f.stat, kind, trust)
          f.read.force_encoding(Encoding::UTF_8)
        end
      rescue SystemCallError, IOError => e
        raise error("cannot read the #{kind} session file #{path}: #{e.message}")
      end
    end

    # st is the stat of the open file. Numeric uid only (s.9.5): a machine
    # file (and the site catalog) belongs to root; a user file to the
    # current uid or root. Neither may be group- or world-writable.
    def check_owner(path, st, kind, trust)
      raise error("the #{kind} session file #{path} is refused: it is not a regular file") unless st.file?
      raise error("the #{kind} session file #{path} is refused: it is group-writable or world-writable") if (st.mode & 0o022).nonzero?

      want = trust == 'machine' ? [machine_file_owner_uid] : [Process.euid, machine_file_owner_uid]
      return if want.include?(st.uid)

      raise error("the #{kind} session file #{path} is refused: it is owned by uid #{st.uid}, not " \
                  "#{trust == 'machine' ? 'root' : 'the current user'}")
    end

    SECTION_RE = /\A\[(.+)\]\z/.freeze

    def section_matches?(section, host, port, database)
      m = /\A(.+):([0-9]+)\/(.+)\z/.match(section.strip) or return false
      m[1].casecmp?(host.to_s) && m[2].to_i == port.to_i && m[3].casecmp?(database.to_s)
    end

    # The INI text as [[header, line, {key => value}]] in file order. '#' and
    # ';' start a comment line; '=' separates key and value; keys are lower
    # case (as configparser); a key or a section given twice is an error.
    def parse_ini(text, kind, path)
      sections = []
      current = nil
      text.each_line.with_index(1) do |raw, n|
        line = raw.strip
        next if line.empty? || line.start_with?('#', ';')

        if (m = SECTION_RE.match(line))
          if sections.any? { |s| s[0] == m[1] }
            raise error("cannot parse the #{kind} session file #{path}: line #{n}: section '#{m[1]}' is given twice")
          end

          current = [m[1], n, {}]
          sections << current
          next
        end
        raise error("cannot parse the #{kind} session file #{path}: line #{n}: no [section] header before it") if current.nil?

        k, sep, v = line.partition('=')
        key = k.strip.downcase
        raise error("cannot parse the #{kind} session file #{path}: line #{n}: not 'key = value'") if sep.empty? || key.empty?
        if current[2].key?(key)
          raise error("cannot parse the #{kind} session file #{path}: line #{n}: key '#{key}' is given twice in [#{current[0]}]")
        end

        current[2][key] = v.strip
      end
      sections
    rescue ArgumentError => e # invalid UTF-8 bytes
      raise error("cannot read the #{kind} session file #{path}: #{e.message}")
    end

    # [[section, {key => value}]] for this target: [default] first, then the
    # matching [host:port/database] section. Each section is its own source
    # (s.9.2). A missing file gives [].
    def read_file(path, kind, host, port, database)
      text = read_checked(path, kind)
      return [] if text.nil?

      sections = parse_ini(text, kind, path)
      out = sections.select { |s| s[0].strip.casecmp?('default') }.map { |s| [s[0], s[2]] }
      targets = sections.select { |s| section_matches?(s[0], host, port, database) }
      if targets.size > 1
        raise error("the #{kind} session file #{path}: sections [#{targets[0][0]}] (line #{targets[0][1]}) and " \
                    "[#{targets[1][0]}] (line #{targets[1][1]}) both match this connection")
      end
      out + targets.map { |s| [s[0], s[2]] }
    end

    # The settings of one connection, after precedence (section 4):
    # [[row, checked value, literal, source]] in rule_order.
    def resolve(host, port, database, session = nil, env = ENV)
      index = load_catalog(env)
      machine, user = default_paths(env)
      sources = []
      [[machine, 'machine'], [user, 'user']].each do |path, kind|
        next unless path

        read_file(path, kind, host, port, database).each do |section, values|
          sources << ["#{kind} file #{path} [#{section}]", values]
        end
      end
      env_values = {}
      env.each do |k, v|
        env_values[k[ENV_PREFIX.size..]] = v if k.start_with?(ENV_PREFIX) && !RESERVED_ENV.include?(k)
      end
      sources << ["environment #{ENV_PREFIX}*", env_values]
      unless session.nil?
        raise error("connect(session: ...) must be a Hash, not #{session.class}") unless session.is_a?(Hash)

        sources << ['connect(session: ...)', session]
      end

      chosen = {}
      sources.each do |source, values|
        seen = {}
        values.each do |name, value|
          row = lookup(index, name, source)
          key = normalise(row['name'])
          if seen.key?(key)
            raise error("session setting '#{row['name']}' is given twice in #{source} (as '#{seen[key]}' and '#{name}')")
          end

          seen[key] = name
          chosen[key] = [row, value, source]
        end
      end
      chosen.values.map { |row, value, source| [row, *to_literal(row, value, source), source] }
            .sort_by { |r| r[0]['rule_order'] }
    end

    # [[row, sql, checked value, source]] for each 'set' row.
    # (#1026) The literal goes in with the block form of sub. The String
    # form reads \' \` \& \0 and \\ in the replacement as back-references,
    # so a value with "\'" put the end of the template into the literal and
    # a second statement into the SQL text.
    def statements(resolved)
      resolved.select { |r| r[0]['apply'] == 'set' }
              .map { |row, checked, literal, source| [row, row['sql_template'].sub('{value}') { literal }, checked, source] }
    end
  end
end
