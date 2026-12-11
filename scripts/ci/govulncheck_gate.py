#!/usr/bin/env python3
"""Fail on a symbol-level govulncheck finding outside the standard library.

PR #1034 review M2. The CVE sweep (Grype) matches go.sum by module version,
so it reports every advisory of golang.org/x/crypto and golang.org/x/net,
also for packages that the Go driver never links. .grype.yaml ignores those
module-level matches for the exact versions. This gate is the other half:
govulncheck reads the call graph, and a finding with a function in its
trace means that the driver calls the vulnerable code. Such a finding in a
module other than the standard library fails the build.

Standard library findings do not fail it: they belong to the Go toolchain
of the CI runner (Go 1.22), not to the driver's dependencies.

Usage:

    govulncheck -format json ./... > vuln.json
    govulncheck_gate.py vuln.json

Exit 0: no symbol-level finding outside the standard library. Exit 1: such
findings (each is printed). Exit 2: the file is not a complete govulncheck
JSON stream of a symbol-level scan (no config or SBOM message, another
scan_level, or bad JSON): a scan that did not run must never read as a
clean scan.
"""

import json
import sys


def read_stream(text):
    """Return the JSON values of a govulncheck JSON stream, in order."""
    dec = json.JSONDecoder()
    out, i, n = [], 0, len(text)
    while True:
        while i < n and text[i].isspace():
            i += 1
        if i >= n:
            return out
        obj, i = dec.raw_decode(text, i)
        out.append(obj)


def symbol_findings(messages):
    """Return (osv, module, version, symbol, fixed) of each symbol-level
    finding outside the standard library."""
    bad = []
    for m in messages:
        f = m.get("finding") if isinstance(m, dict) else None
        if not f:
            continue
        trace = f.get("trace") or []
        top = trace[0] if trace else {}
        if not top.get("function") or top.get("module") == "stdlib":
            continue
        sym = top.get("function")
        if top.get("receiver"):
            sym = "%s.%s" % (top["receiver"], sym)
        bad.append((f.get("osv", "?"), top.get("module", "?"), top.get("version", "?"),
                    "%s.%s" % (top.get("package", "?"), sym), f.get("fixed_version", "none")))
    return bad


def main(argv):
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        with open(argv[1], encoding="utf-8") as fh:
            messages = read_stream(fh.read())
    except (OSError, ValueError) as e:
        print("govulncheck gate: cannot read %s: %s" % (argv[1], e), file=sys.stderr)
        return 2
    # The config message comes first, also from a scan that then fails. The
    # SBOM message comes only after the packages loaded.
    for key in ("config", "SBOM"):
        if not any(isinstance(m, dict) and key in m for m in messages):
            print("govulncheck gate: %s has no %s message; the scan did not run to the end" % (argv[1], key), file=sys.stderr)
            return 2
    # Review 2 N4: only a symbol-level scan finds calls. A package or
    # module scan has no function in its traces, and would read as clean.
    levels = [m["config"].get("scan_level") for m in messages if isinstance(m, dict) and isinstance(m.get("config"), dict)]
    if levels != ["symbol"]:
        print("govulncheck gate: %s has scan_level %s, not symbol" % (argv[1], levels), file=sys.stderr)
        return 2
    bad = symbol_findings(messages)
    for osv, mod, ver, sym, fixed in bad:
        print("::error::%s: %s@%s, the code calls %s (fixed in %s)" % (osv, mod, ver, sym, fixed))
    if bad:
        return 1
    n = sum(1 for m in messages if isinstance(m, dict) and m.get("finding"))
    print("govulncheck gate: no symbol-level finding outside the standard library (%d findings in all)" % n)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
