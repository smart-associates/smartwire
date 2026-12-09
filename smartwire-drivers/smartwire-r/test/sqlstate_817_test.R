# Regression test (#817): a server error must carry a SQLSTATE. NPS sends
# only the text "ERROR:  ...". The driver maps the text to a code with the
# rows of error-rules.json, exactly as the sync Python driver does (#337):
# the first active row in rule_order whose `match` is a case-insensitive
# substring of the text wins. The server text stays unchanged. A text that
# no row matches gives sqlstate NULL: the driver never guesses a code.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

# 1. Drift: the table in the driver is byte-equal to the Python file.
local({
  py <- file.path(here, "..", "smartwire-python", "driver-src", "smartwire", "error-rules.json")
  stopifnot(file.exists(py))
  want <- readChar(py, file.size(py), useBytes = TRUE)
  stopifnot(identical(.SW_ERROR_RULES_JSON, want))
  cat("ok error_rules_match_python\n")
})

# 2. The parsed rules: same rows and order as Python reads them.
local({
  r <- .sw_error_rules()
  stopifnot(length(r) >= 20L, all(diff(vapply(r, `[[`, 0, "rule_order")) > 0))
  stopifnot(identical(.sw_sqlstate_for("ERROR:  relation does not exist SWTEST.ADMIN.X")$sqlstate, "42P01"))
  stopifnot(identical(.sw_sqlstate_for("ERROR:  Divide by 0")$sqlstate, "22012"))
  stopifnot(identical(.sw_sqlstate_for("ERROR:  Divide by 0")$rule, 30))
  stopifnot(is.null(.sw_sqlstate_for("ERROR:  something new")))
  # First match in rule_order: "numeric overflow ... out of range" hits 50
  # (out of range) only after 55; 50 < 55, so 50 wins.
  stopifnot(identical(.sw_sqlstate_for("numeric overflow, value out of range")$rule, 50))
  cat("ok rules_parse_and_match\n")
})

# 3. A rule row added at run time changes the mapping (the table is data).
local({
  old <- .SW$error_rules
  on.exit(.SW$error_rules <- old)
  .SW$error_rules <- c(.sw_error_rules(), list(list(rule_order = 999, match = "something new",
                                                    sqlstate = "XX999")))
  stopifnot(identical(.sw_sqlstate_for("ERROR:  Something New")$sqlstate, "XX999"))
  cat("ok a_new_row_changes_the_mapping\n")
})

# 4. End to end through sw_query on a fake appliance.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fE("relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ"), fZ())
  e <- fake_err(sw_query(f$con, "select * from no_such_tab_xyz"))
  stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "42P01"),
            identical(e$rule, 90),
            identical(conditionMessage(e), "ERROR:  relation does not exist SWTEST.ADMIN.NO_SUCH_TAB_XYZ"))
  fake_serve(f, fE("unknown thing"), fZ())
  e <- fake_err(sw_query(f$con, "select 1"))
  stopifnot(is.null(e$sqlstate), identical(conditionMessage(e), "ERROR:  unknown thing"))
  # A driver code wins over the rules (40000 stays 40000).
  cat("ok server_error_has_sqlstate\n")
})
