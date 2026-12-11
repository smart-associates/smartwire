#!/usr/bin/env Rscript
# Live test (#955, part 3) of char_varchar_encoding on real appliances.
#   - I955_ENC holds the text EURO u r o, S caron, z caron, oe, Y diaeresis in a
#     VARCHAR, a CHAR and an NVARCHAR. latin9 returns it unchanged. latin1
#     returns the LATIN1 characters of the same bytes for VARCHAR and CHAR,
#     and NVARCHAR unchanged. utf8 raises an error with sqlstate 22021, and
#     then SELECT 1 works on the same connection.
#   - I955_UTF8 holds the UTF-8 bytes of "cafe" (e acute), z dot, EURO, built
#     with chr(). utf8 returns exactly that text.
#   - An unknown value fails before any network I/O.
# The test creates I955_ENC and I955_UTF8 and drops them. It runs only small
# statements (the NPS 7.2 rule, #188).
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... Rscript test/char_varchar_enc_955_live.R
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)
hosts <- Sys.getenv("SMARTWIRE_TEST_HOSTS")
user <- Sys.getenv("SMARTWIRE_TEST_USER")
pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB")
if (hosts == "" || user == "" || pass == "" || db == "") {
  cat("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n")
  quit(status = 2)
}
L9_TEXT <- intToUtf8(c(0x20AC, 0x75, 0x72, 0x6F, 0x20, 0x160, 0x20, 0x17E, 0x20,
                       0x153, 0x20, 0x178))
L1_TEXT <- intToUtf8(c(0xA4, 0x75, 0x72, 0x6F, 0x20, 0xA6, 0x20, 0xB8, 0x20, 0xBD,
                       0x20, 0xBE))
U8_TEXT <- intToUtf8(c(0x63, 0x61, 0x66, 0xE9, 0x20, 0x17C, 0x20, 0x20AC))
same <- function(a, b) length(a) == 1L && !is.na(a) &&
  identical(charToRaw(a), charToRaw(b)) && identical(Encoding(a), "UTF-8")
show <- function(s) if (length(s) != 1L || is.na(s)) "<NA>" else
  paste(sprintf("U+%04X", utf8ToInt(s)), collapse = " ")

failed <- FALSE
check <- function(host_i, what, ok, detail = "") {
  if (!ok) failed <<- TRUE
  cat(if (ok) "ok  " else "FAIL", sprintf("host%d: %s %s\n", host_i, what, detail))
}

# An unknown value fails before the network: no host is needed.
e <- tryCatch(sw_connect("127.0.0.1", db, user, pass, port = 1L,
                         char_varchar_encoding = "latin2"), error = function(e) e)
check(0L, "unknown value refused before I/O",
      inherits(e, "error") && grepl("invalid char_varchar_encoding", conditionMessage(e)))

for (i in seq_along(strsplit(hosts, ",")[[1]])) {
  host <- strsplit(hosts, ",")[[1]][i]
  setup <- sw_connect(host, db, user, pass)
  tryCatch({
    sw_execute(setup, "DROP TABLE I955_ENC IF EXISTS")
    sw_execute(setup, "DROP TABLE I955_UTF8 IF EXISTS")
    sw_execute(setup, "CREATE TABLE I955_ENC (V VARCHAR(20), C CHAR(12), N NVARCHAR(20)) DISTRIBUTE ON RANDOM")
    sw_execute(setup, sprintf("INSERT INTO I955_ENC VALUES ('%s', '%s', '%s')",
                              L9_TEXT, L9_TEXT, L9_TEXT))
    sw_execute(setup, "CREATE TABLE I955_UTF8 (V VARCHAR(20)) DISTRIBUTE ON RANDOM")
    sw_execute(setup, paste0("INSERT INTO I955_UTF8 VALUES ('caf' || chr(195) || chr(169) || ' ' || ",
                             "chr(197) || chr(188) || ' ' || chr(226) || chr(130) || chr(172))"))

    for (enc in c("latin9", "LATIN-9")) {
      con <- sw_connect(host, db, user, pass, char_varchar_encoding = enc)
      df <- sw_query(con, "SELECT V, C, N FROM I955_ENC")
      check(i, paste(enc, "V C N unchanged"),
            same(df$V, L9_TEXT) && same(df$C, L9_TEXT) && same(df$N, L9_TEXT),
            show(df$V))
      sw_close(con)
    }
    # The default is latin9.
    df <- sw_query(setup, "SELECT V FROM I955_ENC")
    check(i, "default V unchanged", same(df$V, L9_TEXT), show(df$V))

    con <- sw_connect(host, db, user, pass, char_varchar_encoding = "latin1")
    df <- sw_query(con, "SELECT V, C, N FROM I955_ENC")
    check(i, "latin1 V C as LATIN1, N unchanged",
          same(df$V, L1_TEXT) && same(df$C, L1_TEXT) && same(df$N, L9_TEXT),
          paste(show(df$V), "|", show(df$N)))
    sw_close(con)

    con <- sw_connect(host, db, user, pass, char_varchar_encoding = "utf8")
    e <- tryCatch({ sw_query(con, "SELECT V, C, N FROM I955_ENC"); NULL },
                  error = function(e) e)
    check(i, "utf8 on LATIN9 bytes raises 22021 that names V",
          inherits(e, "smartwire_error") && identical(e$sqlstate, "22021") &&
            grepl("column 1 (V)", conditionMessage(e), fixed = TRUE),
          if (is.null(e)) "no error" else paste0("[", e$sqlstate, "] ", conditionMessage(e)))
    one <- sw_query(con, "SELECT 1 AS ONE")
    check(i, "utf8: SELECT 1 on the same connection", identical(one$ONE, "1"))
    df <- sw_query(con, "SELECT N FROM I955_ENC")
    check(i, "utf8: NVARCHAR unchanged", same(df$N, L9_TEXT), show(df$N))
    df <- sw_query(con, "SELECT V FROM I955_UTF8")
    check(i, "utf8 on UTF-8 bytes gives the exact text", same(df$V, U8_TEXT), show(df$V))
    sw_close(con)
  }, finally = {
    try(sw_execute(setup, "DROP TABLE I955_ENC IF EXISTS"))
    try(sw_execute(setup, "DROP TABLE I955_UTF8 IF EXISTS"))
    left <- sw_query(setup, paste("SELECT COUNT(*) AS N FROM _V_TABLE",
                                  "WHERE TABLENAME IN ('I955_ENC', 'I955_UTF8')"))
    check(i, "both tables dropped", identical(left$N, "0"))
    sw_close(setup)
  })
}
quit(status = if (failed) 1 else 0)
