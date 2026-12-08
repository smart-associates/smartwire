# Regression test (#237, item 2): an empty SQL text broke the connection.
# NPS answers "" with EmptyQueryResponse 'I' (marker, length 1, one NUL byte),
# and then ReadyForQuery 'Z'. The driver stopped at 'I' and left 6 bytes in
# the stream, so every later call read the answer of the call before it
# (live: "select 13" returned the row 11). Now:
#   - blank SQL is refused and nothing is sent;
#   - an 'I' from the server is read to its 'Z';
#   - a protocol failure in the middle of an answer marks the connection
#     closed, so no later call can read an old answer as its own.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

# 1. Blank SQL is refused, and the driver sends nothing.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  for (sql in c("", "   ", " \t\r\n ")) {
    e <- fake_err(sw_query(f$con, sql))
    stopifnot(grepl("empty SQL statement", conditionMessage(e), fixed = TRUE))
    stopifnot(length(fake_sent(f)) == 0)
  }
  e <- fake_err(sw_execute(f$con, ""))
  stopifnot(grepl("empty SQL statement", conditionMessage(e), fixed = TRUE))
  stopifnot(length(fake_sent(f)) == 0)
  # The connection stays usable and in step.
  fake_serve(f, fT("A"), fD("11"), fC("SELECT"), fZ())
  df <- sw_query(f$con, "select 11 as a")
  stopifnot(identical(df$A, "11"), identical(fake_sent(f), "select 11 as a"))
  cat("ok empty_sql_refused_nothing_sent\n")
})

# 2. An 'I' answer is read to its 'Z': the next call gets its OWN rows.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fI(), fZ())
  stopifnot(is.null(sw_query(f$con, "-- server says empty")))
  fake_serve(f, fT("A"), fD("13"), fC("SELECT"), fZ())
  df <- sw_query(f$con, "select 13 as a")
  stopifnot(identical(df$A, "13"))
  fake_serve(f, fT("B"), fD("14"), fC("SELECT"), fZ())
  df <- sw_query(f$con, "select 14 as b")
  stopifnot(identical(df$B, "14"))
  cat("ok empty_query_response_read_to_ready\n")
})

# 3. A protocol failure in the middle of an answer closes the connection: the
# next call fails at once and sends nothing (it must never read the rest of
# the broken answer as its own result).
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fmsg("?", raw(1)), fT("A"), fD("11"), fC("SELECT"), fZ())
  e <- fake_err(sw_query(f$con, "select 1 as a"))
  stopifnot(grepl("unexpected message type 0x3f", conditionMessage(e), fixed = TRUE))
  stopifnot(isTRUE(f$con$closed))
  invisible(fake_sent(f))
  e <- fake_err(sw_query(f$con, "select 2 as a"))
  stopifnot(grepl("connection is closed", conditionMessage(e), fixed = TRUE))
  stopifnot(length(fake_sent(f)) == 0)
  cat("ok protocol_failure_closes_connection\n")
})
