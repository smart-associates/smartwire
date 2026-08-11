#!/bin/sh
# Proves setup-dbeaver.sh's DBeaver-running detection degrades to a WORKING
# `ps` fallback when `pgrep` is unavailable, rather than silently assuming
# "not running" (that assumption is exactly how an edit gets silently
# discarded on DBeaver's next exit). A fallback nobody exercises is not a
# fallback -- this project already shipped one BOM bug for that reason.
#
# Strategy: put a fake `pgrep` on PATH ahead of the real one that always
# fails with "command not found" semantics (exit 127, like a genuinely
# absent binary), forcing setup-dbeaver.sh's `command -v pgrep` check to
# report absent. Then run a real, long-lived background process whose argv
# contains "dbeaver" (a case-insensitive substring match, matching how a
# Flatpak/Snap/tarball DBeaver launch would show up in `ps`), and confirm
# the script's `ps -ef` fallback path still detects it and refuses to
# proceed with --install-dbeaver.
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
JDBC_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
SH="$JDBC_DIR/setup/setup-dbeaver.sh"

WORK="$HOME/.smartwire-dbeaver-fallback-test.$$"
rm -rf "$WORK"
mkdir -p "$WORK/fakebin" "$WORK/.config"
trap 'kill "$FAKE_PID" 2>/dev/null || true; rm -rf "$WORK"' EXIT

# Fake pgrep: mimics "not installed" -- some shells' `command -v` would still
# find a stub, so make it behave exactly like a missing binary would (this
# file itself is never executed; being unresolvable is the point). We instead
# rely on placing NOTHING named pgrep on PATH and removing the real one's
# directory reach via a minimal PATH -- more reliable than trying to shadow
# a real pgrep with a broken stub, since `command -v` on some systems still
# resolves a same-named file even if it errors when run.
# So: build a minimal PATH containing only what the script truly needs
# (ps, awk, grep, sh builtins, date, cp, ...) and excluding any directory
# that provides pgrep.
REAL_PGREP=$(command -v pgrep 2>/dev/null || true)
MINIMAL_PATH="/usr/bin:/bin"
if [ -n "$REAL_PGREP" ]; then
  PGREP_DIR=$(dirname -- "$REAL_PGREP")
  # Strip the pgrep-providing directory out of the minimal PATH so `command
  # -v pgrep` genuinely fails inside the script, proving the fallback (not
  # pgrep) is what does the detecting.
  MINIMAL_PATH=$(printf '%s' "$MINIMAL_PATH" | tr ':' '\n' | grep -vx "$PGREP_DIR" | tr '\n' ':')
  MINIMAL_PATH="${MINIMAL_PATH%:}"
fi

# A long-lived "DBeaver-like" process: sleep, with argv0 renamed via exec -a
# where supported. Not every /bin/sh has `exec -a`; fall back to a
# wrapper script literally named *dbeaver* so its argv/comm still matches
# the case-insensitive "dbeaver" substring the detection greps for.
cat > "$WORK/fakebin/fake-dbeaver-launcher" <<'EOF'
#!/bin/sh
# Deliberately NOT `exec`d into sleep: exec replaces the process's argv,
# which would erase the "dbeaver" substring from `ps -ef` output and make
# this test pass for the wrong reason. Running sleep as a plain foreground
# command keeps the interpreter process (whose argv/comm is this script's
# own dbeaver-containing path) alive and visible in `ps` instead.
sleep 300
EOF
chmod +x "$WORK/fakebin/fake-dbeaver-launcher"
# setsid gives the fake process its OWN process group -- a genuine, separately
# launched DBeaver never shares this test script's pgid, so without setsid a
# non-interactive shell's background job (which does NOT get a new pgid the
# way an interactive shell's job control would) would be wrongly excluded by
# the self-pgid guard, silently passing the test for the wrong reason.
if command -v setsid >/dev/null 2>&1; then
  setsid "$WORK/fakebin/fake-dbeaver-launcher" &
else
  "$WORK/fakebin/fake-dbeaver-launcher" &
fi
FAKE_PID=$!
# Give the OS a moment to register the process's argv before we grep for it.
sleep 1

FIXTURE='<?xml version="1.0" encoding="UTF-8"?>
<drivers>
  <provider id="generic"></provider>
</drivers>'
printf '%s\n' "$FIXTURE" > "$WORK/.config/drivers.xml"

set +e
: > "$WORK/fake.jar"
PATH="$MINIMAL_PATH" HOME="$WORK" SMARTWIRE_JAR="$WORK/fake.jar" \
  sh "$SH" --install-dbeaver --dbeaver-config "$WORK/.config/drivers.xml" \
  >"$WORK/out.log" 2>&1
RC=$?
set -e

kill "$FAKE_PID" 2>/dev/null || true

if [ "$RC" -eq 0 ]; then
  echo "FAIL: expected setup-dbeaver.sh to refuse (DBeaver process present) but it exited 0" >&2
  cat "$WORK/out.log" >&2
  exit 1
fi

if ! grep -qi "DBeaver appears to be running" "$WORK/out.log"; then
  echo "FAIL: expected the DBeaver-running refusal message; got:" >&2
  cat "$WORK/out.log" >&2
  exit 1
fi

echo "PASS: ps-fallback detection (no pgrep on PATH) correctly found the running DBeaver-like process and refused."
