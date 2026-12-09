#!/usr/bin/env Rscript
# Live test (#791) against real appliances: TIMESTAMP far from 2000 keeps its
# microseconds and year. It creates T791_TS and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... [SMARTWIRE_TEST_DB=SWTEST] Rscript test/timestamp_micro_791_live.R
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)
hosts <- Sys.getenv("SMARTWIRE_TEST_HOSTS")
user <- Sys.getenv("SMARTWIRE_TEST_USER")
pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB", "SWTEST")
if (hosts == "" || user == "" || pass == "") {
  cat("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n")
  quit(status = 2)
}
vals <- c("0001-01-01 00:00:00.000001", "9999-12-31 23:59:59.999999",
          "1715-06-01 12:30:45.123457", "2024-02-29 00:00:01.5", "2285-12-31 23:59:59.999999")
failed <- FALSE
for (i in seq_along(strsplit(hosts, ",")[[1]])) {
  host <- strsplit(hosts, ",")[[1]][i]
  con <- sw_connect(host, db, user, pass)
  sw_execute(con, "DROP TABLE T791_TS IF EXISTS")
  sw_execute(con, "CREATE TABLE T791_TS (ID INT, TS TIMESTAMP, IV INTERVAL) DISTRIBUTE ON RANDOM")
  for (k in seq_along(vals))
    sw_execute(con, sprintf("INSERT INTO T791_TS VALUES (%d, '%s', '1 day 00:00:00.000001'::interval)", k, vals[k]))
  t <- sw_query(con, "SELECT ID, TS, IV FROM T791_TS ORDER BY ID")
  sw_execute(con, "DROP TABLE T791_TS IF EXISTS")
  for (k in seq_along(vals)) {
    ok <- identical(t$TS[k], vals[k]) && identical(t$IV[k], "1 day 00:00:00.000001")
    if (!ok) failed <- TRUE
    cat(if (ok) "ok  " else "FAIL", sprintf("host%d id=%d ts=%s iv=%s\n", i, k, t$TS[k], t$IV[k]))
  }
  sw_close(con)
}
quit(status = if (failed) 1 else 0)
