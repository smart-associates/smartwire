# Test (#988): NOTICE messages of a statement reach the caller. Before, the
# driver dropped every notice except "COMMIT ignored". Now sw_notices(con)
# gives the notice texts of the last call, oldest first, at most the last 100
# (rule 9.7 of docs/session-settings.md). Each new call starts an empty list.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

local({
  f <- fake_open()
  on.exit(fake_close(f))
  stopifnot(identical(sw_notices(f$con), character(0)))
  fake_serve(f, fP(), fN("table I988 does not exist, skipping"), fT("ONE"), fD("1"),
             fN("second notice"), fC("SELECT 1"), fZ())
  df <- sw_query(f$con, "drop table I988 if exists; select 1")
  stopifnot(identical(df$ONE, "1"))
  stopifnot(identical(sw_notices(f$con),
                      c("NOTICE:  table I988 does not exist, skipping", "NOTICE:  second notice")))
  # The next call starts empty.
  fake_serve(f, fP(), fT("ONE"), fD("1"), fC("SELECT 1"), fZ())
  sw_query(f$con, "select 1")
  stopifnot(identical(sw_notices(f$con), character(0)))
  cat("ok notices_of_last_call\n")
})

local({
  f <- fake_open()
  on.exit(fake_close(f))
  ns <- do.call(c, lapply(1:150, function(i) fN(sprintf("n%03d", i))))
  fake_serve(f, fP(), ns, fC("SELECT 0"), fZ())
  sw_query(f$con, "call p()")
  n <- sw_notices(f$con)
  stopifnot(length(n) == 100L, identical(n[1], "NOTICE:  n051"), identical(n[100], "NOTICE:  n150"))
  cat("ok at_most_last_100_notices\n")
})

local({
  # The streamed path keeps notices too, and an error keeps them.
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fP(), fN("before rows"), fT("A"), fD("1"), fC("SELECT 1"), fZ())
  res <- sw_send_query(f$con, "select a")
  sw_fetch(res, -1)
  stopifnot(identical(sw_notices(f$con), "NOTICE:  before rows"))
  fake_serve(f, fP(), fN("about to fail"), fE("divide by 0"), fZ())
  e <- tryCatch(sw_query(f$con, "select 1/0"), error = function(e) e)
  stopifnot(inherits(e, "smartwire_error"), identical(sw_notices(f$con), "NOTICE:  about to fail"))
  cat("ok notices_streamed_and_on_error\n")
})
