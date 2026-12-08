#!/usr/bin/env python3
"""Run the differential corpus through each driver on each test system.

  run.py [--systems nps72,nps112] [--drivers python,jdbc] [--no-setup] [--keep] [--out DIR]

1. setup.py loads the SWDIFF_* tables (skip with --no-setup).
2. Each runner of runners.json runs once per system; its stdout is the result.
3. compare.py prints the matrix: pass / differs / error per driver and system.
4. setup.py --drop removes the SWDIFF_* tables (skip with --keep).

Credentials go to each runner in a 0600 file in a private temporary
directory, never on the command line. Reports name systems, not hosts.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile

import compare
import swdiff_common as C


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--systems")
    ap.add_argument("--drivers")
    ap.add_argument("--no-setup", action="store_true")
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--out", default=os.path.join(C.HERE, "out"))
    a = ap.parse_args()
    cfg = C.load_config()
    names = a.systems.split(",") if a.systems else None
    syss = C.systems(cfg, names)
    with open(os.path.join(C.HERE, "runners.json")) as f:
        reg = json.load(f)["runners"]
    want = a.drivers.split(",") if a.drivers else None
    runners = [r for r in reg if (r["name"] in want if want else r["enabled"])]
    if want and len(runners) != len(want):
        sys.exit("unknown driver(s): %s" % (set(want) - {r["name"] for r in runners}))
    sys_arg = ["--systems", ",".join(s["name"] for s in syss)]
    if not a.no_setup:
        subprocess.run([sys.executable, os.path.join(C.HERE, "setup.py")] + sys_arg, check=True)
    os.makedirs(a.out, exist_ok=True)
    corpus_path = os.path.join(C.HERE, "corpus.json")
    tmp = tempfile.mkdtemp(prefix="swdiff_")
    results = []
    try:
        for s in syss:
            db, note = C.resolve_database(s, cfg)
            if note:
                print("[%s] NOTE: %s" % (s["name"], note))
            notes = [note] if note else []
            tpath = os.path.join(tmp, "target_%s.json" % s["name"])
            fd = os.open(tpath, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump({"system": s["name"], "host": s["host"], "port": int(s.get("port", 5480)),
                           "user": s["user"], "password": s["password"], "database": db}, f)
            for r in runners:
                cmd = [x.format(repo=C.REPO, here=C.HERE, target=tpath, corpus=corpus_path) for x in r["cmd"]]
                rpath = os.path.join(a.out, "%s_%s.json" % (r["name"], s["name"]))
                print("[%s] %s ..." % (s["name"], r["name"]), flush=True)
                try:
                    p = subprocess.run(cmd, capture_output=True, timeout=r.get("timeout_s", 300))
                    res = json.loads(p.stdout.decode("utf-8"))
                except subprocess.TimeoutExpired:
                    res = {"cases": {}, "connect_error": {"type": "Timeout", "message": "runner timed out"}}
                except (ValueError, OSError) as e:
                    tail = (p.stderr.decode("utf-8", "replace")[-300:] if "p" in dir() else "")
                    res = {"cases": {}, "connect_error": {"type": "RunnerFailed",
                                                          "message": "%s; stderr: %s" % (e, tail)}}
                res["driver"], res["system"] = r["name"], s["name"]
                res["database"] = db
                res.setdefault("notes", []).extend(notes)
                with open(rpath, "w", encoding="utf-8") as f:
                    json.dump(res, f, indent=1, ensure_ascii=False)
                results.append(res)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
        if not a.no_setup and not a.keep:
            subprocess.run([sys.executable, os.path.join(C.HERE, "setup.py"), "--drop"] + sys_arg)
    with open(corpus_path, encoding="utf-8") as f:
        corpus = json.load(f)
    report = compare.compare(corpus, results)
    with open(os.path.join(a.out, "report.json"), "w", encoding="utf-8") as f:
        json.dump(report, f, indent=1, ensure_ascii=False)
    print(compare.render(report, len(corpus["cases"])))
    return 0 if all(not e["differs"] and not e["error"] for e in report) else 1


if __name__ == "__main__":
    sys.exit(main())
