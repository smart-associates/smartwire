# Test for #716: when statement k of a text fails, the error names k, gives the
# rows of statements 1..k-1 and says if they are committed (autocommit) or not
# (inside a transaction). Before, the message was the bare server text.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

msg_of <- function(f, sql) tryCatch({ sw_query_multi(f$con, sql); "" },
                                    error = function(e) e)
local({
  f <- fake_open()
  on.exit(fake_close(f))
  # autocommit: set 3 fails after 1 + 2 rows
  fake_serve(f, fC("INSERT 0 1"), fC("INSERT 0 2"), fE("value 'toolong' too large for column"), fZ())
  e <- msg_of(f, "insert ...; insert ...; insert ...")
  stopifnot(inherits(e, "smartwire_error"), length(e$results) == 2L,
            grepl("statement 3 failed", conditionMessage(e), fixed = TRUE),
            grepl("(3 rows)", conditionMessage(e), fixed = TRUE),
            grepl("are committed", conditionMessage(e), fixed = TRUE),
            grepl("too large", conditionMessage(e), fixed = TRUE))
  cat("ok autocommit_names_set_rows_and_commit\n")
  # inside a transaction: not committed, aborted
  fake_serve(f, fC("BEGIN"), fC("INSERT 0 1"), fE("value 'toolong' too large for column"), fZ())
  e <- msg_of(f, "begin; insert ...; insert ...")
  stopifnot(grepl("statement 3 failed", conditionMessage(e), fixed = TRUE),
            grepl("(1 row)", conditionMessage(e), fixed = TRUE),
            grepl("not committed, the transaction is aborted", conditionMessage(e), fixed = TRUE))
  cat("ok transaction_says_not_committed\n")
  # first statement fails: nothing ran, message unchanged
  f$con$in_tx <- FALSE; f$con$tx_failed <- FALSE
  fake_serve(f, fE("bad"), fZ())
  e <- msg_of(f, "insert ...")
  stopifnot(grepl("bad", conditionMessage(e)), !grepl("statement 1", conditionMessage(e), fixed = TRUE))
  cat("ok first_statement_failure_unchanged\n")
})

# Cases where no commit state may be claimed (Go rule): the error stays plain.
no_claim <- function(m) !grepl("statement [0-9]+ failed| ran \\(", m)
fresh <- function() { f <- fake_open(); f$con$in_tx <- FALSE; f$con$tx_failed <- FALSE; f }
local({
  # COMMIT answered with ROLLBACK (40000): the ROLLBACK is not a set that ran.
  f <- fresh(); on.exit(fake_close(f))
  fake_serve(f, fC("BEGIN"), fC("INSERT 0 1"), fC("ROLLBACK"), fZ())
  f$con$in_tx <- FALSE
  e <- msg_of(f, "begin; insert ...; commit")
  stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "40000"),
            no_claim(conditionMessage(e)))
  cat("ok commit_rolled_back_makes_no_claim\n")
})
local({
  # COMMIT ignored notice: server rolled back.
  f <- fresh(); on.exit(fake_close(f))
  fake_serve(f, fC("INSERT 0 2"), fN("transaction is aborted, COMMIT ignored; now accepting queries"),
             fC("COMMIT"), fZ())
  e <- msg_of(f, "insert ...; commit")
  stopifnot(identical(e$sqlstate, "40000"), no_claim(conditionMessage(e)))
  cat("ok commit_ignored_makes_no_claim\n")
})
local({
  # An explicit COMMIT or ROLLBACK in the text: the state of earlier sets is not
  # known from the end state alone.
  f <- fresh(); on.exit(fake_close(f))
  fake_serve(f, fC("BEGIN"), fC("INSERT 0 1"), fC("ROLLBACK"), fE("value too large"), fZ())
  e <- msg_of(f, "begin; insert ...; rollback; insert ...")
  stopifnot(no_claim(conditionMessage(e)))
  fake_serve(f, fC("INSERT 0 1"), fC("COMMIT"), fE("value too large"), fZ())
  e <- msg_of(f, "insert ...; commit; insert ...")
  stopifnot(no_claim(conditionMessage(e)))
  cat("ok explicit_commit_or_rollback_makes_no_claim\n")
})
local({
  # The batch started inside a transaction that ended in the text: no claim.
  f <- fresh(); on.exit(fake_close(f))
  f$con$in_tx <- TRUE
  fake_serve(f, fC("INSERT 0 1"), fE("value too large"), fZ())
  e <- msg_of(f, "insert ...; insert ...")
  stopifnot(grepl("not committed", conditionMessage(e), fixed = TRUE))
  cat("ok batch_inside_open_transaction_not_committed\n")
})
local({
  # A guard error (server ignored the statement in an aborted transaction).
  f <- fresh(); on.exit(fake_close(f))
  fake_serve(f, fC("INSERT 0 1"), fC("*ABORT STATE*"), fZ())
  e <- msg_of(f, "insert ...; insert ...")
  stopifnot(identical(e$sqlstate, "25P02"), no_claim(conditionMessage(e)))
  cat("ok guard_error_makes_no_claim\n")
})
local({
  # A text that cannot be split: no claim.
  f <- fresh(); on.exit(fake_close(f))
  fake_serve(f, fC("INSERT 0 1"), fE("boom"), fZ())
  e <- msg_of(f, "create procedure p() begin_proc ...")
  stopifnot(no_claim(conditionMessage(e)))
  cat("ok unsplittable_text_makes_no_claim\n")
})
local({
  # Connection lost after set 1: the connection error, no commit claim.
  f <- fresh(); on.exit(fake_close(f))
  fake_serve(f, fC("INSERT 0 1"))
  close(f$ss)
  e <- msg_of(f, "insert ...; insert ...")
  stopifnot(inherits(e, "smartwire_error"), no_claim(conditionMessage(e)))
  cat("ok connection_lost_makes_no_claim\n")
})
cat("ALL #716 TESTS PASSED\n")
