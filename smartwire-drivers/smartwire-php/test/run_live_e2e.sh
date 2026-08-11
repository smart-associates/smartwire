#!/bin/bash
# Same LD_LIBRARY_PATH strip as run_krb_e2e.sh — harmless for the password
# path too (it doesn't touch krb5), keeps both wrappers consistent.
unset LD_LIBRARY_PATH
exec php -d ffi.enable=1 "$(dirname "$0")/live_e2e.php" "$@"
