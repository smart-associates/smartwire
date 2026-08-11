#!/bin/bash
# Same LD_LIBRARY_PATH strip as run_krb_e2e.sh (NZ kit shadows system krb5).
# KRB5CCNAME is overridden INSIDE the PHP script (process-local putenv), not
# here, so this wrapper never risks leaking a bogus value into the shared
# shell environment other agents/tests use.
unset LD_LIBRARY_PATH
exec php -d ffi.enable=1 "$(dirname "$0")/kerberos_negative_test.php" "$@"
