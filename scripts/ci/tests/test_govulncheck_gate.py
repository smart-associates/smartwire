"""Tests of scripts/ci/govulncheck_gate.py (PR #1034 review M2)."""

import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
GATE = os.path.join(HERE, "..", "govulncheck_gate.py")

CONFIG = {"config": {"protocol_version": "v1.0.0", "scanner_name": "govulncheck", "scan_level": "symbol"}}
SBOM = {"SBOM": {"go_version": "go1.22.12", "modules": [{"path": "golang.org/x/crypto", "version": "v0.33.0"}]}}


def finding(osv, module, package=None, function=None, receiver=None):
    frame = {"module": module, "version": "v0.33.0"}
    if package:
        frame["package"] = package
    if function:
        frame["function"] = function
    if receiver:
        frame["receiver"] = receiver
    return {"finding": {"osv": osv, "fixed_version": "v0.35.0", "trace": [frame]}}


def run(tmp_path, messages, raw=None):
    p = tmp_path / "vuln.json"
    # govulncheck writes indented JSON values one after the other.
    if raw is None:
        if messages and messages[0] is CONFIG:
            messages = [CONFIG, SBOM] + messages[1:]
        raw = "\n".join(json.dumps(m, indent=2) for m in messages)
    p.write_text(raw)
    r = subprocess.run([sys.executable, GATE, str(p)], capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr


def test_module_and_package_level_findings_pass(tmp_path):
    code, out = run(tmp_path, [CONFIG,
                               finding("GO-2025-3487", "golang.org/x/crypto"),
                               finding("GO-2025-3503", "golang.org/x/net", "golang.org/x/net/html")])
    assert code == 0, out


def test_stdlib_symbol_finding_passes(tmp_path):
    code, out = run(tmp_path, [CONFIG, finding("GO-2025-1", "stdlib", "net/http", "Get")])
    assert code == 0, out


def test_non_stdlib_symbol_finding_fails(tmp_path):
    code, out = run(tmp_path, [CONFIG, finding("GO-2025-3487", "golang.org/x/crypto",
                                               "golang.org/x/crypto/ssh", "NewServerConn")])
    assert code == 1, out
    assert "GO-2025-3487" in out and "golang.org/x/crypto/ssh.NewServerConn" in out


def test_method_symbol_names_the_receiver(tmp_path):
    code, out = run(tmp_path, [CONFIG, finding("GO-1", "golang.org/x/net", "golang.org/x/net/http2",
                                               "ReadFrame", "*Framer")])
    assert code == 1 and "*Framer.ReadFrame" in out, out


def test_a_scan_that_did_not_run_fails(tmp_path):
    code, out = run(tmp_path, [{"progress": {"message": "Scanning..."}}])
    assert code == 2, out
    code, out = run(tmp_path, [], raw="")
    assert code == 2, out
    code, out = run(tmp_path, [], raw='{"config": {}} {broken')
    assert code == 2, out
    # A scan that failed after its config message (no SBOM): never clean.
    code, out = run(tmp_path, [], raw=json.dumps(CONFIG))
    assert code == 2 and "SBOM" in out, out



def test_a_package_level_scan_fails(tmp_path):
    """Review 2 N4: a scan below the symbol level cannot see calls."""
    for level in ("package", "module", None):
        cfg = {"config": {"protocol_version": "v1.0.0", "scanner_name": "govulncheck"}}
        if level:
            cfg["config"]["scan_level"] = level
        raw = "\n".join(json.dumps(m) for m in (cfg, SBOM))
        code, out = run(tmp_path, [], raw=raw)
        assert code == 2 and "scan_level" in out, (level, out)
