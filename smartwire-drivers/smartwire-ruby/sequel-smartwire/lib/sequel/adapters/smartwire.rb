# frozen_string_literal: true

# (#983) Sequel adapter for IBM Netezza (NPS) over the SmartWire Ruby driver.
#
#   require 'sequel'
#   DB = Sequel.connect('smartwire://user:password@nps-host:5480/DATABASE')
#   DB = Sequel.connect(adapter: 'smartwire', host: 'nps-host', database: 'DB', user: 'u', password: 'p')
#
# Every other option goes to SmartWire::Client.connect (security_level,
# ssl_verify, session, char_varchar_encoding, ...). The adapter always
# connects with typed: true, so values come back as Integer, BigDecimal,
# Float, true/false, Date and Time (Sequel's timezone rules apply to TIMESTAMP).
#
# NPS facts that shape the adapter:
# - No SAVEPOINT: a nested DB.transaction joins the outer one; savepoint:
#   true raises.
# - No RETURNING and no auto-increment: insert returns nil. Give the key.
# - After an error inside a transaction, NPS ignores every statement; the
#   driver raises 25P02 until ROLLBACK, and COMMIT raises 40000 (#237).
# - Unquoted names fold to upper case (Sequel's default input/output case).
require 'sequel'
require 'smartwire'

module Sequel
  module SmartWire
    # Column OIDs of binary types: their values become Sequel::SQL::Blob
    # (VARBINARY 2568, a hex literal 2569, ST_GEOMETRY 2552, live NPS).
    BLOB_OIDS = [17, 2552, 2568, 2569].freeze

    class Database < Sequel::Database
      set_adapter_scheme :smartwire

      # Options that are not SmartWire::Client.connect keywords.
      SEQUEL_ONLY = %i[adapter adapter_class uri url orig_opts max_connections pool_timeout servers
                       single_threaded test logger loggers sql_log_level log_warn_duration
                       after_connect connect_sqls default_string_column_size identifier_input_method
                       identifier_output_method quote_identifiers preconnect preconnect_concurrently
                       keep_reference extensions name sharded pool_class connection_handling
                       connection_validator_timeout default_dataset_class disconnection_proc
                       before_preconnect connection_expiration_timeout servers_hash provides_accurate_rows_matched
                       cache_schema].freeze
      CONNECT_KEYS = ::SmartWire::Client.method(:connect).parameters.map { |_type, name| name }.freeze

      def connect(server)
        opts = server_opts(server)
        kw = {}
        opts.each do |k, v|
          key = k.to_sym
          next if SEQUEL_ONLY.include?(key) || !CONNECT_KEYS.include?(key)

          kw[key] = v
        end
        kw[:port] = Integer(kw[:port]) if kw[:port].is_a?(String) # a URL gives a String
        kw[:typed] = true
        ::SmartWire::Client.connect(**kw)
      rescue ::SmartWire::Error => e
        raise_error(e, classes: database_error_classes)
      end

      def disconnect_connection(conn)
        conn.close unless conn.closed?
      end

      def database_type = :netezza

      # Run sql and give the SmartWire::Result (or nil) to the block.
      def execute(sql, opts = OPTS)
        synchronize(opts[:server]) do |conn|
          res = driver_call(conn, sql) { conn.query(sql) }
          yield res if defined?(yield)
          nil
        end
      end

      # The affected rows of an INSERT, UPDATE or DELETE.
      def execute_dui(sql, opts = OPTS)
        synchronize(opts[:server]) { |conn| driver_call(conn, sql) { conn.do(sql) } }
      end

      # NPS has no RETURNING and no auto-increment key: nil.
      def execute_insert(sql, opts = OPTS)
        execute_dui(sql, opts)
        nil
      end

      # Stream the rows of sql from the socket in bounded memory (Dataset#stream).
      def execute_stream(sql, opts = OPTS, &blk)
        synchronize(opts[:server]) { |conn| driver_call(conn, sql) { conn.each_row(sql, &blk) } }
      end

      def supports_savepoints? = false
      def supports_transactional_ddl? = true
      def supports_create_table_if_not_exists? = false
      def supports_drop_table_if_exists? = true

      # NPS writes DROP TABLE name IF EXISTS (the words after the name).
      def drop_table_sql(name, options)
        "DROP TABLE #{quote_schema_table(name)}#{' IF EXISTS' if options[:if_exists]}"
      end

      # ---- (#1017) schema parsing through the catalog API of the driver ----
      # Every catalog query comes from the driver's catalog-queries.json.
      # A failed catalog read raises Sequel::DatabaseError: it never gives
      # an empty list.
      def supports_schema_parsing? = true
      def supports_foreign_key_parsing? = true

      # The tables of the current database as Symbols. schema: one schema
      # (default: every schema of the database).
      def tables(opts = OPTS) = catalog_names(:tables, :tablename, opts)

      # The views of the current database as Symbols.
      def views(opts = OPTS) = catalog_names(:views, :viewname, opts)

      # NPS has no indexes (a zone map needs none), so every table has none.
      def indexes(_table, _opts = OPTS) = {}

      # The foreign keys of a table, in Sequel's form. NPS records a foreign
      # key and does not enforce it.
      def foreign_key_list(table, opts = OPTS)
        m = output_identifier_meth
        with_catalog(opts) do |cat|
          schema, name = catalog_relation(cat, table, opts)
          cat.keys(stored(name), schema: stored(schema))[:foreign_keys].group_by { |r| r[:constraintname] }.map do |cname, rows|
            { name: m.call(cname), columns: rows.map { |r| m.call(r[:attname]) },
              key: rows.map { |r| m.call(r[:pkattname]) }, table: m.call(rows.first[:pkrelation]),
              on_update: fk_action(rows.first[:updt_type]), on_delete: fk_action(rows.first[:del_type]),
              deferrable: rows.first[:deferrable].to_s.upcase == 'DEFERRABLE' }
          end
        end
      end

      private

      # (#1017) Run the block with the Catalog of a connection. A driver
      # error becomes a Sequel::DatabaseError, as for every statement.
      def with_catalog(opts)
        synchronize(opts[:server]) do |conn|
          yield conn.catalog
        rescue ::SmartWire::Error => e
          raise_error(e, disconnect: e.is_a?(::SmartWire::ConnectionLostError) || conn.closed?)
        end
      end

      def catalog_names(reader, column, opts)
        m = output_identifier_meth
        schema = opts[:schema] && input_identifier_meth.call(opts[:schema].to_s)
        with_catalog(opts) do |cat|
          cat.public_send(reader, nil, schema: schema && stored(::SmartWire::Catalog.like_exact(schema))).map { |r| m.call(r[column]) }
        end
      end

      # (#1121) The catalog folds a plain name to the identifier_case of the
      # server (contract 5.1). A name here is already as NPS stores it (Sequel
      # applied its identifier rules, or the catalog gave it), so it goes in
      # double quotes and keeps its case.
      def stored(name) = %("#{name.to_s.gsub('"', '""')}")

      # [schema, name] of a table or view as NPS stores them. With no
      # schema: the one schema of the database that holds the name. A name
      # in no schema, or in more than one, raises: a guess could give the
      # columns of another table.
      def catalog_relation(cat, table, opts)
        im = input_identifier_meth(opts[:dataset])
        schema, name = schema_and_table(table)
        name = im.call(name.to_s)
        schema ||= opts[:schema]
        return [im.call(schema.to_s), name] if schema

        exact = stored(::SmartWire::Catalog.like_exact(name))
        found = (cat.tables(exact) + cat.views(exact)).map { |r| r[:schema] }.uniq
        return [found.first, name] if found.size == 1

        raise Sequel::DatabaseError, "no table or view #{name.inspect} in the current database" if found.empty?

        raise Sequel::DatabaseError, "the name #{name.inspect} is in the schemas #{found.sort.join(', ')}: " \
                                     'give the schema (Sequel[:schema][:table])'
      end

      # Sequel's DB.schema: [[column, {db_type:, allow_null:, default:,
      # primary_key:}], ...]. Sequel adds :type and :ruby_default.
      def schema_parse_table(table_name, opts)
        m = output_identifier_meth(opts[:dataset])
        with_catalog(opts) do |cat|
          schema, name = catalog_relation(cat, table_name, opts)
          cols = cat.columns(stored(name), schema: stored(schema))
          pk = cat.query('primary_key', schema: schema, relation: name).map { |r| r[:attname] }
          cols.map do |r|
            # auto_increment false: NPS has no auto-increment column (Sequel
            # assumes one for an integer primary key).
            [m.call(r[:attname]), { db_type: r[:format_type], type: schema_column_type(r[:format_type]),
                                    allow_null: ![true, 't', 'true'].include?(r[:attnotnull]),
                                    default: r[:coldefault], primary_key: pk.include?(r[:attname]),
                                    auto_increment: false }]
          end
        end
      end

      # NPS type names that Sequel's rules do not know: NATIONAL CHARACTER
      # (VARYING), BYTEINT, and TIMESTAMP, TIME WITH TIME ZONE and INTERVAL.
      def schema_column_type(db_type)
        case db_type.to_s
        when /\Anational character/i then :string
        when /\Abyteint/i then :integer
        when /\Atime with time zone|\Ainterval/i then :string # the driver gives a String
        else super
        end
      end

      # 'NO ACTION' gives :no_action.
      def fk_action(text) = text.to_s.downcase.tr(' ', '_').to_sym

      # Not named run: Sequel::Database#run is public API.
      def driver_call(conn, sql, &blk)
        log_connection_yield(sql, conn, &blk)
      rescue ::SmartWire::Error => e
        raise_error(e, disconnect: e.is_a?(::SmartWire::ConnectionLostError) || conn.closed?)
      end

      # The driver follows the transaction from the server tags and owns the
      # failed state (#237): use its methods, never bare SQL text.
      def begin_transaction(conn, opts = OPTS)
        driver_call(conn, begin_transaction_sql) { conn.begin_transaction }
      end

      def commit_transaction(conn, opts = OPTS)
        driver_call(conn, commit_transaction_sql) { conn.commit }
      end

      def rollback_transaction(conn, opts = OPTS)
        driver_call(conn, rollback_transaction_sql) { conn.rollback }
      end

      def connection_execute_method = :query
      def database_error_classes = [::SmartWire::Error]
      def database_exception_sqlstate(exception, _opts) = exception.respond_to?(:sqlstate) ? exception.sqlstate : nil

      def disconnect_error?(exception, opts)
        super || exception.is_a?(::SmartWire::ConnectionLostError)
      end

      def dataset_class_default = Dataset

      # (Time from the driver is UTC with the wall clock of the TIMESTAMP:
      # Sequel's database timezone decides what that wall clock means.)
      def row_value(value, oid)
        case value
        when Time then to_application_timestamp([value.year, value.month, value.day, value.hour, value.min, value.sec, value.nsec])
        when String then BLOB_OIDS.include?(oid) ? Sequel::SQL::Blob.new(value) : value
        else value
        end
      end
    end

    class Dataset < Sequel::Dataset
      # Read the rows with the driver's each_row (bounded memory) and not
      # the whole result. Inside the block, the connection runs no other
      # statement (the driver raises "busy"): read first, write after.
      def stream = clone(stream: true)

      def fetch_rows(sql, &blk)
        return stream_fetch(sql, &blk) if @opts[:stream]

        execute(sql) do |res|
          cols = res ? res.columns : []
          keys = cols.map { |c| output_identifier(c.name) }
          self.columns = keys
          res&.rows&.each { |r| yield hash_row(keys, cols, r) }
        end
        self
      end

      def supports_timestamp_usecs? = true
      def supports_window_functions? = true

      private

      def hash_row(keys, cols, row)
        h = {}
        keys.each_with_index { |k, i| h[k] = db.send(:row_value, row[i], cols[i].oid) }
        h
      end

      def stream_fetch(sql)
        keys = nil
        cols = nil
        conn_cols = nil
        db.execute_stream(sql, server: @opts[:server]) do |row|
          unless keys
            conn_cols = yield_columns
            cols = conn_cols
            keys = cols.map { |c| output_identifier(c.name) }
            self.columns = keys
          end
          yield hash_row(keys, cols, row)
        end
        self.columns = (yield_columns || []).map { |c| output_identifier(c.name) } unless keys
        self
      end

      # The columns of the stream that runs on this thread's connection.
      def yield_columns = db.synchronize(@opts[:server], &:stream_columns)

      # (#1026) NPS ends the statement text at a NUL byte and reads the rest
      # as a new message, so a NUL in a value could run a second statement.
      # Refuse it when the literal is built, before any SQL text exists. The
      # driver refuses a NUL in any SQL text too; this error names the value.
      # A Blob goes as a hex literal (literal_blob_append) and may hold NUL.
      def literal_string_append(sql, v)
        if v.b.include?("\0")
          raise Sequel::InvalidValue, 'a String value contains a NUL byte: NPS ends the statement at a NUL; ' \
                                      'use Sequel.blob for binary data'
        end

        super
      end

      # (#1026) Dates and timestamps with the driver's rules. Sequel's
      # strftime('%Y-%m-%d') wrote the Julian fields of a Ruby Date before
      # 1582 (NPS reads the fields as proleptic Gregorian, so another day)
      # and "-0043-..." for 44 BC (NPS refuses a minus year; it reads
      # "0044-03-15 BC"). gregorian gives the fields of the same day.
      def literal_date(v)
        g = v.gregorian
        "'#{::SmartWire.bc_text(g.year, g.strftime('-%m-%d'))}'"
      end

      # Time and DateTime, after Sequel's timezone conversion.
      def format_timestamp(v)
        t = db.from_application_timestamp(v)
        t = t.gregorian if t.is_a?(DateTime)
        "'#{::SmartWire.bc_text(t.year, t.strftime('-%m-%d %H:%M:%S.%6N'))}'"
      end

      # NPS binary values: the hex literal.
      def literal_blob_append(sql, v)
        sql << "X'" << v.unpack1('H*') << "'"
      end

      def literal_true = 'true'
      def literal_false = 'false'
    end
  end
end
