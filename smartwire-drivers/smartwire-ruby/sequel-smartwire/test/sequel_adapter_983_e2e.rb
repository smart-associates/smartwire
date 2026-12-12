#!/usr/bin/env ruby
# Live #983: basic CRUD through the Sequel adapter on real appliances, with
# Sequel::Model, a transaction, a failed transaction and a stream. Table
# I983_SQ (dropped at the end). It needs the sequel gem.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby sequel_adapter_983_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
$LOAD_PATH.unshift File.expand_path('../../lib', __dir__)
require 'sequel'
require 'bigdecimal'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
dbname = ENV['SMARTWIRE_TEST_DB']
if hosts.empty? || user.nil? || password.nil? || dbname.nil?
  puts 'set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB'
  exit 2
end
ENV['SMARTWIRE_SESSION_MACHINE_FILE'] = ''
ENV['SMARTWIRE_SESSION_USER_FILE'] = ''

$failures = 0
def check(cond, msg)
  if cond
    puts "  ok   #{msg}"
  else
    $failures += 1
    puts "  FAIL #{msg}"
  end
end

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  db = Sequel.connect(adapter: 'smartwire', host: host, user: user, password: password, database: dbname, max_connections: 2)
  begin
    db.drop_table?(:i983_sq)
    db.create_table(:i983_sq) do
      Integer :id, primary_key: true
      String :name, size: 20
      BigDecimal :price, size: [20, 4]
      Date :day
      DateTime :at
      TrueClass :flag
    end
    items = db[:i983_sq]
    items.insert(id: 1, name: "O'Brien", price: BigDecimal('12345678901234.5678'), day: Date.new(2024, 2, 29),
                 at: Time.local(2024, 2, 29, 10, 11, 12, 345_678), flag: true)
    items.insert(id: 2, name: 'b', price: BigDecimal('0.1'), day: nil, at: nil, flag: false)
    r = items.where(id: 1).first
    check(r[:name] == "O'Brien" && r[:price] == BigDecimal('12345678901234.5678') && r[:day] == Date.new(2024, 2, 29),
          "create + read: #{r.inspect}")
    check(r[:at] == Time.local(2024, 2, 29, 10, 11, 12, 345_678) && r[:flag] == true, "timestamp and boolean: #{r[:at].inspect}")
    check(items.where(id: [1, 2]).update(name: 'u') == 2, 'update count 2')
    check(items.where(id: 2).delete == 1 && items.count == 1, 'delete count 1')

    model = Class.new(Sequel::Model(db[:i983_sq]))
    model.unrestrict_primary_key
    model.create(id: 3, name: 'm', flag: false)
    m = model[3]
    check(m && m.name == 'm', "Sequel::Model create and find: #{m.inspect}")
    m.update(name: 'm2')
    check(model[3].name == 'm2', 'Sequel::Model update')
    m.destroy
    check(model[3].nil?, 'Sequel::Model destroy')

    db.transaction { items.insert(id: 4, name: 'tx') }
    check(items.where(id: 4).count == 1, 'transaction commits')
    db.transaction { items.insert(id: 5, name: 'rb'); raise Sequel::Rollback }
    check(items.where(id: 5).count.zero?, 'Sequel::Rollback rolls back')
    begin
      db.transaction do
        items.insert(id: 6, name: 'lost')
        begin
          db.run('SELECT 1/0')
        rescue Sequel::DatabaseError
          nil
        end
      end
      check(false, 'a commit after a failed statement must raise')
    rescue Sequel::DatabaseError => e
      check(e.wrapped_exception.sqlstate == '40000', "the commit raises 40000: #{e.wrapped_exception.class}")
    end
    check(items.where(id: 6).count.zero?, 'the row of the failed transaction is not stored')
    ids = items.order(:id).stream.map { |x| x[:id] }
    check(ids == [1, 4], "Dataset#stream: #{ids.inspect}")
  rescue StandardError => e
    check(false, "#{e.class}: #{e.message}\n#{e.backtrace.first(4).join("\n")}")
  ensure
    begin
      db.drop_table?(:i983_sq)
      left = db.fetch("SELECT COUNT(*) AS n FROM _V_TABLE WHERE TABLENAME = 'I983_SQ'").first[:n]
      check(left.zero?, "I983_SQ dropped (#{left} left)")
    rescue StandardError => e
      check(false, "cleanup: #{e.message}")
    end
    db.disconnect
  end
end
puts($failures.zero? ? 'LIVE OK' : "#{$failures} FAILED")
exit($failures.zero? ? 0 : 1)
