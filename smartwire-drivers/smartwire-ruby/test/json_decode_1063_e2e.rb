#!/usr/bin/env ruby
# Live #1063: JSON, JSONB and JSONPATH decode (docs/session-settings.md 9.11).
# On each appliance that has the JSON types (NPS 11.2; NPS 7.2 has none):
# - A value with only LATIN9 characters and a value with a character outside
#   LATIN9 both read right with the default json_encoding (auto), on the
#   table path and on the text-row path.
# - json_encoding 'utf8' raises CharDecodeError (22021) for the LATIN9 value;
#   the transaction stays usable and COMMIT works.
# - json_encoding 'latin9' reads the LATIN9 value.
# Tables I1063_J, I1063_B and I1063_P (dropped at the end). Small statements.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby json_decode_1063_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV['SMARTWIRE_TEST_DB']
if hosts.empty? || user.nil? || password.nil? || db.nil?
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

L9 = '{"a":"é€"}'    # every character exists in LATIN9
U8 = '{"a":"é ż"}'   # 'ż' does not exist in LATIN9
PATH_L9 = '$."é€"'
PATH_U8 = '$."éż"'
TABLES = { 'I1063_J' => ['JSON', L9, U8], 'I1063_B' => ['JSONB', '{"a":"é"}', '{"a":"x"}'],
           'I1063_P' => ['JSONPATH', PATH_L9, PATH_U8] }.freeze
# JSONB writes a space after the colon.
def same?(got, want) = got.is_a?(String) && got.delete(' ') == want.delete(' ') && got.encoding == Encoding::UTF_8

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  open = ->(**kw) { SmartWire::Client.connect(host: host, database: db, user: user, password: password, **kw) }
  c = open.call
  check(c.json_encoding == 'auto', 'the default json_encoding is auto')
  has_json = begin
    c.query(%q{SELECT '{"a":1}'::JSON})
    true
  rescue SmartWire::Error => e
    puts "  note: no JSON types here (#{e.message.strip[0, 60]})"
    false
  end
  unless has_json
    check(c.query('SELECT 1').rows == [['1']], 'the connection works after the refused JSON cast')
    c.close
    next
  end
  begin
    TABLES.each do |t, (type, l9, u8)|
      c.do("DROP TABLE #{t}") rescue nil
      c.do("CREATE TABLE #{t} (ID INT, V #{type})")
      c.query_params("INSERT INTO #{t} VALUES (1, ?)", [l9])
      c.query_params("INSERT INTO #{t} VALUES (2, ?)", [u8])
      r = c.query("SELECT V FROM #{t} ORDER BY ID").rows.flatten
      check(same?(r[0], l9), "#{type} table path, auto: the LATIN9 value reads right (#{r[0].inspect})")
      check(same?(r[1], u8), "#{type} table path, auto: the UTF-8 value reads right (#{r[1].inspect})")
      r = c.query("SELECT '#{l9.gsub("'", "''")}'::#{type}, '#{u8.gsub("'", "''")}'::#{type}").rows.first
      check(same?(r[0], l9) && same?(r[1], u8), "#{type} text-row path, auto: both values read right (#{r.inspect})")
    end

    u = open.call(json_encoding: 'utf8')
    u.begin_transaction
    u.do("INSERT INTO I1063_J VALUES (3, '{\"k\":1}')")
    e = (u.query('SELECT V FROM I1063_J ORDER BY ID') rescue $!)
    check(e.is_a?(SmartWire::CharDecodeError) && e.sqlstate == '22021', "utf8: the LATIN9 value raises 22021 (#{e.class})")
    check(u.in_transaction? && !u.transaction_failed?, 'utf8: the decode error does not mark the transaction failed')
    r = (u.query('SELECT V FROM I1063_J WHERE ID = 2').rows rescue $!)
    check(r.is_a?(Array) && same?(r[0][0], U8), "utf8: the next statement reads the UTF-8 value (#{r.inspect})")
    u.commit
    check(c.query('SELECT COUNT(*) FROM I1063_J').rows == [['3']], 'utf8: COMMIT stored the row of the transaction')
    u.close

    l = open.call(json_encoding: 'latin9')
    r = l.query('SELECT V FROM I1063_J WHERE ID = 1').rows
    check(same?(r[0][0], L9), "latin9: the LATIN9 value reads right (#{r.inspect})")
    l.close
  ensure
    TABLES.each_key { |t| c.do("DROP TABLE #{t}") rescue nil }
    c.close
  end
end

puts($failures.zero? ? 'ALL OK' : "#{$failures} FAILED")
exit($failures.zero? ? 0 : 1)
