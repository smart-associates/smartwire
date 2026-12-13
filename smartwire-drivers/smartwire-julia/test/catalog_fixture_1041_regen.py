#!/usr/bin/env python3
"""Regenerate the outputs of test/catalog_fixture_1041.json with the reference
reader packaging/catalog_queries.py. The inputs stay: each build (key,
version, params), each DDL case (kind, version, params, recorded rows) and
each export case (version, schema, database, objects, recorded responses).
Run from the repository root: python3 smartwire-drivers/smartwire-julia/test/catalog_fixture_1041_regen.py
A change of the shared catalog-queries.json needs a new run of this script."""
import json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "packaging"))
import catalog_queries as cq  # noqa: E402

PATH = os.path.join(HERE, "catalog_fixture_1041.json")
doc = cq.load()
fx = json.load(open(PATH))

for b in fx["builds"]:
    v = cq.parse_version(b["version"])
    b["sql"], b["values"] = cq.build(cq.query(doc, b["key"], v), b["params"])

for d in fx["ddl"]:
    v = cq.parse_version(d["version"])
    try:
        d["statements"] = cq.render_ddl(doc, d["kind"], v, d["params"], lambda k, p, rows=d["rows"]: rows[k])
        d["error"] = None
    except cq.CatalogError as exc:
        d["statements"], d["error"] = None, str(exc)


def make_fetch(case, calls):
    def fetch(key, params):
        calls.append([key, params])
        for r in case["responses"]:
            if r["key"] == key and all(params.get(k) == x for k, x in (r.get("when") or {}).items()):
                return r["rows"]
        return []
    return fetch


def add_objtype(case, version):
    """The view query returns objtype since the catalog extension (the DDL
    rule for a view refuses a materialized, system or management view). A
    recorded 'view' row without it gets the objtype of the 'plain_views' row
    of the same view, else 'VIEW', and the columns go in the order of the
    query row."""
    columns = cq.query(doc, "view", version)["columns"]
    plain = {(r["schema"], r["viewname"]): r["objtype"]
             for x in case["responses"] if x["key"] == "plain_views" for r in x["rows"]}
    for x in case["responses"]:
        if x["key"] != "view":
            continue
        for i, r in enumerate(x["rows"]):
            r.setdefault("objtype", plain.get((r["schema"], r["viewname"]), "VIEW"))
            x["rows"][i] = {k: r[k] for k in columns if k in r}


for e in fx.get("exports", []):
    v = cq.parse_version(e["version"])
    add_objtype(e, v)
    calls = []
    try:
        e["statements"] = cq.export_ddl(doc, v, e["schema"], make_fetch(e, calls), database=e.get("database"),
                                        objects=e.get("objects"))
        e["error"] = None
    except cq.CatalogError as exc:
        e["statements"], e["error"] = None, str(exc)
    e["calls"] = calls

json.dump(fx, open(PATH, "w"), indent=1, ensure_ascii=False)
open(PATH, "a").write("\n")
