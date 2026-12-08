# Regression test (#237, item 1): statements after an error in a transaction
# read as success, and COMMIT reported success.
# NPS sends ReadyForQuery with NO transaction-status byte. After an error in a
# transaction it answers every later statement with the tag "*ABORT STATE*"
# and no error, and it answers COMMIT with the tag "COMMIT" while it rolls back
# (live NPS 7.2 and 11.2). The driver must keep the state itself:
#   - every statement but ROLLBACK is refused (SQLSTATE 25P02) and not sent;
#   - COMMIT becomes a ROLLBACK that the driver sends, and fails (SQLSTATE 40000).
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

# 1. The case of the issue: begin; error; insert; select; commit.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fC("BEGIN"), fZ())
  stopifnot(is.null(sw_query(f$con, "begin")))
  stopifnot(identical(sw_transaction_status(f$con), "active"))
  fake_serve(f, fE("relation does not exist SWTEST.ADMIN.SW237_NOSUCH"), fZ())
  e <- fake_err(sw_query(f$con, "select * from SW237_NOSUCH"))
  stopifnot(grepl("relation does not exist", conditionMessage(e), fixed = TRUE))
  stopifnot(identical(sw_transaction_status(f$con), "failed"))
  invisible(fake_sent(f))
  # The INSERT and the SELECT are refused and NOT sent.
  e <- fake_err(sw_execute(f$con, "insert into SW237_T values (1)"))
  stopifnot(grepl("SQLSTATE 25P02", conditionMessage(e), fixed = TRUE))
  e <- fake_err(sw_query(f$con, "select 99 as a"))
  stopifnot(grepl("SQLSTATE 25P02", conditionMessage(e), fixed = TRUE))
  stopifnot(length(fake_sent(f)) == 0)
  # COMMIT: the driver sends ROLLBACK in its place and reports a failure.
  fake_serve(f, fN("rollback"), fC("ROLLBACK"), fZ())
  e <- fake_err(sw_query(f$con, "commit"))
  m <- conditionMessage(e)
  stopifnot(grepl("rolled back, not committed", m, fixed = TRUE),
            grepl("SQLSTATE 40000", m, fixed = TRUE))
  stopifnot(identical(fake_sent(f), "ROLLBACK"))
  stopifnot(identical(sw_transaction_status(f$con), "idle"))
  # The session is in step: the next statement runs.
  fake_serve(f, fT("A"), fD("7"), fC("SELECT"), fZ())
  stopifnot(identical(sw_query(f$con, "select 7 as a")$A, "7"))
  cat("ok failed_transaction_refuses_and_commit_rolls_back\n")
})

# 2. ROLLBACK is let through in a failed transaction, also after blanks, ';'
# and comments; a word that only starts with ROLLBACK is not ROLLBACK.
local({
  stopifnot(.sw_first_keyword_is("rollback", "ROLLBACK"),
            .sw_first_keyword_is("  ; RollBack work", "ROLLBACK"),
            .sw_first_keyword_is("-- c\n/* x */ rollback;", "ROLLBACK"),
            !.sw_first_keyword_is("rollbackx", "ROLLBACK"),
            !.sw_first_keyword_is("rollback_1", "ROLLBACK"),
            !.sw_first_keyword_is("/* open comment rollback", "ROLLBACK"),
            !.sw_first_keyword_is("select 1; commit", "COMMIT"),
            .sw_first_keyword_is("COMMIT WORK", "COMMIT"))
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE; f$con$tx_failed <- TRUE
  fake_serve(f, fC("ROLLBACK"), fZ())
  stopifnot(is.null(sw_query(f$con, "/* end */ rollback work")))
  stopifnot(identical(fake_sent(f), "/* end */ rollback work"))
  stopifnot(identical(sw_transaction_status(f$con), "idle"))
  cat("ok rollback_allowed_in_failed_transaction\n")
})

# 3. A failed transaction that the client did not see: the server answers
# "*ABORT STATE*". That must fail, never read as an empty success.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fN("aborted"), fC("*ABORT STATE*"), fZ())
  e <- fake_err(sw_query(f$con, "select 99 as a"))
  stopifnot(grepl("SQLSTATE 25P02", conditionMessage(e), fixed = TRUE))
  stopifnot(identical(sw_transaction_status(f$con), "failed"))
  cat("ok abort_state_tag_is_an_error\n")
})

# 4. BEGIN and the error in ONE call: the transaction is open and failed.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fC("BEGIN"), fE("Divide by 0"), fZ())
  e <- fake_err(sw_query(f$con, "begin; select 1/0; select 3"))
  stopifnot(grepl("Divide by 0", conditionMessage(e), fixed = TRUE))
  stopifnot(identical(sw_transaction_status(f$con), "failed"))
  invisible(fake_sent(f))
  e <- fake_err(sw_query(f$con, "select 3"))
  stopifnot(grepl("SQLSTATE 25P02", conditionMessage(e), fixed = TRUE))
  stopifnot(length(fake_sent(f)) == 0)
  cat("ok begin_and_error_in_one_call\n")
})

# 5. An error outside a transaction does not block the next statement.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fE("Divide by 0"), fZ())
  invisible(fake_err(sw_query(f$con, "select 1/0")))
  stopifnot(identical(sw_transaction_status(f$con), "idle"))
  fake_serve(f, fT("A"), fD("2"), fC("SELECT"), fZ())
  stopifnot(identical(sw_query(f$con, "select 2 as a")$A, "2"))
  cat("ok error_outside_transaction_does_not_block\n")
})

# 6. The server itself fails the COMMIT of an open transaction: the driver
# sends ROLLBACK, so client and server agree that the transaction is over.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE
  fake_serve(f, fE("serialization failure"), fZ(), fC("ROLLBACK"), fZ())
  e <- fake_err(sw_query(f$con, "commit"))
  m <- conditionMessage(e)
  stopifnot(grepl("serialization failure", m, fixed = TRUE),
            grepl("the transaction is rolled back", m, fixed = TRUE))
  stopifnot(identical(fake_sent(f), c("commit", "ROLLBACK")))
  stopifnot(identical(sw_transaction_status(f$con), "idle"))
  cat("ok server_commit_error_rolls_back\n")
})

# 7. COMMIT of a failed transaction, and the ROLLBACK in its place fails too:
# the error says so. Nothing reads as committed.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE; f$con$tx_failed <- TRUE
  fake_serve(f, fE("rollback refused"), fZ())
  e <- fake_err(sw_query(f$con, "commit"))
  m <- conditionMessage(e)
  stopifnot(grepl("COMMIT refused", m, fixed = TRUE),
            grepl("ROLLBACK sent in its place failed too", m, fixed = TRUE),
            grepl("rollback refused", m, fixed = TRUE))
  stopifnot(identical(fake_sent(f), "ROLLBACK"))
  cat("ok commit_refused_rollback_failed\n")
})
