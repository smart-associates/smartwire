#!/bin/sh
# smartwire-jdbc: DBeaver self-registration for macOS and Linux, WITHOUT
# requiring Java on the PATH at all.
#
# WHY this script exists alongside `java -jar smartwirejdbc.jar
# --install-dbeaver`: a real DBeaver install on macOS was found to have NO
# usable system Java at all -- `/usr/bin/java` is only Apple's stub, which
# just prints "Unable to locate a Java Runtime." DBeaver itself works
# because it bundles its own private JRE, but that JRE is not on anyone's
# PATH. A user in that situation needs a way to register the driver that
# does not depend on a JVM the machine may not have.
#
# This script implements the SAME upsert this driver's `Cli.java` does --
# same driver id/attributes, same per-OS config discovery, same guards
# (current-user-only, refuse while DBeaver is running, backup before
# writing, idempotent, re-parse after writing). Keep all three
# implementations (this script, the Windows .ps1, and Cli.java) in
# lock-step: if they drift, users get a different result depending on
# which platform they happen to be on, which is worse than shipping only
# one.
#
# Usage:
#   setup-dbeaver.sh --install-dbeaver [--dbeaver-config <path>]
#   setup-dbeaver.sh --uninstall-dbeaver [--dbeaver-config <path>]
#   setup-dbeaver.sh --help
#
# Scope: configures DBeaver for the CURRENT operating-system user ONLY.
# Never writes to another user's profile, never touches anything
# machine-wide, and never needs sudo/root. Paths are resolved from this
# user's own $HOME -- never a hardcoded or globbed /Users/* or /home/*.

set -eu

DRIVER_ID="smartwire"
DRIVER_NAME="SmartWire"
DRIVER_CLASS="biz.smartassociates.smartwire.jdbc.SmartWireDriver"
DRIVER_URL="jdbc:smartwire://{host}:{port}/{database}"
DRIVER_PORT="5480"
DRIVER_DESCRIPTION="Smart Associates SmartWire driver for IBM Netezza (NPS) appliances"

usage() {
  cat <<'EOF'
Usage:
  setup-dbeaver.sh --install-dbeaver [--dbeaver-config <path>]
  setup-dbeaver.sh --uninstall-dbeaver [--dbeaver-config <path>]
  setup-dbeaver.sh --help

Configures DBeaver for the CURRENT user ONLY -- never another user's
profile, never anything machine-wide, no admin/root required. Paths are
resolved from this user's own $HOME.

DBeaver MUST be closed before running either command: DBeaver rewrites
its drivers.xml from its in-memory registry on exit, silently discarding
any change made while it was still open.

After installing, leave the connection's password field EMPTY to
authenticate with your Kerberos ticket (run kinit first); fill in a
password for local-user authentication instead.

--dbeaver-config <path> overrides auto-discovery (mainly for testing);
the path must still resolve inside this user's own $HOME.

No system Java required: the XML editing is done by python3 if present,
falling back to perl. If neither is available, use the Java path instead:
  java -jar smartwirejdbc.jar --install-dbeaver
(on a Mac with no system Java, DBeaver's own bundled JRE works too:
  /Applications/DBeaver.app/Contents/Eclipse/jre/Contents/Home/bin/java)
EOF
}

err() { printf 'error: %s\n' "$1" >&2; }

ACTION=""
CONFIG_OVERRIDE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --install-dbeaver) ACTION="install" ;;
    --uninstall-dbeaver) ACTION="uninstall" ;;
    --dbeaver-config)
      shift
      [ $# -gt 0 ] || { err "--dbeaver-config requires a path argument"; exit 1; }
      CONFIG_OVERRIDE="$1"
      ;;
    --help|-h) usage; exit 0 ;;
    *) err "unrecognised argument: $1"; usage >&2; exit 1 ;;
  esac
  shift
done

if [ -z "$ACTION" ]; then
  usage >&2
  exit 1
fi

# ---- locate the jar (for the <library path="..."> entry) ------------------
# The driver jar is what DBeaver actually loads; this script only edits XML.
# We look next to this script (typical layout: setup/setup-dbeaver.sh with
# ../dist/smartwirejdbc.jar), and allow an explicit override via the
# SMARTWIRE_JAR environment variable for non-standard layouts.
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
JAR_PATH="${SMARTWIRE_JAR:-}"
if [ -z "$JAR_PATH" ]; then
  for candidate in "$SCRIPT_DIR/../dist/smartwirejdbc.jar" "$SCRIPT_DIR/smartwirejdbc.jar"; do
    if [ -f "$candidate" ]; then
      JAR_PATH=$candidate
      break
    fi
  done
fi
if [ -n "$JAR_PATH" ] && [ -f "$JAR_PATH" ]; then
  JAR_DIR=$(CDPATH= cd -- "$(dirname -- "$JAR_PATH")" && pwd)
  JAR_PATH="$JAR_DIR/$(basename -- "$JAR_PATH")"
fi
if [ "$ACTION" = "install" ] && { [ -z "$JAR_PATH" ] || [ ! -f "$JAR_PATH" ]; }; then
  err "could not find smartwirejdbc.jar near this script (checked ../dist and this directory)."
  err "set SMARTWIRE_JAR=/path/to/smartwirejdbc.jar and retry."
  exit 1
fi

# ---- refuse if DBeaver is running -------------------------------------------
# Same rationale as Cli.java's DbeaverProcessCheck: an edit made while
# DBeaver is open is silently discarded when DBeaver next exits. We must
# also exclude OUR OWN process tree from the match, because our own
# arguments (--install-dbeaver, --dbeaver-config) contain the substring
# "dbeaver" -- a real bug caught while testing the Java implementation of
# this exact check (the parent shell's command line matched itself).
is_ancestor_pid() {
  target=$1
  pid=$$
  while :; do
    if [ "$pid" = "$target" ]; then return 0; fi
    if [ "$pid" = "1" ] || [ -z "$pid" ]; then return 1; fi
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
  done
}

# Our own process GROUP id. Live testing found the ancestor-walk above is
# NOT enough on its own: the `pgrep ... | while read` pipeline used to
# build the candidate list spawns its OWN subshell, whose command line
# also contains "dbeaver" (inherited from this script's own path/args) --
# that subshell is a CHILD of us, not an ancestor, so is_ancestor_pid alone
# misses it. Every process this script spawns to perform its own check
# shares our process group, so filtering on shared pgid catches exactly
# the self-caused matches ancestor-walking cannot, while a genuine
# external DBeaver process (a wholly separate process tree) never shares it.
self_pgid=$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')

# Detection must degrade to a WORKING alternative, never to "assume not
# running": a minimal container or stripped enterprise image may lack
# `pgrep` (procps not installed) entirely, and silently treating that as
# "DBeaver isn't running" is exactly the failure mode that loses the write.
# Fall back through `ps -ef` (POSIX/System V form) then `ps ax` (BSD form,
# e.g. some minimal images ship only this) before giving up and refusing
# outright rather than guessing.
list_candidate_pids() {
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -if dbeaver 2>/dev/null || true
    return 0
  fi
  if ps -ef >/dev/null 2>&1; then
    ps -ef 2>/dev/null | grep -i dbeaver | grep -v grep | awk '{print $2}'
    return 0
  fi
  if ps ax >/dev/null 2>&1; then
    ps ax 2>/dev/null | grep -i dbeaver | grep -v grep | awk '{print $1}'
    return 0
  fi
  return 1
}

dbeaver_running() {
  candidates=$(list_candidate_pids) || {
    err "cannot enumerate running processes (no pgrep, and neither 'ps -ef' nor 'ps ax' worked)."
    err "Refusing to proceed: cannot verify DBeaver isn't running, and editing"
    err "drivers.xml while it is open would silently discard the change on exit."
    exit 1
  }
  for p in $candidates; do
    # pgrep can return a PID for a process that has ALREADY exited by the
    # time we inspect it (e.g. a short-lived helper forked by pgrep/ps
    # itself, whose own argv briefly contained our search pattern) --
    # verified live: such a PID has no readable pgid at all. A process
    # that no longer exists is obviously not a running DBeaver, so skip it
    # rather than treating "we could not verify" as a false "yes, running".
    if ! ps -p "$p" >/dev/null 2>&1; then continue; fi
    if is_ancestor_pid "$p"; then continue; fi
    pgid=$(ps -o pgid= -p "$p" 2>/dev/null | tr -d ' ')
    if [ -n "$self_pgid" ] && [ "$pgid" = "$self_pgid" ]; then continue; fi
    return 0   # a genuine, non-self, non-ancestor DBeaver process was found
  done
  return 1
}

if dbeaver_running; then
  err "DBeaver appears to be running."
  err "DBeaver rewrites drivers.xml from its in-memory registry on exit, which"
  err "would silently discard this change. Close DBeaver completely, then retry."
  exit 1
fi

# ---- resolve the drivers.xml candidate (current user's home only) ---------
HOME_DIR=$HOME
UNAME_S=$(uname -s)
case "$UNAME_S" in
  Darwin)
    CANDIDATE="$HOME_DIR/Library/DBeaverData/workspace6/.metadata/.config/drivers.xml"
    ;;
  *)
    # Linux and anything else POSIX-ish share the XDG-style layout.
    CANDIDATE="$HOME_DIR/.local/share/DBeaverData/workspace6/.metadata/.config/drivers.xml"
    ;;
esac

if [ -n "$CONFIG_OVERRIDE" ]; then
  CONFIG="$CONFIG_OVERRIDE"
else
  CONFIG="$CANDIDATE"
fi

# Boundary enforcement: the resolved path must stay inside $HOME, even for
# an explicit --dbeaver-config override -- this is the concrete "current
# user only" guarantee, matching Cli.java's isWithinHome check.
case "$CONFIG" in
  "$HOME_DIR"/*|"$HOME_DIR") : ;;
  *)
    err "resolved config path is outside your home directory:"
    err "  $CONFIG"
    err "This tool only configures DBeaver for the current user ($HOME_DIR) and refuses to write anywhere else."
    exit 1
    ;;
esac

# workspace6 root = drivers.xml's great-grandparent (drivers.xml -> .config
# -> .metadata -> workspace6). A freshly-installed, never-customized
# DBeaver has this directory populated but no .metadata/.config subtree at
# all (verified live on macOS) -- distinguish that from "no DBeaver here"
# rather than refusing outright in both cases.
CONFIG_DIR=$(dirname -- "$CONFIG")
METADATA_DIR=$(dirname -- "$CONFIG_DIR")
WORKSPACE_DIR=$(dirname -- "$METADATA_DIR")

CONFIG_EXISTS=0
[ -f "$CONFIG" ] && CONFIG_EXISTS=1

WORKSPACE_EXISTS=0
[ -d "$WORKSPACE_DIR" ] && WORKSPACE_EXISTS=1

if [ "$CONFIG_EXISTS" = "0" ] && [ "$WORKSPACE_EXISTS" = "0" ]; then
  err "no DBeaver workspace found. Checked:"
  err "  - $CONFIG"
  err "Start DBeaver at least once (so it creates its workspace), or pass --dbeaver-config <path> explicitly."
  exit 1
fi

if [ "$ACTION" = "uninstall" ] && [ "$CONFIG_EXISTS" = "0" ]; then
  echo "No drivers.xml exists yet under this DBeaver workspace -- nothing to remove."
  exit 0
fi

echo "Using DBeaver config: $CONFIG$([ "$CONFIG_EXISTS" = "0" ] && echo ' (will be created)')"

# ---- back up before writing -------------------------------------------------
if [ "$CONFIG_EXISTS" = "1" ]; then
  STAMP=$(date +%Y%m%d-%H%M%S)
  BACKUP="$CONFIG.$STAMP.bak"
  # Two runs within the same second must not silently overwrite each
  # other's backup (matches the same fix in Cli.java, hit live while
  # building this feature's own proof transcript).
  SUFFIX=1
  while [ -e "$BACKUP" ]; do
    BACKUP="$CONFIG.$STAMP-$SUFFIX.bak"
    SUFFIX=$((SUFFIX + 1))
  done
  cp -p "$CONFIG" "$BACKUP"
  echo "Backed up existing config to: $BACKUP"
fi

# ---- do the actual XML upsert/remove ---------------------------------------
# Prefer python3 (present on the macOS host this was verified against,
# 3.9.6) for real DOM parsing; fall back to perl (5.34 there) with a
# conservative regex-based editor if python3 is unavailable. Both must stay
# behaviourally equivalent to DriversXmlEditor.java -- see the shared test
# that compares all three outputs.
run_python() {
  python3 - "$ACTION" "$CONFIG" "$JAR_PATH" "$WORKSPACE_EXISTS" \
    "$DRIVER_ID" "$DRIVER_NAME" "$DRIVER_CLASS" "$DRIVER_URL" "$DRIVER_PORT" "$DRIVER_DESCRIPTION" <<'PYEOF'
import sys, os
from xml.dom import minidom
from xml.parsers.expat import ExpatError

action, config, jar_path, workspace_exists, did, dname, dclass, durl, dport, ddesc = sys.argv[1:11]
workspace_exists = (workspace_exists == "1")

def load_or_create(path):
    if os.path.exists(path):
        # Stdlib XML parsers expand DOCTYPE/ENTITY declarations by default,
        # which is an XXE risk (external entity / billion-laughs). No
        # third-party defusedxml dependency is assumed present on the
        # target host (this fallback exists precisely for machines with
        # nothing but stdlib python3/perl), so guard by refusing any
        # DOCTYPE/ENTITY declaration outright before parsing -- a real
        # drivers.xml never has one, matching the disallow-doctype-decl /
        # external-entity guards in the Java implementation.
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            raw = f.read()
        if "<!DOCTYPE" in raw or "<!ENTITY" in raw:
            sys.stderr.write("error: %s contains a DOCTYPE/ENTITY declaration -- refusing to parse (XXE guard)\n" % path)
            sys.exit(1)
        try:
            return minidom.parseString(raw)
        except ExpatError as e:
            sys.stderr.write("error: %s is not well-formed XML: %s\n" % (path, e))
            sys.exit(1)
    doc = minidom.Document()
    root = doc.createElement("drivers")
    doc.appendChild(root)
    provider = doc.createElement("provider")
    provider.setAttribute("id", "generic")
    root.appendChild(provider)
    return doc

def find_driver(doc, driver_id):
    for el in doc.getElementsByTagName("driver"):
        if el.getAttribute("id") == driver_id:
            return el
    return None

def find_container(doc):
    bundled = find_driver(doc, "netezza")
    if bundled is not None:
        return bundled.parentNode
    for p in doc.getElementsByTagName("provider"):
        if p.getAttribute("id") == "generic":
            return p
    return doc.documentElement

doc = load_or_create(config)

if action == "install":
    existing = find_driver(doc, did)
    driver = existing if existing is not None else doc.createElement("driver")
    driver.setAttribute("id", did)
    driver.setAttribute("name", dname)
    driver.setAttribute("class", dclass)
    driver.setAttribute("url", durl)
    driver.setAttribute("port", dport)
    driver.setAttribute("categories", "sql,analytic")
    driver.setAttribute("embedded", "false")
    driver.setAttribute("custom", "true")
    driver.setAttribute("allowsEmptyPassword", "true")
    driver.setAttribute("description", ddesc)
    for lib in list(driver.getElementsByTagName("library")):
        driver.removeChild(lib)
    library = doc.createElement("library")
    library.setAttribute("type", "jar")
    library.setAttribute("path", jar_path)
    driver.appendChild(library)
    created = existing is None
    if created:
        find_container(doc).appendChild(driver)
    print("Added" if created else "Updated", "the '%s' driver entry in: %s" % (did, config))
else:
    existing = find_driver(doc, did)
    if existing is None:
        print("No '%s' driver entry was present -- nothing to remove." % did)
        sys.exit(0)
    existing.parentNode.removeChild(existing)
    print("Removed the '%s' driver entry from: %s" % (did, config))

os.makedirs(os.path.dirname(config), exist_ok=True)
tmp = config + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(doc.toprettyxml(indent="  "))

# ---- verification gate: check the candidate the way DBeaver will read it --
# Three checks against the file we just wrote, BEFORE it ever replaces the
# live config. A write call returning without error is not proof the result
# is usable -- each of these failure modes has been observed for real (see
# the BOM comment below, and the Java DriversXmlEditor sibling this mirrors).

# (1) BOM check: DBeaver parses drivers.xml with SAX, and a UTF-8 BOM ahead
# of the <?xml declaration makes it fail with "Content is not allowed in
# prolog" -- DBeaver then discards the ENTIRE file and silently falls back
# to its built-in drivers, dropping any pre-existing override too. Python's
# own "w", encoding="utf-8" never emits one, but check the actual bytes
# rather than trust that -- this is the check that would have caught the
# PowerShell sibling's real bug ([System.Text.Encoding]::UTF8 does emit one).
with open(tmp, "rb") as f:
    head = f.read(3)
if head == b"\xef\xbb\xbf":
    os.remove(tmp)
    sys.stderr.write("error: internal XML write produced a UTF-8 BOM -- DBeaver would discard the whole file\n")
    sys.exit(1)

# (2) Re-parse before replacing the real file -- a malformed drivers.xml can
# stop DBeaver from loading ANY driver, so never leave a broken file in place.
try:
    reparsed = minidom.parse(tmp)
except ExpatError as e:
    os.remove(tmp)
    sys.stderr.write("error: internal XML write produced malformed output: %s\n" % e)
    sys.exit(1)

# (3) Confirm OUR entry is actually present/absent as expected in the
# RE-PARSED document -- not the in-memory `doc` we just serialized, which
# only proves the DOM API worked, not that the bytes on disk are what
# DBeaver will actually load.
expect_present = (action == "install")
actually_present = find_driver(reparsed, did) is not None
if actually_present != expect_present:
    os.remove(tmp)
    sys.stderr.write(
        "error: internal XML write did not produce the expected '%s' entry state "
        "(expected present=%s, found present=%s) -- refusing to replace the live file\n"
        % (did, expect_present, actually_present))
    sys.exit(1)

os.replace(tmp, config)
PYEOF
}

run_perl() {
  # Conservative fallback for hosts without python3. Uses simple, well-
  # anchored regex surgery rather than a real XML parser (no XML::LibXML
  # dependency is assumed present) -- adequate for drivers.xml's flat
  # <driver .../> shape, but prefer the python3 path when available.
  perl -- "$ACTION" "$CONFIG" "$JAR_PATH" "$WORKSPACE_EXISTS" \
    "$DRIVER_ID" "$DRIVER_NAME" "$DRIVER_CLASS" "$DRIVER_URL" "$DRIVER_PORT" "$DRIVER_DESCRIPTION" <<'PLEOF'
use strict;
use warnings;

my ($action, $config, $jar_path, $workspace_exists, $did, $dname, $dclass, $durl, $dport, $ddesc) = @ARGV;

my $xml;
if (-f $config) {
    open(my $fh, '<', $config) or die "error: cannot read $config: $!\n";
    local $/;
    $xml = <$fh>;
    close $fh;
} else {
    $xml = "<drivers>\n  <provider id=\"generic\">\n  </provider>\n</drivers>\n";
}

# XXE guard (this fallback has no real XML parser to lean on): a real
# drivers.xml never declares a DOCTYPE/ENTITY, so refuse outright rather
# than doing anything with one.
if ($xml =~ /<!DOCTYPE/ || $xml =~ /<!ENTITY/) {
    die "error: $config contains a DOCTYPE/ENTITY declaration -- refusing to parse (XXE guard)\n";
}

my $entry = sprintf(
    "<driver id=\"%s\" name=\"%s\" class=\"%s\" url=\"%s\" port=\"%s\" categories=\"sql,analytic\" embedded=\"false\" custom=\"true\" allowsEmptyPassword=\"true\" description=\"%s\"><library type=\"jar\" path=\"%s\"/></driver>",
    $did, $dname, $dclass, $durl, $dport, $ddesc, $jar_path
);

# Remove any existing entry for our driver id first (covers both a
# self-closing form and an explicit open/close block), so re-running is
# idempotent instead of appending a duplicate.
$xml =~ s{<driver\s+id="\Q$did\E"[^>]*?/>}{}s;
$xml =~ s{<driver\s+id="\Q$did\E"[^>]*?>.*?</driver>}{}s;

if ($action eq "install") {
    if ($xml =~ m{(</provider>)}) {
        $xml =~ s{(</provider>)}{  $entry\n$1};
    } elsif ($xml =~ m{(</drivers>)}) {
        $xml =~ s{(</drivers>)}{  $entry\n$1};
    } else {
        die "error: could not find a <provider> or <drivers> close tag to insert into\n";
    }
    print "Wrote the '$did' driver entry into: $config\n";
} else {
    print "Removed (if present) the '$did' driver entry from: $config\n";
}

# Bare structural sanity check (not a full XML parse -- perl fallback has
# no bundled XML parser guaranteed available): tag counts must balance.
my $opens  = () = $xml =~ /<drivers>/g;
my $closes = () = $xml =~ /<\/drivers>/g;
if ($opens != 1 || $closes != 1) {
    die "error: internal XML write looks malformed (drivers tag count $opens/$closes) -- aborting without writing\n";
}

# Confirm OUR entry is actually present/absent as expected in the string
# we are about to write -- mirrors the Java/python3 re-parse check. This
# fallback has no real DOM to re-parse, so this substring test is the best
# available proxy; it still catches the case a regex substitution silently
# failed to insert/remove the entry while everything else "succeeded".
my $expect_present = ($action eq "install") ? 1 : 0;
my $actually_present = ($xml =~ /<driver\s[^>]*\bid="\Q$did\E"/) ? 1 : 0;
if ($actually_present != $expect_present) {
    die "error: internal XML write did not produce the expected '$did' entry state "
      . "(expected present=$expect_present, found present=$actually_present) -- refusing to write\n";
}

require File::Basename;
File::Basename::dirname($config) =~ /^(.*)$/; # untaint-free split, no shell involved
my $dir = File::Basename::dirname($config);
unless (-d $dir) {
    my @parts = split('/', $dir);
    my $built = '';
    for my $p (@parts) {
        next if $p eq '';
        $built .= "/$p";
        mkdir $built unless -d $built;
    }
}
my $tmp = "$config.tmp";
open(my $out, '>:raw', $tmp) or die "error: cannot write $tmp: $!\n";
print $out $xml;
close $out;

# BOM check on the actual bytes written -- plain perl print() never adds
# one, but check rather than assume: a UTF-8 BOM ahead of <?xml makes
# DBeaver's SAX parser discard the ENTIRE file and silently fall back to
# its built-in drivers (dropping any pre-existing override too).
open(my $verify, '<:raw', $tmp) or die "error: cannot read back $tmp: $!\n";
my $head;
read($verify, $head, 3);
close $verify;
if (defined($head) && $head eq "\xEF\xBB\xBF") {
    unlink($tmp);
    die "error: internal XML write produced a UTF-8 BOM -- DBeaver would discard the whole file\n";
}

rename($tmp, $config) or die "error: cannot replace $config: $!\n";
PLEOF
}

if command -v python3 >/dev/null 2>&1; then
  run_python
elif command -v perl >/dev/null 2>&1; then
  echo "note: python3 not found -- using the perl fallback (regex-based, not a full XML parser)." >&2
  run_perl
else
  err "neither python3 nor perl is available to edit drivers.xml."
  err "Use the Java path instead: java -jar smartwirejdbc.jar --$ACTION-dbeaver"
  exit 1
fi

if [ "$ACTION" = "install" ]; then
  echo "Library path: $JAR_PATH"
  echo
  echo "Next steps:"
  echo "  1. Start DBeaver and create a new connection using driver '$DRIVER_NAME'."
  echo "  2. Leave the password field EMPTY to authenticate with your Kerberos"
  echo "     ticket (run kinit first); fill in a password for local-user auth."
fi
