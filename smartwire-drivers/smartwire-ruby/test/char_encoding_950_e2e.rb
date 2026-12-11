#!/usr/bin/env ruby
# Live #950: the connect option char_varchar_encoding on real appliances.
# Table I950_ENC (dropped at the end): V VARCHAR, C CHAR and N NVARCHAR
# with '€uro Š ž œ Ÿ', and U VARCHAR with the UTF-8 BYTES of 'café ż €'.
# - latin9 (default) gives V, C and N unchanged.
# - latin1 gives '¤uro ¦ ¸ ½ ¾' for V and C; N stays unchanged.
# - utf8 gives U as 'café ż €'; V raises CharDecodeError; then SELECT 1
#   runs on the same connection.
# - An unknown value raises before any network I/O.
# Small statements only (NPS 7.2 is fragile).
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby char_encoding_950_e2e.rb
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

EURO = '€uro Š ž œ Ÿ'
EURO_L1 = '¤uro ¦ ¸ ½ ¾'
CAFE = 'café ż €'
# The session is UTF-8 and the database stores LATIN9: the server converts a
# literal to LATIN9. To store the UTF-8 BYTES of CAFE, send the characters
# whose LATIN9 bytes are those bytes.
CAFE_AS_LATIN9 = CAFE.b.force_encoding(Encoding::ISO_8859_15).encode(Encoding::UTF_8)
def utf8?(s) = s.is_a?(String) && s.encoding == Encoding::UTF_8 && s.valid_encoding?

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  open = ->(**o) { SmartWire::Client.connect(host: host, user: user, password: password, database: db, **o) }
  base = open.call
  begin
    base.query('DROP TABLE I950_ENC IF EXISTS')
    base.query('CREATE TABLE I950_ENC (V VARCHAR(20), C CHAR(12), N NVARCHAR(20), U VARCHAR(20))')
    base.query("INSERT INTO I950_ENC VALUES ('#{EURO}', '#{EURO}', '#{EURO}', '#{CAFE_AS_LATIN9}')")
    lens = base.query('SELECT LENGTH(V), LENGTH(U) FROM I950_ENC').rows[0]
    check(lens == %w[12 12], "stored bytes: V 12, U 12 (the UTF-8 bytes of #{CAFE}): got #{lens.inspect}")

    { nil => EURO, 'latin9' => EURO, 'LATIN1' => EURO_L1 }.each do |enc, want|
      c = enc ? open.call(char_varchar_encoding: enc) : base
      v, ch, nv = c.query('SELECT V, C, N FROM I950_ENC').rows[0]
      label = enc || 'default'
      check(v == want && utf8?(v), "#{label}: VARCHAR #{v.inspect}")
      check(ch == want && utf8?(ch), "#{label}: CHAR #{ch.inspect}")
      check(nv == EURO && utf8?(nv), "#{label}: NVARCHAR #{nv.inspect}")
      e = c.query("SELECT CAST('#{EURO}' AS VARCHAR(20))").rows[0][0]
      check(e == EURO, "#{label}: an expression with no table stays session UTF-8: #{e.inspect}")
      c.close unless c.equal?(base)
    end

    u = open.call(char_varchar_encoding: 'utf-8')
    got = u.query('SELECT U FROM I950_ENC').rows[0][0]
    check(got == CAFE && utf8?(got), "utf8: VARCHAR with UTF-8 bytes gives #{got.inspect}")
    nv = u.query('SELECT N FROM I950_ENC').rows[0][0]
    check(nv == EURO, "utf8: NVARCHAR #{nv.inspect}")
    begin
      r = u.query('SELECT V FROM I950_ENC')
      check(false, "utf8: LATIN9 bytes must raise, got #{r.rows.inspect}")
    rescue SmartWire::CharDecodeError => e
      check(e.message.include?('column 1 (V)'), "utf8: CharDecodeError #{e.message}")
    end
    check(u.query('SELECT 1').rows == [['1']], 'utf8: SELECT 1 on the same connection after the error')
    u.close

    begin
      open.call(char_varchar_encoding: 'ebcdic').close
      check(false, 'ebcdic must raise')
    rescue SmartWire::Error => e
      check(e.message.include?('no connection was opened'), "unknown value: #{e.message}")
    end
  ensure
    begin
      base.query('DROP TABLE I950_ENC IF EXISTS')
      puts '  dropped I950_ENC'
    rescue SmartWire::Error => e
      $failures += 1
      puts "  FAIL drop: #{e.message}"
    end
    base.close
  end
end

puts $failures.zero? ? 'ALL OK' : "#{$failures} FAILED"
exit($failures.zero? ? 0 : 1)
