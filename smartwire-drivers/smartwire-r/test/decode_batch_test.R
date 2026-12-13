# The compiled batch decoder of data rows (src/decode.c) and the batched read.
#
# 1. Differential: random row descriptors and rows of every type that the
#    driver decodes (all dbos type codes of .dbos_decode(), NULLs, empty
#    texts, LATIN9, LATIN1 and UTF-8, bad UTF-8, a NUL byte, INT1/2/4/8 and
#    int64 edges, NUMERIC up to 38 digits with a scale beyond the digits,
#    FLOAT and DOUBLE specials and any bit pattern, DATE, TIME, TIMESTAMP,
#    INTERVAL and TIMETZ edges, BOOLEAN, malformed rows). The compiled
#    decoder and the R reference must give identical() rows, encoding marks,
#    error text and SQLSTATE. The table of UTF-8 sequences checks that the
#    compiled UTF-8 check never accepts a text that validUTF8() refuses.
# 2. The full answer path against the fake appliance (the base R socket, and
#    the compiled transport through test/fake_tls_nps.py --plain): the same
#    data frame with the compiled decoder and without it, rows in order
#    around a message of another type, a decode error in the middle of a
#    run (the text names the column), and a streamed fetch that never holds
#    more rows than it asks for.
# 3. (PR #1105 review) The lost-position branch of .sw_stream_drain() sets
#    the error: sw_clear_result() and sw_close() raise it, with the
#    transaction warning.
#
# Run: Rscript test/decode_batch_test.R (it builds the package into a temp
# library; needs a compiler, OpenSSL and python3).
source(file.path(if (file.exists("R/smartwire.R")) "." else "..", "test", "native_988_helpers.R"))
pkg <- build_pkg("decode")
suppressPackageStartupMessages(library(smartwire, lib.loc = pkg$lib))
ns <- asNamespace("smartwire")
env <- new.env(parent = ns)
sys.source(file.path(here, "tests", "testthat", "helper-decode.R"), envir = env)
check <- function(ok, what) {
  if (!isTRUE(ok)) stop("FAIL: ", what, call. = FALSE)
  cat("ok -", what, "\n")
}

# ---- 1. differential ---------------------------------------------------------
n <- c(values = 0, errors = 0)
for (seed in c(1L, 7L, 42L, 988L, 2026L)) n <- n + env$dec_differential(60L, 200L, seed, noise = 0.1, bad_rate = 0.002)
check(n[["values"]] > 100000, sprintf("compiled decode == R decode on %d random values (5 seeds)", n[["values"]]))
n <- c(values = 0, errors = 0)
for (seed in 1:6) n <- n + env$dec_differential(30L, 60L, 100L + seed)
check(n[["errors"]] > 100, sprintf("compiled decode == R decode with bad values: %d decode errors, same text",
                                   n[["errors"]]))
n <- env$dec_differential(4L, 5000L, 1105L, bad_rate = 0, noise = 0)
check(n[["values"]] > 50000, sprintf("compiled decode == R decode on %d values of 4 large tables", n[["values"]]))
check(env$dec_utf8_check() > 20000, "the compiled UTF-8 check accepts no text that validUTF8() refuses")

# A known row: the values of common types, decoded by both paths.
local({
  fld <- function(t, size, off, ph, fixed)
    c(env$dec_be32(t), env$dec_be32(size), env$dec_be32(0), env$dec_be32(off), env$dec_be32(ph),
      env$dec_be32(0), env$dec_be32(0), env$dec_be32(fixed), env$dec_be32(0))
  # fixed fields from offset 3 (2 header bytes, 1 null-bitmap byte); the
  # varying V after them, at fixed_fields_size 44
  x <- c(env$dec_be32(0), env$dec_be32(1), rep(env$dec_be32(0), 4), env$dec_be32(44),
         env$dec_be32(0), env$dec_be32(8),
         fld(3, 4, 3, 0, 1), fld(20, 8, 7, 1, 1), fld(7, 18 * 256 + 4, 15, 2, 1),
         fld(2, 8, 23, 3, 1), fld(16, 40, 0, 4, 0), fld(6, 4, 31, 5, 1), fld(9, 8, 35, 6, 1),
         fld(12, 1, 43, 7, 1))
  tb <- list(x = x, cols = c("I", "B", "N", "F", "V", "D", "TS", "BO"))
  # -123456789 in two words, most significant first, two's complement
  num <- c(env$dec_le(4294967295, 4L), env$dec_le(4294967296 - 123456789, 4L))
  rec <- c(as.raw(c(0, 0)), as.raw(0), env$dec_le(-42, 4L),
           env$dec_le(9007199254740992, 8L), num,
           writeBin(0.1, raw(), size = 8L, endian = "little"), env$dec_le(9497, 4L),
           env$dec_le(820584000000000, 8L), as.raw(1),
           env$dec_le(7L, 2L), charToRaw("caf"), as.raw(0xE9), as.raw(0x41), as.raw(0))
  body <- c(env$dec_be32(length(rec)), rec)
  want <- c("-42", "9007199254740992", "-12345.6789", "0.1", "caf\u00e9A", "2026-01-01",
            "2026-01-01 12:00:00", "true")
  for (compiled in c(FALSE, TRUE)) {
    r <- env$dec_run(tb, list(body), compiled, "latin9", "auto")
    check(identical(r$rows[[1]], want) && identical(Encoding(r$rows[[1]][5]), "UTF-8"),
          sprintf("a known row decodes as expected (compiled = %s)", compiled))
  }
  # A REAL (FLOAT4) just below 1e-4 that "%.1g" rounds up to 1e-4: R's
  # sprintf() prints "1e-04" on Windows and "0.0001" on Linux. The compiled
  # decoder must give that row to R on every platform (row 2 here).
  x1 <- c(env$dec_be32(0), env$dec_be32(1), rep(env$dec_be32(0), 4), env$dec_be32(7),
          env$dec_be32(0), env$dec_be32(1), fld(4, 4, 3, 0, 1))
  fbody <- function(v) {
    rec <- c(as.raw(c(0, 0)), as.raw(0), writeBin(v, raw(), size = 4L, endian = "little"))
    c(env$dec_be32(length(rec)), rec)
  }
  r <- .Call("sw_r_dbos_rows", ns$.dbos_parse(x1), list(fbody(0.5), fbody(1e-4), fbody(0.25)),
             1L, 1L, "latin9", "auto", PACKAGE = "smartwire")
  check(identical(r$stop, 2L) && identical(unlist(r$rows), "0.5"),
        "the compiled decoder gives a REAL that rounds up to 1e-4 to the R decoder")
})

# ---- 2. the answer path ----------------------------------------------------------
# A recorded answer: T, X, many 'Y' rows, a NOTICE in the middle of the rows,
# more rows, C, Z. test/fake_tls_nps.py sends it in random chunks (REPLAY),
# so the run of rows ends at every place in a message.
.pack_i16 <- get(".pack_i16", ns); .pack_i32 <- get(".pack_i32", ns)
msg <- function(type, body) c(charToRaw(type), raw(4), .pack_i32(length(body)), body)
answer_file <- function(nrows, seed = 1L) {
  set.seed(seed)
  env$dec_state$noise <- 0                             # no bad value: only the bad row fails
  on.exit(env$dec_state$noise <- 1)
  tb <- env$dec_table(8L, utf8 = FALSE)
  b <- .pack_i16(length(tb$cols))
  for (cn in tb$cols) b <- c(b, charToRaw(cn), as.raw(0), .pack_i32(25L), .pack_i16(-1L),
                             .pack_i32(-1L), as.raw(0))
  out <- list(msg("T", b), msg("X", tb$x))
  for (i in seq_len(nrows)) {
    if (i == nrows %/% 2L) out[[length(out) + 1L]] <- msg("N", c(charToRaw("NOTICE:  half"), as.raw(0)))
    rb <- env$dec_row(tb)
    out[[length(out) + 1L]] <- msg("Y", rb)
  }
  out <- c(out, list(msg("C", c(charToRaw("SELECT"), as.raw(0))), msg("Z", raw(0))))
  f <- tempfile("answer_", work, ".bin")
  writeBin(unlist(out), f)
  f
}
# The bad row: a table of INT and NVARCHAR, and in row bad_at the NVARCHAR
# value has a byte that is not UTF-8 (SQLSTATE 22021, the column is named).
bad_answer_file <- function(nrows, bad_at) {
  fld <- function(t, size, off, ph, fixed)
    c(env$dec_be32(t), env$dec_be32(size), env$dec_be32(0), env$dec_be32(off), env$dec_be32(ph),
      env$dec_be32(0), env$dec_be32(0), env$dec_be32(fixed), env$dec_be32(0))
  x <- c(env$dec_be32(0), env$dec_be32(1), rep(env$dec_be32(0), 4), env$dec_be32(7),
         env$dec_be32(0), env$dec_be32(2), fld(3, 4, 3, 0, 1), fld(26, 40, 0, 1, 0))
  b <- .pack_i16(2L)
  for (cn in c("ID", "NAME")) b <- c(b, charToRaw(cn), as.raw(0), .pack_i32(25L), .pack_i16(-1L),
                                     .pack_i32(-1L), as.raw(0))
  out <- list(msg("T", b), msg("X", x))
  for (i in seq_len(nrows)) {
    txt <- if (i == bad_at) as.raw(c(0x41, 0xFF, 0x42)) else charToRaw(enc2utf8(paste0("n\u00e9 ", i)))
    v <- c(env$dec_le(length(txt) + 2L, 2L), txt)
    if (length(v) %% 2L) v <- c(v, as.raw(0))
    rec <- c(as.raw(c(0, 0, 0)), env$dec_le(i, 4L), v)
    out[[length(out) + 1L]] <- msg("Y", c(env$dec_be32(length(rec)), rec))
  }
  out <- c(out, list(msg("C", c(charToRaw("SELECT"), as.raw(0))), msg("Z", raw(0))))
  f <- tempfile("bad_", work, ".bin")
  writeBin(unlist(out), f)
  f
}

ca <- make_ca("ca-dec"); good <- make_cert("server-dec", ca, "DNS:localhost,IP:127.0.0.1")
srv_tls <- fake_tls_start(cert = good)                   # 'S' at level 2 and 3
srv_plain <- fake_tls_start("--mode refuse")             # 'N' to every level
connect <- function(s, level)
  suppressWarnings(suppressMessages(sw_connect("localhost", "DB", "USR", "pw", port = s$port,
                                               security_level = level)))
# The three transports: the base R socket (level 1), the compiled transport
# in plaintext (level 2, the server says 'N') and TLS (level 3).
ways <- list(list(name = "base R socket", s = srv_plain, level = 1L),
             list(name = "compiled transport, plaintext", s = srv_plain, level = 2L),
             list(name = "compiled transport, TLS", s = srv_tls, level = 3L))
f_ok <- answer_file(6000L, seed = 11L)
ref <- NULL
for (w in ways) for (compiled in c(FALSE, TRUE)) {
  old <- options(smartwire.compiled_decode = compiled)
  con <- connect(w$s, w$level)
  check(identical(!is.null(con$nio), w$level >= 2L), paste(w$name, "is the transport in use"))
  df <- sw_query(con, paste("REPLAY", f_ok))
  check(identical(sw_notices(con), "NOTICE:  half"), paste(w$name, "keeps the notice between the rows"))
  rx <- con$rx
  # A streamed fetch of 7 rows at a time: never more rows held than asked for.
  res <- sw_send_query(con, paste("REPLAY", f_ok))
  parts <- list(); held_ok <- TRUE
  while (!sw_has_completed(res)) {
    parts[[length(parts) + 1L]] <- sw_fetch(res, 7L)
    if (length(res$st$rows) > 0L) held_ok <- FALSE
  }
  sw_clear_result(res)
  sw_close(con)
  options(old)
  streamed <- do.call(rbind, parts)
  check(nrow(df) == 6000L && held_ok && identical(unname(as.list(streamed)), unname(as.list(df))),
        sprintf("%s, compiled decode %s: 6000 rows; the stream gives the same rows, 7 at a time",
                w$name, compiled))
  check(is.numeric(rx) && rx >= file.size(f_ok) - 9 * 2,
        sprintf("%s, compiled decode %s: con$rx counts the bytes of the messages", w$name, compiled))
  if (is.null(ref)) ref <- df
  else check(identical(df, ref), sprintf("%s, compiled decode %s: the same data frame as the base R path",
                                         w$name, compiled))
}

# A malformed row in the middle of a run: the same error on every path, the
# connection stays usable (the answer was read to its end).
f_bad <- bad_answer_file(3000L, bad_at = 1700L)
errs <- character(0)
for (w in ways) for (compiled in c(FALSE, TRUE)) {
  old <- options(smartwire.compiled_decode = compiled)
  con <- connect(w$s, w$level)
  e <- tryCatch({ sw_query(con, paste("REPLAY", f_bad)); "no error" },
                error = function(e) conditionMessage(e))
  e2 <- tryCatch({ res <- sw_send_query(con, paste("REPLAY", f_bad))
                   while (!sw_has_completed(res)) sw_fetch(res, 500L); "no error" },
                 error = function(e) conditionMessage(e))
  ok_after <- identical(sw_query(con, "select 1")$A, "1")
  sw_close(con)
  options(old)
  if (!(grepl("cannot decode a value of the answer", e) && identical(e, e2) && ok_after))
    cat("  query:", e, "\n  stream:", e2, "\n  usable after:", ok_after, "\n")
  check(grepl("cannot decode a value of the answer", e) && grepl("column 2 (NAME)", e, fixed = TRUE) &&
          identical(e, e2) && ok_after,
        sprintf("%s, compiled decode %s: a bad row is an error, the session stays usable", w$name, compiled))
  errs <- c(errs, e)
}
check(length(unique(errs)) == 1L, "the bad row gives the same error text on every path")

# ---- 3. (PR #1105 review) the lost position of a stream is an error ------------
# A stream whose position is lost (con$framing_ok FALSE: a stop in the middle
# of a message) is cancelled and closed by .sw_stream_drain(). Before the
# fix, sw_clear_result() and sw_close() then returned with no error, and no
# warning said that the server rolls the open transaction back.
options(smartwire.cancel_seconds = 1, smartwire.drain_seconds = 2)
lost_case <- function(end_call) {
  con <- connect(srv_tls, 3L)
  con$in_tx <- TRUE                                      # as after BEGIN
  res <- sw_send_query(con, "MIDCLOSE")                  # T, then a row cut in two, then a close
  con$framing_ok <- FALSE                                # the position is lost
  w <- character(0)
  e <- withCallingHandlers(tryCatch({ end_call(con, res); "no error" },
                                    error = function(e) conditionMessage(e)),
                           warning = function(x) { w <<- c(w, conditionMessage(x))
                                                   invokeRestart("muffleWarning") })
  list(err = e, warn = w, con = con)
}
for (end in list(list(name = "sw_clear_result()", f = function(con, res) sw_clear_result(res)),
                 list(name = "sw_close()", f = function(con, res) sw_close(con)))) {
  r <- lost_case(end$f)
  check(grepl("stopped in the middle of a message", r$err, fixed = TRUE) &&
          grepl("rolls back the open transaction", r$err, fixed = TRUE),
        paste(end$name, "after a lost position raises the error"))
  check(any(grepl("inside a transaction makes the server roll it back", r$warn, fixed = TRUE)),
        paste(end$name, "after a lost position inside a transaction warns of the rollback"))
  check(isTRUE(r$con$closed) && !isTRUE(r$con$in_tx), paste(end$name, "leaves the connection closed"))
}
# ---- 4. (PR #1129 review, MEDIUM-2) a fault of the compiled decoder ---------------
# A .Call() that raises takes the R decoder for the rest of the run: the same
# rows as the R decoder alone, with one warning. First the fault on the first
# call, then on the second call (after a bad row made C stop and R decode it).
local({
  real <- get(".sw_push_dbos", envir = ns)
  env$dec_state$noise <- 0          # no NUL byte: every row but row 120 decodes
  on.exit({ env$dec_state$noise <- 1
            if (exists(".sw_push_dbos", envir = env, inherits = FALSE)) rm(".sw_push_dbos", envir = env) })
  for (fail_at in 1:2) {
    set.seed(1L)                     # a table of values that the R decoder all decodes
    tb <- env$dec_table(6L, utf8 = FALSE)
    bodies <- lapply(1:300, function(i) env$dec_row(tb, bad = i == 120L))
    a <- env$dec_run(tb, bodies, FALSE, "latin9", "latin9")
    calls <- 0L
    f <- real
    environment(f) <- list2env(list(.Call = function(name, ...) {
      if (identical(name, "sw_r_dbos_rows")) {
        calls <<- calls + 1L
        if (calls == fail_at) stop("injected fault")
        if (calls == 1L) {               # fail_at 2: C decodes rows 1..150 and stops at 151
          args <- list(...); args[[2]] <- args[[2]][1:150]
          r <- do.call(base::.Call, c(list(name), args)); r$stop <- 151L
          return(r)
        }
      }
      base::.Call(name, ...)
    }), parent = ns)
    env$.sw_push_dbos <- f
    w <- character()
    b <- withCallingHandlers(env$dec_run(tb, bodies, TRUE, "latin9", "latin9"),
                             warning = function(x) { w <<- c(w, conditionMessage(x)); invokeRestart("muffleWarning") })
    rm(".sw_push_dbos", envir = env)
    check(calls >= fail_at, sprintf("the injected fault hit compiled call %d", fail_at))
    check(identical(a$rows, b$rows) && identical(a$err, b$err),
          sprintf("a fault of compiled call %d: the same %d rows as the R decoder", fail_at, length(a$rows)))
    check(length(a$rows) >= 290L, sprintf("the fault test decodes %d of 300 rows", length(a$rows)))
    check(length(w) == 1L && grepl("injected fault", w),
          sprintf("a fault of compiled call %d gives one warning with its cause", fail_at))
  }
})

cat("decode_batch_test: all checks passed\n")
