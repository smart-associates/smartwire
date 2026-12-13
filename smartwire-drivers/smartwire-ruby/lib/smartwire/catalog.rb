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
# - A name follows the SQL rule (contract section 5.1, the section
#   identifier_folds of the file). A plain name folds to the identifier_case
#   of the server: cat.tables(schema: 'admin') lists ADMIN. A name in double
#   quotes keeps its case ('"MixedCase"'; "" is one quote). The generic
#   Catalog#query does not fold: it takes a name as NPS stores it.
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
    # The fold of identifier_folds.rows by its name in the file.
    FOLD_OPS = { 'upper' => :upcase, 'lower' => :downcase }.freeze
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

      # (#1121) The fold of a name, as an SQL statement reads it. THE one
      # fold function of the driver: the catalog and the bulk load use it.
      # doc: the parsed catalog file (Catalog.document). server_case: the
      # identifier_case of the server ('UPPERCASE' on both lab appliances),
      # from Catalog#identifier_case. A plain name folds with the fold of the
      # first active identifier_folds row for that case (upper or lower), one
      # character at a time, and keeps a character with no single-character
      # form (NPS stores icx_straße as ICX_STRAßE, not ICX_STRASSE). A name
      # in double quotes keeps its case: the quotes go away and a doubled
      # quote is one quote. A name that starts with a double quote must end
      # with one, and a quote inside must be doubled. An unknown case is an
      # error, never a guess. A quoted name needs no server_case.
      def fold_name(doc, server_case, text)
        text = text.to_s if text.is_a?(Symbol)
        raise CatalogError, "a name must be text, not #{text.class}" unless text.is_a?(String)

        # (B2, NAME TRIM) Blanks around a name are not part of it, as in
        # SQL: "id, name" split at the comma gives NAME. The trim is here,
        # in the one fold function, so the catalog and the load agree. A
        # name in double quotes keeps the blanks inside the quotes.
        text = trim_name(utf8(text))
        if text.start_with?('"')
          body = text.length >= 2 && text.end_with?('"') ? text[1...-1] : nil
          if body.nil? || body.gsub('""', '').include?('"')
            raise CatalogError, "the quoted name #{text.inspect} is not complete: a quote inside must be doubled"
          end

          return body.gsub('""', '"')
        end
        op = fold_row(doc, server_case).fetch('fold')
        text.each_char.map { |c| (f = c.public_send(FOLD_OPS.fetch(op))).length == 1 ? f : c }.join
      end

      # The blanks (space, tab, CR, LF, FF, VT) around a name go away.
      NAME_BLANKS = /\A[ \t\r\n\f\v]+|[ \t\r\n\f\v]+\z/.freeze
      def trim_name(text) = text.gsub(NAME_BLANKS, '')

      # True when the text is a name in double quotes: it needs no
      # identifier_case.
      def quoted_name?(text) = text.is_a?(String) && trim_name(text).start_with?('"')

      # The first active row of identifier_folds.rows in rule_order for the
      # identifier_case of the server.
      def fold_row(doc, server_case)
        rows = folds(doc)['rows'].select { |r| r['is_active'] == true && r['identifier_case'] == server_case }
        if !server_case.is_a?(String) || rows.empty?
          raise CatalogError, "no active identifier_folds row for identifier_case #{server_case.inspect}"
        end

        row = rows.min_by { |r| r['rule_order'] }
        unless FOLD_OPS.key?(row['fold'])
          raise CatalogError, "identifier_folds row #{server_case.inspect} has the unknown fold #{row['fold'].inspect}"
        end

        row
      end

      def folds(doc)
        spec = doc['identifier_folds']
        unless spec.is_a?(Hash) && spec['rows'].is_a?(Array) && spec['query'].is_a?(String)
          raise CatalogError, 'the catalog file has no identifier_folds section'
        end

        spec
      end

      # A LIKE pattern that matches the name as such: a backslash goes
      # before each '_', '%' and backslash (NPS LIKE takes the backslash as
      # the escape character; the character comes from the catalog file).
      def like_exact(name, path = FILE)
        esc = document(path).fetch('parameter_contract').fetch('like_escape')
        name.to_s.gsub(/[_%#{Regexp.escape(esc)}]/) { |ch| esc + ch }
      end

      private

      def utf8(text)
        t = text.encoding == Encoding::UTF_8 ? text : text.encode(Encoding::UTF_8)
        raise CatalogError, 'a name must be valid UTF-8 text' unless t.valid_encoding?

        t
      rescue EncodingError
        raise CatalogError, 'a name must be valid UTF-8 text'
      end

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

    # (#1121) The identifier_case of the server ('UPPERCASE' on both lab
    # appliances), read once for each connection with the row of the file
    # that identifier_folds names, and kept on the connection. An answer
    # that no identifier_folds row holds raises CatalogError: never a guess.
    #
    # (B2) The value is kept on the SmartWire::Client, the owner of the
    # session: each lease of a SmartWire::Pool reads it through to its
    # Client (after the checkin a lease refuses). So a second lease of the
    # same connection sends no second query, and a lease never gets the value
    # of another session: a new connection is a new Client with no value.
    # Before, each lease kept its own copy and read it again.
    def identifier_case
      cached = cached_identifier_case
      return cached if cached

      rows = run_key(self.class.folds(@doc)['query'], {})
      raise CatalogError, "the server gave #{rows.size} identifier_case rows, not 1" unless rows.size == 1

      value = rows.first[:identifier_case]
      self.class.fold_row(@doc, value) # an unknown case is an error now
      self.cached_identifier_case = value
      value
    end

    # (#1121) Fold one name or LIKE pattern as an SQL statement reads it (see
    # Catalog.fold_name). The identifier_case of the server is read only for
    # a plain name: a name in double quotes sends no query.
    def fold_name(text)
      self.class.fold_name(@doc, self.class.quoted_name?(text) ? nil : identifier_case, text)
    end

    # ---- the named readers: thin wrappers that only name the parameters ----
    # A pattern is a LIKE pattern ('%' and '_' are wildcards; see
    # Catalog.like_exact). nil means every name. (#1121) Each name and each
    # pattern that the caller gives follows the SQL rule of contract section
    # 5.1: a plain name folds to the identifier_case of the server (admin
    # finds ADMIN), and a name in double quotes keeps its case
    # ('"MixedCase"'; "" is one quote). Only #query takes a name as NPS
    # stores it.

    # Run a named reader: fold the names, then #query.
    def named(key, params = {}, all_databases: false, **more)
      query(key, fold_params(stringify(params).merge(stringify(more))), all_databases: all_databases)
    end

    def databases(pattern = nil) = named('databases', database_pattern: pattern)

    def schemas(pattern = nil, database: nil, min_schemaid: nil, all_databases: false)
      named('schemas', { database: database, schema_pattern: pattern, min_schemaid: min_schemaid },
            all_databases: all_databases)
    end

    def tables(pattern = nil, schema: nil, type: nil, database: nil, min_objid: nil, all_databases: false)
      named('tables', { database: database, schema_pattern: schema, table_pattern: pattern, objtype_pattern: type,
                        min_objid: min_objid }, all_databases: all_databases)
    end

    def views(pattern = nil, schema: nil, database: nil, min_objid: nil, all_databases: false)
      named('views', { database: database, schema_pattern: schema, view_pattern: pattern, min_objid: min_objid },
            all_databases: all_databases)
    end

    # The columns of one table, view or sequence. No such relation raises.
    def columns(relation, schema:, database: nil)
      named('columns', database: database, schema: schema, relation: relation)
    end

    def procedures(pattern = nil, schema: nil, database: nil)
      named('procedures', database: database, schema_pattern: schema, procedure_pattern: pattern)
    end

    def synonyms(pattern = nil, schema: nil, database: nil, all_databases: false)
      named('synonyms', { database: database, schema_pattern: schema, synonym_pattern: pattern },
            all_databases: all_databases)
    end

    def sequences(pattern = nil, schema: nil, database: nil, min_objid: nil, all_databases: false)
      named('sequences', { database: database, schema_pattern: schema, sequence_pattern: pattern,
                           min_objid: min_objid }, all_databases: all_databases)
    end

    # The storage of each table and external table: allocated_bytes,
    # used_bytes and skew. They are nil for a table with no data on disk:
    # nil means "no storage", never 0. include_system: also the system
    # tables (min_objid 0).
    def table_sizes(pattern = nil, schema: nil, database: nil, include_system: false)
      named('table_sizes', system_params({ database: database, schema_pattern: schema, table_pattern: pattern },
                                         :min_objid, include_system))
    end

    # The sessions. A user without the ADMIN privilege sees only some
    # sessions: a short list is a valid answer, not an error.
    def sessions(user_pattern: nil, database_pattern: nil)
      named('sessions', user_pattern: user_pattern, database_pattern: database_pattern)
    end

    # The queries that run now. An empty list is a valid answer.
    def running_queries = named('running_queries')

    # The recent queries, newest first. NPS keeps only the recent ones. A
    # user without the ADMIN privilege gets the rows of other users with
    # qh_user, qh_database and qh_sql nil; a pattern skips them.
    def query_history(user_pattern: nil, database_pattern: nil)
      named('query_history', user_pattern: user_pattern, database_pattern: database_pattern)
    end

    # The users. Without the ADMIN privilege: only the own user.
    def users(pattern = nil) = named('users', user_pattern: pattern)

    # The groups that the user may see.
    def groups(pattern = nil) = named('groups', group_pattern: pattern)

    # The (groupname, username) pairs of the groups.
    def group_members(group_pattern: nil, user_pattern: nil)
      named('group_members', group_pattern: group_pattern, user_pattern: user_pattern)
    end

    # The user-defined functions, one row for each signature.
    # include_system: also the built-in functions.
    def functions(pattern = nil, schema: nil, database: nil, include_system: false)
      named('functions', system_params({ database: database, schema_pattern: schema, function_pattern: pattern },
                                       :min_objid, include_system))
    end

    # The user-defined aggregates, one row for each signature.
    def aggregates(pattern = nil, schema: nil, database: nil, include_system: false)
      named('aggregates', system_params({ database: database, schema_pattern: schema, aggregate_pattern: pattern },
                                        :min_objid, include_system))
    end

    # A search across the object types of a database: tables, external
    # tables, views, sequences, synonyms, procedures and more (objtype).
    def objects(pattern = nil, schema: nil, type: nil, database: nil, include_system: false)
      named('objects', system_params({ database: database, schema_pattern: schema, object_pattern: pattern,
                                       objtype_pattern: type }, :min_objid, include_system))
    end

    # The plain views only (objtype 'VIEW'): never a materialized, system
    # or management view. The DDL export lists views with it.
    def plain_views(pattern = nil, schema: nil, database: nil)
      named('plain_views', database: database, schema_pattern: schema, view_pattern: pattern)
    end

    # The options of one external table: an Array with one Hash (dataobject
    # and each option of the USING clause). No such table raises
    # ObjectNotFoundError.
    def external_table(relation, schema:, database: nil)
      named('external_table', database: database, schema: schema, relation: relation)
    end

    # The keys of one table: { primary_key:, unique_keys:, foreign_keys:,
    # referencing_keys: }, each an Array of Hash with one row per key
    # column. No such table raises ObjectNotFoundError: a wrong name must not
    # read as "no keys". The key queries give no row for a table with no key
    # and for a table that does not exist, so the 'table' query is read
    # first and tells the two cases apart. The names fold once (contract 5.1);
    # the queries then take them as they are.
    def keys(relation, schema:, database: nil)
      names = fold_params({ 'database' => database, 'schema' => schema, 'relation' => relation })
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
      # (#1121) The object name, the schema and the database follow the SQL
      # rule of contract section 5.1 (arguments and the other values stay).
      given = fold_params(given)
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
    # schema and database follow the SQL rule of contract section 5.1: a
    # plain name folds to the identifier_case of the server (export_ddl
    # 'admin' exports ADMIN), a name in double quotes keeps its case
    # ('"MixedCase"'; "" is one quote). A schema that does not exist raises
    # ObjectNotFoundError ('"admin"' finds no schema on an UPPERCASE
    # system). database nil: the current database. objects: an
    # Array of kinds, for example %w[table view] (case does not matter); a
    # String, an empty Array or an unknown kind raises CatalogError. A rule
    # that refuses a listed object, or a listed object that is gone, raises
    # a CatalogError that names the object: the call never returns a partial
    # export. An existing schema with no object of the six kinds gives [].
    #   export_ddl('ADMIN', objects: %w[table view])
    def export_ddl(schema, database: nil, objects: nil)
      raise CatalogError, 'the DDL export needs a schema name' unless schema.is_a?(String) && !schema.empty?

      version = server_version
      folded = fold_params({ 'schema' => schema, 'database' => database })
      schema = folded['schema']
      args = { 'schema' => schema, 'database' => folded['database'] }
      database = args['database']
      rows = export_rows(version, objects)
      check = export_section['schema_check']
      raise CatalogError, 'the catalog file has no ddl.export schema_check' unless check.is_a?(Hash)

      found = run_key(check['list_query'], export_list_params(version, check, args))
      # The list query matches with LIKE; the check needs the exact name, so
      # an empty export never stands for a schema that is not there.
      unless found.any? { |r| r[check['match_field'].to_sym] == schema }
        where = database.nil? ? '' : " in database #{database.inspect}"
        raise ObjectNotFoundError, "the DDL export found no schema #{schema.inspect}#{where}: no such schema " \
                                   '(a plain name folds to the identifier_case of the server; a name in double quotes keeps its case)'
      end
      rows.flat_map { |row| export_kind(version, row, args) }
    end

    private

    # The identifier_case that the session keeps (see #identifier_case).
    # A connection object with no such method (a test double) keeps it in
    # an instance variable.
    def cached_identifier_case
      return @conn.smartwire_identifier_case if @conn.respond_to?(:smartwire_identifier_case)

      @conn.instance_variable_get(:@smartwire_identifier_case)
    end

    def cached_identifier_case=(value)
      return @conn.smartwire_identifier_case = value if @conn.respond_to?(:smartwire_identifier_case=)

      @conn.instance_variable_set(:@smartwire_identifier_case, value)
    end

    # The parameters of a named reader with each name and each LIKE pattern
    # read by fold_name (the lists name_params and pattern_params of the
    # section identifier_folds). A number, an object type, the arguments of a
    # procedure and nil stay as they are. The identifier_case is read once,
    # and only for a plain name.
    def fold_params(params)
      spec = self.class.folds(@doc)
      names = spec['name_params'].to_a + spec['pattern_params'].to_a
      case_of = nil
      params.to_h do |k, v|
        next [k, v] unless names.include?(k) && !v.nil?

        case_of ||= identifier_case unless self.class.quoted_name?(v)
        [k, self.class.fold_name(@doc, case_of, v)]
      end
    end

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

    # The words that open and close a procedure body in NPS DDL. The server
    # reads the body as raw text up to the closing word.
    BODY_OPEN = 'BEGIN_PROC'
    BODY_CLOSE = 'END_PROC'

    # Fill the placeholders of a DDL template. composed: the names of text
    # that this class built from checked pieces (a part, a list). ends_statement:
    # true only for the template of a clause whose text is the end of its
    # statement; a raw fragment at the end of such a template may end with one
    # ';' (a view definition does).
    def fmt(template, lookup, composed = [], ends_statement = false)
      template.gsub(DDL_PLACEHOLDER) do
        m = Regexp.last_match
        name = m[1]
        kind = m[2]
        v = lookup.call(name)
        if v.nil? && kind
          # A NULL must never become a quoted name or an empty literal in DDL.
          # A rule that can meet a NULL uses if_set and leaves the clause out.
          raise CatalogError, "DDL field '#{name}' is NULL and cannot be #{kind == 'ident' ? 'an identifier' : 'a literal'}"
        end

        case kind
        when 'ident' then self.class.quote_ident(v)
        when 'literal' then self.class.quote_literal(v)
        else
          text = v.nil? ? '' : value_text(v)
          if composed.include?(name)
            text
          elsif m.pre_match.rstrip.upcase.end_with?(BODY_OPEN)
            check_body(name, text)
          else
            check_fragment(name, text, ends_statement && m.post_match.strip.empty?)
          end
        end
      end
    end

    # (#944) A procedure body ({field} right after BEGIN_PROC in a template).
    # The body is raw catalog text, and the owner of the procedure wrote it.
    # The closing word inside the body would end the body early, and the rest
    # of the body would run as SQL of the person who runs the DDL. So the word
    # is refused in any letter case and in any place, also inside a literal or
    # a comment: the server does not lex the body.
    def check_body(name, text)
      raise CatalogError, "the DDL field '#{name}' holds a NUL character" if text.include?("\0")

      if text.downcase.include?(BODY_CLOSE.downcase)
        raise CatalogError, "the DDL field '#{name}' holds the word #{BODY_CLOSE}, which would close the " \
                            'procedure body early: the driver does not render this DDL'
      end

      text
    end

    # (#944) A raw SQL fragment of the catalog ({field} with no :ident and no
    # :literal): a column default, a view definition, a type text. Another
    # user can own the object, so the text is not trusted. It must stay ONE
    # piece of ONE statement: the SQL lexer of the driver must find no ';'
    # outside a literal, a quoted name or a comment, no literal, name or block
    # comment that does not end (NPS nests block comments, and the lexer counts
    # the depth), and no '--' comment that runs to the end of the text (it
    # would take the rest of the DDL line with it). final: true for a fragment
    # that ends its statement (a view definition): the text may end with one
    # ';'.
    def check_fragment(name, text, final)
      raise CatalogError, "the DDL field '#{name}' holds a NUL character" if text.include?("\0")
      raise CatalogError, "the DDL field '#{name}' is not valid UTF-8 text" unless text.valid_encoding?

      # The mark is a code character after the text. When it is not the last
      # code position, a comment or a literal swallowed it.
      probe = "#{text} \u0001"
      begin
        code = SmartWire.code_positions(probe)
      rescue CatalogError
        raise
      rescue Error => e
        raise CatalogError, "the DDL field '#{name}' is not complete SQL text (#{e.message}): " \
                            'the driver does not render this DDL'
      end
      if code.empty? || code.last != probe.length - 1
        raise CatalogError, "the DDL field '#{name}' ends inside a '--' comment: the driver does not render this DDL"
      end

      code.pop
      code.pop if final && !code.empty? && probe[code.last] == ';'
      if code.any? { |i| probe[i] == ';' }
        raise CatalogError, "the DDL field '#{name}' holds a ';' outside a literal: it would start a second " \
                            'statement, so the driver does not render this DDL'
      end

      text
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
      composed = extra.keys + parts.keys
      get = lambda do |name|
        next extra[name] if extra.key?(name)

        if parts.key?(name)
          part = parts[name]
          next fmt(passes?(part, get) ? part['then'] : part['else'].to_s, get, composed)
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
        # Only the text of a clause that starts a statement, with nothing put
        # after it, can be the end of that statement.
        ends = clause['new_statement'] && clause['suffix'].to_s.empty? && clause['separator'].to_s.empty?
        items = clause_items(clause, src_rows, obj_row, params, ends ? true : false)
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
          # A fragment with a final ';' ended the statement (a view
          # definition). Text after it would be a second statement.
          if statements[current].rstrip.end_with?(term)
            raise CatalogError, "#{kind} #{shown.inspect}: the clause #{cname.inspect} adds text after the end of a statement"
          end

          statements[current] << text
        end
      end
      statements.map { |s| s.rstrip.end_with?(term) ? s : s.sub(/\n+\z/, '') + term }
    end

    def clause_items(clause, src_rows, obj_row, params, ends)
      gb = clause['group_by']
      unless gb
        return src_rows.map do |r|
          get = lookup(clause, r, obj_row, params, {})
          fmt(clause['template'], get, (clause['parts'] || {}).keys, ends)
        end
      end

      groups = src_rows.group_by { |r| gb == '*' ? '*' : r[gb.to_sym] }
      groups.values.map do |grp|
        extra = (clause['lists'] || {}).to_h do |list, field|
          [list, grp.map { |r| self.class.quote_ident(r.fetch(field.to_sym)) }.join(', ')]
        end
        get = lookup(clause, grp.first, obj_row, params, extra)
        fmt(clause['template'], get, extra.keys + (clause['parts'] || {}).keys, ends)
      end
    end
  end
end
