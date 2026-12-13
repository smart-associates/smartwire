# frozen_string_literal: true

require 'json'

# (#1017) The catalog API and the DDL reconstruction of the Ruby driver.
#
# Every catalog query and every DDL rule is DATA: a row of
# lib/smartwire/catalog-queries.json, a byte-equal copy of the shared file
# smartwire-drivers/catalog-queries.json (the gate
# packaging/tests/test_catalog_queries_943.py fails when they differ). This
# file holds no catalog SQL. A new or changed row changes the behaviour with
# no change of this code: Catalog#query runs any key of the file.
#
#   cat = client.catalog
#   cat.tables(schema: 'ADMIN')                  # Array of Hash, one per table
#   cat.columns('ORDERS', schema: 'ADMIN')
#   puts cat.ddl(:table, 'ORDERS', schema: 'ADMIN')
#
# Rules (the same as the reference reader packaging/catalog_queries.py):
# - A name is the name exactly as NPS stores it: an unquoted name is upper
#   case. The driver does not fold the case.
# - A value is bound through the '?' parameters of the driver (a quoted
#   literal, NUL refused). An identifier is quoted here ('"' doubled).
# - A failed read raises. No row of a query with empty_means 'not_found'
#   raises CatalogError (no such object): it is never an empty list.
module SmartWire
  # (#1017) A catalog read that cannot give a true answer: no such object, a
  # missing or unknown parameter, a guard of a DDL rule, an answer whose
  # columns are not the columns of the catalog row, or a catalog file that
  # is not valid.
  class CatalogError < Error; end

  # (#1111) No such object: a query with empty_means 'not_found' gave no
  # row, or the schema of an export is not there. It is a CatalogError.
  class ObjectNotFoundError < CatalogError; end

  class Catalog
    FILE = File.expand_path('catalog-queries.json', __dir__)

    FALSE_TEXTS = ['', 'f', 'false', '0', 'no'].freeze
    # {FROM}, {FROM:_v_view} and {IDENT:name}, found in ONE pass: a value
    # that one placeholder put in is never scanned again, so a database
    # named "{IDENT:schema}" stays inside its quotes.
    SQL_PLACEHOLDER = /\{FROM(?::(_v_[a-z0-9_]+))?\}|\{IDENT:([a-z_][a-z0-9_]*)\}/.freeze
    DDL_PLACEHOLDER = /\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\}/.freeze
    PARAM_KINDS = %w[value like int identifier].freeze
    # The parsed files by path. A file is read once for each process.
    DOCUMENTS = {} # rubocop:disable Style/MutableConstant
    DOC_LOCK = Mutex.new

    class << self
      # The parsed catalog file. path: another file (tests, a site copy).
      # A file that cannot be read or is not the expected JSON raises: a
      # catalog with no rows must never read as "no objects".
      def document(path = FILE)
        DOC_LOCK.synchronize { DOCUMENTS[path] ||= load_document(path) }
      end

      def quote_ident(name)
        text = name.to_s
        # An empty database name must not mean "the current database".
        raise CatalogError, 'an identifier is empty' if text.empty?
        raise CatalogError, 'an identifier holds a NUL byte' if text.include?("\0")

        %("#{text.gsub('"', '""')}")
      end

      def quote_literal(text)
        text = text.to_s
        raise CatalogError, 'a text value holds a NUL byte' if text.include?("\0")

        "'#{text.gsub("'", "''")}'"
      end

      # 'Release 7.2.1.11-P2 [Build 7]' or '11.2.1.10' gives [11, 2, 1, 10].
      def parse_version(text)
        m = text.to_s.split('Release', 2).last.match(/\d+(?:\.\d+)*/)
        raise CatalogError, "no NPS version in #{text.inspect}" unless m

        m[0].split('.').map(&:to_i)
      end

      # A LIKE pattern that matches the name as such: a backslash goes
      # before each '_', '%' and backslash (NPS LIKE takes the backslash as
      # the escape character; the character comes from the catalog file).
      def like_exact(name, path = FILE)
        esc = document(path).fetch('parameter_contract').fetch('like_escape')
        name.to_s.gsub(/[_%#{Regexp.escape(esc)}]/) { |ch| esc + ch }
      end

      private

      def load_document(path)
        doc = JSON.parse(File.read(path, encoding: 'UTF-8'))
        unless doc.is_a?(Hash) && doc['queries'].is_a?(Array) && !doc['queries'].empty? &&
               doc['ddl'].is_a?(Hash) && doc['ddl']['objects'].is_a?(Array) &&
               doc['parameter_contract'].is_a?(Hash)
          raise CatalogError, "the catalog file #{path} has no queries, DDL objects or parameter contract"
        end

        deep_freeze(doc)
      rescue SystemCallError, JSON::ParserError, EncodingError => e
        raise CatalogError, "the catalog file #{path} cannot be read: #{e.message}"
      end

      def deep_freeze(obj)
        case obj
        when Hash then obj.each_value { |v| deep_freeze(v) }
        when Array then obj.each { |v| deep_freeze(v) }
        end
        obj.freeze
      end
    end

    # conn: a SmartWire::Client or a SmartWire::Pool::Lease (anything with
    # query_params). file: the catalog file (the shipped copy by default).
    def initialize(conn, file: FILE)
      @conn = conn
      @file = file
      @doc = self.class.document(file)
      @version = nil
    end

    # The NPS version of the server as numbers, for example [11, 2, 1, 10].
    # Read once for each Catalog with the 'nps_version' row.
    def server_version
      @version ||= begin
        row = pick(@doc['queries'].select { |q| q['key'] == 'nps_version' }, nil, "query 'nps_version'")
        rows = run(row, {})
        raise CatalogError, 'the server gave no version row' if rows.empty?

        self.class.parse_version(rows.first.values.first)
      end
    end

    # The keys of the catalog file that #query can run.
    def query_keys = @doc['queries'].map { |q| q['key'] }.uniq

    # The object kinds of the catalog file that #ddl can render.
    def ddl_kinds = @doc['ddl']['objects'].map { |o| o['object'] }.uniq

    # Run the catalog query of a key. params: the parameters of the row by
    # name (String or Symbol); nil means "not given" and takes the default
    # of the row. Returns an Array of Hash with the column names of the
    # row as Symbols. all_databases: read the cross-database view of the
    # row when it has one; when NPS refuses that view, read the view of
    # each database (a database that cannot be read raises).
    def query(key, params = {}, all_databases: false, **more)
      row = query_row(key.to_s)
      given = stringify(params).merge(stringify(more))
      return run_all_databases(row, given) if all_databases

      check_rows(row, run(row, given))
    end

    # ---- the named readers: thin wrappers that only name the parameters ----
    # A pattern is a LIKE pattern ('%' and '_' are wildcards; see
    # Catalog.like_exact). nil means every name.

    def databases(pattern = nil) = query('databases', database_pattern: pattern)

    def schemas(pattern = nil, database: nil, min_schemaid: nil, all_databases: false)
      query('schemas', { database: database, schema_pattern: pattern, min_schemaid: min_schemaid },
            all_databases: all_databases)
    end

    def tables(pattern = nil, schema: nil, type: nil, database: nil, min_objid: nil, all_databases: false)
      query('tables', { database: database, schema_pattern: schema, table_pattern: pattern, objtype_pattern: type,
                        min_objid: min_objid }, all_databases: all_databases)
    end

    def views(pattern = nil, schema: nil, database: nil, min_objid: nil, all_databases: false)
      query('views', { database: database, schema_pattern: schema, view_pattern: pattern, min_objid: min_objid },
            all_databases: all_databases)
    end

    # The columns of one table, view or sequence. No such relation raises.
    def columns(relation, schema:, database: nil)
      query('columns', database: database, schema: schema, relation: relation)
    end

    def procedures(pattern = nil, schema: nil, database: nil)
      query('procedures', database: database, schema_pattern: schema, procedure_pattern: pattern)
    end

    def synonyms(pattern = nil, schema: nil, database: nil, all_databases: false)
      query('synonyms', { database: database, schema_pattern: schema, synonym_pattern: pattern },
            all_databases: all_databases)
    end

    def sequences(pattern = nil, schema: nil, database: nil, min_objid: nil, all_databases: false)
      query('sequences', { database: database, schema_pattern: schema, sequence_pattern: pattern,
                           min_objid: min_objid }, all_databases: all_databases)
    end

    # The storage of each table and external table: allocated_bytes,
    # used_bytes and skew. They are nil for a table with no data on disk:
    # nil means "no storage", never 0. include_system: also the system
    # tables (min_objid 0).
    def table_sizes(pattern = nil, schema: nil, database: nil, include_system: false)
      query('table_sizes', system_params({ database: database, schema_pattern: schema, table_pattern: pattern },
                                         :min_objid, include_system))
    end

    # The sessions. A user without the ADMIN privilege sees only some
    # sessions: a short list is a valid answer, not an error.
    def sessions(user_pattern: nil, database_pattern: nil)
      query('sessions', user_pattern: user_pattern, database_pattern: database_pattern)
    end

    # The queries that run now. An empty list is a valid answer.
    def running_queries = query('running_queries')

    # The recent queries, newest first. NPS keeps only the recent ones. A
    # user without the ADMIN privilege gets the rows of other users with
    # qh_user, qh_database and qh_sql nil; a pattern skips them.
    def query_history(user_pattern: nil, database_pattern: nil)
      query('query_history', user_pattern: user_pattern, database_pattern: database_pattern)
    end

    # The users. Without the ADMIN privilege: only the own user.
    def users(pattern = nil) = query('users', user_pattern: pattern)

    # The groups that the user may see.
    def groups(pattern = nil) = query('groups', group_pattern: pattern)

    # The (groupname, username) pairs of the groups.
    def group_members(group_pattern: nil, user_pattern: nil)
      query('group_members', group_pattern: group_pattern, user_pattern: user_pattern)
    end

    # The user-defined functions, one row for each signature.
    # include_system: also the built-in functions.
    def functions(pattern = nil, schema: nil, database: nil, include_system: false)
      query('functions', system_params({ database: database, schema_pattern: schema, function_pattern: pattern },
                                       :min_objid, include_system))
    end

    # The user-defined aggregates, one row for each signature.
    def aggregates(pattern = nil, schema: nil, database: nil, include_system: false)
      query('aggregates', system_params({ database: database, schema_pattern: schema, aggregate_pattern: pattern },
                                        :min_objid, include_system))
    end

    # A search across the object types of a database: tables, external
    # tables, views, sequences, synonyms, procedures and more (objtype).
    def objects(pattern = nil, schema: nil, type: nil, database: nil, include_system: false)
      query('objects', system_params({ database: database, schema_pattern: schema, object_pattern: pattern,
                                       objtype_pattern: type }, :min_objid, include_system))
    end

    # The plain views only (objtype 'VIEW'): never a materialized, system
    # or management view. The DDL export lists views with it.
    def plain_views(pattern = nil, schema: nil, database: nil)
      query('plain_views', database: database, schema_pattern: schema, view_pattern: pattern)
    end

    # The options of one external table: an Array with one Hash (dataobject
    # and each option of the USING clause). No such table raises
    # ObjectNotFoundError.
    def external_table(relation, schema:, database: nil)
      query('external_table', database: database, schema: schema, relation: relation)
    end

    # The keys of one table: { primary_key:, unique_keys:, foreign_keys:,
    # referencing_keys: }, each an Array of Hash with one row per key
    # column. No such table raises: a wrong name must not read as "no keys".
    def keys(relation, schema:, database: nil)
      names = { database: database, schema: schema, relation: relation }
      query('table', names)
      %w[primary_key unique_keys foreign_keys referencing_keys].to_h { |k| [k.to_sym, query(k, names)] }
    end

    # The CREATE statement text of one object: the statements of
    # #ddl_statements, joined with a newline.
    #   ddl(:table, 'ORDERS', schema: 'ADMIN')
    #   ddl(:procedure, 'P', schema: 'ADMIN', arguments: '(INTEGER)')
    #   ddl(:sequence, 'S', schema: 'ADMIN', database: 'DB')
    def ddl(kind, name, **params) = ddl_statements(kind, name, **params).join("\n")

    # The DDL statements of one object, in order, each with its terminator.
    # kind: an object of the DDL rules ('table', 'view', 'procedure',
    # 'synonym', 'sequence', or one that a later file adds). name: the
    # object name; the other parameters of the rule go by name.
    def ddl_statements(kind, name, **params)
      kind = kind.to_s
      obj = pick(@doc['ddl']['objects'].select { |o| o['object'] == kind }, server_version, "DDL object #{kind.inspect}")
      given = stringify(params)
      name_param = ddl_name_param(obj, given)
      given[name_param] = name
      render_ddl(obj, kind, checked_params(obj['params'], given, "DDL object #{kind.inspect}"))
    end


    # The DDL of the objects of one schema, as an Array of statements in the
    # order in which they must run. The order is DATA: the active rows of
    # the section ddl.export of the file, by rule_order, for the server
    # version. The export holds six kinds: sequence, table, external_table,
    # view, procedure and synonym. It does not export functions,
    # aggregates, libraries or materialized views, and a schema that holds
    # them is not an error.
    #
    # schema: the name as NPS stores it (upper case unless it was quoted).
    # A schema that does not exist, or a name in the wrong case, raises
    # ObjectNotFoundError. database nil: the current database. objects: an
    # Array of kinds, for example %w[table view] (case does not matter); a
    # String, an empty Array or an unknown kind raises CatalogError. A rule
    # that refuses a listed object, or a listed object that is gone, raises
    # a CatalogError that names the object: the call never returns a partial
    # export. An existing schema with no object of the six kinds gives [].
    #   export_ddl('ADMIN', objects: %w[table view])
    def export_ddl(schema, database: nil, objects: nil)
      raise CatalogError, 'the DDL export needs a schema name' unless schema.is_a?(String) && !schema.empty?

      version = server_version
      args = { 'schema' => schema, 'database' => database }
      rows = export_rows(version, objects)
      check = export_section['schema_check']
      raise CatalogError, 'the catalog file has no ddl.export schema_check' unless check.is_a?(Hash)

      found = run_key(check['list_query'], export_list_params(version, check, args))
      # The list query matches with LIKE; the check needs the exact name, so
      # an empty export never stands for a schema that is not there.
      unless found.any? { |r| r[check['match_field'].to_sym] == schema }
        where = database.nil? ? '' : " in database #{database.inspect}"
        raise ObjectNotFoundError, "the DDL export found no schema #{schema.inspect}#{where}: no such schema " \
                                   '(NPS keeps names in upper case unless they were quoted)'
      end
      rows.flat_map { |row| export_kind(version, row, args) }
    end

    private

    def system_params(params, name, include_system)
      # min_objid 0 lists the system objects too.
      params[name] = 0 if include_system
      params
    end

    def export_section
      export = @doc['ddl']['export']
      unless export.is_a?(Hash) && export['order'].is_a?(Array)
        raise CatalogError, 'the catalog file has no ddl.export order'
      end

      export
    end

    # The rows of ddl.export.order for the server version, in rule_order.
    # A kind of the filter with no row is an error: the export must not
    # leave a kind out in silence.
    def export_rows(version, kinds)
      rows = export_section['order'].sort_by { |r| r['rule_order'] }
                                    .select { |r| r['is_active'] == true && in_range?(r, version) }
      return rows if kinds.nil?

      unless kinds.is_a?(Array) && kinds.all? { |k| k.is_a?(String) || k.is_a?(Symbol) }
        raise CatalogError, "objects must be an Array of DDL kinds, for example %w[table view]"
      end

      kinds = kinds.map { |k| k.to_s.downcase }
      # An empty filter exports nothing: that is a caller error, not an empty schema.
      raise CatalogError, 'objects is empty: give at least one DDL kind, or nil for every kind' if kinds.empty?

      missing = (kinds - rows.map { |r| r['object'] }).uniq.sort
      unless missing.empty?
        raise CatalogError, "the DDL export has no active row for #{missing.join(', ')} on NPS #{version.join('.')}"
      end

      rows.select { |r| kinds.include?(r['object']) }
    end

    # The parameters of the list query of an export row or of the
    # schema_check. A schema that goes to a LIKE parameter is escaped, so
    # that the schema MY_S does not also list the objects of MYXS.
    def export_list_params(version, row, args)
      defs = pick(@doc['queries'].select { |q| q['key'] == row['list_query'] }, version,
                  "query #{row['list_query'].inspect}")['params']
      kinds = defs.to_h { |p| [p['name'], p['kind']] }
      params = (row['list_values'] || {}).dup
      (row['list_args'] || {}).each do |pname, arg|
        value = args.fetch(arg)
        next if value.nil?

        params[pname] = kinds[pname] == 'like' ? self.class.like_exact(value, @file) : value
      end
      params
    end

    def run_key(key, params)
      row = query_row(key)
      check_rows(row, run(row, params))
    end

    def export_kind(version, row, args)
      listed = run_key(row['list_query'], export_list_params(version, row, args))
      if row['sort_field']
        field = row['sort_field'].to_sym
        # sort_by is not stable: the index keeps the order of the list.
        listed = listed.each_with_index.sort_by { |r, i| [r.fetch(field), i] }.map(&:first)
      end
      listed.flat_map do |item|
        ddl_params = row['ddl_params'].to_h { |p, f| [p, item.fetch(f.to_sym)] }
        begin
          obj = pick(@doc['ddl']['objects'].select { |o| o['object'] == row['object'] }, version,
                     "DDL object #{row['object'].inspect}")
          render_ddl(obj, row['object'], checked_params(obj['params'], ddl_params, "DDL object #{row['object'].inspect}"))
        rescue CatalogError => e
          # A refused or vanished object stops the export and names the
          # object: a skip would give a schema with a hole.
          shown = ddl_params.compact.sort.map { |k, v| "#{k}=#{v.inspect}" }.join(', ')
          raise e.class, "DDL export of #{row['object']} #{shown}: #{e.message}"
        end
      end
    end

    def stringify(hash) = hash.to_h { |k, v| [k.to_s, v] }

    # The parameter of a DDL rule that holds the object name: the one with
    # the name of the object kind (view, procedure, synonym, sequence), else
    # the one required parameter that is not the database or the schema and
    # that the caller did not give by name (relation, for a table).
    def ddl_name_param(obj, given)
      names = obj['params'].map { |p| p['name'] }
      return obj['object'] if names.include?(obj['object']) && !given.key?(obj['object'])

      free = obj['params'].select { |p| p['required'] }.map { |p| p['name'] } - %w[database schema] - given.keys
      return free.first if free.size == 1

      raise CatalogError, "DDL object #{obj['object'].inspect}: the rule does not show which parameter is the " \
                          "object name; its parameters are #{names.join(', ')}"
    end

    # ---- rows of the file -------------------------------------------------

    def in_range?(row, version)
      lo = row['min_nps']
      hi = row['max_nps']
      # A bound compares on as many numbers as it has: max_nps "7.2" holds 7.2.1.11.
      if lo
        b = self.class.parse_version(lo)
        return false if (version.first(b.size) <=> b).negative?
      end
      if hi
        b = self.class.parse_version(hi)
        return false if (version.first(b.size) <=> b).positive?
      end
      true
    end

    # The first active row in rule_order whose version range holds the
    # server version. version nil: the row that reads the version itself.
    def pick(rows, version, what)
      rows.sort_by { |r| r['rule_order'] }.each do |row|
        return row if row['is_active'] == true && (version.nil? || in_range?(row, version))
      end
      on = version ? " on NPS #{version.join('.')}" : ''
      raise CatalogError, "the catalog file has no active row for #{what}#{on}"
    end

    def query_row(key)
      pick(@doc['queries'].select { |q| q['key'] == key }, key == 'nps_version' ? nil : server_version,
           "query #{key.inspect}")
    end

    # ---- SQL building -----------------------------------------------------

    # The values of the parameters of a row by name. An unknown parameter
    # and a missing required one raise: never a NULL bind, which gives
    # "schema LIKE NULL", no rows, and reads as "no tables".
    def checked_params(defs, given, what)
      names = defs.map { |p| p['name'] }
      unknown = given.keys - names
      raise CatalogError, "#{what} has no parameter #{unknown.sort.join(', ')}" unless unknown.empty?

      defs.to_h do |p|
        name = p['name']
        raise CatalogError, "#{what}: the parameter #{name.inspect} has the unknown kind #{p['kind'].inspect}" unless PARAM_KINDS.include?(p['kind'])

        v = given[name]
        v = p['default'] if v.nil?
        raise CatalogError, "#{what} needs the parameter #{name.inspect}" if v.nil? && p['required']

        unless v.nil?
          v = v.to_s if v.is_a?(Symbol)
          case p['kind']
          when 'int' then v = int_param(v, what, name)
          when 'identifier' then nil # quote_ident refuses an empty name and a NUL byte
          else
            raise CatalogError, "#{what}: the parameter #{name.inspect} must be a String, got #{v.class}" unless v.is_a?(String)
          end
        end
        [name, v]
      end
    end

    def int_param(v, what, name)
      return v if v.is_a?(Integer)
      return v.to_i if v.is_a?(String) && v.match?(/\A-?\d{1,18}\z/)

      raise CatalogError, "#{what}: the parameter #{name.inspect} must be an integer, got #{v.inspect}"
    end

    # [sql, values]: the SQL of the row with {FROM} and {IDENT:x} filled and
    # each :name replaced by '?', and the values in that order. view: the
    # view that {FROM} names (the cross-database view when given).
    def build(row, given, view: nil)
      what = "query #{row['key'].inspect}"
      values = checked_params(row['params'], given, what)
      sql = row['sql'].gsub(SQL_PLACEHOLDER) do
        from_view = Regexp.last_match(1)
        ident = Regexp.last_match(2)
        if ident
          v = values[ident]
          raise CatalogError, "#{what} needs the identifier #{ident.inspect}" if v.nil?

          self.class.quote_ident(v)
        else
          db = view ? nil : values['database']
          (db.nil? ? '' : "#{self.class.quote_ident(db)}..") + (from_view || view || row['view'].to_s)
        end
      end
      out = +''
      ordered = []
      last = 0
      named_params(sql) do |from, to, name|
        raise CatalogError, "#{what} uses :#{name}, which is not in its params" unless values.key?(name)

        out << sql[last...from] << '?'
        ordered << values[name]
        last = to
      end
      out << sql[last..]
      [out, ordered]
    end

    # Yield [start, end, name] for each :name outside literals, quoted
    # names and :: casts.
    def named_params(sql)
      i = 0
      n = sql.length
      while i < n
        ch = sql[i]
        if ch == "'" || ch == '"'
          j = i + 1
          while j < n
            if sql[j] == ch
              if sql[j + 1] == ch # '' or "" inside the text
                j += 2
                next
              end
              break
            end
            j += 1
          end
          i = j + 1
        elsif ch == ':' && sql[i + 1] == ':' # a cast such as '0'::NUMERIC
          i += 2
        elsif ch == ':' && (m = sql[(i + 1)..].match(/\A[A-Za-z_][A-Za-z0-9_]*/))
          yield i, i + 1 + m[0].length, m[0]
          i += 1 + m[0].length
        else
          i += 1
        end
      end
    end

    # ---- running ----------------------------------------------------------

    # Run one row and return its rows as Hashes. The answer must have the
    # columns of the row, in order: an answer with other columns is not the
    # catalog data that the caller asked for.
    def run(row, given, view: nil)
      sql, values = build(row, given, view: view)
      res = values.empty? ? @conn.query(sql) : @conn.query_params(sql, values)
      unless res.respond_to?(:columns) && res.respond_to?(:rows) && res.row_set?
        raise CatalogError, "query #{row['key'].inspect} gave no row set"
      end

      want = row['columns']
      got = res.columns.map { |c| c.name.to_s.downcase }
      unless got == want
        raise CatalogError, "query #{row['key'].inspect} gave the columns #{got.join(', ')}, " \
                            "and the catalog row lists #{want.join(', ')}"
      end
      syms = want.map(&:to_sym)
      res.rows.map { |r| syms.zip(r).to_h }
    end

    # The empty_means of the row: no row where it is 'not_found' is an
    # error (no such object), never an empty answer.
    def check_rows(row, rows)
      if rows.empty? && row['empty_means'] != 'empty'
        raise ObjectNotFoundError, "query #{row['key'].inspect} found no row: no such object"
      end

      rows
    end

    # One query for all databases through the cross-database view. NPS
    # refuses that view to a user without the right ("Permission denied"):
    # then read the view of each database. Any other error goes on, and a
    # database that cannot be read raises with its name: a partial list
    # must never read as the whole list.
    def run_all_databases(row, given)
      what = "query #{row['key'].inspect}"
      raise CatalogError, "#{what} has no cross-database view" unless row['xdb_view']
      raise CatalogError, "#{what}: give either database or all_databases, not both" unless given['database'].nil?

      begin
        return run(row, given, view: row['xdb_view'])
      rescue CatalogError
        raise
      rescue Error => e
        raise unless e.message.match?(/permission denied/i)
      end
      rows = []
      databases.each do |db|
        name = db.fetch(:database)
        begin
          rows.concat(run(row, given.merge('database' => name)))
        rescue CatalogError
          raise
        rescue Error => e
          raise CatalogError, "#{what}: the database #{name.inspect} cannot be read (#{e.message}); " \
                              'no list was returned, because it would not be complete'
        end
      end
      rows
    end

    # ---- DDL rendering (the rules of ddl._about in the file) ---------------

    def true?(v)
      case v
      when nil then false
      when true, false then v
      when Numeric then !v.zero?
      else !FALSE_TEXTS.include?(v.to_s.strip.downcase)
      end
    end

    # 'if_set': a value is there. DEFAULT 0 is set although '0' is not true.
    def set?(v) = !v.nil? && v.to_s != ''

    def passes?(spec, get)
      return false if spec['if'] && !true?(get.call(spec['if']))
      return false if spec['if_set'] && !set?(get.call(spec['if_set']))

      true
    end

    def fmt(template, lookup)
      template.gsub(DDL_PLACEHOLDER) do
        v = lookup.call(Regexp.last_match(1))
        case Regexp.last_match(2)
        when 'ident' then self.class.quote_ident(v)
        when 'literal' then self.class.quote_literal(v)
        else v.nil? ? '' : value_text(v)
        end
      end
    end

    # A raw field in a template. A typed client gives Ruby values: write
    # them as NPS does.
    def value_text(v)
      return v.to_s('F').sub(/\.0\z/, '') if defined?(BigDecimal) && v.is_a?(BigDecimal)

      v.to_s
    end

    # A field comes from the lists of the group, then the parts of the
    # clause, then the current row, the object row and the parameters.
    def lookup(clause, row, obj_row, params, extra)
      parts = clause['parts'] || {}
      get = lambda do |name|
        next extra[name] if extra.key?(name)

        if parts.key?(name)
          part = parts[name]
          next fmt(passes?(part, get) ? part['then'] : part['else'].to_s, get)
        end
        src = [row, obj_row].compact.find { |h| h.key?(name.to_sym) }
        next src[name.to_sym] if src
        next params[name] if params.key?(name)

        raise CatalogError, "DDL field #{name.inspect} is not in the row, the object row or the parameters"
      end
      get
    end

    def render_ddl(obj, kind, params)
      term = @doc['ddl'].fetch('statement_terminator')
      shown = params.compact
      rows = obj['sources'].to_h do |src, key|
        qrow = query_row(key)
        names = qrow['params'].map { |p| p['name'] }
        begin
          [src, check_rows(qrow, run(qrow, params.select { |k, _| names.include?(k) }))]
        rescue CatalogError => e
          raise e.class, "no #{kind} #{shown.inspect}: #{e.message}"
        end
      end
      found = rows.fetch(obj['object_source'])
      # Two object rows must not give the DDL of one of them.
      raise CatalogError, "#{kind} #{shown.inspect}: #{found.size} object rows, not 1" unless found.size == 1

      obj_row = found.first
      (obj['guards'] || []).each do |g|
        v = obj_row[g['field'].to_sym]
        next unless (g.key?('in') && !g['in'].include?(v)) || (g['set'] && !set?(v))

        raise CatalogError, "#{kind} #{shown.inspect}: #{g['field']} is #{v.inspect}: #{g['reason']}"
      end
      statements = []
      current = nil
      obj['clause_order'].each do |cname|
        clause = obj['clauses'].fetch(cname)
        src_rows = (clause['source'] ? rows.fetch(clause['source']) : [obj_row])
                   .select { |r| passes?(clause, ->(f) { r[f.to_sym] }) }
        items = clause_items(clause, src_rows, obj_row, params)
        if !items.empty?
          if clause['source'] && clause['new_statement']
            items.each { |t| statements << "#{clause['prefix']}#{t}#{clause['suffix']}" }
            current = nil
            next
          end
          text = "#{clause['prefix']}#{items.join(clause['separator'].to_s)}#{clause['suffix']}"
        elsif clause['source'] && clause.key?('if_empty')
          text = clause['if_empty']
        else
          next
        end
        if clause['new_statement'] || current.nil?
          statements << text.dup
          current = statements.size - 1
        else
          statements[current] << text
        end
      end
      statements.map { |s| s.rstrip.end_with?(term) ? s : s.sub(/\n+\z/, '') + term }
    end

    def clause_items(clause, src_rows, obj_row, params)
      gb = clause['group_by']
      unless gb
        return src_rows.map { |r| fmt(clause['template'], lookup(clause, r, obj_row, params, {})) }
      end

      groups = src_rows.group_by { |r| gb == '*' ? '*' : r[gb.to_sym] }
      groups.values.map do |grp|
        extra = (clause['lists'] || {}).to_h do |list, field|
          [list, grp.map { |r| self.class.quote_ident(r.fetch(field.to_sym)) }.join(', ')]
        end
        fmt(clause['template'], lookup(clause, grp.first, obj_row, params, extra))
      end
    end
  end
end
