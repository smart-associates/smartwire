# Test (#955, part 3): the sw_connect() argument char_varchar_encoding.
# It selects how the driver decodes the bytes of CHAR, VARCHAR and
# VARFIXEDCHAR table columns (dbos tuples): latin9 (the default), latin1 or
# utf8. NCHAR, NVARCHAR and JSON stay UTF-8.
#   1. Each accepted spelling, in any case, gives its encoding.
#   2. An unknown value stops sw_connect() before any network I/O.
#   3. Each value decodes CHAR, VARCHAR and VARFIXEDCHAR as it must, and the
#      R string is marked UTF-8. NVARCHAR does not change.
#   4. Under utf8, bytes that are not valid UTF-8 raise an error that names
#      the column, with SQLSTATE 22021, after the driver read the answer to
#      its end. The next statement on the same connection gets its own answer.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

# The text EURO u r o, S caron, z caron, oe, Y diaeresis, stored as LATIN9.
L9_BYTES <- as.raw(c(0xA4, 0x75, 0x72, 0x6F, 0x20, 0xA6, 0x20, 0xB8, 0x20, 0xBD,
                     0x20, 0xBE))
# The texts come from code points. This file stays ASCII, and a string from
# intToUtf8() is marked UTF-8 in every locale, a C locale too.
L9_TEXT <- intToUtf8(c(0x20AC, 0x75, 0x72, 0x6F, 0x20, 0x160, 0x20, 0x17E, 0x20,
                       0x153, 0x20, 0x178))
L1_TEXT <- intToUtf8(c(0xA4, 0x75, 0x72, 0x6F, 0x20, 0xA6, 0x20, 0xB8, 0x20, 0xBD,
                       0x20, 0xBE))
# The text "cafe" with e acute, z dot, EURO, as UTF-8 bytes.
U8_BYTES <- as.raw(c(0x63, 0x61, 0x66, 0xC3, 0xA9, 0x20, 0xC5, 0xBC, 0x20, 0xE2,
                     0x82, 0xAC))
U8_TEXT <- intToUtf8(c(0x63, 0x61, 0x66, 0xE9, 0x20, 0x17C, 0x20, 0x20AC))

# A dbos tuple of one field, decoded with the encoding enc.
varying <- function(bytes)
  c(as.raw(c((length(bytes) + 2L) %% 256L, (length(bytes) + 2L) %/% 256L)), bytes)
dbos_one <- function(type, size, payload, enc, fixed = FALSE) {
  d <- list(nulls_allowed = 0, fixed_fields_size = 0L, num_fields = 1L,
            type = type, size = size, offset = 0L, phys = 0L, fixed = fixed)
  .dbos_decode(d, c(.pack_i32(length(payload)), payload), 1L, enc, "C1")[1]
}
# Equal bytes, and the driver marked its string UTF-8.
same <- function(a, b) identical(charToRaw(a), charToRaw(b)) && identical(Encoding(a), "UTF-8")

# 1. The accepted spellings, case ignored.
local({
  want <- c(latin9 = "latin9", "latin-9" = "latin9", "iso-8859-15" = "latin9",
            latin1 = "latin1", latin = "latin1", "iso-8859-1" = "latin1",
            utf8 = "utf8", "utf-8" = "utf8")
  for (v in names(want)) {
    stopifnot(identical(.sw_char_encoding(v), want[[v]]))
    stopifnot(identical(.sw_char_encoding(toupper(v)), want[[v]]))
  }
  stopifnot(identical(.sw_char_encoding("Iso-8859-15"), "latin9"))
  stopifnot(identical(formals(sw_connect)$char_varchar_encoding, "latin9"))
  cat("ok spellings_case_ignored\n")
})

# 2. An unknown value stops before any I/O. Port 1 on the loopback has no
#    listener, so a call that tries to connect fails with another error.
local({
  for (v in list("latin2", "", " latin9", "utf16", "ebcdic", NA_character_, NA,
                 1L, c("latin9", "utf8"), NULL, character(0))) {
    e <- fake_err(sw_connect("127.0.0.1", "DB", "u", "p", port = 1L,
                             char_varchar_encoding = v))
    m <- conditionMessage(e)
    stopifnot(grepl("invalid char_varchar_encoding", m, fixed = TRUE),
              grepl("latin9 (default)", m, fixed = TRUE),
              grepl("no connection was opened", m, fixed = TRUE))
  }
  # A valid value gets past the check and fails at the connect.
  for (v in c("latin9", "LATIN1", "utf-8")) {
    e <- fake_err(sw_connect("127.0.0.1", "DB", "u", "p", port = 1L,
                             char_varchar_encoding = v))
    stopifnot(!grepl("char_varchar_encoding", conditionMessage(e), fixed = TRUE))
  }
  cat("ok unknown_value_refused_before_io\n")
})

# 3. Each value on CHAR, VARCHAR, VARFIXEDCHAR and NVARCHAR.
local({
  n <- length(L9_BYTES)
  for (t in c(.SW$T_VARCHAR, .SW$T_VARFIXEDCHAR)) {
    stopifnot(same(dbos_one(t, n, varying(L9_BYTES), "latin9"), L9_TEXT))
    stopifnot(same(dbos_one(t, n, varying(L9_BYTES), NULL), L9_TEXT))  # default
    stopifnot(same(dbos_one(t, n, varying(L9_BYTES), "latin1"), L1_TEXT))
    stopifnot(same(dbos_one(t, nchar(U8_TEXT), varying(U8_BYTES), "utf8"), U8_TEXT))
    stopifnot(identical(dbos_one(t, 2L, varying(raw(0)), "utf8"),
                        if (t == .SW$T_VARFIXEDCHAR) "  " else ""))
  }
  # VARFIXEDCHAR pads to its size and keeps the UTF-8 mark.
  stopifnot(same(dbos_one(.SW$T_VARFIXEDCHAR, n + 2L, varying(L9_BYTES), "latin1"),
                 paste0(L1_TEXT, "  ")))
  stopifnot(same(dbos_one(.SW$T_CHAR, n, L9_BYTES, "latin9", TRUE), L9_TEXT))
  stopifnot(same(dbos_one(.SW$T_CHAR, n, L9_BYTES, "latin1", TRUE), L1_TEXT))
  stopifnot(same(dbos_one(.SW$T_CHAR, n, U8_BYTES, "utf8", TRUE), U8_TEXT))
  # NVARCHAR is UTF-8 on the wire for every value of the key.
  for (enc in c("latin9", "latin1", "utf8"))
    stopifnot(same(dbos_one(.SW$T_NVARCHAR, 64L, varying(charToRaw(L9_TEXT)), enc),
                   L9_TEXT))
  # Every high byte: latin1 is the code point of the byte; latin9 differs in
  # exactly the eight LATIN9 positions.
  all_high <- as.raw(128:255)
  l1 <- utf8ToInt(dbos_one(.SW$T_VARCHAR, 128L, varying(all_high), "latin1"))
  l9 <- utf8ToInt(dbos_one(.SW$T_VARCHAR, 128L, varying(all_high), "latin9"))
  stopifnot(identical(l1, 128:255))
  stopifnot(identical((128:255)[l1 != l9],
                      c(0xA4L, 0xA6L, 0xA8L, 0xB4L, 0xB8L, 0xBCL, 0xBDL, 0xBEL)))
  # ASCII is the same under each value.
  for (enc in c("latin9", "latin1", "utf8"))
    stopifnot(identical(dbos_one(.SW$T_VARCHAR, 8L, varying(charToRaw("abc")), enc), "abc"))
  cat("ok each_value_decodes\n")
})

# 4a. Invalid UTF-8 under utf8 is an error, never NA, "" or U+FFFD. Each
#     form: a lone LATIN9 byte, an overlong form, a surrogate, a cut sequence,
#     a code point above U+10FFFF.
local({
  bad <- list(L9_BYTES, as.raw(c(0x61, 0xC0, 0xAF)), as.raw(c(0xED, 0xA0, 0x80)),
              as.raw(c(0x61, 0x62, 0xE2, 0x82)), as.raw(c(0xF4, 0x90, 0x80, 0x80)))
  at <- c(0L, 1L, 0L, 2L, 0L)
  for (k in seq_along(bad)) {
    for (t in c(.SW$T_VARCHAR, .SW$T_VARFIXEDCHAR)) {
      e <- fake_err(dbos_one(t, 16L, varying(bad[[k]]), "utf8"))
      m <- conditionMessage(e)
      stopifnot(inherits(e, "smartwire_decode_error"), identical(e$sqlstate, "22021"),
                grepl("column 1 (C1)", m, fixed = TRUE),
                grepl("not valid UTF-8", m, fixed = TRUE),
                grepl(sprintf("byte offset %d", at[k]), m, fixed = TRUE))
    }
    e <- fake_err(dbos_one(.SW$T_CHAR, length(bad[[k]]), bad[[k]], "utf8", TRUE))
    stopifnot(identical(e$sqlstate, "22021"))
  }
  cat("ok invalid_utf8_is_an_error\n")
})

# A dbos row descriptor ('X') of varying fields, and one dbos row ('Y').
fX <- function(types, sizes) {
  hdr <- c(0L, 0L, 0L, 0L, 0L, 0L, 0L, 0L, length(types))   # no NULL bitmap
  b <- do.call(c, lapply(hdr, .pack_i32))
  for (i in seq_along(types))
    b <- c(b, do.call(c, lapply(c(types[i], sizes[i], 0L, i - 1L, i - 1L, 0L, 0L, 0L, 0L),
                                .pack_i32)))
  fmsg("X", b)
}
fY <- function(values) {
  rec <- raw(0)
  for (v in values) {
    f <- varying(v)
    if (length(f) %% 2L == 1L) f <- c(f, as.raw(0))          # records pad to even
    rec <- c(rec, f)
  }
  fmsg("Y", c(.pack_i32(length(rec)), rec))
}

# 4b. End to end on a fake appliance: the error comes after 'Z', carries
#     SQLSTATE 22021 and the column name, the connection stays usable, and
#     an open transaction stays open (the server did not fail it).
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$char_enc <- "utf8"
  f$con$in_tx <- TRUE
  answer <- c(fP(), fT(c("V", "N")),
              fX(c(.SW$T_VARCHAR, .SW$T_NVARCHAR), c(32L, 32L)),
              fY(list(U8_BYTES, U8_BYTES)), fY(list(L9_BYTES, U8_BYTES)),
              fC("SELECT 2"), fZ())
  fake_serve(f, answer)
  e <- fake_err(sw_query(f$con, "select v, n from i955"))
  m <- conditionMessage(e)
  stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "22021"),
            grepl("column 1 (V)", m, fixed = TRUE), grepl("not valid UTF-8", m, fixed = TRUE),
            grepl("char_varchar_encoding", m, fixed = TRUE))
  stopifnot(!isTRUE(f$con$closed), !isTRUE(f$con$busy))
  stopifnot(isTRUE(f$con$in_tx), !isTRUE(f$con$tx_failed))
  fake_serve(f, fP(), fT("ONE"), fD("1"), fC("SELECT 1"), fZ())
  stopifnot(identical(sw_query(f$con, "select 1")$ONE, "1"))
  # The same answer with valid bytes gives both rows.
  fake_serve(f, c(fP(), fT(c("V", "N")),
                  fX(c(.SW$T_VARCHAR, .SW$T_NVARCHAR), c(32L, 32L)),
                  fY(list(U8_BYTES, U8_BYTES)), fC("SELECT 1"), fZ()))
  df <- sw_query(f$con, "select v, n from i955")
  stopifnot(same(df$V, U8_TEXT), same(df$N, U8_TEXT))
  # latin1 on the same bytes: VARCHAR changes, NVARCHAR does not.
  f$con$char_enc <- "latin1"
  fake_serve(f, c(fP(), fT(c("V", "N")),
                  fX(c(.SW$T_VARCHAR, .SW$T_NVARCHAR), c(32L, 32L)),
                  fY(list(L9_BYTES, charToRaw(L9_TEXT))), fC("SELECT 1"), fZ()))
  df <- sw_query(f$con, "select v, n from i955")
  stopifnot(same(df$V, L1_TEXT), same(df$N, L9_TEXT))
  cat("ok invalid_utf8_drains_then_raises_22021\n")
})

# 4c. The streamed path gives the same error.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$char_enc <- "utf8"
  fake_serve(f, c(fP(), fT("V"), fX(.SW$T_VARCHAR, 32L), fY(list(L9_BYTES)),
                  fC("SELECT 1"), fZ()))
  res <- sw_send_query(f$con, "select v from i955")
  e <- fake_err(sw_fetch(res, -1))
  stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "22021"),
            grepl("column 1 (V)", conditionMessage(e), fixed = TRUE))
  stopifnot(!isTRUE(f$con$closed))
  fake_serve(f, fP(), fT("ONE"), fD("1"), fC("SELECT 1"), fZ())
  stopifnot(identical(sw_query(f$con, "select 1")$ONE, "1"))
  cat("ok streamed_invalid_utf8_raises_22021\n")
})
cat("[OK] char_varchar_encoding #955\n")
