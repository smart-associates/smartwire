# The features of the compiled code. A binary build must not lose TLS in
# silence: R CMD check must fail instead.

test_that("the compiled code is loaded", {
  expect_true(isTRUE(smartwire:::.sw_caps()[["native"]]))
})

test_that("a Windows build has TLS", {
  # Rtools always has a static OpenSSL, so configure.win always finds it.
  # A Windows build without TLS (a binary of CRAN, for example) would refuse
  # every TLS connection. Only an explicit SMARTWIRE_R_WITHOUT_TLS build may
  # skip this check.
  skip_if_not(.Platform$OS.type == "windows", "not Windows")
  skip_if(nzchar(Sys.getenv("SMARTWIRE_R_WITHOUT_TLS")), "SMARTWIRE_R_WITHOUT_TLS is set")
  expect_true(isTRUE(smartwire:::.sw_caps()[["tls"]]))
})
