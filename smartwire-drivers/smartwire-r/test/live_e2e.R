#!/usr/bin/env Rscript
# Live E2E against both appliance generations: connect+auth, typed
# real-table decode (dbos), NULL, injection-safe params, external tables.
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)

fail <- FALSE
# Hosts come from the environment so no lab address is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" Rscript live_e2e.R
hosts_env <- Sys.getenv("SMARTWIRE_TEST_HOSTS")
if (hosts_env == "") {
  cat("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances\n")
  quit(status = 2)
}
for (host in strsplit(hosts_env, ",")[[1]]) {
  ok <- tryCatch({
    con <- sw_connect(host, "DEVELOPMENT", "admin", "password")
    try(sw_execute(con, "DROP TABLE r_e2e_t"), silent = TRUE)
    sw_execute(con, paste0(
      "CREATE TABLE r_e2e_t (i1 byteint, i8 bigint, f8 double precision, ",
      "num numeric(12,3), big numeric(30,5), b bool, d date, t time, ts timestamp, ",
      "ch char(6), vc varchar(20), nvc nvarchar(20), nul int)"))
    n <- sw_execute(con, paste0(
      "INSERT INTO r_e2e_t VALUES (7, 9000000000, 2.25, 1234.567, ",
      "1234567890123456789.98765, true, '2026-07-22', '13:45:06', ",
      "'2026-07-22 13:45:06.5', 'ab', 'café €', '数据 €', NULL)"))
    stopifnot(n == 1)

    df <- sw_query(con, "SELECT * FROM r_e2e_t")
    want <- c("7", "9000000000", "2.25", "1234.567", "1234567890123456789.98765",
              "true", "2026-07-22", "13:45:06", "2026-07-22 13:45:06.5",
              "ab    ", "café €", "数据 €")
    # This file is UTF-8, so say so. R only marks string literals "UTF-8" when
    # the RUNNING LOCALE is UTF-8; under a C locale these expectations come back
    # "unknown" and comparing them against the driver's (correctly UTF-8-marked)
    # output fails on the encoding label alone, while both sides hold identical
    # bytes. Marking them makes the comparison a comparison of TEXT, and makes
    # the test pass or fail for the same reason in every locale.
    Encoding(want) <- "UTF-8"
    for (i in seq_along(want)) {
      got <- df[1, i]
      if (is.na(got) || got != want[i])
        stop(sprintf("col%d: want [%s] got [%s]", i, want[i], got))
    }
    stopifnot(is.na(df[1, 13]))

    # injection-safe params
    p <- sw_query_params(con, "SELECT ?::varchar(40) AS a, ?::int AS b",
                         list("o'brien; DROP TABLE x--", 2026))
    stopifnot(p[1, 1] == "o'brien; DROP TABLE x--", p[1, 2] == "2026")

    # GH #4 -- NUL bytes cannot truncate the statement. The other ports carry an
    # explicit check; R's protection is structural, so what is asserted here is
    # that R really does refuse to build such a string in the first place (if a
    # future R ever allowed it, this fails and the driver needs the explicit
    # guard the other ports have).
    nul_err <- tryCatch({
      rawToChar(as.raw(c(97L, 0L, 98L)))
      NULL
    }, error = function(e) conditionMessage(e))
    stopifnot(!is.null(nul_err), grepl("nul", nul_err, ignore.case = TRUE))

    # external tables round-trip
    f <- sprintf("/tmp/r_exttab_%s.dat", gsub("\\.", "_", host))
    unlink(f)
    sw_execute(con, sprintf(paste0(
      "CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' DELIMITER '|' ",
      "ENCODING 'internal') AS SELECT i8, nvc FROM r_e2e_t"), f))
    try(sw_execute(con, "DROP TABLE r_e2e_dst"), silent = TRUE)
    sw_execute(con, "CREATE TABLE r_e2e_dst (i8 bigint, nvc nvarchar(20))")
    sw_execute(con, sprintf(paste0(
      "INSERT INTO r_e2e_dst SELECT * FROM EXTERNAL '%s' ",
      "(i8 bigint, nvc nvarchar(20)) USING (REMOTESOURCE 'odbc' DELIMITER '|' ",
      "ENCODING 'internal')"), f))
    back <- sw_query(con, "SELECT i8, nvc FROM r_e2e_dst")
    nvc_want <- "数据 €"; Encoding(nvc_want) <- "UTF-8"   # locale-independent, as above
    stopifnot(back[1, 1] == "9000000000", back[1, 2] == nvc_want)
    unlink(f)

    sw_execute(con, "DROP TABLE r_e2e_t")
    sw_execute(con, "DROP TABLE r_e2e_dst")
    sw_close(con)
    TRUE
  }, error = function(e) { cat(sprintf("[%s] [FAIL] %s\n", host, conditionMessage(e))); FALSE })
  if (ok) cat(sprintf("[%s] [OK]\n", host)) else fail <- TRUE
}
quit(status = if (fail) 1 else 0)
