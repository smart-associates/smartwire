# The fake appliance helpers live in tests/testthat/helper-fake_nps.R (#988),
# one copy for these scripts and for the testthat tests of the package. The
# scripts run from the driver folder or from test/.
local({
  f <- "tests/testthat/helper-fake_nps.R"
  for (d in c(".", ".."))
    if (file.exists(file.path(d, f))) return(sys.source(file.path(d, f), envir = globalenv()))
  stop("tests/testthat/helper-fake_nps.R not found from ", getwd())
})
