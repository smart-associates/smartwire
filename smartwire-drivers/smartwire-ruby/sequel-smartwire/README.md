# sequel-smartwire: Sequel adapter for IBM® Netezza® (#983)

A [Sequel](https://sequel.jeremyevans.net/) adapter over the SmartWire Ruby driver (`smartwire-ruby/lib`). It needs the `sequel` gem (5.x). The driver is not a gem yet: put its `lib` folder on the load path.

```bash
ruby -I smartwire-ruby/lib -I smartwire-ruby/sequel-smartwire/lib app.rb
```

```ruby
require 'sequel'
DB = Sequel.connect('smartwire://user:secret@nps-host:5480/DEVELOPMENT')
# or: Sequel.connect(adapter: 'smartwire', host: 'nps-host', database: 'DEVELOPMENT',
#                    user: 'user', password: 'secret', security_level: 3)

DB.create_table(:items) { Integer :id, primary_key: true; String :name }
DB[:items].insert(id: 1, name: "O'Brien")          # => nil (NPS has no RETURNING)
DB[:items].where(id: 1).update(name: 'x')          # => 1
DB.transaction { DB[:items].insert(id: 2, name: 'y') }
DB[:items].stream.each { |row| p row }             # rows from the socket, bounded memory
DB.drop_table?(:items)                             # DROP TABLE "ITEMS" IF EXISTS
```

## Behaviour

- Every option that `SmartWire::Client.connect` knows goes to it (`security_level`, `ssl_verify`, `session`, `char_varchar_encoding`, ...). The adapter always connects with `typed: true`.
- Values: Integer, BigDecimal (NUMERIC, every digit), Float, true/false, Date, Time (Sequel's timezone settings apply to TIMESTAMP), `Sequel::SQL::Blob` for VARBINARY. TIME, TIMETZ and INTERVAL are Strings.
- Literals (#1026): a Date, Time or DateTime goes in by its proleptic Gregorian day, as NPS reads it (Ruby's Date is Julian before 1582), and a BC year in the NPS form `0044-03-15 BC`. A String value with a NUL byte raises `Sequel::InvalidValue`: NPS ends a statement at a NUL. Use `Sequel.blob` for binary data.
- Identifiers: Sequel upcases input and downcases output, as NPS folds unquoted names to upper case.
- Transactions use the driver API. After a statement fails inside a transaction, every statement raises SQLSTATE 25P02 until the rollback, and the commit raises 40000: a failed transaction never reads as committed. NPS has no SAVEPOINT: `savepoint: true` raises.
- `insert` returns nil: NPS has no RETURNING and no auto-increment column. Give the key (for example from `NEXT VALUE FOR seq`).
- `Dataset#stream` reads the rows with `each_row`. Inside its block, the same connection runs no other statement (the driver raises "busy"): read first, then write.
- Errors are `Sequel::DatabaseError` with the driver error as `wrapped_exception` (with `sqlstate`). A lost link is a `Sequel::DatabaseDisconnectError`.
- Schema parsing (`DB.schema`, `DB.tables`, `DB.indexes`) is not in this adapter: it needs the catalog API of the driver (#950). `Sequel::Model` works: it reads the columns of a dataset.

## ActiveRecord

An ActiveRecord adapter is feasible but larger: Arel visitor, quoting, type map, column definitions, and schema statements and the schema dumper, which need the catalog API (#950). It should come after that API.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
