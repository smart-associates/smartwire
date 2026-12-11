# Test (#988): session settings from the shared session-settings.json, as
# docs/session-settings.md sections 1 to 6, 8 and 9 give them. Offline: the
# fake appliance of test/fake_nps.R plays the server. The test never reads the
# real machine or user file: it sets SMARTWIRE_SESSION_MACHINE_FILE and
# SMARTWIRE_SESSION_USER_FILE, and clears every other SMARTWIRE_SESSION_*.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "R/session.R"))
source(file.path(here, "test/fake_nps.R"))

for (k in grep("^SMARTWIRE_SESSION_", names(Sys.getenv()), value = TRUE)) Sys.unsetenv(k)
Sys.setenv(SMARTWIRE_SESSION_MACHINE_FILE = "", SMARTWIRE_SESSION_USER_FILE = "")
options(smartwire.session_catalog_file = NULL, smartwire.debug = NULL)

TMP <- tempfile("sw988s_"); dir.create(TMP); Sys.chmod(TMP, "0700")
IS_WIN <- .Platform$OS.type == "windows"
# The owner of a new file: the uid that this process gives to files.
REAL_UID <- local({ f <- file.path(TMP, "uid"); file.create(f); u <- file.info(f)$uid; unlink(f); u })
AS_ROOT <- identical(REAL_UID, 0L) || identical(REAL_UID, 0)
# A machine file must belong to root. Files of this test belong to REAL_UID:
# make that the machine owner (as the Python test does with a mock).
.SWS$machine_uid <- REAL_UID

expect_err <- function(expr, ...) {
  e <- tryCatch({ expr; NULL }, error = function(e) e)
  if (is.null(e)) stop("expected an error, but the call succeeded", call. = FALSE)
  for (t in c(...))
    if (!grepl(t, conditionMessage(e), fixed = TRUE))
      stop("the error text has no '", t, "': ", conditionMessage(e), call. = FALSE)
  invisible(e)
}
ok <- function(what) cat("ok", what, "\n")

wfile <- function(name, text, mode = "0600", dir = TMP) {
  p <- file.path(dir, name)
  writeBin(charToRaw(text), p)
  Sys.chmod(p, mode, use_umask = FALSE)
  p
}
with_env <- function(vars, expr) {
  old <- Sys.getenv(names(vars), unset = NA, names = TRUE)
  do.call(Sys.setenv, as.list(vars))
  on.exit(for (k in names(old)) if (is.na(old[[k]])) Sys.unsetenv(k) else
    do.call(Sys.setenv, setNames(list(old[[k]]), k)), add = TRUE)
  force(expr)
}
res <- function(session = NULL, host = "h", port = 5480L, db = "DB")
  .sw_session_resolve(session, host, port, db)
# name -> statement (or the query_timeout entry)
stmts <- function(r) setNames(r$statements, vapply(r$statements, function(s) s$name, ""))
lit <- function(name, value) {
  r <- res(setNames(list(value), name))
  if (name == "query_timeout") return(r$query_timeout)
  s <- r$statements[[1]]$sql
  tpl <- .sw_ss_catalog()$rows[[.sw_ss_catalog()$index[[name]]]][["sql_template"]]
  substring(s, regexpr("{value}", tpl, fixed = TRUE))
}
SOURCE_CATALOG <- file.path(here, "..", "session-settings.json")
SHIPPED <- .sw_json(paste(readLines(file.path(here, "inst", "session-settings.json"), warn = FALSE),
                          collapse = "\n"))$settings
shipped_row <- function(n) Filter(function(r) identical(r$name, n), SHIPPED)[[1]]

# ---- catalog ----------------------------------------------------------------

local({
  if (!file.exists(SOURCE_CATALOG)) {
    message("skip catalog_copy_equals_source: the master ", SOURCE_CATALOG,
            " is not here (R CMD check)")
    return(invisible())
  }
  a <- readBin(SOURCE_CATALOG, "raw", file.info(SOURCE_CATALOG)$size)
  b <- readBin(file.path(here, "inst", "session-settings.json"), "raw",
               file.info(file.path(here, "inst", "session-settings.json"))$size)
  if (!identical(a, b))
    stop("inst/session-settings.json differs from smartwire-drivers/session-settings.json: copy it again")
  ok("catalog_copy_equals_source")
})

local({
  # The driver uses the copy next to R/ when it is source()d.
  stopifnot(identical(normalizePath(.sw_ss_shipped_path()),
                      normalizePath(file.path(here, "inst", "session-settings.json"))))
  df <- sw_session_settings()
  stopifnot(is.data.frame(df), all(c("name", "aliases", "type", "apply", "status", "is_active") %in% names(df)),
            "time_zone" %in% df$name, identical(df$aliases[df$name == "time_zone"], "timezone"),
            identical(df$is_active[df$name == "datestyle"], FALSE))
  ok("sw_session_settings_lists_the_catalog")
})

# ---- names ------------------------------------------------------------------

local({
  stopifnot(identical(.sw_ss_normalise("  Time-Zone "), "time_zone"),
            identical(.sw_ss_normalise("client.application name"), "client_application_name"))
  s <- stmts(res(list(TimeZone = "UTC", "Application-Name" = "x")))
  stopifnot(identical(s$time_zone$sql, "SET TIME ZONE 'UTC'"),
            identical(s$client_application_name$sql, "SET CLIENT_APPLICATION_NAME TO 'x'"))
  # A named character vector works as a named list.
  s <- stmts(res(c(priority = "low")))
  stopifnot(identical(s$priority$sql, "ALTER SESSION SET PRIORITY TO LOW"))
  ok("normalise_and_aliases")
})

local({
  expect_err(res(list(no_such = 1)), "unknown session setting 'no_such' (from sw_connect(session=...))")
  expect_err(res(list(datestyle = "ISO")), "session setting 'datestyle' is not enabled: The drivers parse",
             "(from sw_connect(session=...))")
  with_env(c(SMARTWIRE_SESSION_ENABLE_HASHAGG = "on"),
           expect_err(res(), "session setting 'ENABLE_HASHAGG' is not enabled: Not recognized",
                      "(from environment SMARTWIRE_SESSION_*)"))
  with_env(c(SMARTWIRE_SESSION_BOGUS = "1"),
           expect_err(res(), "unknown session setting 'BOGUS' (from environment SMARTWIRE_SESSION_*)"))
  # The three file variables are not settings.
  with_env(c(SMARTWIRE_SESSION_CATALOG = ""), stopifnot(length(res()$statements) == 0L))
  ok("unknown_and_inactive")
})

local({
  expect_err(res(list(time_zone = "UTC", timezone = "UTC")),
             "session setting 'time_zone' is given twice in sw_connect(session=...) (as 'time_zone' and 'timezone')")
  expect_err(res(list(priority = "LOW", priority = "HIGH")), "given twice")
  with_env(c(SMARTWIRE_SESSION_TIME_ZONE = "UTC", SMARTWIRE_SESSION_TIMEZONE = "UTC"),
           expect_err(res(), "given twice in environment SMARTWIRE_SESSION_*"))
  expect_err(res(list("UTC")), "must be a named list")
  expect_err(res(list(time_zone = "UTC", "x")), "must be a named list")
  ok("given_twice_and_unnamed")
})

# ---- types ------------------------------------------------------------------

local({
  for (v in list("true", "ON", "1", "Yes", TRUE, 1, " on "))
    stopifnot(identical(lit("serializable", v), "TRUE"))
  for (v in list("false", "Off", "0", "no", FALSE, 0))
    stopifnot(identical(lit("serializable", v), "FALSE"))
  for (v in list("maybe", "", "2", 2, "t"))
    expect_err(lit("serializable", v), "is not true/false/on/off/1/0/yes/no")
  expect_err(lit("serializable", NA), "a value is needed, not NA")
  expect_err(lit("serializable", c(TRUE, FALSE)), "one value is needed")
  expect_err(lit("serializable", list(TRUE)), "one value is needed")
  ok("type_bool")
})

local({
  stopifnot(identical(lit("inlist_threshold", "2"), "2"),
            identical(lit("inlist_threshold", 2147483647), "2147483647"),
            identical(lit("inlist_threshold", "+0002147483647"), "2147483647"),
            identical(lit("max_query_restarts", " 0 "), "0"),
            identical(lit("max_query_restarts", 3L), "3"))
  for (v in list("1", "2147483648")) expect_err(lit("inlist_threshold", v), "inlist_threshold")
  expect_err(lit("inlist_threshold", "1"), "1 is less than the minimum 2")
  expect_err(lit("inlist_threshold", "2147483648"), "2147483648 is more than the maximum 2147483647")
  for (v in list("1.5", "0x10", "", "5; DROP", "1e3", 1.5))
    expect_err(lit("inlist_threshold", v), "is not a decimal integer")
  expect_err(lit("inlist_threshold", TRUE), "a int value is needed")
  expect_err(lit("max_query_restarts", -1), "-1 is less than the minimum 0")
  # 9.3: a value must fit in 64 bits before the range check. A site row with
  # no limits shows it.
  row <- shipped_row("inlist_threshold"); row$min <- NULL; row$max <- NULL
  stopifnot(identical(.sw_ss_literal(row, "9223372036854775807", "t")$literal, "9223372036854775807"),
            identical(.sw_ss_literal(row, "-9223372036854775808", "t")$literal, "-9223372036854775808"),
            identical(.sw_ss_literal(row, "-0", "t")$literal, "0"))
  expect_err(.sw_ss_literal(row, "9223372036854775808", "t"), "does not fit in a 64-bit integer")
  expect_err(.sw_ss_literal(row, "-9223372036854775809", "t"), "does not fit in a 64-bit integer")
  # A bound above 2^53 still compares exactly (R has no 64-bit integer).
  row$max <- 9007199254740992
  expect_err(.sw_ss_literal(row, "9007199254740993", "t"), "is more than the maximum")
  # 9.9.2: more than 64 characters is the value error before any parse.
  expect_err(lit("inlist_threshold", strrep("1", 65)), "65 characters is too long for a number")
  expect_err(lit("inlist_threshold", paste0(strrep("0", 64), "7")), "65 characters is too long")
  stopifnot(identical(lit("inlist_threshold", paste0(strrep("0", 63), "7")), "7"))
  ok("type_int_and_limits")
})

local({
  stopifnot(identical(lit("factrel_size_threshold", "1000"), "1000"),
            identical(lit("factrel_size_threshold", "1e8"), "100000000"),
            identical(lit("factrel_size_threshold", "1000.5"), "1.0005e3"),
            identical(lit("factrel_size_threshold", "1e15"), "1e15"),
            identical(lit("factrel_size_threshold", 2.5e20), "2.5e20"),
            identical(lit("factrel_size_threshold", "1.5e20"), "1.5e20"),
            identical(lit("factrel_size_threshold", "999999999999999"), "999999999999999"),
            identical(lit("factrel_size_threshold", "1234567.891"), "1.234567891e6"))
  row <- shipped_row("factrel_size_threshold"); row$min <- NULL
  for (p in list(c("1e-7", "1e-7"), c("2.5e-10", "2.5e-10"), c("-1.5e20", "-1.5e20"),
                 c("0.1", "1e-1"), c("-3", "-3"), c("1e300", "1e300"), c(".5", "5e-1"),
                 c("-0", "0"), c("+12.50", "1.25e1")))
    if (!identical(.sw_ss_literal(row, p[1], "t")$literal, p[2]))
      stop("number literal of ", p[1], ": ", .sw_ss_literal(row, p[1], "t")$literal, ", want ", p[2])
  expect_err(lit("factrel_size_threshold", "999.9"), "999.9 is less than the minimum 1000")
  for (v in list("nan", "inf", "1,000", "abc", "", "0x10", "1e", "--1"))
    expect_err(lit("factrel_size_threshold", v), "is not a decimal number")
  expect_err(lit("factrel_size_threshold", "1e999"), "is not a finite number")
  expect_err(lit("factrel_size_threshold", Inf), "factrel_size_threshold")
  expect_err(lit("factrel_size_threshold", strrep("9", 65)), "65 characters is too long for a number")
  row$max <- 10
  expect_err(.sw_ss_literal(row, "10.5", "t"), "10.5 is more than the maximum 10")
  ok("type_number_and_literal_form")
})

local({
  stopifnot(identical(lit("priority", "low"), "LOW"), identical(lit("priority", " Critical "), "CRITICAL"))
  for (v in list("LOWEST", "", "LOW;", 1, "LOW; DROP TABLE t"))
    expect_err(lit("priority", v), "is not one of LOW, NORMAL, HIGH, CRITICAL")
  ok("type_enum")
})

local({
  stopifnot(identical(lit("client_user_id", ""), "''"),
            identical(lit("client_user_id", "a b\\c"), "'a b\\c'"),
            identical(lit("client_user_id", strrep("x", 512)), paste0("'", strrep("x", 512), "'")),
            identical(lit("client_user_id", " padded "), "' padded '"))
  expect_err(lit("client_user_id", strrep("x", 513)), "513 characters is more than the maximum 512")
  for (v in list(intToUtf8(c(99, 97, 102, 233)), "a\nb", "tab\t", "del\x7f"))
    expect_err(lit("client_user_id", v), "printable ASCII")
  bad_utf8 <- rawToChar(as.raw(c(0x63, 0xe9))); Encoding(bad_utf8) <- "UTF-8"
  expect_err(lit("client_user_id", bad_utf8), "the value is not valid text")
  expect_err(lit("client_user_id", 5), "a string is needed")
  expect_err(lit("client_user_id", TRUE), "a string value is needed")
  ok("type_string")
})

local({
  stopifnot(identical(lit("time_zone", "Europe/Warsaw"), "'Europe/Warsaw'"),
            identical(lit("time_zone", "UTC"), "'UTC'"),
            identical(lit("time_zone", "europe/WARSAW"), "'Europe/Warsaw'"),
            identical(lit("time_zone", "etc/utc"), "'Etc/UTC'"),
            identical(lit("time_zone", "utc"), "'UTC'"))
  for (v in list("+05:30", "-01", "UTC+2", "GMT+1", "5", "Etc/GMT+5", "Etc/GMT-3", "UT+1", "uct-2", "America/X+1"))
    expect_err(lit("time_zone", v), "is an offset")
  for (v in list("Mars/Olympus", ""))
    expect_err(lit("time_zone", v), "is not a time zone name that this client knows")
  ok("type_timezone")
})

local({
  r <- res(list(statement_timeout = "600"))
  stopifnot(identical(r$query_timeout, 600), identical(r$query_timeout_source, "sw_connect(session=...)"),
            length(r$statements) == 0L)
  stopifnot(identical(res(list(query_timeout = 0))$query_timeout, 0), is.null(res()$query_timeout))
  expect_err(lit("query_timeout", -1), "minimum")
  expect_err(lit("query_timeout", 2147484), "maximum")
  ok("query_timeout_is_client_side")
})

# ---- quoting ----------------------------------------------------------------

local({
  bad <- "x'; DROP TABLE t; --"
  r <- res(list(client_application_name = bad))
  stopifnot(length(r$statements) == 1L)
  sql <- r$statements[[1]]$sql
  stopifnot(identical(sql, "SET CLIENT_APPLICATION_NAME TO 'x''; DROP TABLE t; --'"))
  prefix <- "SET CLIENT_APPLICATION_NAME TO "
  l <- substring(sql, nchar(prefix) + 1L)
  # One literal: it starts and ends with a quote, and inside it every quote
  # is doubled. Outside it there is no DROP.
  stopifnot(startsWith(l, "'"), endsWith(l, "'"),
            !grepl("'", gsub("''", "", substr(l, 2L, nchar(l) - 1L), fixed = TRUE), fixed = TRUE),
            !grepl("DROP", prefix))
  # A value with regex replacement codes goes into the SQL unchanged.
  for (v in c("a\\1b", "a&b", "\\\\0", "$1"))
    stopifnot(identical(res(list(client_user_id = v))$statements[[1]]$sql,
                        paste0("SET CLIENT_USER_ID TO '", v, "'")))
  expect_err(lit("priority", "LOW; DROP TABLE t"), "is not one of")
  expect_err(lit("inlist_threshold", "5; DROP TABLE t"), "not a decimal integer")
  ok("quoting_gives_one_literal")
})

# ---- sources ----------------------------------------------------------------

local({
  machine <- wfile("machine.conf", paste0("# machine\n[default]\n",
                                          "client_application_name = machine\n",
                                          "client_user_id = machine\nclient_workstation_name = machine\n",
                                          "client_accounting_string = machine\n"), "0644")
  user <- wfile("user.conf", paste0("; user\n[default]\nclient_user_id = user\n",
                                    "client_workstation_name = user\n",
                                    "client_accounting_string = user\n",
                                    "priority = LOW\n\n",
                                    "[NzHost.Example.COM:5480/sales]\npriority = NORMAL\ntimezone = UTC\n",
                                    "[other:5480/sales]\nserializable = on\n"))
  env <- c(SMARTWIRE_SESSION_MACHINE_FILE = machine, SMARTWIRE_SESSION_USER_FILE = user,
           SMARTWIRE_SESSION_CLIENT_WORKSTATION_NAME = "env",
           SMARTWIRE_SESSION_CLIENT_ACCOUNTING_STRING = "env")
  r <- with_env(env, res(list("client-accounting-string" = "conn"), host = "nzhost.example.com", db = "SALES"))
  s <- stmts(r)
  stopifnot(identical(s$client_application_name$value, "machine"),
            identical(s$client_application_name$source, paste0("machine file ", machine, " [default]")),
            identical(s$client_user_id$value, "user"),
            identical(s$client_workstation_name$value, "env"),
            identical(s$client_workstation_name$source, "environment SMARTWIRE_SESSION_*"),
            identical(s$client_accounting_string$value, "conn"),
            identical(s$client_accounting_string$source, "sw_connect(session=...)"))
  # The target section wins over [default] in the same file.
  stopifnot(identical(s$priority$value, "NORMAL"),
            identical(s$priority$source, paste0("user file ", user, " [NzHost.Example.COM:5480/sales]")),
            identical(s$time_zone$value, "UTC"), is.null(s$serializable))
  # rule_order
  ro <- vapply(r$statements, function(x) .sw_ss_catalog()$rows[[.sw_ss_catalog()$index[[x$name]]]][["rule_order"]], 0)
  stopifnot(!is.unsorted(ro))
  # Another target: [default] only.
  s <- stmts(with_env(env, res(host = "nzhost.example.com", port = 5481L, db = "SALES")))
  stopifnot(identical(s$priority$value, "LOW"))
  # 9.2: 'priority' in [default] and in the target is no "given twice".
  ok("precedence_machine_user_env_connection_and_target_section")
})

local({
  user <- wfile("colon.conf", "[h:5480/DB]\nquery_timeout = 7\n")
  stopifnot(identical(with_env(c(SMARTWIRE_SESSION_USER_FILE = user), res())$query_timeout, 7))
  ok("section_name_with_colon")
})

local({
  stopifnot(length(with_env(c(SMARTWIRE_SESSION_USER_FILE = file.path(TMP, "absent.conf")),
                            res())$statements) == 0L)
  stopifnot(length(with_env(c(SMARTWIRE_SESSION_USER_FILE = file.path(TMP, "nodir", "absent.conf")),
                            res())$statements) == 0L)
  # The default user file under HOME, and the variable that switches it off.
  home <- file.path(TMP, "home"); dir.create(file.path(home, ".smartwire"), recursive = TRUE)
  Sys.chmod(c(home, file.path(home, ".smartwire")), "0755", use_umask = FALSE)
  wfile("session.conf", "[default]\npriority = HIGH\n", dir = file.path(home, ".smartwire"))
  old_home <- Sys.getenv("HOME")
  Sys.unsetenv("SMARTWIRE_SESSION_USER_FILE")
  Sys.setenv(HOME = home)
  s <- stmts(res())
  stopifnot(identical(s$priority$value, "HIGH"))
  Sys.setenv(SMARTWIRE_SESSION_USER_FILE = "")
  stopifnot(length(res()$statements) == 0L)
  # 9.4: no HOME, no user file.
  Sys.unsetenv("SMARTWIRE_SESSION_USER_FILE"); Sys.unsetenv("HOME")
  stopifnot(is.null(.sw_ss_default_paths()$user), length(res()$statements) == 0L)
  Sys.setenv(HOME = old_home, SMARTWIRE_SESSION_USER_FILE = "")
  expect_err(with_env(c(SMARTWIRE_SESSION_USER_FILE = "rel/session.conf"), res()),
             "the session file path 'rel/session.conf' is not absolute")
  ok("missing_file_off_switch_and_home")
})

local({
  uf <- function(name, text) c(SMARTWIRE_SESSION_USER_FILE = wfile(name, text))
  env <- uf("parse.conf", "[default]\ntime_zone = UTC\nnot a pair\n")
  with_env(env, expect_err(res(), env[[1]], "line 3", "not 'key = value'"))
  env <- uf("nosect.conf", "time_zone = UTC\n")
  with_env(env, expect_err(res(), env[[1]], "line 1", "no [section] header"))
  env <- uf("dup.conf", "[default]\npriority = LOW\npriority = HIGH\n")
  with_env(env, expect_err(res(), env[[1]], "line 3", "given twice"))
  env <- uf("dupsec.conf", "[default]\npriority = LOW\n[default]\nserializable = on\n")
  with_env(env, expect_err(res(), env[[1]], "line 3", "section [default] is given twice"))
  env <- uf("indent.conf", "[default]\npriority = LOW\n  serializable = on\n")
  with_env(env, expect_err(res(), env[[1]], "line 3"))
  env <- uf("unknown.conf", "[default]\nbogus = 1\n")
  with_env(env, expect_err(res(), paste0("unknown session setting 'bogus' (from user file ", env[[1]], " [default])")))
  env <- uf("twotargets.conf", "[default]\n\n[h:5480/DB]\npriority = LOW\n[H:5480/db]\npriority = HIGH\n")
  with_env(env, expect_err(res(), env[[1]], "sections [h:5480/DB] (line 3) and [H:5480/db] (line 5) both match"))
  env <- uf("twice.conf", "[default]\ntimezone = UTC\ntime_zone = UTC\n")
  with_env(env, expect_err(res(), "given twice in user file"))
  p <- file.path(TMP, "latin1.conf"); writeBin(c(charToRaw("[default]\nclient_user_id = caf"), as.raw(0xe9), charToRaw("\n")), p)
  Sys.chmod(p, "0600", use_umask = FALSE)
  with_env(c(SMARTWIRE_SESSION_USER_FILE = p), expect_err(res(), p, "is not valid UTF-8"))
  with_env(c(SMARTWIRE_SESSION_CATALOG = p), expect_err(res(), p, "is not valid UTF-8"))
  # A byte order mark, comments, CRLF and an empty value.
  env <- uf("crlf.conf", paste0(intToUtf8(0xFEFF), "# c\r\n; c\r\n[default]\r\nclient_user_id =\r\n"))
  stopifnot(identical(stmts(with_env(env, res()))$client_user_id$sql, "SET CLIENT_USER_ID TO ''"))
  ok("bad_files_give_path_and_line")
})

# ---- file trust -------------------------------------------------------------

local({
  if (IS_WIN) { message("skip posix_trust: Windows"); return(invisible()) }
  p <- wfile("gw.conf", "[default]\n", "0664")
  with_env(c(SMARTWIRE_SESSION_USER_FILE = p), expect_err(res(), p, "group-writable or world-writable"))
  p <- wfile("ww.conf", "[default]\n", "0646")
  with_env(c(SMARTWIRE_SESSION_MACHINE_FILE = p), expect_err(res(), p, "group-writable or world-writable"))
  p <- wfile("owner.conf", "[default]\npriority = LOW\n", "0644")
  # A machine file that does not belong to the machine owner uid.
  local({
    .SWS$machine_uid <- REAL_UID + 1
    on.exit(.SWS$machine_uid <- REAL_UID)
    if (AS_ROOT) {
      with_env(c(SMARTWIRE_SESSION_MACHINE_FILE = p), expect_err(res(), p, "is owned by uid 0, not root"))
    } else {
      with_env(c(SMARTWIRE_SESSION_MACHINE_FILE = p), expect_err(res(), p, "is refused"))
    }
  })
  # A user file of another user (by numeric uid).
  local({
    .SWS$euid <- REAL_UID + 1; .SWS$machine_uid <- REAL_UID + 2
    on.exit({ .SWS$euid <- NULL; .SWS$machine_uid <- REAL_UID })
    with_env(c(SMARTWIRE_SESSION_USER_FILE = p), expect_err(res(), p, "is refused"))
    if (AS_ROOT)
      with_env(c(SMARTWIRE_SESSION_USER_FILE = p), expect_err(res(), "it is owned by uid 0, not the current user"))
  })
  # 9.5: a user file may also belong to root (here: the machine owner uid).
  local({
    .SWS$euid <- REAL_UID + 1
    on.exit(.SWS$euid <- NULL)
    stopifnot(identical(stmts(with_env(c(SMARTWIRE_SESSION_USER_FILE = p), res()))$priority$value, "LOW"))
  })
  if (AS_ROOT && nzchar(Sys.which("chown"))) {
    q <- wfile("nobody.conf", "[default]\n", "0644")
    system2("chown", c("65534", q))
    with_env(c(SMARTWIRE_SESSION_USER_FILE = q), expect_err(res(), q, "owned by uid 65534, not the current user"))
    with_env(c(SMARTWIRE_SESSION_MACHINE_FILE = q), expect_err(res(), q, "owned by uid 65534, not root"))
  } else message("note: the chown case runs only as root")
  # A folder on the path that another user can write; a sticky one is safe.
  d <- file.path(TMP, "gwdir"); dir.create(d); Sys.chmod(d, "0775", use_umask = FALSE)
  q <- wfile("session.conf", "[default]\npriority = LOW\n", dir = d)
  with_env(c(SMARTWIRE_SESSION_USER_FILE = q), expect_err(res(), q, "another user can write the folder", d))
  Sys.chmod(d, "1777", use_umask = FALSE)
  stopifnot(identical(stmts(with_env(c(SMARTWIRE_SESSION_USER_FILE = q), res()))$priority$value, "LOW"))
  Sys.chmod(d, "0700", use_umask = FALSE)
  if (AS_ROOT && nzchar(Sys.which("chown"))) {
    system2("chown", c("65534", d))
    with_env(c(SMARTWIRE_SESSION_USER_FILE = q), expect_err(res(), q, "the folder", "owned by uid 65534"))
    system2("chown", c("0", d))
  }
  # A folder in place of a file; a '..' part.
  with_env(c(SMARTWIRE_SESSION_USER_FILE = d), expect_err(res(), "it is not a regular file"))
  with_env(c(SMARTWIRE_SESSION_USER_FILE = file.path(d, "..", "gwdir", "session.conf")),
           expect_err(res(), "the path has a '.' or '..' part"))
  # A folder that the driver cannot search hides the file: an error, never
  # "missing". Root can search every folder, so base::file.access is played.
  local({
    assign("file.access", function(names, mode = 0) rep(-1L, length(names)), envir = globalenv())
    on.exit(rm("file.access", envir = globalenv()))
    q <- file.path(d, "absent.conf")
    with_env(c(SMARTWIRE_SESSION_USER_FILE = q), expect_err(res(), q, "cannot be searched"))
  })
  ok("posix_owner_mode_and_folders")
})

local({
  if (IS_WIN) { message("skip links_refused: Windows"); return(invisible()) }
  real <- wfile("real.conf", "[default]\npriority = LOW\n")
  link <- file.path(TMP, "link.conf"); file.symlink(real, link)
  with_env(c(SMARTWIRE_SESSION_USER_FILE = link), expect_err(res(), link, "symbolic link"))
  # A link to a file that does not exist is refused too, never "missing".
  dangling <- file.path(TMP, "dangling.conf"); file.symlink(file.path(TMP, "none"), dangling)
  with_env(c(SMARTWIRE_SESSION_USER_FILE = dangling), expect_err(res(), dangling, "symbolic link"))
  d <- tempfile("sw988d_", tmpdir = TMP); dir.create(d); Sys.chmod(d, "0700", use_umask = FALSE)
  wfile("session.conf", "[default]\npriority = LOW\n", dir = d)
  dlink <- file.path(TMP, "dirlink"); file.symlink(d, dlink)
  p <- file.path(dlink, "session.conf")
  with_env(c(SMARTWIRE_SESSION_USER_FILE = p), expect_err(res(), "its folder", "symbolic link"))
  with_env(c(SMARTWIRE_SESSION_CATALOG = link), expect_err(res(), "symbolic link"))
  ok("links_refused")
})

local({
  # Base R reads by path: a file that changes between the check and the end
  # of the read is refused.
  p <- wfile("change.conf", "[default]\npriority = LOW\n")
  chk <- .sw_ss_open_checked(p, "user", "user")
  Sys.sleep(0.05)
  cat("priority = CRITICAL\n", file = p, append = TRUE)
  expect_err(.sw_ss_read_checked(chk), p, "changed while the driver read it")
  chk <- .sw_ss_open_checked(p, "user", "user")
  stopifnot(grepl("CRITICAL", rawToChar(.sw_ss_read_checked(chk))))
  # The file goes away (or becomes a link) between the first look and the
  # check of the canonical path: base::normalizePath is played for that.
  local({
    q <- wfile("vanish.conf", "[default]\npriority = LOW\n")
    assign("normalizePath", function(path, ...) { unlink(q); base::normalizePath(path, ...) }, envir = globalenv())
    on.exit(rm("normalizePath", envir = globalenv()))
    expect_err(.sw_ss_open_checked(q, "user", "user"), q, "it changed while the driver checked it")
  })
  # A canonical folder that is not a folder.
  local({
    q <- wfile("plain.conf", "[default]\n")
    assign("normalizePath", function(path, ...) q, envir = globalenv())
    on.exit(rm("normalizePath", envir = globalenv()))
    expect_err(.sw_ss_open_checked(q, "user", "user"), "cannot read the folder")
  })
  ok("changed_file_refused")
})

local({
  # Windows: base R cannot read an owner or an ACL, so a file that exists is
  # refused (fail closed). Played here with the platform switch.
  p <- wfile("win.conf", "[default]\npriority = LOW\n")
  real <- .sw_ss_windows
  assign(".sw_ss_windows", function() TRUE, envir = globalenv())
  on.exit(assign(".sw_ss_windows", real, envir = globalenv()))
  expect_err(.sw_ss_open_checked(p, "machine", "machine"), p, "cannot check the owner and the access rights",
             "on Windows")
  stopifnot(is.null(.sw_ss_open_checked(file.path(TMP, "absent.conf"), "user", "user")))
  ok("windows_fails_closed")
})

# ---- site catalog -----------------------------------------------------------

site_json <- function(rows) {
  enc <- function(v) {
    if (is.null(v)) return("null")
    if (is.list(v)) return(paste0("[", paste(vapply(v, enc, ""), collapse = ","), "]"))
    if (is.logical(v)) return(if (v) "true" else "false")
    if (is.numeric(v)) return(format(v, scientific = FALSE))
    paste0("\"", gsub("\"", "\\\\\"", v), "\"")
  }
  paste0("{\"version\":1,\"settings\":[", paste(vapply(rows, function(r)
    paste0("{", paste(sprintf("\"%s\":%s", names(r), vapply(r, enc, "")), collapse = ","), "}"), ""),
    collapse = ","), "]}")
}
site_n <- 0L
site <- function(rows) {
  site_n <<- site_n + 1L
  wfile(sprintf("site-%d.json", site_n), if (is.character(rows)) rows else site_json(rows), "0644")
}

local({
  off <- shipped_row("serializable"); off$is_active <- FALSE; off$reason_excluded <- "site policy"
  new <- shipped_row("inlist_threshold"); new$name <- "new_site_option"; new$aliases <- list()
  new$rule_order <- 500; new$sql_template <- "SET NEW_SITE_OPTION TO {value}"
  stopifnot(identical(lit("serializable", "on"), "TRUE"))
  expect_err(lit("new_site_option", 7), "unknown session setting")
  env <- c(SMARTWIRE_SESSION_CATALOG = site(list(off, new)))
  with_env(env, {
    expect_err(res(list(serializable = "on")), "not enabled: site policy")
    stopifnot(identical(vapply(res(list(new_site_option = 7))$statements, function(s) s$sql, ""),
                        "SET NEW_SITE_OPTION TO 7"))
    stopifnot("new_site_option" %in% sw_session_settings()$name)
  })
  # Back to the shipped catalog when the variable goes.
  stopifnot(identical(lit("serializable", "on"), "TRUE"))
  # 9.9.6: a site row replaces a shipped row by the normalised name.
  up <- shipped_row("priority"); up$name <- "Priority"; up$allowed <- list("LOW", "NORMAL")
  with_env(c(SMARTWIRE_SESSION_CATALOG = site(list(up))),
           expect_err(res(list(priority = "HIGH")), "is not one of LOW, NORMAL"))
  ok("site_catalog_switches_off_and_adds")
})

local({
  # 9.8: the parse is kept while the file stays the same; a change reloads.
  row <- shipped_row("priority"); row$allowed <- list("LOW")
  p <- site(list(row))
  with_env(c(SMARTWIRE_SESSION_CATALOG = p), {
    expect_err(res(list(priority = "NORMAL")), "is not one of LOW")
    Sys.sleep(1.1)
    row$allowed <- list("LOW", "NORMAL")
    writeBin(charToRaw(site_json(list(row))), p)
    stopifnot(identical(stmts(res(list(priority = "NORMAL")))$priority$value, "NORMAL"))
    # 9.9.1: the trust check runs on every connect, also with a kept parse.
    Sys.chmod(p, "0666", use_umask = FALSE)
    expect_err(res(), p, "group-writable or world-writable")
    Sys.chmod(p, "0644", use_umask = FALSE)
  })
  ok("site_catalog_reload_and_trust_every_connect")
})

local({
  env <- c(SMARTWIRE_SESSION_CATALOG = file.path(TMP, "absent.json"))
  with_env(env, expect_err(res(), "cannot read the session catalog named by SMARTWIRE_SESSION_CATALOG",
                           "absent.json", "does not exist"))
  p <- site("{not json")
  with_env(c(SMARTWIRE_SESSION_CATALOG = p), expect_err(res(), "cannot read the session catalog", p))
  e <- with_env(c(SMARTWIRE_SESSION_CATALOG = p), expect_err(res(), "cannot read"))
  stopifnot(!grepl("error-rules.json", conditionMessage(e), fixed = TRUE))
  with_env(c(SMARTWIRE_SESSION_CATALOG = site("[1, 2]")), expect_err(res(), "has no 'settings' list"))
  with_env(c(SMARTWIRE_SESSION_CATALOG = site("{\"settings\": {\"a\": 1}}")), expect_err(res(), "has no 'settings' list"))
  with_env(c(SMARTWIRE_SESSION_CATALOG = site("{\"settings\": [{\"name\": \"x\"}]}")), expect_err(res(), "row 0 needs"))
  base <- shipped_row("inlist_threshold"); base$name <- "site_x"; base$aliases <- list(); base$rule_order <- 600
  try_row <- function(mod, ...) {
    r <- base; for (k in names(mod)) r[[k]] <- mod[[k]]
    with_env(c(SMARTWIRE_SESSION_CATALOG = site(list(r))), expect_err(res(), ...))
  }
  try_row(list(apply = "client"), "session setting 'site_x': apply=client is not implemented by this driver")
  try_row(list(sql_template = "SET X TO {value} {value}"), "sql_template must contain {value} exactly once")
  try_row(list(sql_template = "SET X TO 1"), "sql_template must contain {value} exactly once")
  try_row(list(sql_template = "SELECT {value}"), "must start with SET or ALTER SESSION SET")
  try_row(list(sql_template = "SET X TO {value}; DROP TABLE t"), "must not contain ';'")
  try_row(list(sql_template = "SET X TO '{value}'"), "must not contain")
  try_row(list(sql_template = "SET X TO {value} -- c"), "must not contain '--'")
  try_row(list(sql_template = "SET X TO {value} /* c */"), "must not contain '/*'")
  try_row(list(type = "enum", allowed = list("LOW", "A B")), "allowed value 'A B' is not a plain word")
  try_row(list(max = "10"), "max must be a number or null")
  try_row(list(aliases = list("time_zone")), "the name 'time_zone' is used by both")
  try_row(list(rule_order = 1.5), "row 0 needs")
  # A site row may switch off with no template (a rejected row).
  r <- base; r$sql_template <- NULL; r$is_active <- FALSE; r$reason_excluded <- "off"
  with_env(c(SMARTWIRE_SESSION_CATALOG = site(list(r))), stopifnot(length(res()$statements) == 0L))
  # 9.1.1: a site catalog that another user can write is refused.
  p <- site(list(base)); Sys.chmod(p, "0664", use_umask = FALSE)
  if (!IS_WIN) with_env(c(SMARTWIRE_SESSION_CATALOG = p), expect_err(res(), p, "is refused"))
  ok("site_catalog_load_rules")
})

# ---- apply ------------------------------------------------------------------

local({
  f <- fake_open()
  on.exit(fake_close(f))
  # No setting: no statement and no round trip.
  r <- res()
  stopifnot(length(r$statements) == 0L)
  .sw_session_apply(f$con, r)
  stopifnot(identical(fake_sent(f), character(0)))
  # query_timeout alone adds no statement either.
  .sw_session_apply(f$con, res(list(query_timeout = 5)))
  stopifnot(identical(fake_sent(f), character(0)))
  # Settings: one statement each, in rule_order.
  with_env(c(SMARTWIRE_SESSION_PRIORITY = "low"), r <- res(list(serializable = "yes", time_zone = "Europe/Warsaw")))
  fake_serve(f, fC("SET VARIABLE"), fZ(), fC("SET VARIABLE"), fZ(), fC("SET VARIABLE"), fZ())
  old <- options(smartwire.debug = TRUE); on.exit(options(old), add = TRUE)
  msgs <- character(0)
  withCallingHandlers(.sw_session_apply(f$con, r),
                      message = function(m) { msgs <<- c(msgs, conditionMessage(m)); invokeRestart("muffleMessage") })
  stopifnot(identical(fake_sent(f), c("SET TIME ZONE 'Europe/Warsaw'", "ALTER SESSION SET PRIORITY TO LOW",
                                      "SET SERIALIZABLE TO TRUE")))
  stopifnot(length(msgs) == 3L, any(grepl("priority = 'LOW' applied (from environment SMARTWIRE_SESSION_*)", msgs, fixed = TRUE)))
  ok("apply_in_rule_order_no_round_trip_without_settings")
})

local({
  f <- fake_open()
  on.exit(fake_close(f))
  r <- res(list(priority = "HIGH", serializable = "on"))
  fake_serve(f, fP(), fE("request exceeds maximum priority limit"), fZ())
  e <- expect_err(.sw_session_apply(f$con, r),
                  "session setting 'priority' failed: request exceeds maximum priority limit (from sw_connect(session=...))")
  stopifnot(inherits(e, "smartwire_error"))
  # The later statement never ran, and the connection is closed.
  stopifnot(identical(fake_sent(f), "ALTER SESSION SET PRIORITY TO HIGH"))
  stopifnot(isTRUE(f$con$closed), isTRUE(f$con$sock_closed),
            !isTRUE(tryCatch(isOpen(f$con$s), error = function(e) FALSE)))
  expect_err(sw_query(f$con, "select 1"), "connection is closed", "session setting 'priority' failed")
  ok("failed_set_fails_and_closes_the_socket")
})

# ---- sw_connect() end to end, when it has the session argument --------------

login_fake <- function(fail_on = NULL) {
  dir <- tempfile("sw988c_", tmpdir = TMP); dir.create(dir)
  login <- c(rep(charToRaw("N"), 7L), charToRaw("R"), .pack_i32(.SW$AUTH_OK),
             charToRaw("K"), raw(4), .pack_i32(8L), .pack_i32(4711L), .pack_i32(99L), fZ())
  writeBin(login, file.path(dir, "login.bin"))
  port <- NULL
  for (p in sample(20000:60000, 50)) {
    s <- tryCatch(serverSocket(p), error = function(e) NULL)
    if (!is.null(s)) { close(s); port <- p; break }
  }
  stopifnot(!is.null(port))
  child <- file.path(dir, "child.R")
  writeLines(c(
    sprintf('source("%s")', normalizePath(file.path(here, "R/smartwire.R"))),
    sprintf('source("%s")', normalizePath(file.path(here, "test/fake_nps.R"))),
    sprintf('srv <- serverSocket(%d); file.create("%s/ready")', port, dir),
    'ss <- socketAccept(srv, blocking = TRUE, open = "r+b", timeout = 60)',
    'msg <- function() { n <- .unpack_i32(readBin(ss, "raw", 4L)); readBin(ss, "raw", n - 4L) }',
    sprintf('ans <- readBin("%s/login.bin", "raw", 4096L)', dir),
    'for (i in 1:7) { msg(); writeBin(ans[i], ss); flush(ss) }',
    'msg()',
    'writeBin(ans[-(1:7)], ss); flush(ss)',
    'repeat {',
    '  h <- readBin(ss, "raw", 5L)',
    sprintf('  if (length(h) < 5L) { cat("EOF\\n", file = "%s/sql.log", append = TRUE); break }', dir),
    '  b <- raw(0)',
    '  repeat { x <- readBin(ss, "raw", 1L); if (!length(x) || x == 0) break; b <- c(b, x) }',
    '  sql <- rawToChar(b)',
    sprintf('  cat(sql, "\\n", file = "%s/sql.log", append = TRUE, sep = "")', dir),
    sprintf('  if (%s && grepl("%s", sql, fixed = TRUE)) writeBin(c(fE("bad setting"), fZ()), ss)',
            !is.null(fail_on), if (is.null(fail_on)) "" else fail_on),
    '  else writeBin(c(fC("SET VARIABLE"), fZ()), ss)',
    '  flush(ss)',
    '}',
    'close(ss); close(srv)'), child)
  system2(file.path(R.home("bin"), "Rscript"), c("--vanilla", child), wait = FALSE, stdout = FALSE, stderr = FALSE)
  for (i in 1:400) if (file.exists(file.path(dir, "ready"))) break else Sys.sleep(0.05)
  stopifnot(file.exists(file.path(dir, "ready")))
  list(port = port, log = file.path(dir, "sql.log"))
}
read_log <- function(f, want_eof = FALSE) {
  for (i in 1:400) {
    l <- if (file.exists(f)) readLines(f, warn = FALSE) else character(0)
    if (!want_eof || "EOF" %in% l) return(l)
    Sys.sleep(0.05)
  }
  l
}

if ("session" %in% names(formals(sw_connect))) local({
  fk <- login_fake()
  con <- with_env(c(SMARTWIRE_SESSION_PRIORITY = "low"),
                  sw_connect("127.0.0.1", "TESTDB", "u", "p", port = fk$port,
                             session = list(serializable = "on", time_zone = "UTC")))
  sw_close(con)
  l <- read_log(fk$log, want_eof = TRUE)
  boot <- which(grepl("DateStyle", l))
  stopifnot(length(boot) == 1L,
            identical(l[(boot + 1L):(boot + 3L)], c("SET TIME ZONE 'UTC'", "ALTER SESSION SET PRIORITY TO LOW",
                                                    "SET SERIALIZABLE TO TRUE")))
  # No setting: only the bootstrap statements.
  fk <- login_fake()
  sw_close(sw_connect("127.0.0.1", "TESTDB", "u", "p", port = fk$port))
  l <- read_log(fk$log, want_eof = TRUE)
  stopifnot(!any(grepl("PRIORITY|TIME ZONE|SERIALIZABLE", l)))
  # A failed SET fails sw_connect() and closes the socket.
  fk <- login_fake(fail_on = "PRIORITY")
  e <- expect_err(sw_connect("127.0.0.1", "TESTDB", "u", "p", port = fk$port,
                             session = list(priority = "HIGH", serializable = "on")),
                  "session setting 'priority' failed: bad setting (from sw_connect(session=...))")
  l <- read_log(fk$log, want_eof = TRUE)
  stopifnot("EOF" %in% l, !any(grepl("SERIALIZABLE", l)))
  # A bad value stops before any network I/O: the port has no listener.
  e <- expect_err(sw_connect("127.0.0.1", "TESTDB", "u", "p", port = fk$port,
                             session = list(priority = "x")), "session setting 'priority'", "is not one of")
  # The client setting query_timeout reaches the connection. The
  # query_timeout argument wins over it, and 0 means no limit.
  qt <- function(...) {
    fk <- login_fake()
    con <- sw_connect("127.0.0.1", "TESTDB", "u", "p", port = fk$port, ...)
    on.exit(sw_close(con))
    con$query_timeout
  }
  stopifnot(isTRUE(all.equal(qt(session = list(query_timeout = 7)), 7)),
            isTRUE(all.equal(qt(query_timeout = 3, session = list(query_timeout = 7)), 3)),
            is.null(qt(session = list(query_timeout = 0))), is.null(qt()))
  ok("sw_connect_applies_settings_end_to_end")
}) else cat("SKIP sw_connect_end_to_end: sw_connect() has no session argument yet\n")

unlink(TMP, recursive = TRUE)
cat("all session settings tests passed\n")

# (#988) The wiring. A source() of R/smartwire.R alone loads R/session.R from
# the same folder. With no R/session.R there, sw_connect() stops before any
# network I/O: it must never connect without the settings in silence.
local({
  e1 <- new.env()
  source(file.path(here, "R/smartwire.R"), local = e1)
  stopifnot(exists(".sw_session_resolve", envir = e1, inherits = FALSE),
            "session" %in% names(formals(e1$sw_connect)))
  d <- tempfile("swalone"); dir.create(d)
  on.exit(unlink(d, recursive = TRUE))
  file.copy(file.path(here, "R/smartwire.R"), file.path(d, "smartwire.R"))
  e2 <- new.env(parent = baseenv())
  source(file.path(d, "smartwire.R"), local = e2)
  stopifnot(!exists(".sw_session_resolve", envir = e2, inherits = FALSE))
  err <- tryCatch(e2$sw_connect("127.0.0.1", "D", "U", "P", port = 1L), error = function(e) e)
  stopifnot(inherits(err, "error"),
            grepl("R/session.R is not loaded", conditionMessage(err), fixed = TRUE))
  cat("ok source_alone_loads_session_file_or_stops\n")
})
