#!/usr/bin/env Rscript
# Live test of #1004 and #1024 on real appliances.
#   #1004: valid NVARCHAR text ('EURO uro S-caron z-caron oe Y-diaeresis' and
#          'cafe e-acute z-dot EURO') reads back unchanged in a table scan and
#          in a query with no FROM. Both servers refuse to store invalid UTF-8
#          in NVARCHAR, so the invalid path is proven offline
#          (test/utf8_strict_1004_test.R).
#   #1024: the login sends SET CLIENT_VERSION = 'Release 12.0.5.0' first. On
#          NPS 11 and later a JSON, a JSONB and a JSONPATH value read without
#          the "Client does not support JSON datatype" error. On NPS 7.2 the
#          login works.
# The test creates I1004_NV and drops it. Small statements only (#188).
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... Rscript test/utf8_client_version_1004_1024_live.R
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
EURO_TEXT <- intToUtf8(c(0x20AC, 0x75, 0x72, 0x6F, 0x20, 0x160, 0x20, 0x17E, 0x20,
                         0x153, 0x20, 0x178))
CAFE_TEXT <- intToUtf8(c(0x63, 0x61, 0x66, 0xE9, 0x20, 0x17C, 0x20, 0x20AC))
same <- function(a, b) length(a) == 1L && !is.na(a) &&
  identical(charToRaw(a), charToRaw(b)) && identical(Encoding(a), "UTF-8")

failed <- FALSE
check <- function(host_i, what, ok, detail = "") {
  if (!ok) failed <<- TRUE
  cat(if (ok) "ok  " else "FAIL", sprintf("host%d: %s %s\n", host_i, what, detail))
}

for (hi in seq_along(strsplit(hosts, ",")[[1]])) {
  host <- trimws(strsplit(hosts, ",")[[1]][hi])
  con <- sw_connect(host, db, user, pass)
  ver <- sw_query(con, "select version() as v")$V
  major <- as.integer(sub("^Release ([0-9]+).*", "\\1", ver))
  cat(sprintf("host%d: NPS major version %d\n", hi, major))
  check(hi, "#1024 login with SET CLIENT_VERSION works", TRUE)
  try(sw_execute(con, "drop table I1004_NV if exists"), silent = TRUE)
  sw_execute(con, "create table I1004_NV (id int, n nvarchar(40)) distribute on random")
  sw_query_params(con, "insert into I1004_NV values (1, ?)", list(EURO_TEXT))
  sw_query_params(con, "insert into I1004_NV values (2, ?)", list(CAFE_TEXT))
  df <- sw_query(con, "select id, n from I1004_NV order by id")
  check(hi, "#1004 NVARCHAR table scan unchanged",
        nrow(df) == 2L && same(df$N[1], EURO_TEXT) && same(df$N[2], CAFE_TEXT))
  df <- sw_query_params(con, "select ?::nvarchar(40) as n", list(EURO_TEXT))
  check(hi, "#1004 NVARCHAR text row unchanged", same(df$N, EURO_TEXT))
  sw_execute(con, "drop table I1004_NV")
  if (major >= 11L) {
    r <- tryCatch(sw_query(con, paste0("select '{\"a\":1}'::JSON as j, '{\"a\":1}'::JSONB as jb,",
                                       " '$.a'::JSONPATH as jp")),
                  error = function(e) e)
    ok <- !inherits(r, "error") && nrow(r) == 1L && !is.na(r$J) && !is.na(r$JB) && !is.na(r$JP)
    check(hi, "#1024 JSON, JSONB and JSONPATH read",
          ok, if (inherits(r, "error")) conditionMessage(r) else
            paste(r$J, r$JB, r$JP, paste(attr(r, "oids"), collapse = "/")))
  }
  sw_close(con)
}
if (failed) quit(status = 1)
cat("all live checks passed\n")
