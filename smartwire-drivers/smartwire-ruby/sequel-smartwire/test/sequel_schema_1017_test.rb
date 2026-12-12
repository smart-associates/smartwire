#!/usr/bin/env ruby
# frozen_string_literal: true

# Test for #1017: schema parsing of the Sequel adapter through the catalog
# API of the driver. The fake appliance replays the catalog answers of a
# live NPS 11.2 (../../test/catalog_fixture_1017.json).
# - DB.tables, DB.views, DB.schema, DB.foreign_key_list.
# - A name in no schema, or in two schemas, raises; DB.indexes is {} (NPS has no indexes).
# - A failed catalog read raises Sequel::DatabaseError, never an empty list.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
$LOAD_PATH.unshift File.expand_path('../../lib', __dir__)
require 'sequel'
require 'smartwire'
require 'json'
require_relative '../../test/fake_nps_816'

FIX = JSON.parse(File.read(File.expand_path('../../test/catalog_fixture_1017.json', __dir__)))
def desc(cols) = msg('T', [cols.size].pack('s>') + cols.map { |n, oid| "#{n}\0" + [oid, -1, -1].pack('l> s> l>') + "\0" }.join)

def text_row(vals)
  bm = Array.new((vals.size + 7) / 8, 0)
  vals.each_with_index { |v, i| bm[i / 8] |= (0x80 >> (i % 8)) unless v.nil? }
  msg('D', bm.pack('C*') + vals.compact.map { |v| [v.bytesize + 4].pack('l>') + v.b }.join)
end

# The recorded statements, as the driver sends them: '?' filled with literals.
def filled(sql, values)
  vals = values.dup
  sql.gsub('?') { (v = vals.shift).is_a?(Integer) ? " #{v}" : "'#{v.to_s.gsub("'", "''")}'" } # the driver writes ' 5'
end
answers = FIX['log'].to_h { |q| [filled(q['sql'], q['values']), q] }
tcols = FIX['log'].find { |q| q['sql'].include?('FROM _v_table WHERE schema LIKE') }
vcols = FIX['log'].find { |q| q['sql'].include?('FROM _v_view WHERE schema LIKE') }
down = false
fake = FakeNps.new do |sql, c, _f|
  q = answers[sql]
  if down then c.write(server_error('ERROR:  Permission denied on "_V_TABLE".'))
  elsif q then c.write(desc(q['columns']) + q['rows'].map { |r| text_row(r) }.join + done + ready)
  # The name DUP is a table in two schemas.
  elsif sql.include?("FROM _v_table WHERE schema LIKE '%' AND tablename LIKE 'DUP'")
    c.write(desc(tcols['columns']) + %w[S1 S2].map { |sc| text_row(['D', sc, 'DUP', 'TABLE', 'O', nil, '300000']) }.join + done + ready)
  elsif sql =~ /FROM _v_table WHERE schema LIKE '(%|ADMIN)' AND tablename LIKE '%'/
    c.write(desc(tcols['columns']) + tcols['rows'].map { |r| text_row(r) }.join + done + ready)
  elsif sql =~ /FROM _v_view WHERE schema LIKE '(%|ADMIN)' AND viewname LIKE '%'/
    c.write(desc(vcols['columns']) + vcols['rows'].map { |r| text_row(r) }.join + done + ready)
  # A lookup of one name in every schema: the rows of the recorded list with that name.
  elsif sql =~ /FROM _v_table WHERE schema LIKE '%' AND tablename LIKE '(.*?)' AND/
    name = $1.delete('\\')
    c.write(desc(tcols['columns']) + tcols['rows'].select { |r| r[2] == name }.map { |r| text_row(r) }.join + done + ready)
  elsif sql =~ /FROM _v_view WHERE schema LIKE '%' AND viewname LIKE '(.*?)' AND/
    name = $1.delete('\\')
    c.write(desc(vcols['columns']) + vcols['rows'].select { |r| r[2] == name }.map { |r| text_row(r) }.join + done + ready)
  else c.write(server_error("ERROR:  the fake has no answer for #{sql}"))
  end
end

db = Sequel.connect("smartwire://u:p@127.0.0.1:#{fake.port}/D", max_connections: 1)
check(db.supports_schema_parsing? && db.supports_foreign_key_parsing?, 'the adapter supports schema parsing')
t = (db.tables rescue $!)
check(t == [:'i1017 mixed-case', :i1017_p, :i1017_t] || t == [:'I1017 Mixed-Case', :i1017_p, :i1017_t], "DB.tables (#{t.inspect})")
check((db.tables(schema: :admin) rescue $!) == t, 'DB.tables(schema:) lists one schema')
check((db.views rescue $!) == [:i1017_v], 'DB.views')
sch = (db.schema(:i1017_t) rescue $!)
check(sch.is_a?(Array) && sch.map(&:first) == %i[id cust amt n ts pid], "DB.schema gives the columns in order (#{sch.inspect[0, 120]})")
if sch.is_a?(Array)
  h = sch.to_h
  check(h[:id][:primary_key] == true && h[:id][:allow_null] == false && h[:id][:type] == :integer, "id: primary key, NOT NULL, integer (#{h[:id].inspect})")
  check(h[:cust][:allow_null] == true && h[:cust][:db_type] == 'CHARACTER VARYING(20)' && h[:cust][:type] == :string &&
        h[:cust][:primary_key] == false, "cust: nullable string (#{h[:cust].inspect})")
  check(h[:amt][:type] == :decimal && h[:amt][:default] == '0', "amt: decimal with DEFAULT 0 (#{h[:amt].inspect})")
  check(h[:n][:type] == :string && h[:ts][:type] == :datetime && h[:id][:auto_increment] == false,
        "NVARCHAR is a string, TIMESTAMP a datetime, and no column is auto-increment (#{h[:n].inspect})")
end
check((db.schema(Sequel[:admin][:i1017_t]) rescue $!) == sch, 'a schema-qualified name reads the same columns')
fk = (db.foreign_key_list(:i1017_t) rescue $!)
check(fk == [{ name: :i1017_t_fk, columns: [:pid], key: [:id], table: :i1017_p, on_update: :no_action,
               on_delete: :no_action, deferrable: false }], "DB.foreign_key_list (#{fk.inspect})")
check(db.indexes(:i1017_t) == {}, 'DB.indexes is {}: NPS has no indexes')
e = (db.schema(:i1017_nope) rescue $!)
check(e.is_a?(Sequel::Error), "a table that does not exist raises (#{e.class}: #{e.message.to_s[0, 60]})")
e = (db.schema(:dup) rescue $!)
check(e.is_a?(Sequel::Error) && e.message.include?('S1, S2'), "a name in two schemas raises and names them (#{e.class}: #{e.message.to_s[0, 80]})")
down = true
e = (db.tables rescue $!)
check(e.is_a?(Sequel::DatabaseError) && e.message.include?('Permission denied'), "a failed catalog read raises, never [] (#{e.inspect[0, 80]})")

db.disconnect
fake.close
finish!
