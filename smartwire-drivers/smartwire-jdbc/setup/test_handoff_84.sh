#!/bin/sh
# Regression test for #84: a root run of setup-kerberos.sh must not follow a
# symlink that an unprivileged user planted in the handoff path, and must not
# trust $HOME.
#
# Needs root and the account "nobody". Writes only under a new mktemp -d
# directory, and uses --root so /etc/krb5.conf is never touched.
# Run: sudo sh smartwire-drivers/smartwire-jdbc/setup/test_handoff_84.sh
set -eu
HERE=$(cd "$(dirname -- "$0")" && pwd)
SCRIPT="$HERE/setup-kerberos.sh"
[ "$(id -u)" = "0" ] || { echo "SKIP-AS-FAIL: needs root" >&2; exit 1; }
U=nobody
W=$(mktemp -d /tmp/sw84.XXXXXX)
chmod 0755 "$W"
trap 'rm -rf "$W"' EXIT
FAIL=0
ok()   { echo "ok   $1"; }
bad()  { echo "FAIL $1"; FAIL=1; }

run() { # $1 = handoff root; extra env via the caller
  env SUDO_USER="$U" SMARTWIRE_HANDOFF_ROOT="$1" HOME="$1" \
    sh "$SCRIPT" --configure --root "$W/sysroot" --realm EXAMPLE.TEST >"$W/out" 2>&1 || true
}

fresh() { # $1 = name; a home owned by the user
  rm -rf "$W/sysroot" "$W/$1"
  mkdir -p "$W/$1"; chown "$U" "$W/$1"
}

# 1. Normal path: the record is written, as the user, by rename.
fresh h1
run "$W/h1"
f="$W/h1/SmartWire-IT-Request/README-WHAT-WAS-CONFIGURED.md"
if [ -f "$f" ] && [ "$(stat -c %U "$f")" = "$U" ] && grep -q EXAMPLE.TEST "$f"; then
  ok "success record written and owned by $U"
else bad "success record missing or wrong owner"; cat "$W/out"; fi
if ls -A "$W/h1/SmartWire-IT-Request" | grep -q '^\.README'; then bad "mktemp file left behind"; else ok "no temp file left"; fi

# 2. Planted directory symlink: root must not write into the link target.
fresh h2
mkdir "$W/victim"; chmod 0755 "$W/victim"
ln -s "$W/victim" "$W/h2/SmartWire-IT-Request"; chown -h "$U" "$W/h2/SmartWire-IT-Request"
run "$W/h2"
if [ -z "$(ls -A "$W/victim")" ]; then ok "directory symlink refused, target empty"; else bad "wrote through directory symlink"; ls -l "$W/victim"; fi
grep -q "refusing" "$W/out" && ok "refusal reported" || bad "no refusal message"
grep -q "^Recorded what was configured" "$W/out" && bad "success claimed after refusal" || ok "no success claim after refusal"

# 3. Planted leaf symlink to a root-owned file: the file must not change.
fresh h3
mkdir "$W/h3/SmartWire-IT-Request"; chown "$U" "$W/h3/SmartWire-IT-Request"
echo ORIGINAL > "$W/rootfile"; chmod 0644 "$W/rootfile"
ln -s "$W/rootfile" "$W/h3/SmartWire-IT-Request/README-WHAT-WAS-CONFIGURED.md"
chown -h "$U" "$W/h3/SmartWire-IT-Request/README-WHAT-WAS-CONFIGURED.md"
run "$W/h3"
[ "$(cat "$W/rootfile")" = "ORIGINAL" ] && ok "leaf symlink refused, root file unchanged" || bad "root file changed through leaf symlink"

# 4. A home not owned by the user is refused.
rm -rf "$W/sysroot" "$W/h4"; mkdir "$W/h4"
run "$W/h4"
[ ! -e "$W/h4/SmartWire-IT-Request" ] && ok "root-owned handoff root refused" || bad "wrote into a home the user does not own"

# 5. $HOME is not trusted: with no override, the home comes from getent.
rm -rf "$W/sysroot" "$W/h5"; mkdir "$W/h5"; chown "$U" "$W/h5"
env -u SMARTWIRE_HANDOFF_ROOT SUDO_USER="$U" HOME="$W/h5" \
  sh "$SCRIPT" --configure --root "$W/sysroot" --realm EXAMPLE.TEST >"$W/out" 2>&1 || true
[ ! -e "$W/h5/SmartWire-IT-Request" ] && ok "\$HOME ignored for a root run" || bad "root run wrote under \$HOME"

[ "$FAIL" = 0 ] && echo "test_handoff_84: PASS" || { echo "test_handoff_84: FAIL"; exit 1; }
