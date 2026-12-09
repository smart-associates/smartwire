# Regression test (#677): a non-integer double renders as
# CAST('<shortest text>' AS DOUBLE PRECISION), as JDBC does (#268/#358).
# NPS reads a bare number as NUMERIC first; a 17-digit double with a large or
# small exponent failed with "make_const: numeric value out of range".
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))

failures <- 0
check <- function(ok, what) if (!isTRUE(ok)) { cat("FAILED", what, "\n"); failures <<- failures + 1 }

for (v in c(.Machine$double.xmax, .Machine$double.xmin, 1.2345678901234567e+38, -2.5, 0.1, 1e300, 1e15)) {
  got <- .sw_literal(v)
  m <- regmatches(got, regexec("^ CAST\\('([^']+)' AS DOUBLE PRECISION\\)$", got))[[1]]
  check(length(m) == 2, paste0("literal(", format(v, digits = 17), ") = [", got, "], want a double cast"))
  if (length(m) == 2) check(identical(as.numeric(m[2]), v), paste0("text ", m[2], " reads back as ", format(v, digits = 17)))
}
# a whole number below 1e15 and an integer stay bare (LIMIT ?, WHERE id = ?)
check(.sw_literal(5) == " 5", "whole double 5 stays bare")
check(.sw_literal(-7) == " -7", "whole double -7 stays bare")
check(.sw_literal(5L) == " 5", "integer stays bare")
if (failures > 0) quit(status = 1)
cat("ok float_bind_677\n")
