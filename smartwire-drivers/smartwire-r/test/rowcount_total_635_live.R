#!/usr/bin/env Rscript
# Live test (#635) against real appliances: sw_execute of a multi-statement
# text gives the total. It creates SW635_R_T and drops it. Short queries only.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... [SMARTWIRE_TEST_DB=SWTEST] Rscript test/rowcount_total_635_live.R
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
failed <- FALSE
for (i in seq_along(strsplit(hosts, ",")[[1]])) {
  host <- strsplit(hosts, ",")[[1]][i]
  con <- sw_connect(host, db, user, pass)
  sw_execute(con, "DROP TABLE SW635_R_T IF EXISTS")
  sw_execute(con, "CREATE TABLE SW635_R_T (id INT, v INT) DISTRIBUTE ON (id)")
  n <- sw_execute(con, paste("INSERT INTO SW635_R_T SELECT 1,0 UNION ALL SELECT 2,0 UNION ALL SELECT 3,0;",
                             "UPDATE SW635_R_T SET v=9 WHERE id<3; SELECT 1"))
  sw_execute(con, "DROP TABLE SW635_R_T IF EXISTS")
  ok <- n == 5L
  if (!ok) failed <- TRUE
  cat(if (ok) "ok  " else "FAIL", sprintf("host%d: sw_execute gave %d (want 5)\n", i, n))
  sw_close(con)
}
quit(status = if (failed) 1 else 0)
