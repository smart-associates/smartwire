#!/usr/bin/env ruby
# frozen_string_literal: true

# Test for the owed items of batch B2 (ruby):
# 1  The identifier_case of the server is kept on the Client, the owner of
#    the session. Two leases of the same pooled connection send ONE
#    identifier_case query; a lease of a new connection (after the pool
#    dropped a changed session) reads its own value, never the value of
#    another session.
# 2  NAME TRIM: blanks around a plain name are not part of it, in the one
#    fold function (catalog and load agree: "id, name" gives NAME). A name
#    in double quotes keeps the blanks inside the quotes.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require_relative 'fake_nps_816'

def text_col(name) = msg('T', [1].pack('s>') + "#{name}\0" + [25, -1, -1].pack('l> s> l>') + "\0")

# ---- 1 the identifier_case read once for each session ---------------------------
sessions = 0
case_reads = Hash.new(0) # connection number => identifier_case queries
answers = { 1 => 'UPPERCASE', 2 => 'LOWERCASE' }
lock = Mutex.new
fake = FakeNps.new do |sql, sock, _f|
  id = Thread.current[:sw_id] ||= lock.synchronize { sessions += 1 }
  if sql == 'SELECT identifier_case'
    case_reads[id] += 1
    sock.write(text_col('IDENTIFIER_CASE') + data_row(answers.fetch(id, 'UPPERCASE')) + done + ready)
  elsif sql == 'SELECT version() AS version'
    sock.write(text_col('VERSION') + data_row('Release 11.2.1.10 [Build 1]') + done + ready)
  else
    sock.write(done('SELECT') + ready)
  end
end
pool = SmartWire::Pool.new(size: 1, host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p')
a = pool.with { |l| l.catalog.identifier_case }
b = pool.with { |l| l.catalog.identifier_case }
check(a == 'UPPERCASE' && b == 'UPPERCASE', "two leases of one connection read UPPERCASE (#{a.inspect}, #{b.inspect})")
check(case_reads[1] == 1, "two leases of one connection send one identifier_case query (#{case_reads.inspect})")
check(pool.with { |l| l.catalog.fold_name('orders') } == 'ORDERS', 'a third lease folds with the kept value')
check(case_reads[1] == 1, 'the third lease sends no query either')
# A SET changes the session: the pool drops the connection at the checkin.
pool.with { |l| l.query('set x = 1') }
c2 = pool.with { |l| [l.catalog.identifier_case, l.catalog.fold_name('Orders')] }
check(c2 == %w[LOWERCASE orders], "a new connection reads its own identifier_case, never the old one (#{c2.inspect})")
check(case_reads[2] == 1, "the new connection sends its own query (#{case_reads.inspect})")
# After the checkin a lease refuses, also for the kept value.
lease = pool.checkout
pool.checkin(lease)
e = begin
  lease.catalog.identifier_case
  nil
rescue SmartWire::Error => x
  x
end
check(e&.message&.include?('checked in'), "a checked-in lease refuses the identifier_case (#{e.inspect})")
pool.close
fake.close
puts 'ok 1 identifier_case: one read for each session, shared by its leases'

# ---- 2 NAME TRIM -------------------------------------------------------------------
doc = SmartWire::Catalog.document
fold = ->(t) { SmartWire::Catalog.fold_name(doc, 'UPPERCASE', t) }
check(fold.call(' name ') == 'NAME', 'a plain name loses the blanks around it')
check(fold.call("\tid\r\n") == 'ID', 'tab, CR and LF around a plain name go too')
check(fold.call(' "a b " ') == 'a b ', 'a quoted name keeps the blanks inside the quotes')
check(fold.call('"  x"') == '  x', 'a quoted name keeps leading blanks inside the quotes')
check(%w[id name].map { |n| fold.call(n) } == 'id, name'.split(',').map { |n| fold.call(n) }, '"id, name" split at the comma gives ID and NAME')
check(SmartWire::Catalog.quoted_name?(' "x"'), 'a quoted name with blanks before it is quoted')
puts 'ok 2 NAME TRIM'

finish!
