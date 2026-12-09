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
cat("ALL #716 TESTS PASSED\n")
