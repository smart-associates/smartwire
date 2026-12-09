# Regression test (#454): a decode error in the middle of an answer left the
# rest of the answer unread, so every later statement returned the answer of
# the one before it. Two inputs caused it: an empty string in a 'D' row (the
# range p:(p - 1) counts down in R) and a VARBINARY value with a NUL byte
# (rawToChar() fails). Now:
#   - '' decodes to "";
#   - binary decodes to a lower-case hex string, NUL bytes included;
#   - any decode error still reads to 'Z' and then raises, so the next call on
#     the same connection gets its own answer.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

# 1. An empty string in a text row is "" (not two stray bytes).
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fP(), fT(c("E", "ONE")), fD(c("", "1")), fC("SELECT"), fZ())
  df <- sw_query(f$con, "select '' as e, 1 as one")
  stopifnot(nrow(df) == 1L, identical(df$E, ""), identical(df$ONE, "1"))
  cat("ok empty_string_row\n")
})

# 2. A decode error drains to 'Z', raises, and leaves the connection in step.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  # A text value with a NUL byte: .r_utf8() cannot make an R string of it.
  bad <- fmsg("D", c(as.raw(0x80), .pack_i32(7L), as.raw(c(0x61, 0x00, 0x62))))
  fake_serve(f, fP(), fT("A"), bad, fD("x"), fC("SELECT"), fZ())
  e <- fake_err(sw_query(f$con, "select a"))
  stopifnot(inherits(e, "smartwire_error"))
  stopifnot(!isTRUE(f$con$closed), !isTRUE(f$con$busy))
  fake_serve(f, fP(), fT("B"), fD("b"), fC("SELECT"), fZ())
  df <- sw_query(f$con, "select 'b' as b")
  stopifnot(identical(names(df), "B"), identical(df$B, "b"))
  cat("ok decode_error_drains_to_ready\n")
})

# 3. A dbos tuple of one field, for the unit tests of .dbos_decode().
dbos_one <- function(type, size, payload, fixed = FALSE) {
  d <- list(nulls_allowed = 0, fixed_fields_size = 0L, num_fields = 1L,
            type = type, size = size, offset = 0L, phys = 0L, fixed = fixed)
  .dbos_decode(d, c(.pack_i32(length(payload)), payload), 1L)[1]
}
varying <- function(bytes)
  c(as.raw(c((length(bytes) + 2L) %% 256L, (length(bytes) + 2L) %/% 256L)), bytes)

# 4. VARBINARY, BINARY and GEOMETRY give hex, NUL bytes included; empty gives "".
local({
  b <- as.raw(c(0x00, 0xff, 0x10))
  stopifnot(identical(dbos_one(.SW$T_VARBINARY, 8L, varying(b)), "00ff10"))
  stopifnot(identical(dbos_one(.SW$T_BINARY, 8L, varying(b)), "00ff10"))
  stopifnot(identical(dbos_one(.SW$T_VARBINARY, 8L, varying(raw(0))), ""))
  cat("ok binary_is_hex\n")
})
