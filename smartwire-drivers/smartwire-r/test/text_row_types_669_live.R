#!/usr/bin/env Rscript
# Live test (#669) against real appliances: no-FROM BOOLEAN and VARBINARY equal
# the table path. It creates SW669_R_T and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... [SMARTWIRE_TEST_DB=SWTEST] Rscript test/text_row_types_669_live.R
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
  sw_execute(con, "DROP TABLE SW669_R_T IF EXISTS")
  sw_execute(con, "CREATE TABLE SW669_R_T (b boolean, vb varbinary(8)) DISTRIBUTE ON RANDOM")
  sw_execute(con, "INSERT INTO SW669_R_T VALUES (true, hex_to_binary('00ff')::varbinary(8))")
  t <- sw_query(con, "SELECT b AS B, vb AS VB FROM SW669_R_T")
  n <- sw_query(con, "SELECT true AS B, hex_to_binary('00ff')::varbinary(8) AS VB")
  sw_execute(con, "DROP TABLE SW669_R_T IF EXISTS")
  ok <- identical(t$B, n$B) && identical(t$VB, n$VB) && identical(n$B, "true") && identical(n$VB, "00ff")
  if (!ok) failed <- TRUE
  cat(if (ok) "ok  " else "FAIL", sprintf("host%d: table=%s,%s nofrom=%s,%s\n", i, t$B, t$VB, n$B, n$VB))
  sw_close(con)
}
quit(status = if (failed) 1 else 0)
