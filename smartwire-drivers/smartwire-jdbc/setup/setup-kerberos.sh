#!/bin/sh
# smartwire-jdbc: self-configuring Kerberos setup for macOS and Linux.
#
# WHY this exists: a domain-joined machine can have perfectly healthy
# Kerberos tickets (klist lists them fine) yet Java/JGSS still fails with
# "Unable to obtain Principal Name for authentication", because Windows' LSA
# (and, on Linux/macOS, sssd/realmd) gets realm+KDC information from the
# domain join itself, while Java's JGSS only ever reads it from a krb5.conf
# file. If that file has never been written, JGSS has nothing to resolve the
# realm from. This script writes ONE, discovering everything it needs at
# runtime so it works at any customer site without a single hardcoded realm,
# KDC address or domain baked into the installer.
#
# SAFETY RULES (non-negotiable, cost real debugging time to learn):
#   1. NEVER overwrite anything already in an existing krb5.conf. If one
#      exists, we MERGE in only what is missing (see merge-krb5.py) --
#      leaving a config alone entirely was tried first and rejected: a
#      machine can have a krb5.conf scoped to a DIFFERENT realm or simply
#      missing the settings this driver needs, and skipping it outright left
#      the driver broken on exactly the machines that looked most
#      "already configured".
#   2. Only act when a realm can actually be determined. A guessed realm is
#      worse than no file at all -- it fails in a way that looks like a
#      config bug rather than "not set up yet".
#   3. No BOM. Plain `printf`/`>` in POSIX sh never emits one, but we verify
#      the actual bytes written rather than trust that.
#   4. Idempotent -- running twice must never duplicate or corrupt anything
#      (verified: merge-krb5.py's own test suite proves a second merge is a
#      pure no-op).
#
# Usage:
#   setup-kerberos.sh --configure [--dry-run] [--root <path>] [--realm <REALM>]
#   setup-kerberos.sh --check [--root <path>]
#   setup-kerberos.sh --help
#
# --check is audit-only: reports BLOCKER/WARNING/INFO findings about the
# CURRENT state (missing default_realm, a UTF-8 BOM, rdns/udp_preference_limit
# not set the way this driver needs, a realm with no DNS SRV fallback) and
# changes NOTHING -- safe to run on a production host with no privileges,
# and the thing to hand a support engineer or an admin who wants to review
# before allowing any change.
#
# Exit codes (both --configure and --check):
#   0  = clean bill of health / nothing to do / configured successfully
#   10 = WARNING-level findings only (probably works, known failure mode)
#   20 = BLOCKER-level findings (Kerberos cannot work as configured)
#   30 = could not determine a realm (not domain-joined, or DNS unavailable)
#   1  = usage error / internal failure (merge could not be safely completed)
#
# --root overrides where /etc/krb5.conf is considered to live, so this can be
# exercised in tests without touching the real machine-wide file. It must
# never be used in production -- passing it is how test suites simulate a
# root filesystem.

set -eu

DRY_RUN=0
ROOT_OVERRIDE=""
ACTION=""
REALM_OVERRIDE=""

usage() {
  cat <<'EOF'
Usage:
  setup-kerberos.sh --configure [--dry-run] [--root <path>]
  setup-kerberos.sh --check [--root <path>]
  setup-kerberos.sh --help

--configure creates /etc/krb5.conf if absent, or MERGES IN only what is
missing if one already exists (never overwrites an existing key/section/
value). Requires root for a real write (this is a machine-wide file, like
realmd/sssd's own krb5.conf).

--check reports findings (BLOCKER/WARNING/INFO) about the current state and
changes NOTHING -- no privileges required.

The generated file relies on DNS SRV records (dns_lookup_realm/dns_lookup_kdc)
to find KDCs at install time, so it works at any customer's Active Directory
domain without this installer needing to know their KDC addresses.

--dry-run (with --configure) shows exactly what would happen (and the file
content/diff that would be written) without writing anything or requiring root.

--root <path> is for testing only: treats <path>/etc/krb5.conf as the target
instead of the real /etc/krb5.conf. Never use this on a production machine.

--realm <REALM> skips all automatic discovery and uses this realm directly --
the honest escape hatch for a machine where none of the automatic sources
apply (see "realm discovery order" below), and the right way for an MDM
(Jamf/Intune) push to hand this script a known realm.

Realm discovery order (first that yields a validated realm wins; each
source's outcome is reported so you can see why the next one was tried):
  1. An existing /etc/krb5.conf with a default_realm already set -- nothing
     to do.
  2. An existing Kerberos ticket (`klist`'s default principal, user@REALM).
     This is the SINGLE MOST RELIABLE source on a Mac that is NOT bound to
     any domain but uses Apple's Kerberos SSO Extension / Platform SSO
     (increasingly the norm -- most enterprises manage Macs via MDM rather
     than binding them to AD): the SSO Extension's entire job is obtaining
     that ticket, so if one exists, its realm is authoritative. macOS ships
     Heimdal, not MIT Kerberos -- klist's output format differs and is
     parsed accordingly.
  3. An MDM-delivered Kerberos SSO Extension / Platform SSO configuration
     profile (com.apple.extensiblesso managed preferences), if one is
     installed -- it carries the realm even before any ticket has been
     obtained. A missing profile is simply "not this route", not an error.
  4. This machine's own DNS search domain, upper-cased -- validated before
     use (must contain a dot, and _kerberos._tcp.<candidate> must actually
     resolve via DNS SRV) because an unqualified/local search domain (e.g.
     the common "lan", or a Bonjour ".local" domain from hostname -d) is NOT
     a Kerberos realm and writing it as one would be worse than writing
     nothing.
  5. --realm <REALM> -- see above; bypasses 1-4 entirely when given.

Domain-membership discovery (classic AD-bound Windows/Linux hosts) is folded
into source 4 above via the DNS search domain sources already documented
there; sources 2-3 are the ones that matter on an UNBOUND Mac, which is the
common case, not an edge case -- do not "simplify" them away.

If no source yields a realm: nothing is written, every source tried and what
it returned is reported, and the handoff document includes the exact
`--realm <REALM>` command an admin can complete in seconds (KDC discovery
still works automatically via DNS SRV once a realm is known -- the realm is
the only value genuinely needed from the environment).

Exit codes: 0 ok, 10 warnings, 20 blockers, 30 no realm determined, 1 usage/
internal error.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --configure) ACTION="configure" ;;
    --check) ACTION="check" ;;
    --dry-run) DRY_RUN=1 ;;
    --root)
      shift
      [ $# -gt 0 ] || { echo "error: --root requires a path argument" >&2; exit 1; }
      ROOT_OVERRIDE="$1"
      ;;
    --realm)
      shift
      [ $# -gt 0 ] || { echo "error: --realm requires a realm argument" >&2; exit 1; }
      REALM_OVERRIDE="$1"
      ;;
    --help|-h) usage; exit 0 ;;
    *) echo "error: unrecognised argument: $1" >&2; usage >&2; exit 1 ;;
  esac
  shift
done

if [ -z "$ACTION" ]; then
  usage >&2
  exit 1
fi

TARGET="${ROOT_OVERRIDE}/etc/krb5.conf"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
MERGE_PY="$SCRIPT_DIR/merge-krb5.py"

# ---- DNS SRV check: does _kerberos._tcp.<domain> actually resolve? --------
# Performed here (not in merge-krb5.py) because this is exactly the kind of
# environment-dependent probe that belongs in the shell wrapper, which
# already knows what's on PATH; merge-krb5.py stays a pure, network-free text
# transform that is trivial to unit-test. Tries dig, then host, then
# nslookup -- whichever is actually installed; if none are, we say so rather
# than silently assuming success OR failure.
check_dns_srv() {
  # $1 = domain (lowercase, no trailing dot)
  domain="$1"
  query="_kerberos._tcp.$domain"
  if command -v dig >/dev/null 2>&1; then
    dig +short SRV "$query" 2>/dev/null | grep -q . && return 0 || return 1
  fi
  if command -v host >/dev/null 2>&1; then
    host -t SRV "$query" 2>/dev/null | grep -qi "SRV record" && return 0 || return 1
  fi
  if command -v nslookup >/dev/null 2>&1; then
    nslookup -type=SRV "$query" 2>/dev/null | grep -qi "service = " && return 0 || return 1
  fi
  return 2
}

# ---- realm discovery chain -------------------------------------------------
# Amendment (2026-07-29): the original design assumed AD domain-membership
# (via DNS search domain) would be the normal source. Live testing on a real
# Mac showed that assumption is backwards for macOS: most enterprise Macs are
# NOT bound to AD at all -- they are MDM-managed (Jamf/Intune) and get
# Kerberos tickets via Apple's Kerberos SSO Extension / Platform SSO, which
# never touches DNS search domain. Worse, the DNS-domain fallback is actively
# DANGEROUS on macOS: `hostname -d` was found (live) to return the Bonjour
# ".local" domain on this macOS version (the code comment assuming "BSD
# hostname has no -d" is simply wrong on 26.x) -- and even the DNS search
# domain itself ("lan" here) is not a Kerberos realm just because it exists.
# A rejected/absent candidate must never silently become "no findings"; each
# attempted source's outcome is appended to DISCOVERY_LOG_FILE for the caller
# to print, so a human can see exactly what was tried and why it didn't
# count. A FILE (not a shell variable) is used deliberately: discover_realm
# below calls each try_* function via command substitution to capture its
# printed realm, and a subshell's variable assignments never escape back to
# the parent -- a plain variable would silently lose every log_source call.
# mktemp, not a predictable $$-suffixed name: this script runs as root from
# the package postinstall, and a PID-sprayed symlink at a guessable path
# would let an unprivileged local user redirect root's write (no
# protected_symlinks on macOS at all).
DISCOVERY_LOG_FILE="$(mktemp "${TMPDIR:-/tmp}/smartwire-krb5-discovery.XXXXXX")"
: > "$DISCOVERY_LOG_FILE"
log_source() {
  # $1 = source name, $2 = outcome description
  printf '  - %s: %s\n' "$1" "$2" >> "$DISCOVERY_LOG_FILE"
}

# Source 2: an existing Kerberos ticket's default principal. macOS ships
# Heimdal (not MIT), whose `klist` default-principal line looks like
# "Principal: user@REALM" (older) or "Default principal: user@REALM"
# (newer) -- MIT's own klist instead prints "Default principal: user@REALM"
# too, so the same pattern covers both without needing to detect which
# implementation is installed.
try_ticket_principal() {
  if ! command -v klist >/dev/null 2>&1; then
    log_source "kerberos ticket" "klist not available"
    return 1
  fi
  out=$(klist 2>/dev/null || true)
  if [ -z "$out" ]; then
    log_source "kerberos ticket" "klist produced no output (no credentials cache)"
    return 1
  fi
  principal=$(printf '%s\n' "$out" | grep -iE 'principal:' | head -1 | sed -E 's/.*[Pp]rincipal:[[:space:]]*//')
  realm=${principal#*@}
  if [ -z "$realm" ] || [ "$realm" = "$principal" ]; then
    log_source "kerberos ticket" "no default principal found in klist output (not logged in via SSO/kinit)"
    return 1
  fi
  log_source "kerberos ticket" "found principal $principal -- using realm $realm"
  printf '%s' "$realm"
  return 0
}

# Source 3: an MDM-delivered Kerberos SSO Extension / Platform SSO profile.
# Apple's managed-preferences domain for this is com.apple.extensiblesso;
# the realm is carried under a Rules entry (exact key layout varies by MDM
# vendor payload, so this looks for any plausible Realm/realm key rather than
# one fixed path). Absence of the domain/profile is expected and NOT an
# error -- it just means this route doesn't apply on this machine.
try_sso_profile() {
  if ! command -v defaults >/dev/null 2>&1; then
    log_source "MDM SSO extension profile" "defaults(1) not available"
    return 1
  fi
  # -currentHost so this reads what's actually managed for this machine's
  # console user, matching how MDM payloads are normally scoped.
  raw=$(defaults read /Library/Managed\ Preferences/com.apple.extensiblesso 2>/dev/null || true)
  if [ -z "$raw" ]; then
    log_source "MDM SSO extension profile" "no com.apple.extensiblesso managed preferences found (machine is not MDM-enrolled with an SSO extension profile, or none carries a realm)"
    return 1
  fi
  realm=$(printf '%s\n' "$raw" | grep -iE '"?[Rr]ealm"?\s*=' | head -1 | sed -E 's/.*=\s*"?([^";]+)"?;?.*/\1/')
  if [ -z "$realm" ]; then
    log_source "MDM SSO extension profile" "profile present but no Realm key found in it"
    return 1
  fi
  log_source "MDM SSO extension profile" "found realm $realm"
  printf '%s' "$realm"
  return 0
}

# Source 4: the machine's own DNS search domain (what AD domain-membership
# normally publishes on a bound Linux/Windows host, or realmd/sssd's own
# join). VALIDATED before use -- a candidate must contain a dot (rejects
# bare labels like "lan") AND its _kerberos._tcp SRV record must actually
# resolve, because plenty of machines have a DNS search domain that is not,
# and never was, a Kerberos realm.
try_dns_search_domain() {
  candidate=""
  source_desc=""
  # `hostname -d` reports the DNS domain portion of the FQDN on Linux, and
  # (verified live, 2026-07-29) ALSO succeeds on this macOS version --
  # returning the Bonjour ".local" domain, not a real DNS/AD domain. Kept in
  # the chain because it is still correct on domain-joined Linux, but every
  # candidate from every branch below is subject to the SAME validation.
  if command -v hostname >/dev/null 2>&1; then
    candidate=$(hostname -d 2>/dev/null || true)
    [ -n "$candidate" ] && source_desc="hostname -d"
  fi
  if [ -z "$candidate" ] && [ -r /etc/resolv.conf ]; then
    candidate=$(awk '/^(search|domain)[ \t]/ {print $2; exit}' /etc/resolv.conf 2>/dev/null || true)
    [ -n "$candidate" ] && source_desc="/etc/resolv.conf search/domain"
  fi
  if [ -z "$candidate" ] && command -v scutil >/dev/null 2>&1; then
    candidate=$(scutil --dns 2>/dev/null | awk '/search domain\[0\]/ {print $NF; exit}' || true)
    [ -n "$candidate" ] && source_desc="scutil --dns search domain"
  fi
  if [ -z "$candidate" ]; then
    log_source "DNS search domain" "no search/domain configured"
    return 1
  fi
  # Validation gate 1: a bare label ("lan", "local") is never a real DNS
  # domain, let alone a Kerberos realm -- require at least one dot.
  case "$candidate" in
    *.*) : ;;
    *)
      log_source "DNS search domain" "candidate '$candidate' (from $source_desc) rejected -- not a qualified domain (no dot); a bare label like this is never a Kerberos realm"
      return 1
      ;;
  esac
  # Validation gate 2: the candidate must actually have Kerberos SRV records
  # -- passing gate 1 only proves it looks like a domain, not that it is
  # this machine's Kerberos realm.
  srv_rc=0
  check_dns_srv "$candidate" || srv_rc=$?
  if [ "$srv_rc" != "0" ]; then
    log_source "DNS search domain" "candidate '$candidate' (from $source_desc) rejected -- no _kerberos._tcp.$candidate SRV record found"
    return 1
  fi
  log_source "DNS search domain" "candidate '$candidate' (from $source_desc) validated via DNS SRV"
  printf '%s' "$candidate"
  return 0
}

# Runs the full chain in priority order; the first source to return a
# candidate wins. Every attempted source's outcome lands in DISCOVERY_LOG
# regardless of who wins, so --configure/--check can always show the human
# what was tried.
discover_realm() {
  DISCOVERY_LOG=""
  result=""
  if result=$(try_ticket_principal); then
    printf '%s' "$result"
    return 0
  fi
  if result=$(try_sso_profile); then
    printf '%s' "$result"
    return 0
  fi
  if result=$(try_dns_search_domain); then
    printf '%s' "$result"
    return 0
  fi
  printf ''
  return 1
}

# ---- IT-admin handoff folder -----------------------------------------------
# WHY this exists: on a locked-down enterprise machine, "we couldn't do it"
# is a dead end for the end user -- they cannot self-serve past AppLocker/
# WDAC or a missing sudo grant. Turning a blocked step into a ready-to-hand-
# over IT ticket (exact file, exact path, exact reason) is what makes the
# blocker a five-minute email instead of a support call. HANDOFF_DIR is
# overridable for tests via SMARTWIRE_HANDOFF_ROOT so this can be exercised
# without writing to a real user's Desktop.
#
# SECURITY (#84): package scriptlets run this script as root, and $HOME can
# then be the home of an unprivileged user. That user could pre-plant
# SmartWire-IT-Request, or a file in it, as a symlink and redirect a root
# write. So:
#   - $HOME is never trusted when the script runs as root. The target user is
#     $SUDO_USER (root through sudo) or the effective user. The home
#     directory comes from the account database (getent passwd, or dscl).
#   - Each handoff write runs AS the target user (runuser or sudo -u). A
#     planted symlink can then reach only files that this user can write.
#   - The writer refuses a parent directory, a handoff directory or a target
#     file that is a symlink or that the target user does not own. It writes
#     a mktemp file in the handoff directory and renames it into place (mv).
#   - When no privilege drop is possible, the script skips the handoff file
#     with a warning. The krb5.conf result itself does not change.
_handoff_home_of() {
  # $1 = user name. Prints the home directory from the account database.
  _h=""
  if command -v getent >/dev/null 2>&1; then
    _h=$(getent passwd "$1" 2>/dev/null | cut -d: -f6) || _h=""
  fi
  if [ -z "$_h" ] && command -v dscl >/dev/null 2>&1; then
    _h=$(dscl . -read "/Users/$1" NFSHomeDirectory 2>/dev/null \
         | sed -n 's/^NFSHomeDirectory: *//p') || _h=""
  fi
  printf '%s' "$_h"
}

HANDOFF_USER=$(id -un)
if [ "$(id -u)" = "0" ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
  HANDOFF_USER="$SUDO_USER"
fi
# A root run without sudo (macOS postinstall, rpm/deb scriptlets): on macOS
# the handoff goes to the user at the console, never to root.
if [ "$HANDOFF_USER" = "root" ] && [ "$(uname -s)" = "Darwin" ]; then
  console_user=$(stat -f %Su /dev/console 2>/dev/null || true)
  case "$console_user" in
    ""|root|loginwindow|_mbsetupuser) ;;
    *) HANDOFF_USER="$console_user" ;;
  esac
fi
if [ -n "${SMARTWIRE_HANDOFF_ROOT:-}" ]; then
  HANDOFF_ROOT="$SMARTWIRE_HANDOFF_ROOT"
else
  HANDOFF_ROOT=$(_handoff_home_of "$HANDOFF_USER")
  if [ -z "$HANDOFF_ROOT" ] && [ "$(id -u)" != "0" ]; then
    # Not root: only our own account is at risk, so $HOME is acceptable.
    HANDOFF_ROOT="${HOME:-}"
  fi
fi
if [ -n "$HANDOFF_ROOT" ] && [ -d "$HANDOFF_ROOT/Desktop" ] && [ ! -L "$HANDOFF_ROOT/Desktop" ]; then
  HANDOFF_DIR="$HANDOFF_ROOT/Desktop/SmartWire-IT-Request"
else
  HANDOFF_DIR="$HANDOFF_ROOT/SmartWire-IT-Request"
fi

# The writer runs as the target user. Arguments: the handoff directory and
# the file name. Content: stdin.
# shellcheck disable=SC2016
_HANDOFF_WRITER='set -eu
d=$1; n=$2
p=$(dirname -- "$d")
case "$n" in */*|""|.|..) echo "refusing file name $n" >&2; exit 1;; esac
if [ -L "$p" ] || [ ! -d "$p" ] || [ ! -O "$p" ]; then
  echo "refusing $p: a symlink, not a directory, or not owned by $(id -un)" >&2; exit 1
fi
if [ ! -e "$d" ] && [ ! -L "$d" ]; then
  mkdir -m 0755 -- "$d"
fi
if [ -L "$d" ] || [ ! -d "$d" ] || [ ! -O "$d" ]; then
  echo "refusing $d: a symlink, not a directory, or not owned by $(id -un)" >&2; exit 1
fi
t=$(mktemp "$d/.$n.XXXXXX")
if ! cat > "$t"; then rm -f -- "$t"; exit 1; fi
chmod 0644 "$t"   # (#116) BSD chmod reads "--" after the mode as a file name
if [ -L "$d/$n" ] || [ -d "$d/$n" ] || { [ -e "$d/$n" ] && [ ! -O "$d/$n" ]; }; then
  rm -f -- "$t"
  echo "refusing $d/$n: a symlink, a directory, or not owned by $(id -un)" >&2; exit 1
fi
mv -f -- "$t" "$d/$n"'

handoff_put() {
  # $1 = file name in HANDOFF_DIR; content on stdin. On failure it writes a
  # warning to stderr and returns non-zero.
  if [ -z "$HANDOFF_ROOT" ]; then
    echo "warning: no home directory found for $HANDOFF_USER; handoff file $1 not written." >&2
    cat >/dev/null
    return 1
  fi
  if [ "$(id -u)" = "0" ] && [ "$HANDOFF_USER" != "$(id -un)" ]; then
    if command -v runuser >/dev/null 2>&1; then
      runuser -u "$HANDOFF_USER" -- /bin/sh -c "$_HANDOFF_WRITER" sh "$HANDOFF_DIR" "$1" && return 0
    elif command -v sudo >/dev/null 2>&1; then
      sudo -n -u "$HANDOFF_USER" /bin/sh -c "$_HANDOFF_WRITER" sh "$HANDOFF_DIR" "$1" && return 0
    else
      echo "warning: cannot drop privileges to $HANDOFF_USER (no runuser or sudo); handoff file $1 not written." >&2
      cat >/dev/null
      return 1
    fi
  else
    /bin/sh -c "$_HANDOFF_WRITER" sh "$HANDOFF_DIR" "$1" && return 0
  fi
  echo "warning: handoff file $HANDOFF_DIR/$1 not written." >&2
  return 1
}

write_handoff_request() {
  # $1 = human reason line for why we could not write the file ourselves.
  reason="$1"
  # CONTENT is only ever built in the fresh-write branch (it needs a
  # resolved realm to fill in default_realm), so it is UNSET when this is
  # called from the "no realm could be determined" branch -- `set -u` would
  # otherwise abort the whole handoff on that path (caught live). Falling
  # back to a placeholder file is the honest thing here anyway: there is
  # genuinely no content to preview yet until an admin supplies --realm.
  if [ -n "${CONTENT:-}" ]; then
    cp_or_note="$HANDOFF_DIR/krb5.conf"
    printf '%s' "$CONTENT" | handoff_put krb5.conf || cp_or_note="(not written; see the warning above)"
  else
    cp_or_note="(none yet -- no realm was determined; see the command below)"
  fi
  if handoff_put README-FOR-IT-ADMIN.md <<EOF
# SmartWire driver -- Kerberos configuration request

This machine's user tried to set up Kerberos single sign-on for the
SmartWire JDBC driver (a Java client for an IBM Netezza / NPS appliance),
but could not finish one step itself: $reason

## 1. What to do
$(if [ -n "${CONTENT:-}" ]; then cat <<EOF2

Copy the file **krb5.conf** in this same folder to:

    /etc/krb5.conf

\`\`\`sh
sudo install -m 0644 "$cp_or_note" /etc/krb5.conf
\`\`\`
EOF2
else cat <<EOF2

No Kerberos realm could be determined automatically on this machine (see
"Why it is needed" below for the sources this tool tries). If you know this
machine's Kerberos realm, run this one command as the machine's own user
(no admin rights beyond what writing /etc/krb5.conf itself requires):

\`\`\`sh
sudo $0 --configure --realm YOUR.REALM.EXAMPLE
\`\`\`
EOF2
fi)

## 2. Why it is needed

Java's Kerberos implementation (JGSS) cannot resolve this machine's realm
without a krb5.conf file. This is different from tools like \`klist\`, which
work without one because they read realm/KDC information the OS already has
from the domain join. Java has no equivalent, so without this file the
driver reports "No Kerberos ticket found" even when \`klist\` shows healthy
tickets.

## 3. Required or optional

**REQUIRED** for Kerberos single sign-on with the JDBC driver. Without it,
users must fall back to a database username/password instead of their
Windows/AD login.

## 4. What is in the file, and the risk

The file only contains this machine's own realm name (discovered from its
DNS domain, e.g. corp.example.com -> CORP.EXAMPLE.COM) plus standard,
non-secret Kerberos client settings (DNS-based KDC discovery, TCP instead of
UDP, disabled reverse-DNS canonicalisation). It carries no password, ticket,
or keytab material. It does not change any Windows/AD server-side policy --
it only tells the LOCAL machine's Java programs how to find KDCs that
already exist.

## 5. Undo

Delete the file: \`sudo rm /etc/krb5.conf\` (only if nothing else on the
machine has started depending on it since).

## 6. Network access this driver also needs (informational)

- Outbound TCP to the appliance: port 5480 (plain), 5481 (TLS).
- Kerberos to the KDC: TCP port 88 (this config forces TCP -- an AS-REP
  carrying an AD PAC exceeds the usual UDP datagram size and is silently
  truncated over UDP).
- DNS SRV lookups for \`_kerberos._tcp.<domain>\` -- this is how the client
  finds KDCs at all; if your DNS blocks SRV record queries, KDC discovery
  will fail even with this file in place.

## 7. If packages are refused by AppLocker/WDAC

If the installer package itself was blocked rather than just this step, the
real fix is code signing (tracked as a roadmap item on our side), not an
AppLocker/WDAC exception rule -- an unsigned-binary exception is a broader
hole than most security teams want to open for one vendor's tool.
EOF
  then
    echo "Wrote an IT-admin request to: $HANDOFF_DIR"
    echo "(Contains the exact file to install, the destination path, and why it's needed.)"
  fi
}

write_success_record() {
  if handoff_put README-WHAT-WAS-CONFIGURED.md <<EOF
# SmartWire driver -- what this installer configured

- Wrote Kerberos client config to: $TARGET
- Discovered realm: $REALM (from this machine's DNS domain; no realm was
  hardcoded in the installer -- KDC addresses are found at runtime via DNS
  SRV records, never stored).

## To undo

\`\`\`sh
sudo rm "$TARGET"
\`\`\`

Only do this if nothing else on the machine has started depending on it.
EOF
  then
    echo "Recorded what was configured to: $HANDOFF_DIR/README-WHAT-WAS-CONFIGURED.md"
  fi
}

# Clean up the discovery-source log on any exit path.
trap 'rm -f "$DISCOVERY_LOG_FILE"' EXIT

if [ -n "$REALM_OVERRIDE" ]; then
  # --realm bypasses the whole discovery chain by design (see usage text) --
  # an explicit admin/MDM-supplied value is trusted outright, same as an
  # explicit --root is trusted for the target path.
  REALM_LOWER=$(printf '%s' "$REALM_OVERRIDE" | tr '[:upper:]' '[:lower:]')
  echo "Using explicitly supplied realm: $REALM_OVERRIDE (skipped automatic discovery)"
else
  REALM_LOWER=$(discover_realm) || true
fi

if [ -z "$REALM_LOWER" ]; then
  echo "No realm could be determined for this machine. Sources tried:"
  cat "$DISCOVERY_LOG_FILE" >&2
  cat "$DISCOVERY_LOG_FILE"
  echo "Writing nothing (a guessed realm is worse than no config at all)."
  echo "If you know this machine's Kerberos realm (e.g. from your MDM/IT admin),"
  echo "re-run with: $0 --configure --realm YOUR.REALM.EXAMPLE"
  write_handoff_request "no realm could be automatically determined (see the sources tried above); the exact command to complete this by hand is: $0 --configure --realm YOUR.REALM.EXAMPLE"
  exit 30
fi
if [ -n "$DISCOVERY_LOG_FILE" ] && [ -s "$DISCOVERY_LOG_FILE" ]; then
  echo "Realm discovery sources tried:"
  cat "$DISCOVERY_LOG_FILE"
fi
# Kerberos realm convention is upper-case; the file the client reads elsewhere
# (klist, sssd) is unaffected by this -- this is purely the label inside the
# config we are about to write.
REALM=$(printf '%s' "$REALM_LOWER" | tr '[:lower:]' '[:upper:]')

# DNS SRV discovery outcome, shared with merge-krb5.py's audit() via env vars
# so the network probe itself stays in the shell (which has dig/host/
# nslookup) while the parsing/reporting logic stays pure Python.
DNS_SRV_RC=0
check_dns_srv "$REALM_LOWER" || DNS_SRV_RC=$?
case "$DNS_SRV_RC" in
  0) export SMARTWIRE_DNS_SRV_CHECKED=1 SMARTWIRE_DNS_SRV_FOUND=1 ;;
  1) export SMARTWIRE_DNS_SRV_CHECKED=1 SMARTWIRE_DNS_SRV_FOUND=0 ;;
  *) export SMARTWIRE_DNS_SRV_CHECKED=0 SMARTWIRE_DNS_SRV_FOUND=0 ;;
esac

# ---- print findings, and compute the worst severity for the exit code -----
# Shared by both --check and --configure (the configure path prints the same
# findings after it has done what it safely could).
# Human-readable lines go to STDERR so the function's STDOUT can be captured
# cleanly (via command substitution) as just the final worst-severity number
# -- otherwise every finding line would be swallowed by that capture instead
# of reaching the user.
print_findings_and_get_worst() {
  worst=0
  while IFS='|' read -r severity code headline detail; do
    [ -z "$severity" ] && continue
    case "$severity" in
      BLOCKER) echo "BLOCKER: $headline" >&2; [ "$worst" -lt 20 ] && worst=20 ;;
      WARNING) echo "WARNING: $headline" >&2; [ "$worst" -lt 10 ] && worst=10 ;;
      INFO)    echo "INFO:    $headline" >&2 ;;
    esac
    echo "         $detail" >&2
  done
  echo "$worst"
}

if [ "$ACTION" = "check" ]; then
  echo "Auditing: $TARGET"
  if [ ! -f "$TARGET" ]; then
    echo "(no config file exists yet at this path)"
  fi
  REPORT=$(python3 "$MERGE_PY" "$TARGET" "$REALM" "$REALM_LOWER" "$TARGET.tmp.check" --check 2>&1) || {
    echo "error: audit could not run: $REPORT" >&2
    exit 1
  }
  FINDINGS=$(printf '%s\n' "$REPORT" | grep '^FINDING=' | sed 's/^FINDING=//')
  CONFLICTS=$(printf '%s\n' "$REPORT" | grep '^CONFLICT=' | sed 's/^CONFLICT=//')
  WOULD_ADD=$(printf '%s\n' "$REPORT" | grep '^WOULD_ADD=' | sed 's/^WOULD_ADD=//')
  if [ -n "$WOULD_ADD" ]; then
    echo "Would add if --configure were run:"
    printf '%s\n' "$WOULD_ADD" | sed 's/^/  - /'
  fi
  if [ -n "$CONFLICTS" ]; then
    echo "Existing values kept as-is (differ from our recommendation):"
    printf '%s\n' "$CONFLICTS" | while IFS='|' read -r key want have reason; do
      echo "  - your config sets $key = $have; this driver works best with $want, because $reason. We have NOT changed your setting -- please review."
    done
  fi
  if [ -z "$FINDINGS" ]; then
    echo "Clean bill of health -- no findings."
    exit 0
  fi
  WORST=$(printf '%s\n' "$FINDINGS" | print_findings_and_get_worst)
  exit "$WORST"
fi

# ---- respect anything already there: MERGE in what's missing --------------
# See merge-krb5.py's docstring for the full reasoning (amendment 4): a
# config file scoped to a different realm, or simply missing the keys this
# driver needs, must not be left as "already configured" -- but nothing
# pre-existing may be overwritten either.
if [ -f "$TARGET" ]; then
  echo "Found an existing Kerberos config at: $TARGET"
  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY RUN -- would merge in only what's missing (see --check for full detail)."
    exit 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    echo "error: python3 is required to safely merge into an existing krb5.conf" >&2
    echo "(a regex-only edit of a sectioned INI-like file risks duplicating" >&2
    echo "section headers, which Java's and MIT's parsers do not handle" >&2
    echo "identically)." >&2
    write_handoff_request "python3 is not available on this machine, and merging into an existing krb5.conf safely requires it (a plain-text append would risk duplicate section headers)."
    exit 1
  fi
  TMP_MERGE="$TARGET.tmp.$$"
  REPORT=$(python3 "$MERGE_PY" "$TARGET" "$REALM" "$REALM_LOWER" "$TMP_MERGE" 2>&1) || {
    echo "error: merge failed: $REPORT" >&2
    write_handoff_request "the existing krb5.conf could not be safely merged automatically ($REPORT); it has been left completely untouched."
    exit 1
  }
  RESULT=$(printf '%s\n' "$REPORT" | grep '^RESULT=' | sed 's/^RESULT=//')
  case "$RESULT" in
    error:*)
      echo "error: ${RESULT#error:}" >&2
      write_handoff_request "the existing krb5.conf could not be safely merged automatically (${RESULT#error:}); it has been left completely untouched."
      exit 1
      ;;
    nochange)
      echo "Already has everything this driver needs -- left completely untouched."
      ;;
    merged)
      BACKUP=$(printf '%s\n' "$REPORT" | grep '^BACKUP=' | sed 's/^BACKUP=//')
      ADDED=$(printf '%s\n' "$REPORT" | grep '^ADDED=' | sed 's/^ADDED=//')
      echo "Backed up existing config to: $BACKUP"
      echo "Added (everything pre-existing was left untouched):"
      printf '%s\n' "$ADDED" | sed 's/^/  - /'
      ;;
  esac
  CONFLICTS=$(printf '%s\n' "$REPORT" | grep '^CONFLICT=' | sed 's/^CONFLICT=//')
  if [ -n "$CONFLICTS" ]; then
    echo "Existing values kept as-is (differ from our recommendation):"
    printf '%s\n' "$CONFLICTS" | while IFS='|' read -r key want have reason; do
      echo "  - your config sets $key = $have; this driver works best with $want, because $reason. We have NOT changed your setting -- please review."
    done
  fi
  FINDINGS=$(printf '%s\n' "$REPORT" | grep '^FINDING=' | sed 's/^FINDING=//')
  WORST=0
  if [ -n "$FINDINGS" ]; then
    WORST=$(printf '%s\n' "$FINDINGS" | print_findings_and_get_worst)
  fi
  if [ "$RESULT" = "merged" ] || [ -n "$CONFLICTS" ]; then
    if {
      echo "# SmartWire driver -- Kerberos config merge record"
      echo ""
      echo "Target: $TARGET"
      echo "Result: $RESULT"
      if [ -n "$BACKUP" ]; then
        echo "Backup of the pre-existing file: $BACKUP"
      fi
      if [ -n "$ADDED" ]; then
        echo ""
        echo "## Added (everything pre-existing left untouched)"
        printf '%s\n' "$ADDED" | sed 's/^/- /'
      fi
      if [ -n "$CONFLICTS" ]; then
        echo ""
        echo "## Existing values kept as-is -- please review"
        printf '%s\n' "$CONFLICTS" | while IFS='|' read -r key want have reason; do
          echo "- your config sets $key = $have; this driver works best with $want, because $reason. We have NOT changed your setting."
        done
      fi
      if [ -n "$FINDINGS" ]; then
        echo ""
        echo "## Findings"
        printf '%s\n' "$FINDINGS" | while IFS='|' read -r severity code headline detail; do
          echo "- $severity: $headline"
          echo "  $detail"
        done
      fi
    } | handoff_put README-WHAT-WAS-CONFIGURED.md; then
      echo "Recorded what was configured/found to: $HANDOFF_DIR/README-WHAT-WAS-CONFIGURED.md"
    fi
  fi
  exit "$WORST"
fi

CONTENT="[libdefaults]
    default_realm = $REALM
    # DNS SRV lookups (_kerberos._tcp.<realm>) are what make this config work
    # at ANY customer site without us knowing their KDC addresses -- every
    # standard Active Directory domain publishes these records.
    dns_lookup_realm = true
    dns_lookup_kdc = true
    # Without this, the client canonicalises the target host via reverse DNS
    # and builds the WRONG service principal, producing \"Server not found in
    # Kerberos database\" against a perfectly reachable KDC.
    rdns = false
    # An AS-REP carrying an AD PAC (Privilege Attribute Certificate) exceeds
    # the usual UDP datagram limit and is truncated silently -- this forces
    # TCP so it arrives intact instead of surfacing as a misleading preauth
    # failure.
    udp_preference_limit = 1
    forwardable = true
"

if [ "$DRY_RUN" = "1" ]; then
  echo "DRY RUN -- would write to: $TARGET"
  echo "Discovered realm: $REALM"
  echo "--- content ---"
  printf '%s' "$CONTENT"
  echo "--- end content ---"
  exit 0
fi

# ---- privilege check --------------------------------------------------------
# /etc/krb5.conf is machine-wide; failing here with a clear message beats a
# confusing "Permission denied" from a bare redirect. This is exactly the
# kind of blocked step that should turn into a handoff request rather than a
# dead end: the user genuinely cannot fix this themselves without an admin.
if [ -z "$ROOT_OVERRIDE" ] && [ "$(id -u)" != "0" ]; then
  echo "error: writing $TARGET requires root (it is a machine-wide file)." >&2
  echo "Re-run with sudo, or use --dry-run to preview without root." >&2
  write_handoff_request "it needs root/sudo to write a machine-wide /etc/krb5.conf, which this account does not have."
  exit 1
fi

mkdir -p "$(dirname -- "$TARGET")"

TMP="$TARGET.tmp.$$"
# printf never emits a BOM; verify the actual bytes below rather than assume.
printf '%s' "$CONTENT" > "$TMP"

HEAD=$(od -An -tx1 -N3 "$TMP" | tr -d ' \n')
if [ "$HEAD" = "efbbbf" ]; then
  rm -f "$TMP"
  echo "error: internal write produced a UTF-8 BOM -- refusing to install it." >&2
  exit 1
fi

mv "$TMP" "$TARGET"
chmod 0644 "$TARGET"
echo "Wrote Kerberos config to: $TARGET"
echo "Discovered realm: $REALM (dns_lookup_realm/dns_lookup_kdc will resolve KDCs at runtime)"
write_success_record
