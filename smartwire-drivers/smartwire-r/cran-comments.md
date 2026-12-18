## Submission

This is the first submission of smartwire to CRAN (version 0.2.15).

smartwire is a native driver and a 'DBI' backend for 'IBM Netezza'
Performance Server (NPS) appliances. It talks the wire protocol of the
appliance directly, so it needs no 'ODBC' or 'Java' layer.

## Test environments

* Linux: Red Hat Enterprise Linux 9 (x86_64), R 4.6.2, gcc 11.5.
  `R CMD check --as-cran` with the PDF manual.
* macOS: macOS 27.2 (arm64), R 4.6.2, Apple clang 21, SDK MacOSX27.2,
  OpenSSL 3 static from the CRAN macOS recipes in /opt/R/arm64.
  `R CMD check --as-cran --no-manual`.
* mac-builder (R-devel): the upload on 2026-12-18 failed with HTTP 502 four
  times. No result exists yet.
* win-builder: R-release (4.6.2 ucrt) and R-devel (2026-12-17 r91109
  ucrt), uploaded on 2026-12-18.

## R CMD check results

Linux: 0 errors | 0 warnings | 2 notes.
win-builder R-release and R-devel: 0 errors | 0 warnings | 1 note.
macOS arm64: 0 errors | 1 warning | 1 note. The warning exists only because
that Mac has no 'checkbashisms' tool. We ran `checkbashisms` on `configure`
and `cleanup` on Linux, and it reports no problem.

* checking CRAN incoming feasibility ... NOTE
  Maintainer: 'Adam Matusewicz <smartwire-support@smart.associates>'
  New submission
  Possibly misspelled words in DESCRIPTION:
    NPS (9:62)
    TLS (14:31)

  This is a new submission. The two words are correct abbreviations:
  NPS is Netezza Performance Server, the database that the package
  connects to, and TLS is Transport Layer Security.

* The Linux check host also gives a NOTE for the compilation flags
  ('-Werror=format-security', '-Wp,-D_FORTIFY_SOURCE=2',
  '-Wp,-D_GLIBCXX_ASSERTIONS', '-march=x86-64-v2'). These flags come from the
  R build of the operating system on that host, not from the package. The
  package sets no compilation flag of its own.

The shared library holds the static 'OpenSSL' library, as the CRAN policy
asks for Windows and macOS. For this reason the installed size is large.

## Notes for the CRAN team

* Compiled code and system libraries. The package uses 'OpenSSL' for TLS and
  a 'GSS-API' library for 'Kerberos' login. The configure script finds them
  with pkg-config, then with a compile-and-link test. On Windows the package
  links the static 'OpenSSL' of Rtools. On macOS it links the static
  'OpenSSL' of the CRAN toolchain (/opt/R/<arch>) and the GSS framework of
  the system. A library that is not found does not stop the install: the
  package then builds without that feature, and a request for the feature
  stops with a clear error before any network I/O. Rtools has no 'GSS-API'
  library, so the Windows build has no 'Kerberos' login.
* Network use. Every test and example that needs an appliance is skipped
  when the test environment variables are not set. No test and no example
  connects to a remote host on CRAN. One Windows test connects to port 1
  of the loopback address (127.0.0.1) to check the text of a refused
  connection; nothing listens there, and no data leaves the machine. The connection example is in \dontrun{}
  because it needs a reachable NPS appliance and a login; the same Rd file
  has an example that runs offline.
* The package writes no file outside tempdir() during the checks.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
