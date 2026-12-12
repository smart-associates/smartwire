# Test (#1004): bytes that are not valid UTF-8 in an NCHAR, NVARCHAR, JSON,
# JSONB or JSONPATH value, or in a text-format row ('D'), are an error with
# SQLSTATE 22021 that names the column. Before, the driver marked the bytes
# as UTF-8 with no check, and invalid bytes reached the caller in silence.
#   1. dbos NCHAR and NVARCHAR: an error under every char_varchar_encoding
#      (these types are always UTF-8 on the wire). JSON, JSONB and JSONPATH:
#      the same error under json_encoding = "utf8" only (#1063, rule 9.11;
#      see json_encoding_1063_test.R for the default).
#   2. Valid NVARCHAR text decodes unchanged.
#   3. The untyped type 18 decodes like VARCHAR, through
#      char_varchar_encoding (NPS sends untyped literals in the database
#      encoding), and is strict under utf8.
#   4. End to end: a text row with invalid bytes raises 22021 after 'Z'.
#      The connection stays usable, and an open transaction stays open and
#      not failed (the server did not fail it).
#   5. A dbos NVARCHAR row: the same, in the buffered and the streamed path.
#   6. A row that the caller never fetches never raises (the drain of a
#      cleared streamed result does not decode it).
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

# The text EURO u r o, S caron, z caron, oe, Y diaeresis (built from code
# points, so this file stays ASCII and the string is marked UTF-8).
EURO_TEXT <- intToUtf8(c(0x20AC, 0x75, 0x72, 0x6F, 0x20, 0x160, 0x20, 0x17E, 0x20,
                         0x153, 0x20, 0x178))
CAFE_TEXT <- intToUtf8(c(0x63, 0x61, 0x66, 0xE9, 0x20, 0x17C, 0x20, 0x20AC))
# Invalid forms: a lone LATIN9 byte, an overlong form, a surrogate, a cut
# sequence, a code point above U+10FFFF. at = the 0-based bad offset.
BAD <- list(as.raw(c(0xA4, 0x75, 0x72, 0x6F)), as.raw(c(0x61, 0xC0, 0xAF)),
            as.raw(c(0xED, 0xA0, 0x80)), as.raw(c(0x61, 0x62, 0xE2, 0x82)),
            as.raw(c(0xF4, 0x90, 0x80, 0x80)))
AT <- c(0L, 1L, 0L, 2L, 0L)

varying <- function(bytes)
  c(as.raw(c((length(bytes) + 2L) %% 256L, (length(bytes) + 2L) %/% 256L)), bytes)
dbos_one <- function(type, size, payload, enc, json_enc = "utf8") {
  d <- list(nulls_allowed = 0, fixed_fields_size = 0L, num_fields = 1L,
            type = type, size = size, offset = 0L, phys = 0L, fixed = FALSE)
  .dbos_decode(d, c(.pack_i32(length(payload)), payload), 1L, enc, "C1", json_enc)[1]
}
same <- function(a, b) identical(charToRaw(a), charToRaw(b)) && identical(Encoding(a), "UTF-8")

UTF8_TYPES <- c(NCHAR = .SW$T_NCHAR, NVARCHAR = .SW$T_NVARCHAR, JSON = .SW$T_JSON,
                JSONB = .SW$T_JSONB, JSONPATH = .SW$T_JSONPATH)

# 1. Invalid bytes in each UTF-8 type are an error, under every encoding.
local({
  for (tn in names(UTF8_TYPES)) for (enc in c("latin9", "latin1", "utf8")) {
    for (k in seq_along(BAD)) {
      e <- fake_err(dbos_one(UTF8_TYPES[[tn]], 16L, varying(BAD[[k]]), enc))
      m <- conditionMessage(e)
      stopifnot(inherits(e, "smartwire_decode_error"), identical(e$sqlstate, "22021"),
                grepl("column 1 (C1)", m, fixed = TRUE),
                grepl(paste0("an ", tn, " value"), m, fixed = TRUE) ||
                  grepl(paste0("a ", tn, " value"), m, fixed = TRUE),
                grepl("not valid UTF-8", m, fixed = TRUE),
                grepl(sprintf("byte offset %d", AT[k]), m, fixed = TRUE))
    }
  }
  cat("ok utf8_types_strict\n")
})

# 2. Valid text in each UTF-8 type decodes unchanged and is marked UTF-8.
local({
  for (tn in setdiff(names(UTF8_TYPES), "NCHAR")) for (txt in c(EURO_TEXT, CAFE_TEXT))
    stopifnot(same(dbos_one(UTF8_TYPES[[tn]], 64L, varying(charToRaw(txt)), "latin9"), txt))
  stopifnot(same(dbos_one(.SW$T_NCHAR, nchar(EURO_TEXT), varying(charToRaw(EURO_TEXT)),
                          "latin9"), EURO_TEXT))
  stopifnot(identical(dbos_one(.SW$T_NVARCHAR, 4L, varying(raw(0)), "utf8"), ""))
  cat("ok valid_utf8_unchanged\n")
})

# 3. Type 18 (an untyped literal) decodes through char_varchar_encoding.
local({
  l9 <- as.raw(c(0xA4, 0x75, 0x72, 0x6F))                  # EURO u r o in LATIN9
  stopifnot(same(dbos_one(.SW$T_UNKNOWN, 8L, varying(l9), "latin9"),
                 intToUtf8(c(0x20AC, 0x75, 0x72, 0x6F))))
  stopifnot(same(dbos_one(.SW$T_UNKNOWN, 8L, varying(l9), "latin1"),
                 intToUtf8(c(0xA4, 0x75, 0x72, 0x6F))))
  stopifnot(same(dbos_one(.SW$T_UNKNOWN, 64L, varying(charToRaw(CAFE_TEXT)), "utf8"), CAFE_TEXT))
  e <- fake_err(dbos_one(.SW$T_UNKNOWN, 8L, varying(l9), "utf8"))
  stopifnot(identical(e$sqlstate, "22021"),
            grepl("column 1 (C1)", conditionMessage(e), fixed = TRUE))
  stopifnot(identical(dbos_one(.SW$T_UNKNOWN, 8L, varying(raw(0)), "utf8"), ""))
  cat("ok unknown_type_18_uses_char_varchar_encoding\n")
})

# A text row ('D') with raw values (fD takes R strings only).
fDraw <- function(vals) {
  b <- as.raw(bitwAnd(bitwShiftL(255L, 8L - length(vals)), 255L))
  for (v in vals) b <- c(b, .pack_i32(length(v) + 4L), v)
  fmsg("D", b)
}

# 4. A text row: the error comes after 'Z', the connection stays in step, and
#    the open transaction stays open and not failed.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE
  for (k in seq_along(BAD)) {
    fake_serve(f, fP(), fT(c("A", "B")), fDraw(list(charToRaw("ok"), charToRaw("ok"))),
               fDraw(list(charToRaw("x"), BAD[[k]])), fC("SELECT 2"), fZ())
    e <- fake_err(sw_query(f$con, "select a, b"))
    m <- conditionMessage(e)
    stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "22021"),
              grepl("column 2 (B)", m, fixed = TRUE), grepl("not valid UTF-8", m, fixed = TRUE),
              grepl(sprintf("byte offset %d", AT[k]), m, fixed = TRUE))
    stopifnot(!isTRUE(f$con$closed), !isTRUE(f$con$busy))
    stopifnot(identical(sw_transaction_status(f$con), "active"))
  }
  # Valid text in a text row is unchanged.
  fake_serve(f, fP(), fT("A"), fDraw(list(charToRaw(EURO_TEXT))), fC("SELECT 1"), fZ())
  df <- sw_query(f$con, "select a")
  stopifnot(same(df$A, EURO_TEXT))
  cat("ok text_row_strict_drains_keeps_tx\n")
})

# A dbos row descriptor ('X') of varying fields, and one dbos row ('Y').
fX <- function(types, sizes) {
  hdr <- c(0L, 0L, 0L, 0L, 0L, 0L, 0L, 0L, length(types))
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
    if (length(f) %% 2L == 1L) f <- c(f, as.raw(0))
    rec <- c(rec, f)
  }
  fmsg("Y", c(.pack_i32(length(rec)), rec))
}

# 5. A dbos NVARCHAR row, buffered and streamed.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE
  fake_serve(f, fP(), fT("N"), fX(.SW$T_NVARCHAR, 32L), fY(list(BAD[[1]])),
             fC("SELECT 1"), fZ())
  e <- fake_err(sw_query(f$con, "select n from i1004"))
  stopifnot(identical(e$sqlstate, "22021"),
            grepl("column 1 (N)", conditionMessage(e), fixed = TRUE))
  stopifnot(!isTRUE(f$con$busy), identical(sw_transaction_status(f$con), "active"))
  fake_serve(f, fP(), fT("N"), fX(.SW$T_NVARCHAR, 32L), fY(list(BAD[[2]])),
             fC("SELECT 1"), fZ())
  res <- sw_send_query(f$con, "select n from i1004")
  e <- fake_err(sw_fetch(res, -1))
  stopifnot(identical(e$sqlstate, "22021"))
  stopifnot(!isTRUE(f$con$busy), identical(sw_transaction_status(f$con), "active"))
  fake_serve(f, fP(), fT("ONE"), fD("1"), fC("SELECT 1"), fZ())
  stopifnot(identical(sw_query(f$con, "select 1")$ONE, "1"))
  cat("ok dbos_nvarchar_strict_buffered_and_streamed\n")
})

# 6. A bad row that the caller never fetches never raises.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fP(), fT("N"), fX(.SW$T_NVARCHAR, 32L), fY(list(charToRaw("good"))),
             fY(list(BAD[[1]])), fC("SELECT 2"), fZ())
  res <- sw_send_query(f$con, "select n from i1004")
  df <- sw_fetch(res, 1)
  stopifnot(identical(df$N, "good"))
  stopifnot(isTRUE(sw_clear_result(res)))
  stopifnot(!isTRUE(f$con$busy), !isTRUE(f$con$closed))
  cat("ok unfetched_bad_row_never_raises\n")
})
