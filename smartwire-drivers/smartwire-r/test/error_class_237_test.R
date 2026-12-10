# Regression test (#237 review, PR #261): every error of sw_query() and
# sw_query_multi() has class "smartwire_error", so one handler catches them
# all; 25P02 and 40000 carry a sqlstate field. A failed send marks the
# connection closed, and sw_transaction_status() then says "closed".
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

is_sw <- function(e) inherits(e, "smartwire_error") && is.list(e$results)

# 1. Every error path has the class; codes where a code exists.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  e <- fake_err(sw_query_multi(f$con, ""))                       # empty SQL
  stopifnot(is_sw(e), grepl("empty SQL", conditionMessage(e)))
  e <- fake_err(sw_query(f$con, NA_character_))                  # not a string
  stopifnot(is_sw(e))
  f$con$in_tx <- TRUE; f$con$tx_failed <- TRUE
  e <- fake_err(sw_query_multi(f$con, "select 1"))               # 25P02
  stopifnot(is_sw(e), identical(e$sqlstate, "25P02"))
  fake_serve(f, fC("ROLLBACK"), fZ())
  e <- fake_err(sw_query(f$con, "commit"))                       # 40000
  stopifnot(is_sw(e), identical(e$sqlstate, "40000"))
  invisible(fake_sent(f))
  fake_serve(f, fC("*ABORT STATE*"), fZ())                       # 25P02 from the tag
  e <- fake_err(sw_query(f$con, "select 1"))
  stopifnot(is_sw(e), identical(e$sqlstate, "25P02"))
  sw_query_ok <- function() { fake_serve(f, fC("ROLLBACK"), fZ()); sw_query(f$con, "rollback") }
  sw_query_ok()
  fake_serve(f, fE("Divide by 0"), fZ())                         # server error
  e <- fake_err(sw_query(f$con, "select 1/0"))
  stopifnot(is_sw(e), identical(e$sqlstate, "22012"))   # (#817) from error-rules.json
  fake_serve(f, fD("1"), fZ())                                   # protocol error
  e <- fake_err(sw_query_multi(f$con, "select 1"))
  stopifnot(is_sw(e), grepl("protocol error", conditionMessage(e)))
  e <- fake_err(sw_query(f$con, "select 1"))                     # connection closed
  stopifnot(is_sw(e), grepl("connection is closed", conditionMessage(e)))
  stopifnot(identical(sw_transaction_status(f$con), "closed"))
  cat("ok every_query_error_is_a_smartwire_error\n")
})

# 2. A send that fails marks the connection closed; the stale transaction
# state is not reported.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE
  close(f$con$s)                       # the next write fails
  e <- fake_err(sw_query(f$con, "select 1"))
  stopifnot(is_sw(e), isTRUE(f$con$closed))
  stopifnot(identical(sw_transaction_status(f$con), "closed"))
  cat("ok failed_send_closes_connection\n")
})
