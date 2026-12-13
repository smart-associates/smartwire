#!/usr/bin/env ruby
# frozen_string_literal: true

# Test for the line end of a -- comment (CATALOG-AND-LOAD.md section 5.1
# rule 9, batch B2 item 1). NPS ends a -- comment at the first CR or LF
# (live on NPS 7.2 and 11.2: "SELECT 1 AS a --x" CR ", 2 AS b" gives two
# columns). Every SQL scanner of the driver must use this rule. A scanner
# that waits for LF reads the code after a CR as comment: a ';' there starts
# a second statement that the check does not see, and a bound value after
# it can leave its literal.
#
# One check (or more) for each scanner:
#   code_positions      the ';' check of a DDL fragment (Catalog#check_fragment)
#   placeholder_positions  the '?' scan of query_params and prepare
#   statement_words     statement_heads, sets_datestyle?, changes_session?,
#                       the COMMIT / ROLLBACK count of the transaction guard
#   into_temp?          the INTO TEMP scan of changes_session?
#   first_keyword?      the first keyword (failed transaction, tx_control?)
#   batch_template      the trailing -- comment cut of execute_batch
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'

$failures = 0
def check(cond, msg)
  if cond
    puts "ok   #{msg}"
  else
    $failures += 1
    warn "FAILED: #{msg}"
  end
end

def raises(klass = SmartWire::Error, part = nil)
  yield
  nil
rescue StandardError => e
  e.is_a?(klass) && (part.nil? || e.message.include?(part)) ? e : nil
end

# The value of the block, or the exception that it raised: a scanner with
# the old rule can raise, and the next checks must still run.
def safe
  yield
rescue StandardError => e
  e
end

CR = "\r"
client = SmartWire::Client.allocate

# ---- (a) the fragment check refuses a ';' after '--c' CR ------------------------
cat = SmartWire::Catalog.new(Object.new)
e = raises(SmartWire::CatalogError, "';'") { cat.send(:check_fragment, 'f', "x --c#{CR}; DROP TABLE t", false) }
check(e, "check_fragment refuses 'x --c CR; DROP TABLE t' (#{e&.message.inspect})")
check(raises(SmartWire::CatalogError, "'--'") { cat.send(:check_fragment, 'f', 'x --c', false) },
      'check_fragment still refuses a -- comment that runs to the end')
check(safe { cat.send(:check_fragment, 'f', "x --c#{CR}y", false) } == "x --c#{CR}y", 'check_fragment takes code after a CR')
check(SmartWire.code_positions("a --b#{CR}c") == [0, 6], 'code_positions: the code after CR counts')

# ---- (b) a placeholder after '--c' CR is bound --------------------------------
check(SmartWire.placeholder_positions("SELECT 1 --c#{CR}, ?") == [15], 'placeholder_positions finds the ? after CR')
got = safe { client.render_params("SELECT 1 --c#{CR}, ?", [7]) }
check(got == "SELECT 1 --c#{CR},  7", "render_params binds the ? after CR (#{got.inspect})")
check(SmartWire.placeholder_positions("SELECT 1 --c ?#{CR}").empty?, 'a ? before the CR is still comment')

# ---- (c) the injection case: the server reads a literal after the CR ----------
# "SELECT 1 --'" CR ", '" LF " ?" : NPS ends the comment at the CR, so "'" LF
# " ?" opens a literal that does not end. A scan that waits for LF reads
# "--'" CR ", '" as comment and binds the value into code. The driver must
# refuse the text, as the server reads it, and send nothing.
inj = "SELECT 1 --'#{CR}, '\n ?"
e = raises(SmartWire::Error, 'unterminated string literal') { client.render_params(inj, ["x' OR 1=1 --"]) }
check(e, "the injection text is refused, not rendered (#{e&.message.inspect})")
check(raises(SmartWire::Error, 'unterminated') { SmartWire::Statement.new(client, inj) },
      'prepare refuses the injection text too')

# ---- statement_words and its users ----------------------------------------------
check(SmartWire.statement_heads("SELECT 1 --x#{CR}; COMMIT") == %w[SELECT COMMIT],
      'statement_heads: the ; after CR splits')
check(SmartWire.sets_datestyle?("SELECT 1 --x#{CR}; SET DATESTYLE TO 'DMY'"),
      'sets_datestyle?: the SET after CR counts')
check(SmartWire.changes_session?("SELECT 1 --x#{CR}; SET x = 1"), 'changes_session?: the SET after CR is a change')
check(!SmartWire.changes_session?("SELECT 1 --x; SET x = 1\n"), 'changes_session?: a SET inside the comment is no change')
ends = client.send(:tx_end_statements, "SELECT 1 --x#{CR}; COMMIT")
check(ends[:commits] == 1 && ends[:count] == 2, "tx_end_statements counts the COMMIT after CR (#{ends.inspect})")
client.instance_variable_set(:@tx_block, true)
e = raises(SmartWire::Error, 'COMMIT or ROLLBACK in the SQL text') { client.send(:execute_owned, "SELECT 1 --x#{CR}; COMMIT", nil) }
check(e, 'the transaction guard refuses a COMMIT after CR inside Client#transaction')
client.instance_variable_set(:@tx_block, false)

# ---- into_temp? -------------------------------------------------------------------
check(SmartWire.into_temp?("SELECT 1 INTO --x#{CR} TEMP t"), 'into_temp?: TEMP after CR follows INTO')
check(!SmartWire.into_temp?("SELECT 1 --INTO TEMP t\nFROM x"), 'into_temp?: INTO TEMP inside the comment is no code')

# ---- first_keyword? ---------------------------------------------------------------
check(client.send(:first_keyword?, "--x#{CR}COMMIT", 'COMMIT'), 'first_keyword?: the word after CR is the first keyword')
check(client.send(:tx_control?, "-- note#{CR}ROLLBACK"), 'tx_control?: ROLLBACK after CR is transaction control')

# ---- batch_template ---------------------------------------------------------------
e = raises(SmartWire::Error, 'execute_batch takes one statement') { client.send(:batch_template, "INSERT INTO t VALUES (?) --c#{CR};SELECT 2") }
check(e, 'batch_template does not cut the code after a CR; two statements are refused')
check(safe { client.send(:batch_template, 'INSERT INTO t VALUES (?) --c') } == 'INSERT INTO t VALUES (?)',
      'batch_template still cuts a trailing comment')

# ---- QUOTED SET NAME: the SET DATESTYLE guard reads a quoted name -----------
# NPS takes SET "DATESTYLE" TO 'SQL' and SET "datestyle" TO 'SQL' (live, NPS
# 7.2 and 11.2), and the date text of the driver then breaks.
check(SmartWire.sets_datestyle?(%q(SET "DATESTYLE" TO 'SQL')), 'sets_datestyle?: SET "DATESTYLE" is refused')
check(SmartWire.sets_datestyle?(%q(SET "datestyle" TO 'SQL')), 'sets_datestyle?: SET "datestyle" is refused')
check(SmartWire.sets_datestyle?(%q(SET SESSION "DateStyle" TO ISO)), 'sets_datestyle?: SET SESSION "DateStyle" is refused')
check(SmartWire.sets_datestyle?(%Q(SELECT 1 --x#{CR}; SET "datestyle" TO 'SQL')), 'sets_datestyle?: a quoted SET after CR is refused')
check(SmartWire.sets_datestyle?(%q(SET "datestyle" TO 'SQL)), 'sets_datestyle?: the unsure fallback reads a quoted name too')
check(!SmartWire.sets_datestyle?(%q(SET "DATE""STYLE" TO 'SQL')), 'sets_datestyle?: another quoted name is no DATESTYLE')
# DATESTYLE GUARD WITH COMMENTS (node #1114 / dotnet #1122 round 2): a
# comment is a blank, in the sure split and in the unsure fallback.
check(SmartWire.sets_datestyle?('SET/**/DATESTYLE TO ISO'), 'sets_datestyle?: SET/**/DATESTYLE is refused')
check(SmartWire.sets_datestyle?(%Q(SET --x\n"DATESTYLE" TO ISO)), 'sets_datestyle?: SET --x LF "DATESTYLE" is refused')
check(SmartWire.sets_datestyle?(%Q(SET --x\r"datestyle" TO ISO)), 'sets_datestyle?: SET --x CR "datestyle" is refused')
check(SmartWire.sets_datestyle?('SET /* a /* b */ c */ SESSION/**/DATESTYLE TO ISO'), 'sets_datestyle?: nested comments between the words')
check(SmartWire.sets_datestyle?(%q(SET/**/DATESTYLE TO 'SQL)), 'sets_datestyle?: the unsure fallback: SET/**/DATESTYLE')
check(SmartWire.sets_datestyle?(%Q(SET --x\n"datestyle" TO 'SQL)), 'sets_datestyle?: the unsure fallback: SET --x LF "datestyle"')
check(SmartWire.sets_datestyle?(%q(SET /* a /* b */ c */ DATESTYLE TO 'SQL)), 'sets_datestyle?: the unsure fallback: nested comments')
check(SmartWire.sets_datestyle?(%q(SET/* -- */DATESTYLE TO 'SQL)), 'sets_datestyle?: the unsure fallback: a -- inside a block comment')
check(SmartWire.blank_comments("a/* -- */b--c\rd/* /* */ */e".b) == "a b \rd e", 'blank_comments: one blank per comment, left to right, nested')
check(!SmartWire.sets_datestyle?(%q(SET/**/DATESTYLEX TO 'SQL)), 'sets_datestyle?: the unsure fallback: another name is no DATESTYLE')
e = raises(SmartWire::Error, 'SET DATESTYLE is refused') { client.query('SET/**/DATESTYLE TO ISO') }
check(e, 'Client#query refuses SET/**/DATESTYLE before any send')
check(!SmartWire.sets_datestyle?(%q(SELECT "datestyle" FROM t)), 'sets_datestyle?: a quoted column is no SET')
check(SmartWire.statement_heads(%q("x" ; SELECT 1)) == ['', 'SELECT'], 'statement_heads: a quoted first word stays the empty head')
e = raises(SmartWire::Error, 'SET DATESTYLE is refused') { client.query(%q(SET "datestyle" TO 'SQL')) }
check(e, 'Client#query refuses SET "datestyle" before any send')

if $failures.zero?
  puts 'ALL OK line_end_b2_test'
else
  warn "#{$failures} FAILED"
  exit 1
end
