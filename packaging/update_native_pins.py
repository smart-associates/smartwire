#!/usr/bin/env python3
"""Write packaging/native-outputs.json, the pins of the untracked build outputs (#92).

verify_installers.py compares every build output that is not in git (the C
and Rust libraries, the Windows cross-builds, the .NET assembly) with these
pins whenever the output is not on the machine that runs it, for example the
CI runner. A missing pin fails the gate. Run this script at each installer
rebuild, on the build host, after build.py and before verify_installers.py:

    python3 packaging/update_native_pins.py            # this host's section
    python3 packaging/update_native_pins.py --check    # report only, no write

Sections: "linux" (rpm, deb and the msi payloads, which build.py makes on
Linux, the windows-gnu and .NET cross-builds included), "darwin" (pkg) and
"portable" (an output that is the same on every platform, the .NET
assembly). The default source is the local build output of each manifest
payload of this host's platform; the "portable" section is written on the
Linux host, which builds the .NET assembly for every package.

--from-installers DIR takes the hashes from the payloads inside the
installers in DIR instead. Use it only for installers that were verified on
the build host (verify_installers.py --strict, 0 failures), and record that
provenance with --note.

Exit status: 0 written (or --check clean), 1 a build output is missing or the
installers disagree, 2 bad invocation.
"""
import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import verify_installers as vi  # noqa: E402
from manifest_loader import load_manifest  # noqa: E402
from verify_artifact import _DEFAULT_MANIFEST, inspect  # noqa: E402

# Build outputs that are byte-identical in every installer of every platform.
DEFAULT_PORTABLE = (
    "smartwire-drivers/smartwire-dotnet/src/SmartAssociates.SmartWire/bin/Release/"
    "net8.0/SmartAssociates.SmartWire.dll",
)


def untracked_outputs(drivers, tracked, pins):
    """{section: set(src)} for every manifest payload that is not in git."""
    out = {}
    for d in drivers.values():
        for fmt, payloads in d.payloads.items():
            if fmt not in vi._BUILD_PLATFORM:
                continue
            for p in payloads:
                if p.src not in tracked:
                    out.setdefault(vi.pin_platform(p.src, fmt, pins), set()).add(p.src)
    return out


def from_local(sections, srcs_by_section, errors):
    pins = {}
    for section in sections:
        for src in sorted(srcs_by_section.get(section, ())):
            local = vi.local_output(src)
            if local is None:
                errors.append("build output %s (%s) is not on this host" % (src, section))
                continue
            pins.setdefault(section, {})[src] = vi.sha256(local)
    return pins


def from_installers(installers_dir, sections, pins_before, errors):
    drivers = load_manifest(_DEFAULT_MANIFEST)
    tracked = vi.tracked_files()
    seen = {}
    for name in sorted(os.listdir(installers_dir)):
        m = vi.NAME.match(name)
        if not m:
            continue
        driver, fmt = m.group(1) or "libnz", m.group(2)
        problems, shipped = inspect(drivers[driver], fmt, os.path.join(installers_dir, name))
        if problems:
            errors += ["%s: %s" % (name, p) for p in problems]
        for _dest, src, h in shipped:
            if src in tracked:
                continue
            section = vi.pin_platform(src, fmt, pins_before)
            if section in sections:
                seen.setdefault(section, {}).setdefault(src, {}).setdefault(h, []).append(name)
    pins = {}
    for section, by_src in seen.items():
        for src, by_hash in by_src.items():
            if len(by_hash) > 1:
                errors.append("%s differs between installers: %s" % (src, sorted(by_hash.items())))
                continue
            pins.setdefault(section, {})[src] = next(iter(by_hash))
    return pins


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--platform", choices=("linux", "darwin"),
                    help="section to write (default: this host)")
    ap.add_argument("--from-installers", metavar="DIR",
                    help="take hashes from the payloads of these verified installers")
    ap.add_argument("--note", help="replace the _note (state the provenance)")
    ap.add_argument("--pins", default=vi.NATIVE_PINS, help=argparse.SUPPRESS)
    ap.add_argument("--check", action="store_true", help="print the result, do not write")
    args = ap.parse_args(argv)

    platform = args.platform or ("darwin" if sys.platform == "darwin" else
                                 "linux" if sys.platform.startswith("linux") else None)
    if platform is None:
        print("unknown build platform; pass --platform", file=sys.stderr)
        return 2
    sections = {platform} | ({vi.PORTABLE} if platform == "linux" else set())

    try:
        with open(args.pins) as f:
            doc = json.load(f)
    except FileNotFoundError:
        doc = {}
    doc.setdefault(vi.PORTABLE, {})
    for src in DEFAULT_PORTABLE:
        doc[vi.PORTABLE].setdefault(src, None)
    pins_before = {k: v for k, v in doc.items() if not k.startswith("_")}

    errors = []
    if args.from_installers:
        new = from_installers(args.from_installers, sections, pins_before, errors)
    else:
        drivers = load_manifest(_DEFAULT_MANIFEST)
        srcs = untracked_outputs(drivers, vi.tracked_files(), pins_before)
        new = from_local(sections, srcs, errors)
    for line in errors:
        print("ERROR " + line, file=sys.stderr)
    if errors:
        return 1
    for section in sorted(sections):
        doc[section] = dict(sorted(new.get(section, {}).items()))
        for src, h in doc[section].items():
            print("%s  %s  %s" % (section, h, src))
    if args.note:
        doc["_note"] = args.note
    if args.check:
        return 0
    ordered = {k: doc[k] for k in sorted(doc, key=lambda k: (not k.startswith("_"), k))}
    with open(args.pins, "w") as f:
        json.dump(ordered, f, indent=2)
        f.write("\n")
    print("wrote %s" % args.pins)
    return 0


if __name__ == "__main__":
    sys.exit(main())
