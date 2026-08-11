#!/bin/sh
# Cross-implementation equivalence check for the DBeaver self-registration
# feature (issue #9 amendment): Java (Cli.java), the shell script's python3
# path, and its perl fallback fragment must all upsert the SAME driver
# attributes given the same starting fixture. This is a real assertion, not
# three separate hand-checked runs -- if any implementation drifts from the
# other two, users get a different result depending on which platform they
# happen to run this on, which is worse than shipping only one.
#
# Run from anywhere:
#   sh setup/tests/compare-implementations.sh
#
# Requires: java, python3, perl (all three must be present to run the full
# comparison; this is a developer/CI check, not something end users run).
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
JDBC_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
JAR="$JDBC_DIR/dist/smartwirejdbc.jar"
SH="$JDBC_DIR/setup/setup-dbeaver.sh"

if [ ! -f "$JAR" ]; then
  echo "error: $JAR not found -- run 'mvn package' first" >&2
  exit 1
fi


# Must live under $HOME: the "current user only" boundary check refuses
# any config path outside the invoking user's home, including for the sh
# implementation under test here, so a /tmp scratch dir would legitimately
# fail rather than proving anything.
WORK="$HOME/.smartwire-dbeaver-compare-test.$$"
rm -rf "$WORK"
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/java/.config" "$WORK/python/.config" "$WORK/perl/.config"

FIXTURE='<?xml version="1.0" encoding="UTF-8"?>
<drivers>
  <provider id="generic">
    <driver id="netezza" name="Netezza" class="org.netezza.Driver" url="jdbc:netezza://{host}:{port}/{database}" port="5480" custom="false">
      <library type="jar" path="/opt/dbeaver/drivers/nzjdbc.jar"/>
    </driver>
  </provider>
</drivers>'

for impl in java python perl; do
  printf '%s\n' "$FIXTURE" > "$WORK/$impl/.config/drivers.xml"
done

# Java implementation.
java -Duser.home="$WORK/java" -jar "$JAR" --install-dbeaver \
  --dbeaver-config "$WORK/java/.config/drivers.xml" >/dev/null

# Shell script, python3 code path (the primary path on any host that has it).
if command -v python3 >/dev/null 2>&1; then
  SMARTWIRE_JAR="$JAR" "$SH" --install-dbeaver \
    --dbeaver-config "$WORK/python/.config/drivers.xml" >/dev/null
else
  echo "note: python3 not present -- skipping the sh(python3) leg of the comparison" >&2
  cp "$WORK/java/.config/drivers.xml" "$WORK/python/.config/drivers.xml"
fi

# Perl fallback: exercised by extracting the embedded PLEOF fragment and
# running it directly with perl, since command -v python3 cannot be hidden
# without also hiding perl on a merged-/usr host (both live in /usr/bin) --
# see the JDBC report/README for why this is the chosen verification method.
PERL_FRAGMENT="$WORK/perl_fragment.pl"
awk '/^run_perl\(\) \{/,0' "$SH" | sed -n '/<<.PLEOF./,/^PLEOF$/p' | sed '1d;$d' > "$PERL_FRAGMENT"
if command -v perl >/dev/null 2>&1; then
  perl "$PERL_FRAGMENT" install "$WORK/perl/.config/drivers.xml" "$JAR" 1 \
    smartwire SmartWire biz.smartassociates.smartwire.jdbc.SmartWireDriver \
    'jdbc:smartwire://{host}:{port}/{database}' 5480 \
    "Smart Associates SmartWire driver for IBM Netezza (NPS) appliances" >/dev/null 2>/dev/null
else
  echo "note: perl not present -- skipping the perl-fallback leg of the comparison" >&2
  cp "$WORK/java/.config/drivers.xml" "$WORK/perl/.config/drivers.xml"
fi

extract_attrs() {
  # Normalize to a sorted "key=value" list so formatting/attribute-order
  # differences between a real DOM writer (Java/python) and the perl
  # fragment's hand-built tag don't cause a false mismatch -- what matters
  # is the SET of attributes and the library path, not whitespace.
  python3 - "$1" <<'PY'
import sys, re
xml = open(sys.argv[1]).read()
m = re.search(r'<driver\s+([^>]*id="smartwire"[^>]*?)/?>(.*?)</driver>|<driver\s+([^>]*id="smartwire"[^>]*?)/>', xml, re.S)
attrs_text = m.group(1) or m.group(3)
attrs = dict(re.findall(r'(\w+)="([^"]*)"', attrs_text))
lib = re.search(r'<library[^>]*path="([^"]*)"', xml[xml.index('id="smartwire"'):])
attrs["__library_path__"] = lib.group(1) if lib else None
for k in sorted(attrs):
    print(f"{k}={attrs[k]}")
PY
}

JAVA_OUT=$(extract_attrs "$WORK/java/.config/drivers.xml")
PY_OUT=$(extract_attrs "$WORK/python/.config/drivers.xml")
PERL_OUT=$(extract_attrs "$WORK/perl/.config/drivers.xml")

# Library path legitimately differs per invocation location -- compare
# everything except that one line.
JAVA_CMP=$(printf '%s\n' "$JAVA_OUT" | grep -v '^__library_path__=')
PY_CMP=$(printf '%s\n' "$PY_OUT" | grep -v '^__library_path__=')
PERL_CMP=$(printf '%s\n' "$PERL_OUT" | grep -v '^__library_path__=')

echo "=== Java ==="; printf '%s\n' "$JAVA_OUT"
echo "=== sh (python3) ==="; printf '%s\n' "$PY_OUT"
echo "=== perl fragment ==="; printf '%s\n' "$PERL_OUT"

if [ "$JAVA_CMP" = "$PY_CMP" ] && [ "$PY_CMP" = "$PERL_CMP" ]; then
  echo "[OK] all three implementations produced equivalent driver attributes"
else
  echo "[FAIL] implementations diverge" >&2
  exit 1
fi

for impl in java python perl; do
  if ! grep -q 'id="netezza"' "$WORK/$impl/.config/drivers.xml"; then
    echo "[FAIL] $impl lost the bundled netezza entry" >&2
    exit 1
  fi
done
echo "[OK] bundled netezza entry survived in all three implementations"

# --- BOM regression -----------------------------------------------------------
# DBeaver parses drivers.xml with SAX. A byte-order mark before the <?xml
# declaration fails with "Content is not allowed in prolog", and DBeaver then
# DISCARDS THE ENTIRE FILE and silently falls back to its built-in drivers. That
# does not merely hide the driver we add -- it also drops any override the user
# already had, which resurfaces later as a baffling "Class not found" error.
# This happened for real on a Windows host: PowerShell's
# [System.Text.Encoding]::UTF8 emits a BOM, where UTF8Encoding($false) does not.
bom_rc=0
for impl in java python perl; do
  first3=$(head -c 3 "$WORK/$impl/.config/drivers.xml" | od -An -tx1 | tr -d ' \n')
  if [ "$first3" = "efbbbf" ]; then
    echo "[FAIL] $impl wrote a UTF-8 BOM - DBeaver would refuse to parse it" >&2
    bom_rc=1
  else
    echo "[OK] $impl output is BOM-free"
  fi
done
[ "$bom_rc" -eq 0 ] || exit 1

# --- post-write validation gate (Deliverable B) --------------------------------
# Each implementation must, before ever replacing the live file: reject a BOM
# (checked above), require a real re-parse to succeed, and confirm the
# smartwire entry is actually present/absent as expected in the RE-PARSED
# document. The install runs above already exercised this gate implicitly
# (a failure would have made the script exit non-zero); this section proves
# the file each produced actually parses as real XML AND contains our entry
# readably -- not merely that some bytes landed on disk.
parse_rc=0
for impl in java python perl; do
  f="$WORK/$impl/.config/drivers.xml"
  if ! python3 -c "import sys, xml.dom.minidom as m; m.parse(sys.argv[1])" "$f" 2>/dev/null; then
    echo "[FAIL] $impl output does not parse as XML" >&2
    parse_rc=1
    continue
  fi
  if ! python3 -c "
import sys, xml.dom.minidom as m
doc = m.parse(sys.argv[1])
found = any(e.getAttribute('id') == 'smartwire' for e in doc.getElementsByTagName('driver'))
sys.exit(0 if found else 1)
" "$f" 2>/dev/null; then
    echo "[FAIL] $impl output parses but the smartwire entry is not readable in it" >&2
    parse_rc=1
    continue
  fi
  echo "[OK] $impl output parses and the smartwire entry is present and readable"
done
[ "$parse_rc" -eq 0 ] || exit 1
