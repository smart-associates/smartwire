#!/bin/bash
# Wrapper: the NZ kit's LD_LIBRARY_PATH shadows the system krb5 libs, which
# breaks anything linking krb5 (undefined symbol krb5int_labeled_open) —
# strip it before running PHP so FFI loads the real system libgssapi_krb5.
unset LD_LIBRARY_PATH
export KRB5CCNAME="${KRB5CCNAME:-FILE:/tmp/smartwire_e2e_cc}"
exec php -d ffi.enable=1 "$(dirname "$0")/kerberos_e2e.php" "$@"
