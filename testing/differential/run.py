#!/usr/bin/env python3
"""Run the differential corpus through each driver on each test system.

  run.py [--systems nps72,nps112] [--drivers python,jdbc] [--no-setup] [--keep] [--out DIR]
         [--prefix SWDIFF_XXXXXX_]

1. setup.py loads the tables of this run (skip with --no-setup).
2. Each runner of runners.json runs once per system; its stdout is the result.
3. compare.py prints the matrix: pass / differs / error per driver and system.
4. setup.py --drop removes the tables of this run (skip with --keep).

Each run has its own table prefix (SWDIFF_<random6>_, #693). Two runs at once
never share a table. The runners get a copy of the corpus with this prefix.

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


def write_run_corpus(out_dir, prefix):
    """Write a copy of corpus.json with this run's table prefix. Return its path.

    The runners read this copy, so their SQL names the tables of this run.
    The expected values come from corpus.json, which this function never changes.
    """
    with open(os.path.join(C.HERE, "corpus.json"), encoding="utf-8") as f:
        corpus = json.load(f)
    path = os.path.join(out_dir, "corpus_%s.json" % prefix.strip("_"))
    with open(path, "w", encoding="utf-8") as f:
        json.dump(C.apply_prefix(corpus, prefix), f, ensure_ascii=False)
    return path


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--systems")
    ap.add_argument("--prefix")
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
    prefix = a.prefix or C.new_prefix()
    print("table prefix: %s" % prefix)
    sys_arg = ["--systems", ",".join(s["name"] for s in syss), "--prefix", prefix]
    if not a.no_setup:
        subprocess.run([sys.executable, os.path.join(C.HERE, "setup.py")] + sys_arg, check=True)
    os.makedirs(a.out, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix="swdiff_")
    corpus_path = write_run_corpus(tmp, prefix)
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
    with open(os.path.join(C.HERE, "corpus.json"), encoding="utf-8") as f:
        corpus = json.load(f)
    report = compare.compare(corpus, results)
    with open(os.path.join(a.out, "report.json"), "w", encoding="utf-8") as f:
        json.dump(report, f, indent=1, ensure_ascii=False)
    print(compare.render(report, len(corpus["cases"])))
    return 0 if all(not e["differs"] and not e["error"] for e in report) else 1


if __name__ == "__main__":
    sys.exit(main())
