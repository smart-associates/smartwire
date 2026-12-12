# session.R: session settings (#988) for the R driver, in base R only.
#
# The contract is docs/session-settings.md. The catalog session-settings.json
# (inst/, a byte copy of smartwire-drivers/session-settings.json) is the only
# list of settings. A site file that SMARTWIRE_SESSION_CATALOG names replaces
# or adds rows. This file resolves the settings of one connection from four
# sources (machine file < user file < environment < connection), checks each
# value against its catalog row, and builds the SQL statements. Only
# .sw_session_apply() does network I/O.
#
#   r <- .sw_session_resolve(session, host, port, database)   # before any I/O
#   .sw_session_apply(con, r)                                 # after login
#   sw_session_settings()                                     # the catalog
#
# LIMITS OF BASE R (#988). Base R has no fstat(), no O_NOFOLLOW, no lstat()
# owner and no Windows security API. So:
#   - POSIX: the driver cannot check and read one open file. It does what the
#     contract gives the JDBC driver for the same gap (section 9.5, #110): each
#     folder of the canonical path must be owned by root or by the uid that the
#     file needs, and no other user may write it (a sticky folder is safe).
#     Then no other user can exchange the file between the check and the read.
#     The driver reads the canonical path, and compares the size, times, owner
#     and mode before the read and after it.
#   - POSIX: base R cannot tell a FIFO or a device from a regular file. Only
#     root or the owner uid can put one into a checked folder.
#   - Windows: base R cannot read an owner or an ACL. The driver refuses every
#     session file and site catalog that exists (fail closed). The environment
#     and the session argument still work.

.SWS <- new.env(parent = emptyenv())
.SWS$shipped <- NULL       # the shipped rows, parsed once per process (9.8)
.SWS$site <- NULL          # list(key, rows) of the last site catalog
.SWS$index <- NULL         # list(key, rows, index) of the merged catalog
.SWS$zones <- NULL         # OlsonNames(), once per process (9.8)
.SWS$euid <- NULL          # the effective uid; tests may set it
.SWS$machine_uid <- 0      # the uid that must own a machine file; tests may set it

# The folder of this file when it is source()d, so that the driver finds the
# catalog in ../inst. NULL in the installed package (system.file() then).
.SWS$src_dir <- local({
  d <- NULL
  for (fr in rev(sys.frames()))
    if (exists("ofile", envir = fr, inherits = FALSE)) {
      f <- get("ofile", envir = fr, inherits = FALSE)
      if (is.character(f) && length(f) == 1L && file.exists(f))
        d <- normalizePath(dirname(f))
      break
    }
  d
})

.SWS_ENV_CATALOG <- "SMARTWIRE_SESSION_CATALOG"
.SWS_ENV_MACHINE <- "SMARTWIRE_SESSION_MACHINE_FILE"
.SWS_ENV_USER <- "SMARTWIRE_SESSION_USER_FILE"
.SWS_ENV_PREFIX <- "SMARTWIRE_SESSION_"
.SWS_CONN_SOURCE <- "sw_connect(session=...)"
.SWS_CLIENT_SETTINGS <- "query_timeout"   # the apply=client rows this driver implements (9.1.2)

.sw_ss_fail <- function(...) stop(.sw_error(paste0(...)))

# (#988) DEBUG lines go to message() when options(smartwire.debug = TRUE).
.sw_ss_debug <- function(...)
  if (isTRUE(getOption("smartwire.debug"))) message("smartwire: ", ...)

# The one name function (section 3): trim, lower case, and '-', '.' and
# spaces become '_'. Every lookup uses it on both sides (#988).
.sw_ss_normalise <- function(name)
  chartr("-. ", "___", tolower(trimws(as.character(name), whitespace = "[\\h\\v]")))

# Replace every `pat` in x by `rep`, both taken literally. A split and a join:
# sub() and gsub() read "\\1" and "&" in a replacement (#988).
.sw_ss_replace_all <- function(x, pat, rep) {
  pos <- gregexpr(pat, x, fixed = TRUE)[[1]]
  if (pos[1] == -1L) return(x)
  starts <- c(1L, pos + nchar(pat))
  ends <- c(pos - 1L, nchar(x))
  paste(substring(x, starts, ends), collapse = rep)
}

# A value as Python's %r shows it, for error texts.
.sw_ss_show <- function(v) {
  if (is.character(v) && length(v) == 1L && !is.na(v)) return(encodeString(v, quote = "'"))
  if (is.numeric(v) && length(v) == 1L && !is.na(v)) return(as.character(v))
  paste(deparse(v), collapse = " ")
}

# ---- catalog ----------------------------------------------------------------

# The shipped catalog file: the option smartwire.session_catalog_file (tests),
# then ../inst next to a source()d R/, then the installed package.
.sw_ss_shipped_path <- function() {
  p <- getOption("smartwire.session_catalog_file")
  if (!is.null(p)) return(p)
  if (!is.null(.SWS$src_dir)) {
    p <- file.path(dirname(.SWS$src_dir), "inst", "session-settings.json")
    if (file.exists(p)) return(p)
  }
  p <- system.file("session-settings.json", package = "smartwire")
  if (!nzchar(p))
    .sw_ss_fail("cannot read the session catalog file session-settings.json: ",
                "it is missing from the package")
  p
}

# The JSON text of a catalog as rows. The reader of smartwire.R names its own
# file in its errors; this names the catalog and its path.
.sw_ss_parse_catalog <- function(bytes, label, path) {
  txt <- rawToChar(bytes)
  if (!validUTF8(txt))
    .sw_ss_fail("cannot read the session catalog ", label, " ", path, ": it is not valid UTF-8")
  Encoding(txt) <- "UTF-8"
  data <- tryCatch(.sw_json(txt), error = function(e)
    .sw_ss_fail("cannot read the session catalog ", label, " ", path, ": ",
                sub("^error-rules\\.json: ", "", conditionMessage(e))))
  rows <- if (is.list(data) && !is.null(names(data))) data[["settings"]] else NULL
  .sw_ss_check_rows(rows, label, path)
}

.sw_ss_is_num1 <- function(x) is.numeric(x) && length(x) == 1L && is.finite(x)

# The load-time rules of section 2 and 9.1.2 to 9.1.4 (#988). A broken row is
# an error when the catalog loads, so that no connection runs with it.
.sw_ss_check_rows <- function(rows, label, path) {
  # (#988) A catalog with no 'settings' list would give "unknown setting" for
  # every name, and hide the real cause.
  if (!is.list(rows) || (length(rows) && !is.null(names(rows))))
    .sw_ss_fail("the session catalog ", label, " ", path, " has no 'settings' list")
  for (i in seq_along(rows)) {
    row <- rows[[i]]
    ok <- is.list(row) && is.character(row[["name"]]) && length(row[["name"]]) == 1L &&
      is.character(row[["apply"]]) && length(row[["apply"]]) == 1L && row[["apply"]] %in% c("set", "client") &&
      .sw_ss_is_num1(row[["rule_order"]]) && row[["rule_order"]] == round(row[["rule_order"]]) &&
      is.logical(row[["is_active"]]) && length(row[["is_active"]]) == 1L && !is.na(row[["is_active"]]) &&
      (is.null(row[["aliases"]]) || (is.list(row[["aliases"]]) &&
                                all(vapply(row[["aliases"]], function(a) is.character(a) && length(a) == 1L, TRUE))))
    if (!ok)
      .sw_ss_fail("the session catalog ", label, " ", path, ": row ", i - 1L,
                  " needs name, rule_order, apply ('set' or 'client') and is_active")
    name <- row[["name"]]
    bad <- function(why)
      .sw_ss_fail("the session catalog ", label, " ", path, ": row '", name, "': ", why)
    # (#988) 9.1.2: a client row needs code in the driver; any other one
    # would be accepted and then do nothing.
    if (row[["apply"]] == "client" && !(.sw_ss_normalise(name) %in% .SWS_CLIENT_SETTINGS))
      .sw_ss_fail("session setting '", name, "': apply=client is not implemented by this ",
                  "driver (the session catalog ", label, " ", path, ")")
    tpl <- row[["sql_template"]]
    if (row[["apply"]] == "set" && (!is.null(tpl) || row[["is_active"]])) {
      # (#988) 9.1.3: the value goes into one place of one SET statement. A
      # second {value}, a quote, a ';' or a comment would let a value or a
      # site row run other SQL.
      if (!is.character(tpl) || length(tpl) != 1L ||
          length(gregexpr("{value}", tpl, fixed = TRUE)[[1]]) != 1L ||
          !grepl("{value}", tpl, fixed = TRUE))
        bad("sql_template must contain {value} exactly once")
      if (!grepl("^(SET |ALTER SESSION SET )", tpl, ignore.case = TRUE))
        bad("sql_template must start with SET or ALTER SESSION SET")
      for (banned in c(";", "'", "\"", "--", "/*"))
        if (grepl(banned, tpl, fixed = TRUE))
          bad(paste0("sql_template must not contain ", encodeString(banned, quote = "'")))
    }
    # (#988) 9.1.4: an enum literal goes into the SQL bare, so each allowed
    # value must be a plain word.
    if (identical(row[["type"]], "enum"))
      for (a in row[["allowed"]])
        if (!is.character(a) || length(a) != 1L || !grepl("^[A-Za-z0-9_]+$", a))
          bad(paste0("allowed value ", .sw_ss_show(a), " is not a plain word ([A-Za-z0-9_]+)"))
    # (#988) A limit that is not a number would compare as text in R.
    for (f in c("min", "max", "max_length"))
      if (!is.null(row[[f]]) && !.sw_ss_is_num1(row[[f]]))
        bad(paste0(f, " must be a number or null"))
  }
  rows
}

.sw_ss_shipped_rows <- function() {
  if (is.null(.SWS$shipped)) {
    p <- .sw_ss_shipped_path()
    bytes <- tryCatch(readBin(p, "raw", file.info(p)$size + 1),
                      error = function(e) .sw_ss_fail("cannot read the session catalog file ",
                                                      p, ": ", conditionMessage(e)),
                      warning = function(w) .sw_ss_fail("cannot read the session catalog file ",
                                                        p, ": ", conditionMessage(w)))
    .SWS$shipped <- .sw_ss_parse_catalog(bytes, "file", p)
  }
  .SWS$shipped
}

# The site rows. The trust check runs on every call (9.9.1); only the parse is
# kept, and only while the path, size, times, owner and mode stay the same.
.sw_ss_site_rows <- function(path) {
  label <- paste("named by", .SWS_ENV_CATALOG)
  chk <- .sw_ss_open_checked(path, "site catalog", "machine")
  # (#988) A site catalog that the environment names but that does not exist
  # is an error: a site policy must never be dropped in silence (section 2).
  if (is.null(chk))
    .sw_ss_fail("cannot read the session catalog ", label, " ", path, ": the file does not exist")
  key <- paste(path, chk$key)
  if (!is.null(.SWS$site) && identical(.SWS$site$key, key)) return(.SWS$site)
  rows <- .sw_ss_parse_catalog(.sw_ss_read_checked(chk), label, path)
  .SWS$site <- list(key = key, rows = rows)
  .SWS$site
}

# The merged catalog: list(rows, index). index maps every normalised name and
# alias to the position of its row in rows.
.sw_ss_catalog <- function() {
  shipped <- .sw_ss_shipped_rows()
  site_path <- Sys.getenv(.SWS_ENV_CATALOG)
  site <- if (nzchar(site_path)) .sw_ss_site_rows(site_path) else list(key = "", rows = list())
  if (!is.null(.SWS$index) && identical(.SWS$index$key, site$key)) return(.SWS$index)
  rows <- list(); keys <- character(0)
  for (r in c(shipped, site$rows)) {
    # 9.9.6: a site row replaces the shipped row with the same normalised name.
    k <- .sw_ss_normalise(r[["name"]])
    at <- match(k, keys)
    if (is.na(at)) { rows[[length(rows) + 1L]] <- r; keys <- c(keys, k) } else rows[[at]] <- r
  }
  index <- integer(0)
  for (i in seq_along(rows)) {
    r <- rows[[i]]
    for (k in unique(.sw_ss_normalise(c(r[["name"]], unlist(r[["aliases"]]))))) {
      # (#988) 9.1.5: a name that two rows claim would make the row of a
      # setting depend on the load order.
      if (!is.na(index[k]) && index[[k]] != i)
        .sw_ss_fail("the session catalog: the name '", k, "' is used by both '",
                    rows[[index[[k]]]][["name"]], "' and '", r[["name"]], "'")
      index[k] <- i
    }
  }
  .SWS$index <- list(key = site$key, rows = rows, index = index)
  .SWS$index
}

.sw_ss_lookup <- function(catalog, name, source) {
  i <- catalog$index[.sw_ss_normalise(name)]
  # (#988) Section 3: a name that matches no row is an error, never ignored.
  if (is.na(i))
    .sw_ss_fail("unknown session setting '", name, "' (from ", source, ")")
  row <- catalog$rows[[i]]
  # (#988) Section 3: a switched-off row is refused with its reason.
  if (!isTRUE(row[["is_active"]]))
    .sw_ss_fail("session setting '", name, "' is not enabled: ",
                if (is.null(row[["reason_excluded"]])) "NULL" else row[["reason_excluded"]],
                " (from ", source, ")")
  row
}

# The active catalog as a data frame, in rule_order: what a user can set.
sw_session_settings <- function() {
  rows <- .sw_ss_catalog()$rows
  rows <- rows[order(vapply(rows, function(r) r[["rule_order"]], 0))]
  chr <- function(f) vapply(rows, function(r) if (is.null(r[[f]])) NA_character_ else
    as.character(r[[f]]), "")
  data.frame(name = chr("name"),
             aliases = vapply(rows, function(r) paste(unlist(r[["aliases"]]), collapse = ","), ""),
             type = chr("type"), apply = chr("apply"),
             is_active = vapply(rows, function(r) isTRUE(r[["is_active"]]), TRUE),
             status = chr("status"), stringsAsFactors = FALSE)
}

# ---- values -----------------------------------------------------------------

# A finite double as the shortest text that reads back to the same double:
# the integer digits when it is integral and below 1e15, else the scientific
# form of 9.9.5 (1e15, 1.5e20, 1e-7, 2.5e-10).
.sw_ss_num_text <- function(x) {
  if (is.na(x) || !is.finite(x)) return(as.character(x))
  if (x == 0) return("0")
  if (x == trunc(x) && abs(x) < 1e15) return(sprintf("%.0f", x))
  for (p in 0:16) {
    s <- sprintf(paste0("%.", p, "e"), x)
    if (as.numeric(s) == x) break
  }
  m <- regmatches(s, regexec("^(-?)([0-9])(\\.[0-9]*)?e([+-][0-9]+)$", s))[[1]]
  frac <- sub("0+$", "", sub("^\\.", "", m[4]))
  paste0(m[2], m[3], if (nzchar(frac)) paste0(".", frac), "e", as.integer(m[5]))
}

# Canonical integer text ("-7", "0", "12") of a text that matches the int form.
.sw_ss_int_canon <- function(text) {
  neg <- startsWith(text, "-")
  d <- sub("^0+", "", sub("^[+-]", "", text))
  if (!nzchar(d)) "0" else if (neg) paste0("-", d) else d
}

# Compare two canonical integer texts: -1, 0 or 1. R has no 64-bit integer,
# and a double loses digits above 2^53.
.sw_ss_int_cmp <- function(a, b) {
  na <- startsWith(a, "-"); nb <- startsWith(b, "-")
  if (na != nb) return(if (na) -1L else 1L)
  da <- sub("^-", "", a); db <- sub("^-", "", b)
  r <- if (nchar(da) != nchar(db)) sign(nchar(da) - nchar(db)) else {
    d <- utf8ToInt(da) - utf8ToInt(db); d <- d[d != 0]
    if (length(d)) sign(d[1]) else 0L
  }
  as.integer(if (na) -r else r)
}

.sw_ss_zones <- function() {
  if (is.null(.SWS$zones)) {
    z <- tryCatch(OlsonNames(), error = function(e) character(0))
    .SWS$zones <- list(names = z, lower = tolower(z))
  }
  .SWS$zones
}

.SWS_OFFSET_RE <- "(^[+\\-0-9])|((^|/)(gmt|utc|ut|uct)[+\\-]?[0-9])|[+]"

# Check a value against its row. Returns list(value = the checked value,
# literal = the SQL literal). The literal comes from the checked value only.
.sw_ss_literal <- function(row, value, source) {
  kind <- if (is.null(row[["type"]])) "NULL" else row[["type"]]
  name <- row[["name"]]
  bad <- function(why) .sw_ss_fail("session setting '", name, "': ", why, " (from ", source, ")")
  # (#988) One plain value: a vector, a list or NA has no single literal.
  if (!is.atomic(value) || is.null(value) || length(value) != 1L)
    bad(paste0("one value is needed, not ", .sw_ss_show(value)))
  if (is.na(value)) bad("a value is needed, not NA")
  # (#988) TRUE is not a number, a word or a name: only a bool takes it.
  if (is.logical(value) && kind != "bool")
    bad(paste0("a ", kind, " value is needed, not ", .sw_ss_show(value)))
  if (kind == "string") {
    # (#988) A number is not a string: as.character() would invent a spelling.
    if (!is.character(value)) bad(paste0("a string is needed, not ", .sw_ss_show(value)))
    text <- value
  } else {
    text <- if (is.character(value)) value else if (is.logical(value)) "" else .sw_ss_num_text(value)
    text <- trimws(text, whitespace = "[\\h\\v]")
  }

  if (kind == "bool") {
    flag <- if (is.logical(value)) value else {
      t <- tolower(text)
      if (t %in% c("true", "on", "1", "yes")) TRUE else if (t %in% c("false", "off", "0", "no")) FALSE
      else bad(paste0(.sw_ss_show(value), " is not true/false/on/off/1/0/yes/no"))
    }
    return(list(value = flag, literal = if (flag) "TRUE" else "FALSE"))
  }

  # (#988) 9.9.2: a long number text is refused before any parse.
  if (kind %in% c("int", "number") && nchar(text) > 64L)
    bad(paste0(nchar(text), " characters is too long for a number"))

  range_check <- function(show, cmp_low, cmp_high) {
    if (!is.null(row[["min"]]) && cmp_low < 0)
      bad(paste0(show, " is less than the minimum ", .sw_ss_num_text(row[["min"]])))
    if (!is.null(row[["max"]]) && cmp_high > 0)
      bad(paste0(show, " is more than the maximum ", .sw_ss_num_text(row[["max"]])))
  }

  if (kind == "int") {
    # (#988) 9.3: only plain decimal digits; "1.5", "0x10" and "5; DROP" fail.
    if (!grepl("^[+-]?[0-9]+$", text)) bad(paste0(.sw_ss_show(value), " is not a decimal integer"))
    v <- .sw_ss_int_canon(text)
    # (#988) 9.3: the value must fit in a 64-bit integer before the range check.
    if (.sw_ss_int_cmp(v, "9223372036854775807") > 0 || .sw_ss_int_cmp(v, "-9223372036854775808") < 0)
      bad(paste0(.sw_ss_show(value), " does not fit in a 64-bit integer"))
    bound <- function(b, f) { b <- f(b); if (b == 0) "0" else sprintf("%.0f", b) }
    range_check(v,
                if (is.null(row[["min"]])) 0L else .sw_ss_int_cmp(v, bound(row[["min"]], ceiling)),
                if (is.null(row[["max"]])) 0L else .sw_ss_int_cmp(v, bound(row[["max"]], floor)))
    return(list(value = as.numeric(v), literal = v))
  }

  if (kind == "number") {
    # (#988) 9.3: the decimal form only; "nan", "inf", "1,000" and hex fail.
    if (!grepl("^[+-]?([0-9]+(\\.[0-9]*)?|\\.[0-9]+)([eE][+-]?[0-9]+)?$", text))
      bad(paste0(.sw_ss_show(value), " is not a decimal number"))
    x <- suppressWarnings(as.numeric(text))
    # (#988) 9.3: an overflow ("1e999") is a value error, never Inf in SQL.
    if (is.na(x) || !is.finite(x)) bad(paste0(.sw_ss_show(value), " is not a finite number"))
    range_check(text,
                if (is.null(row[["min"]])) 0 else sign(x - row[["min"]]),
                if (is.null(row[["max"]])) 0 else sign(x - row[["max"]]))
    return(list(value = x, literal = .sw_ss_num_text(x)))
  }

  if (kind == "enum") {
    allowed <- unlist(row[["allowed"]])
    at <- match(tolower(text), tolower(allowed))
    # (#988) Only an allowed word reaches the SQL, bare and in upper case.
    if (is.na(at))
      bad(paste0(.sw_ss_show(value), " is not one of ", paste(allowed, collapse = ", ")))
    return(list(value = toupper(allowed[at]), literal = toupper(allowed[at])))
  }

  if (kind == "string") {
    cp <- utf8ToInt(enc2utf8(text))
    # (#988) Printable ASCII only: a control character or a byte that NPS
    # reads in another encoding has no safe literal.
    if (length(cp) == 1L && is.na(cp)) bad("the value is not valid text")
    badc <- cp[cp < 0x20 | cp > 0x7E]
    if (length(badc))
      bad(paste0("only printable ASCII (0x20..0x7E) is accepted, not ",
                 encodeString(intToUtf8(badc[1]), quote = "'")))
    if (!is.null(row[["max_length"]]) && length(cp) > row[["max_length"]])
      bad(paste0(length(cp), " characters is more than the maximum ", .sw_ss_num_text(row[["max_length"]])))
    # The literal: one quoted string with each quote doubled.
    return(list(value = text, literal = paste0("'", .sw_ss_replace_all(text, "'", "''"), "'")))
  }

  if (kind == "timezone") {
    # (#988) Section 5 and 9.3: NPS takes an offset or an unknown name and
    # falls back to UTC in silence, so the driver refuses them.
    if (grepl(.SWS_OFFSET_RE, text, ignore.case = TRUE, perl = TRUE))
      bad(paste0(.sw_ss_show(value), " is an offset; give an IANA zone name such as Europe/Warsaw"))
    low <- tolower(text)
    canon <- if (low == "utc") "UTC" else if (low == "etc/utc") "Etc/UTC" else {
      z <- .sw_ss_zones()
      at <- match(low, z$lower)
      if (is.na(at))
        bad(paste0(.sw_ss_show(value), " is not a time zone name that this client knows",
                   if (!length(z$names)) " (R finds no time zone database: OlsonNames() is empty)" else ""))
      z$names[at]
    }
    return(list(value = canon, literal = paste0("'", canon, "'")))
  }

  bad(paste0("the catalog type ", .sw_ss_show(kind), " is not supported by this driver"))
}

# ---- files ------------------------------------------------------------------

.sw_ss_windows <- function() .Platform$OS.type == "windows"

.sw_ss_is_abs <- function(p)
  if (.sw_ss_windows()) grepl("^([A-Za-z]:[/\\\\]|[/\\\\]{2})", p) else startsWith(p, "/")

# (machine file, user file); NULL for a file that is off or has no base
# folder (9.4). Never a relative path.
.sw_ss_default_paths <- function() {
  env <- function(v) { x <- Sys.getenv(v, unset = NA); if (is.na(x)) NULL else x }
  missing_base <- function(var, which) {
    .sw_ss_debug("session settings: ", var, " is not set, so there is no ", which, " file")
    NULL
  }
  if (.sw_ss_windows()) {
    b <- env("ProgramData")
    machine <- if (!is.null(b) && nzchar(b)) file.path(b, "SmartWire", "session.conf")
               else missing_base("ProgramData", "machine")
    b <- env("APPDATA")
    user <- if (!is.null(b) && nzchar(b)) file.path(b, "SmartWire", "session.conf")
            else missing_base("APPDATA", "user")
  } else {
    machine <- "/etc/smartwire/session.conf"
    b <- env("HOME")
    user <- if (!is.null(b) && nzchar(b)) file.path(b, ".smartwire", "session.conf")
            else missing_base("HOME", "user")
  }
  # Section 4: the two variables replace the paths; an empty value is "off".
  m <- env(.SWS_ENV_MACHINE); if (!is.null(m)) machine <- if (nzchar(m)) m else NULL
  u <- env(.SWS_ENV_USER); if (!is.null(u)) user <- if (nzchar(u)) u else NULL
  for (p in c(machine, user))
    # (#988) 9.4: a relative path would depend on the working folder.
    if (!.sw_ss_is_abs(p)) .sw_ss_fail("the session file path ", .sw_ss_show(p), " is not absolute")
  list(machine = machine, user = user)
}

.sw_ss_link <- function(p) { l <- Sys.readlink(p); !is.na(l) && nzchar(l) }

.sw_ss_euid <- function() {
  if (is.null(.SWS$euid)) {
    # Base R has no geteuid(). A new file gets the effective uid as owner.
    f <- tempfile("sw988uid")
    if (!file.create(f, showWarnings = FALSE))
      .sw_ss_fail("session settings: cannot find the current uid (no temporary file)")
    on.exit(unlink(f), add = TRUE)
    .SWS$euid <- file.info(f)$uid
  }
  .SWS$euid
}

# The checks of section 4.1, 9.1.1, 9.5 and 9.9.1 before a read. NULL when the
# file does not exist. Else list(read_path, info, key) for .sw_ss_read_checked().
.sw_ss_open_checked <- function(path, kind, trust) {
  refuse <- function(...) .sw_ss_fail("the ", kind, " session file ", path, " is refused: ", ...)
  # (#988) A '.' or '..' part makes the checked folders differ from the
  # folders that the open uses (9.5, the rule of the JDBC driver).
  parts <- strsplit(path, if (.sw_ss_windows()) "[/\\\\]" else "/")[[1]]
  if (any(parts %in% c(".", "..")))
    refuse("the path has a '.' or '..' part")
  # (#988) Section 4.1: a link, junction or reparse point is refused, so that
  # nobody can point a trusted name at another file.
  if (.sw_ss_link(path))
    refuse("it is a symbolic link, junction or reparse point")
  folder <- dirname(path)
  if (!file.exists(path)) {
    # (#988) A folder that the driver cannot search hides the file: that is
    # an error, never a "missing file".
    if (dir.exists(folder) && file.access(folder, 1L) != 0L)
      .sw_ss_fail("cannot read the ", kind, " session file ", path, ": its folder ",
                  folder, " cannot be searched")
    return(NULL)
  }
  if (.sw_ss_link(folder))
    refuse("its folder ", folder, " is a symbolic link, junction or reparse point")
  # (#988) Windows: base R cannot read an owner or an ACL, and a file that
  # nobody checked must never set a session value (fail closed).
  if (.sw_ss_windows())
    refuse("base R cannot check the owner and the access rights of a file on Windows; ",
           "give the settings in SMARTWIRE_SESSION_* variables or in sw_connect(session = ...)")
  want <- if (trust == "machine") .SWS$machine_uid else c(.sw_ss_euid(), .SWS$machine_uid)
  owner_text <- if (trust == "machine") "root" else "the current user"
  # (#988) Base R has no fstat() and no O_NOFOLLOW, so the read uses a path.
  # The path is safe only when no other user can change a folder on it. The
  # driver checks each folder of the canonical path, up to '/', as the JDBC
  # driver does (9.5, #110), and then reads that canonical path.
  canon <- tryCatch(normalizePath(folder, mustWork = TRUE), error = function(e)
    .sw_ss_fail("cannot read the folder of the ", kind, " session file ", path, ": ",
                conditionMessage(e)))
  d <- canon
  repeat {
    fi <- file.info(d)
    if (is.na(fi$isdir) || !fi$isdir) refuse("cannot read the folder ", d)
    if (!(fi$uid %in% c(want, 0)))
      refuse("the folder ", d, " is owned by uid ", fi$uid, ", not ", owner_text)
    mode <- as.integer(fi$mode)
    if (bitwAnd(mode, 18L) != 0L && bitwAnd(mode, 512L) == 0L)
      refuse("another user can write the folder ", d)
    up <- dirname(d)
    if (identical(up, d)) break
    d <- up
  }
  read_path <- file.path(canon, basename(path))
  info <- file.info(read_path, extra_cols = TRUE)
  if (.sw_ss_link(read_path) || is.na(info$isdir))
    refuse("it changed while the driver checked it")
  if (info$isdir) refuse("it is not a regular file")
  # (#988) Section 4.1: a file that another user can write is not the
  # setting of its owner.
  if (bitwAnd(as.integer(info$mode), 18L) != 0L)
    refuse("it is group-writable or world-writable")
  # (#988) 9.5: the owner by numeric uid. A user file may also belong to root.
  if (!(info$uid %in% want))
    refuse("it is owned by uid ", info$uid, ", not ", owner_text)
  list(path = path, kind = kind, read_path = read_path, info = info,
       key = paste(read_path, info$size, format(info$mtime, "%Y%m%d%H%M%OS6"),
                   format(info$ctime, "%Y%m%d%H%M%OS6"), info$uid, info$mode))
}

# Read a checked file. (#988) The size, times, owner and mode before and
# after the read must be equal, and the size must be the count of bytes read:
# a file that changed during the read is refused, never half used.
.sw_ss_read_checked <- function(chk) {
  rd <- tryCatch({
    con <- file(chk$read_path, "rb")
    on.exit(close(con), add = TRUE)
    out <- raw(0)
    repeat { b <- readBin(con, "raw", 65536L); if (!length(b)) break; out <- c(out, b) }
    out
  }, error = function(e) .sw_ss_fail("cannot read the ", chk$kind, " session file ", chk$path,
                                     ": ", conditionMessage(e)),
     warning = function(w) .sw_ss_fail("cannot read the ", chk$kind, " session file ", chk$path,
                                       ": ", conditionMessage(w)))
  after <- file.info(chk$read_path, extra_cols = TRUE)
  same <- !.sw_ss_link(chk$read_path) && !is.na(after$size) &&
    identical(after$size, chk$info$size) && identical(after$mtime, chk$info$mtime) &&
    identical(after$ctime, chk$info$ctime) && identical(after$uid, chk$info$uid) &&
    identical(after$mode, chk$info$mode) && length(rd) == after$size
  if (!same)
    .sw_ss_fail("the ", chk$kind, " session file ", chk$path,
                " is refused: it changed while the driver read it")
  rd
}

# INI of section 4.1: '#' and ';' start a comment line; only '=' separates a
# key and its value. Returns a list of list(name, line, values).
.sw_ss_parse_ini <- function(text, kind, path) {
  fail <- function(n, why)
    .sw_ss_fail("cannot parse the ", kind, " session file ", path, ": line ", n, ": ", why)
  text <- sub("^\uFEFF", "", text)   # a UTF-8 byte order mark
  lines <- strsplit(text, "\r?\n")[[1]]
  sections <- list()
  for (n in seq_along(lines)) {
    raw <- lines[n]
    line <- trimws(raw)
    if (!nzchar(line) || startsWith(line, "#") || startsWith(line, ";")) next
    # (#988) An indented line is a continuation line in other INI readers:
    # refuse it, so that no driver reads the file differently.
    if (grepl("^[ \t]", raw)) fail(n, "not 'key = value' (the line starts with a space)")
    if (grepl("^\\[.+\\]$", line)) {
      name <- substr(line, 2L, nchar(line) - 1L)
      # (#988) A section given twice would hide one of its values.
      if (any(vapply(sections, function(s) identical(s$name, name), TRUE)))
        fail(n, paste0("section [", name, "] is given twice"))
      sections[[length(sections) + 1L]] <- list(name = name, line = n, values = character(0))
      next
    }
    eq <- regexpr("=", line, fixed = TRUE)
    # (#988) No '=' or no key: the line is not a setting.
    if (eq <= 1L) fail(n, "not 'key = value'")
    if (!length(sections)) fail(n, "no [section] header before it")
    key <- tolower(trimws(substr(line, 1L, eq - 1L)))
    s <- length(sections)
    # (#988) The same key twice in one section: one value would win in silence.
    if (key %in% names(sections[[s]][["values"]]))
      fail(n, paste0("key '", key, "' is given twice in section [", sections[[s]][["name"]], "]"))
    sections[[s]][["values"]][key] <- trimws(substring(line, eq + 1L))
  }
  sections
}

.sw_ss_section_matches <- function(section, host, port, database) {
  m <- regmatches(section, regexec("^(.+):([0-9]+)/(.+)$", trimws(section), perl = TRUE))[[1]]
  length(m) == 4L && tolower(m[2]) == tolower(host) &&
    as.numeric(m[3]) == as.numeric(port) && tolower(m[4]) == tolower(database)
}

# list(list(source, values)) of one file for this target: each [default]
# section first, then the one target section. A missing file gives list().
.sw_ss_read_file <- function(path, kind, host, port, database) {
  chk <- .sw_ss_open_checked(path, kind, kind)
  if (is.null(chk)) return(list())
  txt <- rawToChar(.sw_ss_read_checked(chk))
  if (!validUTF8(txt))
    .sw_ss_fail("cannot read the ", kind, " session file ", path, ": it is not valid UTF-8")
  Encoding(txt) <- "UTF-8"
  secs <- .sw_ss_parse_ini(txt, kind, path)
  label <- function(s) paste0(kind, " file ", path, " [", s$name, "]")
  out <- list()
  for (s in secs)
    if (tolower(trimws(s$name)) == "default") out[[length(out) + 1L]] <- list(source = label(s), values = s$values)
  targets <- Filter(function(s) .sw_ss_section_matches(s$name, host, port, database), secs)
  # (#988) 9.5: two headers for one target would make the winner depend on
  # the order of the file.
  if (length(targets) > 1L)
    .sw_ss_fail("the ", kind, " session file ", path, ": sections [", targets[[1]][["name"]],
                "] (line ", targets[[1]][["line"]], ") and [", targets[[2]][["name"]], "] (line ",
                targets[[2]][["line"]], ") both match this connection")
  for (s in targets) out[[length(out) + 1L]] <- list(source = label(s), values = s$values)
  out
}

# ---- resolve and apply ------------------------------------------------------

# The settings of one connection after precedence (section 4). Call it before
# any network I/O. session: NULL, a named list or a named character vector.
# Returns list(statements, query_timeout, query_timeout_source):
#   statements: the active 'set' rows in rule_order, each
#               list(name, sql, value, source);
#   query_timeout: the client-side seconds of query_timeout, or NULL when no
#               source gives it (0 means no limit).
.sw_session_resolve <- function(session, host, port, database) {
  catalog <- .sw_ss_catalog()
  paths <- .sw_ss_default_paths()
  sources <- list()
  for (kind in c("machine", "user")) {
    p <- paths[[kind]]
    if (!is.null(p)) sources <- c(sources, .sw_ss_read_file(p, kind, host, port, database))
  }
  env <- Sys.getenv()
  env <- env[startsWith(names(env), .SWS_ENV_PREFIX) &
             !(names(env) %in% c(.SWS_ENV_CATALOG, .SWS_ENV_MACHINE, .SWS_ENV_USER))]
  ev <- as.list(as.character(env)); names(ev) <- substring(names(env), nchar(.SWS_ENV_PREFIX) + 1L)
  sources[[length(sources) + 1L]] <- list(source = paste0("environment ", .SWS_ENV_PREFIX, "*"),
                                          values = ev)
  if (!is.null(session) && length(session)) {
    nm <- names(session)
    # (#988) A value with no name cannot be matched to a setting.
    if (!(is.list(session) || is.character(session)) || is.null(nm) || any(is.na(nm) | !nzchar(nm)))
      .sw_ss_fail("sw_connect(session = ...) must be a named list or a named character vector")
    sources[[length(sources) + 1L]] <- list(source = .SWS_CONN_SOURCE, values = as.list(session))
  }

  chosen <- list()
  for (src in sources) {
    seen <- character(0)
    for (i in seq_along(src$values)) {
      name <- names(src$values)[i]
      row <- .sw_ss_lookup(catalog, name, src$source)
      key <- .sw_ss_normalise(row[["name"]])
      # (#988) 9.2: one setting twice in one source has no clear winner.
      if (key %in% names(seen))
        .sw_ss_fail("session setting '", row[["name"]], "' is given twice in ", src$source,
                    " (as '", seen[[key]], "' and '", name, "')")
      seen[key] <- name
      chosen[[key]] <- list(row = row, value = src$values[[i]], source = src$source)
    }
  }

  res <- lapply(chosen, function(ch) {
    lit <- .sw_ss_literal(ch$row, ch$value, ch$source)
    list(row = ch$row, value = lit$value, literal = lit$literal, source = ch$source)
  })
  if (length(res)) res <- res[order(vapply(res, function(r) r[["row"]][["rule_order"]], 0), names(res))]
  stmts <- list(); qt <- NULL; qt_source <- NULL
  for (r in res) {
    if (r[["row"]][["apply"]] == "set") {
      tpl <- r[["row"]][["sql_template"]]
      at <- regexpr("{value}", tpl, fixed = TRUE)
      # The literal goes in by position, never through a regex replacement.
      sql <- paste0(substr(tpl, 1L, at - 1L), r[["literal"]], substring(tpl, at + 7L))
      stmts[[length(stmts) + 1L]] <- list(name = r[["row"]][["name"]], sql = sql, value = r[["value"]],
                                          source = r[["source"]])
    } else if (.sw_ss_normalise(r[["row"]][["name"]]) == "query_timeout") {
      qt <- r[["value"]]; qt_source <- r[["source"]]
    }
  }
  list(statements = stmts, query_timeout = qt, query_timeout_source = qt_source)
}

# Run the resolved statements on a connection, after login and after the
# driver's own bootstrap statements (section 6). No round trip when there is
# no statement. A failure closes the connection and raises an error with the
# setting name, the server text and the source.
.sw_session_apply <- function(con, resolved) {
  for (s in resolved$statements) {
    err <- tryCatch({ .sw_run(con, s$sql); NULL }, error = function(e) e)
    if (!is.null(err)) {
      # (#988) Section 6: a failed statement is never skipped; the caller
      # must not get a connection without its settings. The statement has
      # ended (or .sw_shutdown() cancels and drains it), so a close is safe.
      con$broken <- paste0("session setting '", s$name, "' failed")
      tryCatch(.sw_shutdown(con), error = function(e) NULL)
      con$closed <- TRUE
      text <- sub("^ERROR:\\s*", "", conditionMessage(err))
      stop(.sw_error(paste0("session setting '", s$name, "' failed: ", text,
                            " (from ", s$source, ")"), sqlstate = err$sqlstate))
    }
    .sw_ss_debug("session setting ", s$name, " = ", .sw_ss_show(s$value),
                 " applied (from ", s$source, ")")
  }
  invisible(con)
}
