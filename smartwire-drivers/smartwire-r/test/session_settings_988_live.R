#!/usr/bin/env Rscript
# Live test (#988): session settings on real appliances
# (docs/session-settings.md section 8).
#   - Every active 'set' row of the catalog is set at connect time, then read
#     back with its SHOW text (from sw_notices()). priority has no SHOW.
#   - A SET that the server refuses fails the connect with the setting name,
#     the server text and the source; a new connection then works.
#   - A connection with no setting sends no session statement: SHOW gives
#     the server default of client_application_name.
# No query_timeout and no cancel here: NPS 7.2 restarts when a client closes
# during a query (#188), and the fixer of the R module covers query_timeout.
# Until sw_connect() has a 'session' argument, the test calls
# .sw_session_resolve() and .sw_session_apply() itself.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... Rscript test/session_settings_988_live.R
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "R/session.R"))

hosts <- Sys.getenv("SMARTWIRE_TEST_HOSTS")
user <- Sys.getenv("SMARTWIRE_TEST_USER")
pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB")
if (hosts == "" || user == "" || pass == "" || db == "") {
  # Section 8: a live test never skips in silence.
  cat("NOT RUN: set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n")
  quit(status = 2)
}
# The lab machine's own session files and variables must not change the test.
for (k in grep("^SMARTWIRE_SESSION_", names(Sys.getenv()), value = TRUE)) Sys.unsetenv(k)
Sys.setenv(SMARTWIRE_SESSION_MACHINE_FILE = "", SMARTWIRE_SESSION_USER_FILE = "")

# One value for each active 'set' row, and the texts of which SHOW must
# give one (lower case).
VALUES <- list(
  time_zone = list("Europe/Warsaw", "europe/warsaw"),
  client_application_name = list("SW988 x'y\\z", "sw988 x'y\\z"),
  client_workstation_name = list("ws-988", "ws-988"),
  client_user_id = list("uid-988", "uid-988"),
  client_accounting_string = list("acct-988", "acct-988"),
  priority = list("LOW", NULL),
  inlist_threshold = list("7", "7"),
  show_deleted_records = list("on", c("on", "true")),
  serializable = list("on", c("on", "true")),
  max_query_restarts = list("3", "3"),
  enable_hashjoin = list("off", c("off", "false")),
  enable_mergejoin = list("off", c("off", "false")),
  enable_nestloop = list("off", c("off", "false")),
  enable_seqscan = list("off", c("off", "false")),
  enable_jit_stats = list("off", c("off", "false")),
  enable_jit_join = list("off", c("off", "false")),
  enable_factrel_planner = list("off", c("off", "false")),
  factrel_size_threshold = list("2e8", c("2e+08", "200000000")))

WIRED <- "session" %in% names(formals(sw_connect))
cat(if (WIRED) "sw_connect() has the session argument\n" else
  "sw_connect() has no session argument: the test applies the settings itself\n")

connect <- function(host, session = NULL) {
  once <- function() {
    if (WIRED) return(sw_connect(host, db, user, pass, session = session))
    r <- .sw_session_resolve(session, host, 5480L, db)     # before any I/O
    con <- sw_connect(host, db, user, pass)
    .sw_session_apply(con, r)
    con
  }
  # Many agents share the lab: on "connection refused" wait 60 s, then once more.
  tryCatch(once(), error = function(e) {
    if (!grepl("refused|cannot open", conditionMessage(e), ignore.case = TRUE)) stop(e)
    cat("  connection refused; wait 60 s and try once more\n")
    Sys.sleep(60)
    once()
  })
}

failed <- FALSE
check <- function(hi, what, ok, detail = "") {
  if (!isTRUE(ok)) failed <<- TRUE
  cat(if (isTRUE(ok)) "ok  " else "FAIL", sprintf("host%d: %s %s\n", hi, what, detail))
}
show_text <- function(con, what) {
  sw_query(con, paste("SHOW", what))
  paste(sw_notices(con), collapse = " ")
}

catalog <- .sw_ss_catalog()
active <- sort(unique(vapply(Filter(function(r) isTRUE(r[["is_active"]]) && r[["apply"]] == "set",
                                    catalog$rows), function(r) r[["name"]], "")))
if (!identical(sort(names(VALUES)), active))
  stop("VALUES must cover every active 'set' row: ", paste(setdiff(active, names(VALUES)), collapse = ", "))

for (hi in seq_along(strsplit(hosts, ",")[[1]])) {
  host <- trimws(strsplit(hosts, ",")[[1]][hi])
  ver <- tryCatch({
    con <- connect(host)
    v <- sw_query(con, "SELECT version() AS v")$V
    def <- show_text(con, "CLIENT_APPLICATION_NAME")
    sw_close(con)
    check(hi, "no setting: the default client_application_name", !grepl("sw988", tolower(def), fixed = TRUE), def)
    v
  }, error = function(e) { check(hi, "connect with no setting", FALSE, conditionMessage(e)); NA })
  cat(sprintf("host%d: %s\n", hi, ver))

  # Every active row, read back with SHOW.
  tryCatch({
    con <- connect(host, lapply(VALUES, `[[`, 1L))
    for (name in active) {
      row <- catalog$rows[[catalog$index[[name]]]]
      want <- VALUES[[name]][[2]]
      if (is.null(row[["show"]])) {
        check(hi, sprintf("%-26s applied (the catalog has no SHOW)", name), TRUE)
        next
      }
      got <- show_text(con, row[["show"]])
      check(hi, sprintf("%-26s", name), any(vapply(want, function(w) grepl(w, tolower(got), fixed = TRUE), TRUE)), got)
    }
    sw_close(con)
  }, error = function(e) check(hi, "set every active row", FALSE, conditionMessage(e)))

  # A SET that the server refuses: a site row with an option NPS does not know.
  tryCatch({
    site <- tempfile("sw988site_", fileext = ".json")
    writeLines(paste0('{"version": 1, "settings": [{"rule_order": 990, "name": "sw988_no_such_option", ',
                      '"aliases": [], "apply": "set", "sql_template": "SET SW988_NO_SUCH_OPTION TO {value}", ',
                      '"type": "int", "min": 0, "max": 10, "is_active": true, "status": "enabled"}]}'), site)
    Sys.chmod(site, "0644", use_umask = FALSE)
    Sys.setenv(SMARTWIRE_SESSION_CATALOG = site)
    e <- tryCatch({ con <- connect(host, list(sw988_no_such_option = 1, serializable = "on")); sw_close(con); NULL },
                  error = function(e) e)
    Sys.unsetenv("SMARTWIRE_SESSION_CATALOG"); unlink(site)
    msg <- if (is.null(e)) "the connect succeeded" else conditionMessage(e)
    check(hi, "refused SET fails the connect", !is.null(e) &&
            grepl("session setting 'sw988_no_such_option' failed: ", msg, fixed = TRUE) &&
            grepl("(from sw_connect(session=...))", msg, fixed = TRUE), msg)
    con <- connect(host)
    check(hi, "a new connection works after it", identical(sw_query(con, "SELECT 1 AS one")$ONE, "1"))
    sw_close(con)
  }, error = function(e) check(hi, "refused SET", FALSE, conditionMessage(e)))

  # priority HIGH: the server refuses it when the user has a lower limit.
  # Information only: the limit of the lab user decides.
  e <- tryCatch({ con <- connect(host, list(priority = "HIGH")); sw_close(con); NULL }, error = function(e) e)
  cat(sprintf("info host%d: priority HIGH: %s\n", hi, if (is.null(e)) "accepted" else conditionMessage(e)))
}
cat(if (failed) "SOME CHECKS FAILED\n" else "all live session settings checks passed\n")
quit(status = if (failed) 1L else 0L)
