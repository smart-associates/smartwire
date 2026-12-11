#!/usr/bin/env ruby
# Test for #983, part 3: prepared statements and batch execution.
# - prepare(sql) checks the template once and binds with the same literal
#   rules as query_params (#80, #93, #487): the safe literal boundary.
# - execute_batch(sql, sets) gives one count per set. Under autocommit, a
#   DML batch of two or more sets runs in ONE transaction and commits once,
#   as the Python driver (#835). A failed set rolls back every set, and the
#   error names the set. Inside a caller's transaction the driver opens
#   none, and a failed set fails that transaction (#237).
# - The sets go in chunks of statements in one SQL text. The driver checks
#   on the client that a chunk splits into exactly one statement per set
#   before it sends it: a template with two statements, or a trailing
#   comment that hides the next set, is refused, and nothing is sent.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require_relative 'fake_nps_816'

SmartWire::Client.drain_seconds = 4

# The fake answers each statement of a text: INSERT 0 1, or an error for a
# statement that contains 'BOOM' (NPS runs nothing after a failed statement).
texts = []
fake = FakeNps.new do |sql, c, _f|
  texts << sql
  up = sql.strip.upcase
  if %w[BEGIN COMMIT ROLLBACK].include?(up)
    c.write(done(up) + ready)
  elsif up.start_with?('SELECT')
    c.write(row_desc + data_row(1) + done + ready)
  else
    out = +''.b
    SmartWire.statement_heads(sql).size.times do |k|
      stmt = sql.split("\n;\n")[k].to_s
      if stmt.include?('BOOM')
        out << msg('E', "ERROR:  value too large\n\0")
        break
      end
      out << done(stmt.include?('UPDATE') ? 'UPDATE 2' : 'INSERT 0 1')
    end
    c.write(out + ready)
  end
end

c = connect(fake)

# ---- prepare ------------------------------------------------------------------
st = c.prepare('INSERT INTO t VALUES (?, ?)')
check(st.param_count == 2, "param_count: #{st.param_count}")
check(st.do(1, "O'Brien") == 1, 'Statement#do gives the count')
check(texts.last == "INSERT INTO t VALUES ( 1, 'O''Brien')", "quote doubled: #{texts.last.inspect}")
begin
  st.do(1)
  check(false, 'too few parameters must raise')
rescue SmartWire::Error => e
  check(e.message.include?('parameter 2'), e.message)
end
n = texts.size
begin
  st.do(1, "a\0b")
  check(false, 'a NUL byte must raise')
rescue SmartWire::Error => e
  check(e.message.include?('NUL') && texts.size == n, "NUL refused, nothing sent: #{e.message}")
end
begin
  c.prepare("SELECT 'open")
  check(false, 'an unterminated literal in the template must raise at prepare')
rescue SmartWire::Error => e
  check(e.message.include?('unterminated'), e.message)
end
sel = c.prepare('SELECT ?')
check(sel.query(5).rows == [['1']], 'Statement#query gives the Result')
check(texts.last == 'SELECT  5', "bound SELECT: #{texts.last.inspect}")
got = []
sel.each_row(7) { |r| got << r }
check(got == [['1']] && texts.last == 'SELECT  7', 'Statement#each_row')
check(sel.sql == 'SELECT ?', 'Statement#sql')

# ---- execute_batch: one transaction, chunked ------------------------------------
n = texts.size
counts = c.execute_batch('INSERT INTO t VALUES (?, ?)', [[1, 'a'], [2, "b'"], [3, nil]])
check(counts == [1, 1, 1], "counts: #{counts.inspect}")
sent = texts[n..]
check(sent.first == 'BEGIN' && sent.last == 'COMMIT', "one transaction: #{sent.inspect}")
check(sent[1] == "INSERT INTO t VALUES ( 1, 'a')\n;\nINSERT INTO t VALUES ( 2, 'b''')\n;\nINSERT INTO t VALUES ( 3, NULL)",
      "one chunk: #{sent[1].inspect}")
check(!c.in_transaction?, 'no transaction after the batch')
check(c.execute_batch('INSERT INTO t VALUES (?)', []) == [], 'no sets: nothing')
n = texts.size
check(c.execute_batch('INSERT INTO t VALUES (?)', [[1]]) == [1] && texts[n..] == ['INSERT INTO t VALUES ( 1)'],
      "one set: no transaction #{texts[n..].inspect}")
check(c.execute_batch('UPDATE t SET a = ?', [[1], [2]]) == [2, 2], 'UPDATE counts')
# A trailing ';' and a trailing comment are taken off, so no set hides the next.
n = texts.size
check(c.execute_batch("INSERT INTO t VALUES (?); -- note\n", [[1], [2]]) == [1, 1], 'trailing ; and comment')
check(texts[n + 1] == "INSERT INTO t VALUES ( 1)\n;\nINSERT INTO t VALUES ( 2)", "comment removed: #{texts[n + 1].inspect}")
n = texts.size
check(c.execute_batch('INSERT INTO t VALUES (?) -- note', [[1], [2]]) == [1, 1], 'a -- comment at the end')
check(SmartWire.statement_heads(texts[n + 1]).size == 2, "the comment does not hide set 2: #{texts[n + 1].inspect}")

# Many sets: more than one chunk, still one transaction.
n = texts.size
counts = c.execute_batch('INSERT INTO t VALUES (?)', (1..2500).map { |i| [i] })
check(counts.size == 2500 && counts.all?(1), "2500 counts: #{counts.size}")
sent = texts[n..]
check(sent.first == 'BEGIN' && sent.last == 'COMMIT' && sent.size == 5, "3 chunks in one transaction: #{sent.size}")

# ---- the guards: refused before any send ----------------------------------------
[['INSERT INTO t VALUES (?); INSERT INTO u VALUES (?)', [[1, 2], [3, 4]], 'one statement'],
 ['INSERT INTO t VALUES (?)', [[1], 'x'], 'Array'],
 ['', [[1]], 'empty']].each do |sql, sets, word|
  n = texts.size
  c.execute_batch(sql, sets)
  check(false, "#{sql.inspect} #{sets.inspect} must raise")
rescue SmartWire::Error => e
  check(e.message.include?(word) && texts.size == n, "refused, nothing sent (#{word}): #{e.message}")
end

# The split check fires on its own: with the template check bypassed, a
# two-statement template is still refused before the send.
c2 = connect(fake)
c2.define_singleton_method(:batch_template) { |sql| sql }
n = texts.size
begin
  c2.execute_batch('INSERT INTO t VALUES (?); INSERT INTO u VALUES (?)', [[1, 2], [3, 4]])
  check(false, 'the split check must refuse a chunk with 4 statements for 2 sets')
rescue SmartWire::Error => e
  check(e.message.include?('splits into 4') && texts[n..] == %w[BEGIN ROLLBACK],
        "split check, no INSERT sent: #{e.message} #{texts[n..].inspect}")
end
c2.close
# The server gives fewer results than sets: never a short count list.
short = FakeNps.new do |sql, sock, _f|
  up = sql.strip.upcase
  sock.write(%w[BEGIN COMMIT ROLLBACK].include?(up) ? done(up) + ready : done('INSERT 0 1') + ready)
end
c3 = connect(short)
begin
  c3.execute_batch('INSERT INTO t VALUES (?)', [[1], [2]])
  check(false, '1 result for 2 sets must raise')
rescue SmartWire::Error => e
  check(e.message.include?('1 results for 2 sets') && !c3.in_transaction?, e.message)
end
c3.close
short.close

# ---- a failed set: all rolled back, the error names the set --------------------
n = texts.size
begin
  c.execute_batch('INSERT INTO t VALUES (?)', [['ok'], ['ok'], ['BOOM'], ['ok']])
  check(false, 'a failed set must raise')
rescue SmartWire::Error => e
  check(e.message.include?('value too large') && e.message.include?('set 3 of 4') &&
        e.message.include?('no set is committed'), "the error names the set: #{e.message}")
end
check(texts.last == 'ROLLBACK' && !c.in_transaction?, "rolled back: #{texts[n..].inspect}")

# Inside the caller's transaction: no own BEGIN or COMMIT; the failure fails it.
c.begin_transaction
n = texts.size
check(c.execute_batch('INSERT INTO t VALUES (?)', [[1], [2]]) == [1, 1], 'batch in a transaction')
check(texts[n..].size == 1 && c.in_transaction?, "no own BEGIN or COMMIT: #{texts[n..].inspect}")
begin
  c.execute_batch('INSERT INTO t VALUES (?)', [['ok'], ['BOOM']])
  check(false, 'must raise')
rescue SmartWire::Error => e
  check(e.message.include?('set 2 of 2') && e.message.include?('roll back'), e.message)
end
check(c.transaction_failed?, 'the caller transaction is failed')
c.rollback

# autocommit = false: the implicit BEGIN; the transaction stays open.
c.autocommit = false
n = texts.size
c.execute_batch('INSERT INTO t VALUES (?)', [[1], [2]])
check(texts[n..].first == 'BEGIN' && texts.last != 'COMMIT' && c.in_transaction?, "autocommit false: #{texts[n..].inspect}")
c.rollback
c.autocommit = true
c.close
fake.close
finish!
