# Test (#1063, rule 9.11 of docs/session-settings.md): NPS 11.2 sends a JSON,
# JSONB or JSONPATH value in LATIN9 when every character of it exists in
# LATIN9, else in UTF-8, with no marker. The driver decodes UTF-8 and, when
# the bytes are not valid UTF-8, LATIN9. It never raises 22021 for these
# types, unless json_encoding = "utf8" forces the strict decode.
#   1. dbos path, auto: the two wire forms of the issue decode to the text.
#   2. dbos path: json_encoding utf8 is strict (22021), latin9 always LATIN9.
#   3. The documented limit: LATIN9 bytes that are valid UTF-8 read as UTF-8.
#   4. NCHAR and NVARCHAR stay strict under every json_encoding.
#   5. Text-row path ('D'), by the type OID: the same rule; another OID
#      stays strict.
#   6. End to end with the fake server: auto gives the text and no error.
#   7. json_encoding is checked before any network I/O.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

u <- function(...) intToUtf8(c(...))
E_ACUTE <- 0xE9; EURO <- 0x20AC; Z_DOT <- 0x17C
# {"a":"<e acute><euro>"}: all in LATIN9, so the server sends e9 a4.
TXT_L9 <- paste0('{"a":"', u(E_ACUTE, EURO), '"}')
RAW_L9 <- c(charToRaw('{"a":"'), as.raw(c(0xE9, 0xA4)), charToRaw('"}'))
# {"a":"<e acute><euro><z with dot>"}: z with dot is not in LATIN9: UTF-8.
TXT_U8 <- paste0('{"a":"', u(E_ACUTE, EURO, Z_DOT), '"}')
RAW_U8 <- charToRaw(enc2utf8(TXT_U8))
stopifnot(identical(RAW_U8[7:13], as.raw(c(0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xC5, 0xBC))))

varying <- function(bytes)
  c(as.raw(c((length(bytes) + 2L) %% 256L, (length(bytes) + 2L) %/% 256L)), bytes)
dbos_one <- function(type, payload, json_enc, enc = "latin9") {
  d <- list(nulls_allowed = 0, fixed_fields_size = 0L, num_fields = 1L,
            type = type, size = 64L, offset = 0L, phys = 0L, fixed = FALSE)
  .dbos_decode(d, c(.pack_i32(length(payload)), payload), 1L, enc, "J", json_enc)[1]
}
same <- function(a, b) identical(charToRaw(a), charToRaw(b)) && identical(Encoding(a), "UTF-8")
JSON_TYPES <- c(JSON = .SW$T_JSON, JSONB = .SW$T_JSONB, JSONPATH = .SW$T_JSONPATH)
JSON_OIDS <- c(JSON = 2652L, JSONB = 2653L, JSONPATH = 2654L)

# 1. auto reads both wire forms, under every char_varchar_encoding.
local({
  for (t in JSON_TYPES) for (enc in c("latin9", "latin1", "utf8")) {
    stopifnot(same(dbos_one(t, varying(RAW_L9), "auto", enc), TXT_L9),
              same(dbos_one(t, varying(RAW_U8), "auto", enc), TXT_U8),
              identical(dbos_one(t, varying(raw(0)), "auto", enc), ""))
  }
  cat("ok auto_reads_latin9_and_utf8\n")
})

# 2. The forced decodes.
local({
  for (tn in names(JSON_TYPES)) {
    t <- JSON_TYPES[[tn]]
    e <- fake_err(dbos_one(t, varying(RAW_L9), "utf8"))
    stopifnot(inherits(e, "smartwire_decode_error"), identical(e$sqlstate, "22021"),
              grepl("column 1 (J)", conditionMessage(e), fixed = TRUE),
              grepl(paste0(tn, " value"), conditionMessage(e), fixed = TRUE),
              grepl("json_encoding", conditionMessage(e), fixed = TRUE))
    stopifnot(same(dbos_one(t, varying(RAW_U8), "utf8"), TXT_U8),
              same(dbos_one(t, varying(RAW_L9), "latin9"), TXT_L9))
    # latin9 on UTF-8 bytes gives one character for each byte, and no error.
    stopifnot(nchar(dbos_one(t, varying(RAW_U8), "latin9")) == length(RAW_U8))
  }
  cat("ok forced_utf8_is_strict_and_latin9_never_fails\n")
})

# 3. The limit of auto: bytes c3 a9 are valid UTF-8, so they read as e acute,
#    also when the stored LATIN9 text was A tilde, copyright sign.
local({
  b <- c(charToRaw('"'), as.raw(c(0xC3, 0xA9)), charToRaw('"'))
  stopifnot(same(dbos_one(.SW$T_JSON, varying(b), "auto"), paste0('"', u(E_ACUTE), '"')),
            same(dbos_one(.SW$T_JSON, varying(b), "latin9"), paste0('"', u(0xC3, 0xA9), '"')))
  cat("ok auto_limit_documented\n")
})

# 4. NCHAR and NVARCHAR stay strict, whatever json_encoding says.
local({
  for (t in c(.SW$T_NCHAR, .SW$T_NVARCHAR)) for (je in c("auto", "utf8", "latin9")) {
    e <- fake_err(dbos_one(t, varying(RAW_L9), je))
    stopifnot(inherits(e, "smartwire_decode_error"), identical(e$sqlstate, "22021"))
  }
  cat("ok nchar_nvarchar_stay_strict\n")
})

# 5 and 6. The text-row path and the whole call, with the fake server.
fT_oid <- function(name, oid)
  fmsg("T", c(.pack_i16(1L), charToRaw(name), as.raw(0), .pack_i32(oid),
              .pack_i16(-1L), .pack_i32(-1L), as.raw(0)))
fD_raw <- function(bytes)
  fmsg("D", c(as.raw(0x80), .pack_i32(length(bytes) + 4L), bytes))
run <- function(oid, bytes, json_enc) {
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$json_enc <- json_enc
  fake_serve(f, fT_oid("J", oid), fD_raw(bytes), fC("SELECT 1"), fZ(),
             fT_oid("K", 23L), fD_raw(charToRaw("1")), fC("SELECT 1"), fZ())
  r <- tryCatch(sw_query(f$con, "select j"), error = function(e) e)
  # The connection is in step after a value or an error.
  stopifnot(identical(sw_query(f$con, "select 1")$K, "1"))
  r
}
local({
  for (oid in JSON_OIDS) {
    stopifnot(same(run(oid, RAW_L9, "auto")$J, TXT_L9), same(run(oid, RAW_U8, "auto")$J, TXT_U8),
              same(run(oid, RAW_L9, "latin9")$J, TXT_L9), same(run(oid, RAW_U8, "utf8")$J, TXT_U8))
    e <- run(oid, RAW_L9, "utf8")
    stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "22021"))
    # A connection made before this option existed (no json_enc) reads as auto.
    stopifnot(same(run(oid, RAW_L9, NULL)$J, TXT_L9))
  }
  # NVARCHAR (2530) and VARCHAR (1043) text rows stay strict UTF-8.
  for (oid in c(2530L, 1043L)) {
    e <- run(oid, RAW_L9, "auto")
    stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "22021"))
  }
  cat("ok text_rows_by_oid\n")
})

# 7. A wrong json_encoding stops before any network I/O (the port is closed:
#    a connect try would give another error).
local({
  for (bad in list("utf16", NA_character_, 1L, c("auto", "utf8"), NULL, "")) {
    e <- fake_err(sw_connect("127.0.0.1", "D", "U", "P", port = 1L, json_encoding = bad))
    stopifnot(grepl("invalid json_encoding", conditionMessage(e), fixed = TRUE),
              grepl("no connection was opened", conditionMessage(e), fixed = TRUE))
  }
  stopifnot(identical(.sw_json_encoding("AUTO"), "auto"), identical(.sw_json_encoding("UTF-8"), "utf8"),
            identical(.sw_json_encoding("Latin9"), "latin9"))
  cat("ok json_encoding_checked_first\n")
})
