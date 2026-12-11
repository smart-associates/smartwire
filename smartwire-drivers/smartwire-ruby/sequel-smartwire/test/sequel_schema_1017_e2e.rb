#!/usr/bin/env ruby
# Live #1017: schema parsing of the Sequel adapter on real appliances.
# Tables I1017_SP and I1017_ST (a primary key, a foreign key, a default),
# dropped at the end. DB.tables, DB.schema, DB.foreign_key_list and
# DB.views read them through the catalog API of the driver.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby sequel_schema_1017_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
$LOAD_PATH.unshift File.expand_path('../../lib', __dir__)
require 'sequel'
require 'smartwire'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
dbname = ENV['SMARTWIRE_TEST_DB']
if hosts.empty? || user.nil? || password.nil? || dbname.nil?
  puts 'set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB'
  exit 2
end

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
  db = Sequel.connect(adapter: 'smartwire', host: host, database: dbname, user: user, password: password, max_connections: 1)
  begin
    db.run('DROP VIEW I1017_SV') rescue nil
    db.drop_table?(:i1017_st, :i1017_sp)
    db.run('CREATE TABLE I1017_SP (ID INTEGER NOT NULL, CONSTRAINT I1017_SP_PK PRIMARY KEY (ID)) DISTRIBUTE ON (ID)')
    db.run("CREATE TABLE I1017_ST (ID INTEGER NOT NULL, NAME NVARCHAR(20) DEFAULT 'n', AMT NUMERIC(9,2), PID INTEGER, " \
           'CONSTRAINT I1017_ST_PK PRIMARY KEY (ID), CONSTRAINT I1017_ST_FK FOREIGN KEY (PID) REFERENCES I1017_SP (ID))')
    db.run('CREATE VIEW I1017_SV AS SELECT ID FROM I1017_ST')
    t = db.tables
    check(t.include?(:i1017_st) && t.include?(:i1017_sp) && !t.include?(:i1017_sv), "DB.tables lists the tables (#{t.size} names)")
    check(db.views.include?(:i1017_sv), 'DB.views lists the view')
    h = db.schema(:i1017_st).to_h
    check(h.keys == %i[id name amt pid], "DB.schema gives the columns in order (#{h.keys.inspect})")
    check(h[:id][:primary_key] && h[:id][:allow_null] == false && h[:id][:type] == :integer, "id (#{h[:id].inspect})")
    check(h[:name][:type] == :string && h[:name][:allow_null] && !h[:name][:default].to_s.empty?, "name (#{h[:name].inspect})")
    check(h[:amt][:type] == :decimal && h[:amt][:db_type] == 'NUMERIC(9,2)', "amt (#{h[:amt].inspect})")
    fk = db.foreign_key_list(:i1017_st)
    check(fk.size == 1 && fk[0][:columns] == [:pid] && fk[0][:table] == :i1017_sp && fk[0][:key] == [:id], "DB.foreign_key_list (#{fk.inspect})")
    check(db.schema(:i1017_sv).map(&:first) == [:id], 'DB.schema reads a view')
    e = (db.schema(:i1017_nope) rescue $!)
    check(e.is_a?(Sequel::Error), "a table that does not exist raises (#{e.class})")
    check(db[:i1017_st].count.zero?, 'the connection works after the error')
  ensure
    db.run('DROP VIEW I1017_SV') rescue nil
    db.drop_table?(:i1017_st, :i1017_sp)
    db.disconnect
  end
end

puts($failures.zero? ? 'ALL OK' : "#{$failures} FAILED")
exit($failures.zero? ? 0 : 1)
