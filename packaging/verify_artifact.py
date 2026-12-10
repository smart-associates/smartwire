#!/usr/bin/env python3
"""Assert a built artifact's payloads match the SHA-256 of the source files.

GH #11's root cause was invisible precisely because nothing checked this: an
installer can report success while quietly shipping (or keeping) the wrong
bytes. This is the release-gate half of that fix — run it AFTER build.py, on
the artifact you are about to publish, not just on a fresh build in the same
breath as the source.

Each format needs its own extraction tool (all four are cheap, read-only, and
never require root):
    rpm  -> rpm2cpio | cpio -idm   (both in the util-linux/cpio packages)
    deb  -> dpkg-deb -x            (dpkg-deb itself)
    msi  -> msiextract             (msitools; Linux-only tool, reads an MSI's
                                     cabinet without invoking Windows Installer)
    pkg  -> pure Python, stdlib only (#82): the xar header and zlib TOC, then
            the gzip cpio Payload and Scripts, PackageInfo and Distribution
            (read_pkg). No pkgutil and no macOS host are needed.

Usage:
    python3 verify_artifact.py --driver jdbc --format rpm --artifact out/smartwire-jdbc-0.1.0.rpm
    python3 verify_artifact.py --driver jdbc --format msi --artifact out/smartwire-jdbc-0.1.0.msi
"""
import argparse
import hashlib
import html
import re
import stat
import os
import shutil
import subprocess
import sys
import struct
import tempfile
import xml.etree.ElementTree as ET
import zlib

from manifest_loader import ManifestError, load_manifest

_REPO_ROOT = os.path.dirname(os.path.abspath(__file__))
_REPO_ROOT = os.path.dirname(_REPO_ROOT)
_DEFAULT_MANIFEST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "manifest.yaml")

# Windows payload dests are declared as "C:/Program Files/..." in the
# manifest (see renderers._WINDOWS_ROOT_PREFIX) but msiextract lays files out
# under PFiles64/<everything below Program Files> — confirmed empirically
# against a real built MSI (packaging/proof/transcripts/operational-audit.log).
_MSI_ROOT_PREFIX = "C:/Program Files/"


def _sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _unsafe_member(name):
    """True for an archive member name that could leave the extract dir."""
    parts = name.replace("\\", "/").split("/")
    return name.startswith("/") or ".." in parts


def _extract_rpm(artifact, workdir):
    # rpm2cpio writes the cpio archive to stdout. Before extracting, list it:
    # a member with an absolute path, a ".." component, or a symlink type is
    # refused (#69: a crafted committed rpm must not write outside workdir on
    # the CI runner). cpio then runs with --no-absolute-filenames as well.
    cpio_path = workdir.rstrip("/") + ".cpio"   # beside, not inside, workdir
    with open(cpio_path, "wb") as out:
        subprocess.check_call(["rpm2cpio", artifact], stdout=out)
    try:
        listing = subprocess.check_output(["cpio", "-itv", "--quiet", "--file", cpio_path],
                                          stderr=subprocess.DEVNULL).decode("utf-8", "replace")
        names = subprocess.check_output(["cpio", "-it", "--quiet", "--file", cpio_path],
                                        stderr=subprocess.DEVNULL).decode("utf-8", "replace").splitlines()
        for line in listing.splitlines():
            if line[:1] not in ("-", "d"):
                raise ManifestError("rpm member is not a regular file or directory: %s" % line)
        for n in names:
            if _unsafe_member(n[2:] if n.startswith("./") else n):
                raise ManifestError("rpm member path leaves the extract directory: %s" % n)
        subprocess.check_call(["cpio", "-idm", "--no-absolute-filenames", "--quiet", "--file", cpio_path],
                              cwd=workdir, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    finally:
        os.remove(cpio_path)
    return lambda dest: os.path.join(workdir, dest.lstrip("/"))


def _extract_deb(artifact, workdir):
    # List first: refuse a symlink, device or other non-regular member, and a
    # path that leaves the extract dir (#69). dpkg-deb -x also refuses "..".
    listing = subprocess.check_output(["dpkg-deb", "-c", artifact]).decode("utf-8", "replace")
    for line in listing.splitlines():
        if line[:1] not in ("-", "d"):
            raise ManifestError("deb member is not a regular file or directory: %s" % line)
        member = line.split(None, 5)[-1]
        if ".." in member.split("/"):
            raise ManifestError("deb member path leaves the extract directory: %s" % member)
    subprocess.check_call(["dpkg-deb", "-x", artifact, workdir])
    return lambda dest: os.path.join(workdir, dest.lstrip("/"))


def _extract_msi(artifact, workdir):
    if shutil.which("msiextract") is None:
        raise ManifestError(
            "msiextract not found (part of msitools) — install it to verify "
            "MSI payload hashes on Linux; see packaging/proof/transcripts/"
            "operational-audit.log for the exact command this project ran")
    subprocess.check_call(["msiextract", "--directory", workdir, artifact], stdout=subprocess.DEVNULL)

    def _resolve(dest):
        if not dest.startswith(_MSI_ROOT_PREFIX):
            raise ManifestError("MSI payload dest %r is not under %r" % (dest, _MSI_ROOT_PREFIX))
        relative = dest[len(_MSI_ROOT_PREFIX):]
        return os.path.join(workdir, "PFiles64", relative)
    return _resolve


def _extract_pkg(artifact, workdir):
    # #82: a pure-Python reader (xar + gzip cpio, stdlib only), so a .pkg is
    # checked on every host, not only on macOS with pkgutil. The payload of
    # each component is written under workdir/<component>/; dest paths are
    # absolute (/usr/local/...), rooted at that directory.
    pkg = read_pkg(artifact)
    roots = []
    for comp, info in sorted(pkg["components"].items()):
        root = os.path.join(workdir, comp)
        roots.append(root)
        for rel, (_mode, _uid, _gid, data) in info["payload"].items():
            if data is None:
                os.makedirs(os.path.join(root, rel), exist_ok=True)
                continue
            target = os.path.join(root, rel)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as fh:
                fh.write(data)

    def _resolve(dest):
        rel = dest.lstrip("/")
        for root in roots:
            candidate = os.path.join(root, rel)
            if os.path.isfile(candidate):
                return candidate
        return os.path.join(roots[0] if roots else workdir, rel)
    return _resolve


# ---- #82: macOS flat package (xar) reader -----------------------------------
#
# A flat .pkg is a xar archive: a 28-byte big-endian header ("xar!", header
# size, version, compressed and uncompressed TOC length, checksum algorithm),
# a zlib-compressed XML table of contents, then the heap. productbuild output
# holds "Distribution" and one directory per component package; each
# component holds Bom, PackageInfo, Payload and (here, always) Scripts.
# Payload and Scripts are gzip-compressed cpio archives in the odc ("070707")
# format.
#
# #90: the Bom (the bill of materials that pkgutil --files and the receipt
# report) is parsed too. Its Paths tree must list exactly the Payload paths
# (plus the root "."), with the same type, mode, owner, size and POSIX cksum
# CRC, so a tampered Bom cannot misreport what the Payload installs.

_PKG_MAX_BYTES = 1 << 30          # refuse a member that inflates past 1 GiB
_PKG_COMPONENT_MEMBERS = {"Bom", "PackageInfo", "Payload", "Scripts"}


def _xml(data, what):
    """ElementTree over expat resolves no external entity; a DOCTYPE (and so
    any entity definition) is refused outright, which also stops entity
    expansion bombs. The builder never writes one."""
    if b"<!DOCTYPE" in data or b"<!ENTITY" in data:
        raise ManifestError("%s carries a DOCTYPE or ENTITY declaration" % what)
    try:
        return ET.fromstring(data)
    except ET.ParseError as e:
        raise ManifestError("%s is not well-formed XML (%s)" % (what, e))


def _inflate(data, what):
    d = zlib.decompressobj()
    out = d.decompress(data, _PKG_MAX_BYTES)
    if d.unconsumed_tail:
        raise ManifestError("%s inflates past %d bytes" % (what, _PKG_MAX_BYTES))
    return out + d.flush()


def _gunzip(data, what):
    if data[:2] != b"\x1f\x8b":
        raise ManifestError("%s is not gzip data (pbzx or another encoding is not supported)" % what)
    d = zlib.decompressobj(16 + zlib.MAX_WBITS)
    out = d.decompress(data, _PKG_MAX_BYTES)
    if d.unconsumed_tail:
        raise ManifestError("%s inflates past %d bytes" % (what, _PKG_MAX_BYTES))
    return out + d.flush()


def _read_cpio_odc(data, what):
    """{relative path: (mode, uid, gid, bytes or None for a directory)}.
    Any member that is not a regular file or a directory, or whose path is
    absolute or has a ".." component, is a failure."""
    out, i = {}, 0
    while True:
        h = data[i:i + 76]
        if len(h) < 76 or h[:6] != b"070707":
            raise ManifestError("%s: bad cpio header at offset %d" % (what, i))
        try:
            mode, uid, gid = int(h[18:24], 8), int(h[24:30], 8), int(h[30:36], 8)
            namesize, filesize = int(h[59:65], 8), int(h[65:76], 8)
        except ValueError:
            raise ManifestError("%s: bad cpio header at offset %d" % (what, i))
        name = data[i + 76:i + 76 + namesize].rstrip(b"\0").decode("utf-8", "replace")
        i += 76 + namesize
        body = data[i:i + filesize]
        i += filesize
        if name == "TRAILER!!!":
            return out
        if len(body) != filesize:
            raise ManifestError("%s: truncated cpio member %s" % (what, name))
        rel = name[2:] if name.startswith("./") else name
        if rel in (".", ""):
            continue
        if _unsafe_member(rel):
            raise ManifestError("%s member path leaves the extract directory: %s" % (what, name))
        if rel in out:
            raise ManifestError("%s: duplicate cpio member %s" % (what, name))
        if stat.S_ISDIR(mode):
            out[rel] = (mode, uid, gid, None)
        elif stat.S_ISREG(mode):
            out[rel] = (mode, uid, gid, body)
        else:
            raise ManifestError("%s member is not a regular file or directory: %s (mode %o)"
                                % (what, name, mode))


def _posix_cksum(data):
    """The CRC of POSIX cksum(1) (polynomial 0x04C11DB7, length appended,
    complemented). mkbom stores this value, not zlib's CRC-32."""
    tbl = _CKSUM_TABLE
    crc = 0
    for b in data:
        crc = ((crc << 8) ^ tbl[((crc >> 24) ^ b) & 0xff]) & 0xffffffff
    n = len(data)
    while n:
        crc = ((crc << 8) ^ tbl[((crc >> 24) ^ n) & 0xff]) & 0xffffffff
        n >>= 8
    return ~crc & 0xffffffff


def _cksum_table():
    out = []
    for i in range(256):
        c = i << 24
        for _ in range(8):
            c = ((c << 1) ^ 0x04C11DB7) if c & 0x80000000 else (c << 1)
        out.append(c & 0xffffffff)
    return out


_CKSUM_TABLE = _cksum_table()
_BOM_FILE, _BOM_DIR = 1, 2


def _read_bom(data, what):
    """{relative path: (type, mode, uid, gid, size, cksum)} from the Paths
    tree of a BOMStore file (all fields big-endian). Layout: header "BOMStore",
    version, block count, index offset and length, vars offset and length;
    the index is a count then (address, length) pairs; the vars are a count
    then (block, name length, name). Paths names a "tree" block whose child
    is the first BOMPaths node; leaf nodes are linked by their forward
    pointer, and each entry points at (id, info block) and (parent id, name).
    Every read is bounds-checked; a loop or a malformed block fails."""
    def u(fmt, buf, off):
        size = struct.calcsize(fmt)
        if off < 0 or off + size > len(buf):
            raise ManifestError("%s is truncated" % what)
        return struct.unpack_from(fmt, buf, off)

    magic, ver, _nb, io, il, vo, vl = u(">8sIIIIII", data, 0)
    if magic != b"BOMStore" or ver != 1 or io + il > len(data) or vo + vl > len(data):
        raise ManifestError("%s is not a BOMStore file" % what)
    (n,) = u(">I", data, io)
    if 4 + 8 * n > il:
        raise ManifestError("%s block index overruns its length" % what)
    blocks = [u(">II", data, io + 4 + 8 * i) for i in range(n)]

    def blk(i):
        if not 0 < i < len(blocks):
            raise ManifestError("%s refers to block %d of %d" % (what, i, len(blocks)))
        a, ln = blocks[i]
        if a + ln > len(data):
            raise ManifestError("%s block %d runs past the end" % (what, i))
        return data[a:a + ln]

    def text(raw, kind):
        try:
            return raw.decode("utf-8")
        except UnicodeDecodeError:
            raise ManifestError("%s has a %s that is not UTF-8: %r" % (what, kind, raw))

    (cnt,) = u(">I", data, vo)
    p, names = vo + 4, {}
    for _ in range(cnt):
        idx, ln = u(">IB", data, p)
        name = text(data[p + 5:p + 5 + ln], "var name")
        if name in names:
            # A reader that takes the first one could see another tree (#90 review).
            raise ManifestError("%s has two vars named %s" % (what, name))
        names[name] = idx
        p += 5 + ln
    if "Paths" not in names:
        raise ManifestError("%s has no Paths tree" % what)
    tmagic, _tv, child, _bs, count = u(">4sIIII", blk(names["Paths"]), 0)
    if tmagic != b"tree":
        raise ManifestError("%s Paths is not a tree" % what)

    # Walk every node of the tree: each child of each branch node (and its
    # forward pointer). The leaves found this way must be exactly the leaves
    # of the forward chain, so no route through the tree hides entries.
    tree_leaves, seen, stack = set(), set(), [child]
    while stack:
        node = stack.pop()
        if node in seen:
            raise ManifestError("%s Paths tree has a loop" % what)
        seen.add(node)
        d = blk(node)
        leaf, k, fwd, _b = u(">HHII", d, 0)
        if leaf:
            tree_leaves.add(node)
            continue
        if not k:
            raise ManifestError("%s Paths has an empty branch node" % what)
        kids = [u(">I", d, 12 + 8 * j)[0] for j in range(k)]
        stack.extend(reversed(kids + ([fwd] if fwd else [])))
    node = child
    while True:                                 # the leftmost leaf
        d = blk(node)
        leaf, k, _f, _b = u(">HHII", d, 0)
        if leaf:
            break
        (node,) = u(">I", d, 12)
    entries, chain = {}, []
    while True:
        if node in chain or len(chain) > len(tree_leaves):
            raise ManifestError("%s Paths leaf chain has a loop" % what)
        chain.append(node)
        leaf, k, fwd, _b = u(">HHII", d, 0)
        if not leaf:
            raise ManifestError("%s Paths leaf chain reaches a branch node" % what)
        for j in range(k):
            i0, i1 = u(">II", d, 12 + 8 * j)
            fid, i2 = u(">II", blk(i0), 0)
            info = u(">BBHHIIIIBI", blk(i2), 0)
            f = blk(i1)
            (parent,) = u(">I", f, 0)
            name = text(f[4:].split(b"\0", 1)[0], "path name")
            if fid in entries:
                raise ManifestError("%s has duplicate path id %d" % (what, fid))
            entries[fid] = (parent, name, info)
        if not fwd:
            break
        node = fwd
        d = blk(node)
    if set(chain) != tree_leaves:
        raise ManifestError("%s Paths leaf chain and tree reach different leaves" % what)
    if len(entries) != count:
        raise ManifestError("%s Paths tree holds %d entries, its header says %d"
                            % (what, len(entries), count))

    # Resolve each path once (memoised), so a deep chain costs linear time.
    # Each entry also keeps one flag: does any part of its path name "..".
    # A child inherits the flag from its parent, so the check costs one step
    # per entry. Re-scanning the full path for every entry costs time that
    # grows with the depth, so a deep chain would cost quadratic time.
    # The table holds each path relative to the root ("." for the root), so
    # each entry costs one string copy, not two.
    rels = {}
    climbs = {}

    def shown(rel):
        return "." if rel == "." else "./" + rel

    def resolve(fid):
        pending = []
        pending_set = set()     # the same ids as pending, for a fast loop check
        cur = fid
        while cur not in rels:
            if cur not in entries or cur in pending_set:
                raise ManifestError("%s path id %d has a bad parent chain" % (what, fid))
            pending.append(cur)
            pending_set.add(cur)
            parent, name, _info = entries[cur]
            if parent == 0:
                if name != ".":
                    raise ManifestError("%s top-level entry %r is not the root ." % (what, name))
                rels[cur] = "."
                climbs[cur] = False
                pending.pop()
                break
            cur = parent
        while pending:
            cur = pending.pop()
            parent, name, _info = entries[cur]
            if name in ("", ".", "..") or "/" in name:
                raise ManifestError("%s has a bad path name %r" % (what, name))
            if rels[parent] == ".":             # a child of the root
                rels[cur] = name
            else:
                rels[cur] = "".join((rels[parent], "/", name))
            # A backslash also separates parts, as _unsafe_member treats it.
            climbs[cur] = climbs[parent] or ".." in name.replace("\\", "/").split("/")
        return rels[fid]

    out = {}
    for fid, (_parent, _name, info) in entries.items():
        rel = resolve(fid)
        if rel != "." and (climbs[fid] or rel.startswith("/")):
            raise ManifestError("%s path leaves the install root: %s" % (what, shown(rel)))
        typ, _u1, _arch, mode, uid, gid, _mt, size, _u2, ck = info
        if rel in out:
            raise ManifestError("%s has duplicate path %s" % (what, shown(rel)))
        out[rel] = (typ, mode, uid, gid, size, ck)
    return out


def _bom_problems(bom, payload):
    """Differences between the Bom and the Payload cpio it describes."""
    f = []
    root = bom.pop(".", None)
    if root is None or root[0] != _BOM_DIR or root[1] & 0o7022 or root[2:4] != (0, 0):
        f.append("pkg Bom root entry is %r, expected a root:wheel directory" % (root,))
    for rel in sorted(set(bom) - set(payload)):
        f.append("pkg Bom lists /%s, which the Payload does not install" % rel)
    for rel in sorted(set(payload) - set(bom)):
        f.append("pkg Bom omits /%s, which the Payload installs" % rel)
    for rel in sorted(set(bom) & set(payload)):
        typ, mode, uid, gid, size, ck = bom[rel]
        pmode, puid, pgid, body = payload[rel]
        if (mode, uid, gid) != (pmode, puid, pgid):
            f.append("pkg Bom /%s mode %o owner %d:%d, the Payload has %o %d:%d"
                     % (rel, mode, uid, gid, pmode, puid, pgid))
        if body is None:
            if typ != _BOM_DIR:
                f.append("pkg Bom /%s type %d, the Payload has a directory" % (rel, typ))
        elif typ != _BOM_FILE:
            f.append("pkg Bom /%s type %d, the Payload has a regular file" % (rel, typ))
        elif size != len(body) or ck != _posix_cksum(body):
            f.append("pkg Bom /%s size or checksum differs from the Payload" % rel)
    return f


def _xar_int(elem, tag):
    """A required, non-negative integer child of a xar TOC element."""
    try:
        v = int((elem.findtext(tag) or "").strip())
    except ValueError:
        v = -1
    if v < 0:
        raise ManifestError("xar TOC <%s> is missing or negative" % tag)
    return v


def _xar_members(artifact):
    """{path inside the xar: bytes, or None for a directory}."""
    with open(artifact, "rb") as fh:
        raw = fh.read()
    if len(raw) < 28:
        raise ManifestError("not a xar archive (too short)")
    magic, hsize, _ver, toc_len, _toc_raw, cksum_alg = struct.unpack(">4sHHQQI", raw[:28])
    if magic != b"xar!" or hsize < 28 or hsize + toc_len > len(raw):
        raise ManifestError("not a xar archive (bad header)")
    toc_z = raw[hsize:hsize + toc_len]
    heap = hsize + toc_len
    toc = _xml(_inflate(toc_z, "xar TOC"), "xar TOC")
    t = toc.find("toc")
    if t is None:
        raise ManifestError("xar TOC has no <toc>")
    # The TOC checksum (sha1 = algorithm 1) sits at the heap offset that
    # <checksum> names; a mismatch means a corrupt or hand-edited archive.
    # productbuild always writes it, so a missing or non-sha1 checksum fails.
    cks = t.findall("checksum")
    if cksum_alg != 1 or len(cks) != 1 or cks[0].get("style") != "sha1":
        raise ManifestError("xar TOC has no single sha1 checksum (algorithm %d)" % cksum_alg)
    off, size = _xar_int(cks[0], "offset"), _xar_int(cks[0], "size")
    if size != 20 or raw[heap + off:heap + off + size] != hashlib.sha1(toc_z).digest():
        raise ManifestError("xar TOC checksum mismatch")
    for child in t:
        if child.tag not in ("creation-time", "checksum", "file"):
            # e.g. <signature> or <x-signature>: this builder does not sign.
            raise ManifestError("xar TOC element <%s> not produced by the builder" % child.tag)
    out = {}

    def walk(elem, prefix):
        for f in elem.findall("file"):
            names = {n.text for n in f.findall("name")}
            if len(names) != 1:
                raise ManifestError("xar entry with %d names" % len(names))
            name = names.pop() or ""
            if "/" in name or name in ("", ".", ".."):
                raise ManifestError("xar entry name %r leaves the archive" % name)
            path = prefix + name
            if path in out:
                raise ManifestError("duplicate xar entry %s" % path)
            for tag in ("type", "data"):
                if len(f.findall(tag)) > 1:
                    raise ManifestError("xar entry %s has more than one <%s>" % (path, tag))
            typ = f.findtext("type")
            if typ == "directory":
                out[path] = None
                walk(f, path + "/")
            elif typ == "file":
                if f.findall("file"):
                    raise ManifestError("xar file entry %s has children" % path)
                d = f.find("data")
                if d is None:
                    out[path] = b""
                    continue
                for tag in ("offset", "length", "size", "encoding", "archived-checksum",
                            "extracted-checksum"):
                    if len(d.findall(tag)) > 1:
                        raise ManifestError("xar entry %s has more than one <%s>" % (path, tag))
                off, length = _xar_int(d, "offset"), _xar_int(d, "length")
                blob = raw[heap + off:heap + off + length]
                if len(blob) != length:
                    raise ManifestError("xar entry %s runs past the end of the file" % path)
                arch = d.find("archived-checksum")
                if arch is None or arch.get("style") != "sha1":
                    raise ManifestError("xar entry %s has no sha1 archived checksum" % path)
                if hashlib.sha1(blob).hexdigest() != (arch.text or "").strip().lower():
                    raise ManifestError("xar entry %s archived checksum mismatch" % path)
                enc = d.find("encoding")
                style = enc.get("style") if enc is not None else "application/octet-stream"
                if style == "application/x-gzip":        # xar's name for zlib deflate
                    blob = _inflate(blob, path)
                elif style != "application/octet-stream":
                    raise ManifestError("xar entry %s has unsupported encoding %s" % (path, style))
                out[path] = blob
            else:
                raise ManifestError("xar entry %s has type %r (only file and directory)" % (path, typ))
    walk(t, "")
    return out


def read_pkg(artifact):
    """Parse a productbuild .pkg. Returns {"distribution": text,
    "components": {name: {"payload": cpio dict, "scripts": cpio dict,
    "packageinfo": text}}}. A member the builder does not produce fails."""
    members = _xar_members(artifact)
    top = {p for p in members if "/" not in p}
    comps = sorted(p for p in top if members[p] is None)
    for p in sorted(top - set(comps) - {"Distribution"}):
        raise ManifestError("pkg member not produced by the builder: %s" % p)
    if "Distribution" not in members:
        raise ManifestError("pkg has no Distribution")
    result = {"distribution": members["Distribution"].decode("utf-8", "replace"), "components": {}}
    for c in comps:
        if not c.endswith(".pkg"):
            raise ManifestError("pkg member not produced by the builder: %s/" % c)
        inner = {p[len(c) + 1:]: v for p, v in members.items() if p.startswith(c + "/")}
        for p in sorted(set(inner) - _PKG_COMPONENT_MEMBERS):
            raise ManifestError("pkg member not produced by the builder: %s/%s" % (c, p))
        for need in ("Bom", "PackageInfo", "Payload"):
            if inner.get(need) is None:
                raise ManifestError("pkg component %s has no %s" % (c, need))
        result["components"][c] = {
            "payload": _read_cpio_odc(_gunzip(inner["Payload"], c + "/Payload"), c + "/Payload"),
            "scripts": (_read_cpio_odc(_gunzip(inner["Scripts"], c + "/Scripts"), c + "/Scripts")
                        if inner.get("Scripts") is not None else {}),
            "packageinfo": inner["PackageInfo"].decode("utf-8", "replace"),
            "bom": _read_bom(inner["Bom"], c + "/Bom"),
        }
    if not comps:
        raise ManifestError("pkg has no component package")
    return result


def _pkg_expected(driver):
    """(files {dest: (src, mode)}, scripts {name: text}) as build._build_pkg
    stages them, from the same build.py constants and functions."""
    import build
    from renderers import package_name
    name = package_name(driver)
    files = {p.dest: (p.src, int(p.mode, 8)) for p in driver.payloads["pkg"]}
    files[build.kerberos_installed_path(name)] = (build._KERBEROS_SCRIPT_SRC, 0o755)
    files[build.merge_installed_path(name)] = (build._MERGE_SCRIPT_SRC, 0o644)
    jdbc = name == "smartwire-jdbc"
    if jdbc:
        files[build.dbeaver_installed_path(name)] = (build._DBEAVER_SCRIPT_SRC, 0o755)
    scripts = {"postinstall": build._postinstall_script(driver, jdbc)}
    # (#112) The Kerberos setup also travels in Scripts; root runs that copy.
    for src in (build._KERBEROS_SCRIPT_SRC, build._MERGE_SCRIPT_SRC):
        with open(os.path.join(build._REPO_ROOT, src), encoding="utf-8") as fh:
            scripts[os.path.basename(src)] = fh.read()
    if driver.depends_resolved:
        scripts["preinstall"] = build._preinstall_script(driver)
    return name, files, scripts


def _xml_canon(elem):
    return (elem.tag, tuple(sorted(elem.attrib.items())), (elem.text or "").strip(),
            tuple(_xml_canon(c) for c in elem))


def _pkg_distribution_problems(driver, text, comp):
    """Compare the shipped Distribution with the rendered template. productbuild
    adds installKBytes/updateKBytes, a "#" before the component name and a
    bundle-version pkg-ref; those are removed before the compare. Any other
    difference fails, so an added <script> or installation-check cannot pass."""
    try:
        want = _xml(_rendered(driver, "pkg").encode("utf-8"), "rendered Distribution")
        got = _xml(text.encode("utf-8"), "pkg Distribution")
    except ManifestError as e:
        return [str(e)]
    for ref in list(got.findall("pkg-ref")):
        ref.attrib.pop("installKBytes", None)
        ref.attrib.pop("updateKBytes", None)
        if ref.text and ref.text.startswith("#"):
            ref.text = ref.text[1:]
        if [c.tag for c in ref] == ["bundle-version"] and not (ref.text or "").strip() \
                and set(ref.attrib) == {"id"} and len(ref[0]) == 0 and not ref[0].attrib:
            got.remove(ref)
    if _xml_canon(want) != _xml_canon(got):
        return ["pkg Distribution differs from the rendered template"]
    if not any((r.text or "").strip() == comp for r in got.findall("pkg-ref")):
        return ["pkg Distribution does not reference component %s" % comp]
    return []


def _pkg_packageinfo_problems(text, name, version, script_names):
    try:
        pi = _xml(text.encode("utf-8"), "pkg PackageInfo")
    except ManifestError as e:
        return [str(e)]
    f = []
    want_id = "biz.smartassociates.%s" % name.replace("-", ".")
    for k, v in (("identifier", want_id), ("version", version), ("install-location", "/"),
                 ("auth", "root")):
        if pi.get(k) != v:
            f.append("pkg PackageInfo %s is %r, the builder produces %r" % (k, pi.get(k), v))
    sc = pi.find("scripts")
    got = {} if sc is None else {c.tag: c.get("file") for c in sc}
    want = {n: "./" + n for n in script_names}
    if got != want:
        f.append("pkg PackageInfo scripts %r, the builder produces %r" % (got, want))
    allowed = {"payload", "bundle-version", "upgrade-bundle", "update-bundle",
               "atomic-update-bundle", "strict-identifier", "relocate", "scripts"}
    for c in pi:
        if c.tag not in allowed or (c.tag != "scripts" and c.tag != "payload" and len(c)):
            f.append("pkg PackageInfo element <%s> not produced by the builder" % c.tag)
    return f


def _pkg_inspect(driver, artifact):
    """(failures, shipped) for a .pkg, as inspect() returns them."""
    failures, shipped = [], []
    name, files, scripts = _pkg_expected(driver)
    pkg = read_pkg(artifact)
    want_comp = "%s-%s-component.pkg" % (name, driver.version)
    if sorted(pkg["components"]) != [want_comp]:
        return ["pkg components %s, the builder produces [%s]"
                % (sorted(pkg["components"]), want_comp)], []
    comp = pkg["components"][want_comp]
    failures += _pkg_distribution_problems(driver, pkg["distribution"], want_comp)
    failures += _pkg_packageinfo_problems(comp["packageinfo"], name, driver.version,
                                          sorted(k for k in scripts if k in ("preinstall", "postinstall")))
    payload = comp["payload"]
    failures += _bom_problems(dict(comp["bom"]), payload)
    got_files = {"/" + rel: v for rel, v in payload.items() if v[3] is not None}
    for extra in sorted(set(got_files) - set(files)):
        failures.append("file not produced by the builder: %s" % extra)
    for dest in sorted(files):
        if dest not in got_files:
            failures.append("MISSING in artifact: %s" % dest)
            continue
        mode, uid, gid, data = got_files[dest]
        src, want_mode = files[dest]
        if stat.S_IMODE(mode) != want_mode:
            failures.append("%s mode %o, the builder stages %o" % (dest, stat.S_IMODE(mode), want_mode))
        if (uid, gid) != (0, 0):
            failures.append("%s owner %d:%d, expected root:wheel (0:0)" % (dest, uid, gid))
        shipped.append((dest, src, hashlib.sha256(data).hexdigest()))
    for rel, (mode, uid, gid, data) in sorted(payload.items()):
        if data is None and (stat.S_IMODE(mode) & 0o7022 or (uid, gid) != (0, 0)):
            failures.append("pkg payload directory /%s has mode %o owner %d:%d"
                            % (rel, stat.S_IMODE(mode), uid, gid))
    got_scripts = {rel: v for rel, v in comp["scripts"].items() if v[3] is not None}
    for k in sorted(set(got_scripts) | set(scripts)):
        if k not in scripts:
            failures.append("install-time script %s not generated by the builder" % k)
        elif k not in got_scripts:
            failures.append("install-time script %s missing" % k)
        elif got_scripts[k][3].decode("utf-8", "replace") != scripts[k]:
            failures.append("install-time script %s differs from the builder output" % k)
    return failures, shipped


_EXTRACTORS = {"rpm": _extract_rpm, "deb": _extract_deb, "msi": _extract_msi,
               "pkg": _extract_pkg}


# ---- #69: whole-package binding (files, scriptlets, custom actions) --------
#
# The payload check above only hashes the files manifest.yaml lists. A
# committed installer also carries files the builder stages outside the
# manifest (setup scripts, licence texts) and scripts that run as root or
# SYSTEM at install time. inspect() binds all of it: the extracted file set
# must equal what the builder ships, and every maintainer script or MSI custom
# action must equal what the builder generates. Expectations come from the
# same renderers and build.py functions the builder uses, never from copies.

_RPM_SCRIPT_TAGS = {"%pre": "PREIN", "%post": "POSTIN", "%preun": "PREUN",
                    "%postun": "POSTUN", "%pretrans": "PRETRANS",
                    "%posttrans": "POSTTRANS", "%verifyscript": "VERIFYSCRIPT"}


def _rendered(driver, fmt):
    from renderers import render
    return render(driver, fmt)


def _rpm_expected(driver):
    from renderers import package_name
    spec = _rendered(driver, "rpm").replace("%{name}", package_name(driver))
    files = {}
    for m in re.finditer(r"^install\s+-D\s+-m\s+\d+\s+%\{_sourcedir\}/(\S+)\s+%\{buildroot\}(\S+)\s*$", spec, re.M):
        files[m.group(2)] = m.group(1)
    sections = set(_RPM_SCRIPT_TAGS) | {"%description", "%prep", "%build", "%install", "%check",
                                         "%clean", "%files", "%changelog", "%package", "%trigger",
                                         "%triggerin", "%triggerun", "%triggerpostun", "%filetriggerin"}
    scripts, current, body = {}, None, []
    for line in spec.splitlines() + ["%changelog"]:
        words = line.split()
        if words and words[0] in sections:
            if current is not None:
                scripts[_RPM_SCRIPT_TAGS[current]] = "\n".join(body).strip()
            current, body = (words[0] if words[0] in _RPM_SCRIPT_TAGS else None), []
        elif current is not None:
            body.append(line)
    return files, scripts


def _rpm_actual_scripts(artifact):
    out = {}
    for tag in _RPM_SCRIPT_TAGS.values():
        v = subprocess.check_output(["rpm", "-qp", "--nosignature", "--qf", "%%{%s}" % tag, artifact],
                                    stderr=subprocess.DEVNULL).decode("utf-8", "replace")
        if v.strip() != "(none)":
            out[tag] = v.strip()
    trig = subprocess.check_output(["rpm", "-qp", "--nosignature", "--triggers", artifact],
                                   stderr=subprocess.DEVNULL).decode("utf-8", "replace").strip()
    if trig:
        out["TRIGGERS"] = trig
    return out


def _deb_expected(driver, fmt):
    import build
    from renderers import package_name
    name = package_name(driver)
    files = {p.dest: p.src for p in driver.payloads[fmt]}
    for dest, src, _mode in build.deb_extra_files(name):
        files[dest] = src
    return files, build.deb_control_scripts(name, driver.payloads[fmt])


def _deb_actual_scripts(artifact, workdir):
    ctrl = workdir.rstrip("/") + ".control"
    subprocess.check_call(["dpkg-deb", "-e", artifact, ctrl])
    try:
        out = {}
        for n in sorted(os.listdir(ctrl)):
            pth = os.path.join(ctrl, n)
            if not stat.S_ISREG(os.lstat(pth).st_mode):
                out[n] = None
                continue
            if n != "control":
                with open(pth, encoding="utf-8", errors="replace") as fh:
                    out[n] = fh.read()
        return out
    finally:
        shutil.rmtree(ctrl, ignore_errors=True)


def _msi_expected(driver):
    wxs = _rendered(driver, "msi")
    files = {}
    for m in re.finditer(r"<File\b[^>]*?\bName=\"([^\"]+)\"[^>]*?\bSource=\"([^\"]+)\"", wxs):
        files[m.group(1)] = html.unescape(m.group(2))
    actions = {}
    for m in re.finditer(r"<CustomAction\b(.*?)/>", wxs, re.S):
        attrs = dict(re.findall(r"(\w+)=(?:\"([^\"]*)\"|'([^']*)')", m.group(1)) and
                     [(k, a or b) for k, a, b in re.findall(r"(\w+)=(?:\"([^\"]*)\"|'([^']*)')", m.group(1))])
        actions[attrs["Id"]] = html.unescape(attrs.get("ExeCommand", ""))
    return files, actions


# ---- #69 review follow-up: interpreters, triggers, modes, MSI tables ---------

# Interpreter tag of each rpm script tag. The builder writes plain `%post`
# sections (no -p), which rpmbuild records as /bin/sh.
_RPM_PROG_TAGS = {t: t + "PROG" for t in _RPM_SCRIPT_TAGS.values()}
_RPM_DEFAULT_PROG = "/bin/sh"
# Script and trigger tags the builder never generates. Any value fails. The
# *UNTRANS tags exist only in rpm >= 4.20; a local rpm that does not know a
# tag cannot read it, and the gate reports that as a limit, not a pass.
_RPM_FORBIDDEN_TAGS = ("PREUNTRANS", "POSTUNTRANS", "PREUNTRANSPROG", "POSTUNTRANSPROG",
                       "FILETRIGGERSCRIPTS", "FILETRIGGERSCRIPTPROG",
                       "TRANSFILETRIGGERSCRIPTS", "TRANSFILETRIGGERSCRIPTPROG")


def rpm_header_tags(artifact):
    """Tag numbers in the signature and main headers of an rpm, read from the
    file itself (lead 96 bytes, then two headers: magic 8eade801, 4 reserved
    bytes, index count, data size, 16-byte index entries, data; the signature
    header is padded to 8 bytes). Independent of the local rpm version."""
    import struct
    with open(artifact, "rb") as f:
        b = f.read()
    if b[:4] != b"\xed\xab\xee\xdb":
        raise ManifestError("%s: not an rpm (bad lead magic)" % artifact)
    off, tags = 96, []
    for n in range(2):
        if b[off:off + 4] != b"\x8e\xad\xe8\x01":
            raise ManifestError("%s: bad rpm header magic" % artifact)
        nindex, hsize = struct.unpack(">II", b[off + 8:off + 16])
        if nindex > 100000 or hsize > len(b):
            raise ManifestError("%s: implausible rpm header size" % artifact)
        for i in range(nindex):
            tags.append((n, struct.unpack(">I", b[off + 16 + 16 * i:off + 20 + 16 * i])[0]))
        off += 16 + 16 * nindex + hsize
        if n == 0:
            off += (8 - off % 8) % 8
    return tags


def unknown_rpm_header_tags(artifact):
    """Main-header tag numbers that the local rpm library cannot name. Such a
    tag (for example a newer rpm's PREUNTRANS script) cannot be checked, so
    it is a failure, never a pass. Fails closed if the rpm module is missing."""
    try:
        import rpm as _rpm
    except ImportError:
        raise ManifestError("python rpm module not available (install python3-rpm): "
                            "rpm header tags cannot be checked")
    known = set(_rpm.tagnames)
    # 1000..: header tags; 100..: region/i18n bookkeeping tags (HEADERIMAGE etc).
    return sorted({t for h, t in rpm_header_tags(artifact) if h == 1 and t not in known and t >= 1000})


def _rpm_known_tags():
    out = subprocess.check_output(["rpm", "--querytags"], stderr=subprocess.DEVNULL)
    return set(out.decode("utf-8", "replace").split())


def _rpm_expected_meta(driver):
    """Interpreters and file modes that the rendered spec produces."""
    from renderers import package_name
    spec = _rendered(driver, "rpm").replace("%{name}", package_name(driver))
    modes = {}
    for m in re.finditer(r"^install\s+-D\s+-m\s+(\d+)\s+%\{_sourcedir\}/\S+\s+%\{buildroot\}(\S+)\s*$", spec, re.M):
        modes[m.group(2)] = int(m.group(1), 8)
    progs = {}
    for line in spec.splitlines():
        words = line.split()
        if words and words[0] in _RPM_SCRIPT_TAGS:
            prog = words[words.index("-p") + 1] if "-p" in words else _RPM_DEFAULT_PROG
            progs[_RPM_PROG_TAGS[_RPM_SCRIPT_TAGS[words[0]]]] = prog
    filetriggers = bool(re.search(r"^%(trans)?filetrigger", spec, re.M))
    # Issue #908: the directories the spec owns with %dir.
    dirs = set(re.findall(r"^%dir\s+(\S+)\s*$", spec, re.M))
    return {"modes": modes, "progs": progs, "filetriggers": filetriggers, "dirs": dirs}


def _rpm_query(artifact, fmt):
    return subprocess.check_output(["rpm", "-qp", "--nosignature", "--qf", fmt, artifact],
                                   stderr=subprocess.DEVNULL).decode("utf-8", "replace")


def _rpm_actual_meta(artifact):
    known = _rpm_known_tags()
    progs = {}
    for tag in _RPM_PROG_TAGS.values():
        v = _rpm_query(artifact, "%%{%s}" % tag).strip()
        if v != "(none)":
            progs[tag] = v
    forbidden, unknown = {}, []
    for tag in _RPM_FORBIDDEN_TAGS:
        if tag not in known:
            unknown.append(tag)
            continue
        v = _rpm_query(artifact, "[%%{%s}\n]" % tag).strip()
        if v and v != "(none)":
            forbidden[tag] = v
    ft = subprocess.check_output(["rpm", "-qp", "--nosignature", "--filetriggers", artifact],
                                 stderr=subprocess.DEVNULL).decode("utf-8", "replace").strip()
    caps = {}
    if "FILECAPS" in known:
        for line in _rpm_query(artifact, "[%{FILECAPS}\t%{FILENAMES}\n]").splitlines():
            cap, _, path = line.partition("\t")
            if cap.strip() and cap.strip() != "(none)":
                caps[path] = cap.strip()
    else:
        unknown.append("FILECAPS")
    files = {}
    for line in _rpm_query(artifact, "[%{FILEMODES:octal}\t%{FILEUSERNAME}\t%{FILEGROUPNAME}\t%{FILENAMES}\n]").splitlines():
        if line.strip():
            mode, user, group, path = line.split("\t", 3)
            files[path] = (int(mode, 8), user, group)
    return {"progs": progs, "forbidden": forbidden, "unknown_tags": unknown,
            "filetriggers": ft, "files": files, "caps": caps}


def _owner_mode_problems(path, mode, user, group, want_mode=None):
    """Fail on a wrong owner, setuid/setgid/sticky or world-write bits, or a
    mode other than the builder's (when the builder sets one)."""
    out = []
    perm = mode & 0o7777
    if (user, group) != ("root", "root"):
        out.append("%s is owned by %s:%s, not root:root" % (path, user, group))
    if perm & 0o7000:
        out.append("%s has setuid/setgid/sticky bits (mode %04o)" % (path, perm))
    if perm & 0o002:
        out.append("%s is world-writable (mode %04o)" % (path, perm))
    if want_mode is not None and perm != want_mode:
        out.append("%s has mode %04o, the builder sets %04o" % (path, perm, want_mode))
    return out


def check_rpm_meta(expected, actual):
    failures = []
    for tag in sorted(set(expected["progs"]) | set(actual["progs"])):
        want, got = expected["progs"].get(tag), actual["progs"].get(tag)
        if want != got:
            failures.append("rpm interpreter %s is %r, the builder produces %r" % (tag, got, want))
    for tag, v in sorted(actual["forbidden"].items()):
        failures.append("rpm %s present but not generated by the builder: %s" % (tag, v[:80]))
    # The builder sets no file capabilities, so any capability set fails.
    for path, cap in sorted(actual.get("caps", {}).items()):
        failures.append("rpm member %s has file capabilities %r; the builder sets none" % (path, cap))
    if actual["filetriggers"] and not expected["filetriggers"]:
        failures.append("rpm file triggers present but not generated by the builder")
    for path, (mode, user, group) in sorted(actual["files"].items()):
        if stat.S_ISDIR(mode) and path in expected.get("dirs", ()):
            # A directory the spec owns with %dir (Issue #908).
            failures += _owner_mode_problems(path, mode, user, group, 0o755)
            continue
        if not stat.S_ISREG(mode):
            failures.append("rpm member %s is not a regular file" % path)
            continue
        if path not in expected["modes"]:
            continue   # reported as "file not produced by the builder" elsewhere
        failures += _owner_mode_problems(path, mode, user, group, expected["modes"][path])
    return failures


_PERM_BITS = (("r", 0o400), ("w", 0o200), ("x", 0o100), ("r", 0o040), ("w", 0o020), ("x", 0o010),
              ("r", 0o004), ("w", 0o002), ("x", 0o001))


def _perm_to_mode(perm):
    """'-rwsr-xr-x' -> st_mode bits (type plus permission and special bits)."""
    mode = {"-": stat.S_IFREG, "d": stat.S_IFDIR}.get(perm[0], 0)
    for i, (ch, bit) in enumerate(_PERM_BITS):
        c = perm[1 + i]
        if c in (ch, "s", "t"):
            mode |= bit
    if perm[3] in "sS":
        mode |= 0o4000
    if perm[6] in "sS":
        mode |= 0o2000
    if perm[9] in "tT":
        mode |= 0o1000
    return mode


def _tar_listing(text):
    """Parse `tar tv` style lines (dpkg-deb -c) into {path: (mode, user, group)}."""
    out = {}
    for line in text.splitlines():
        if not line.strip():
            continue
        perm, owner, rest = line.split(None, 2)
        path = rest.split(None, 3)[-1]
        user, _, group = owner.partition("/")
        out["/" + path[2:] if path.startswith("./") else path] = (_perm_to_mode(perm), user, group)
    return out


def _deb_expected_meta(driver, fmt):
    import build
    from renderers import package_name
    modes = {p.dest: int(p.mode, 8) for p in driver.payloads[fmt]}
    for dest, _src, mode in build.deb_extra_files(package_name(driver)):
        modes[dest] = mode
    scripts = {"/" + n: build.deb_control_mode(n)
               for n in build.deb_control_scripts(package_name(driver), driver.payloads[fmt])}
    return {"modes": modes, "control_modes": scripts}


def _deb_actual_meta(artifact):
    data = subprocess.check_output(["dpkg-deb", "-c", artifact]).decode("utf-8", "replace")
    p1 =subprocess.Popen(["dpkg-deb", "--ctrl-tarfile", artifact], stdout=subprocess.PIPE)
    ctrl = subprocess.check_output(["tar", "tvf", "-"], stdin=p1.stdout)
    p1.stdout.close()
    if p1.wait() != 0:
        raise ManifestError("dpkg-deb --ctrl-tarfile failed for %s" % artifact)
    return {"data": _tar_listing(data), "control": _tar_listing(ctrl.decode("utf-8", "replace"))}


def check_deb_meta(expected, actual):
    failures = []
    for path, (mode, user, group) in sorted(actual["data"].items()):
        if stat.S_ISDIR(mode):
            failures += _owner_mode_problems(path + "/" if not path.endswith("/") else path, mode, user, group)
        elif path in expected["modes"]:
            failures += _owner_mode_problems(path, mode, user, group, expected["modes"][path])
        else:
            failures += _owner_mode_problems(path, mode, user, group)
    for path, (mode, user, group) in sorted(actual["control"].items()):
        if path in ("/", ""):
            continue
        failures += ["control member " + f for f in
                     _owner_mode_problems(path, mode, user, group, expected["control_modes"].get(path))]
    return failures


# MSI CustomAction Type bits (Windows Installer SDK, "Custom Action Types").
_MSI_TYPE_EXE_IN_DIRECTORY = 34          # msidbCustomActionTypeExe | TypeDirectory
_MSI_EXECUTE = {"immediate": 0, "deferred": 1024, "rollback": 1280, "commit": 1536}
_MSI_RETURN = {"check": 0, "ignore": 64, "asyncWait": 128, "asyncNoWait": 192}
_MSI_NO_IMPERSONATE = 2048
_MSI_SEQUENCE_TABLES = ("InstallExecuteSequence", "InstallUISequence", "AdminExecuteSequence",
                        "AdminUISequence", "AdvtExecuteSequence")
# Rows that the WiX 5.0.2 extensions add when the wxs uses them. They are
# WiX toolset output, pinned here by the toolset version the build uses
# (packaging/proof/transcripts/installers-build-*.log). The CA code itself
# lives in the extension Binary streams. #82: each stream is bound by its
# SHA-256, pinned below for WiX 5.0.2. Wix4UtilCA_X64 holds the code of the
# deferred no-impersonate (LocalSystem) action
# Wix4CloseApplicationsDeferred_X64, so a stream with the right name and other
# bytes must fail. A WiX upgrade changes these hashes: update them from the
# new toolset build, in a separate reviewed change.
_WIX5_EXTENSIONS = {
    "<util:CloseApplication": {
        "actions": {"Wix4CloseApplications_X64": (1, "Wix4UtilCA_X64", "WixCloseApplications"),
                    "Wix4CloseApplicationsDeferred_X64": (3073, "Wix4UtilCA_X64", "WixCloseApplicationsDeferred"),
                    "Wix4CheckRebootRequired_X64": (65, "Wix4UtilCA_X64", "WixCheckRebootRequired")},
        "sequence": {("InstallExecuteSequence", "Wix4CloseApplications_X64"): "VersionNT > 400",
                     ("InstallExecuteSequence", "Wix4CheckRebootRequired_X64"): 'NOT REMOVE~="ALL" AND VersionNT > 400'},
        "binaries": {"Wix4UtilCA_X64": "7aacd4c18710e9bc4ff2034895a0a0c8f80f21809fb177d520e93f7688216e6d"},
        "tables": {"Wix4CloseApplication"},
        "doaction": set(),
    },
    "<ui:WixUI": {
        "actions": {"WixUIPrintEula_X64": (65, "WixUiCa_X64", "PrintEula")},
        "sequence": {},
        "binaries": {"WixUiCa_X64": "9d6745913a51d4c6749a4119f87da410cb226c45a72d6dbc3231efe5b928f491",
                     "WixUI_Bmp_Banner": "92b3a0a230bbc2fa58e67e9ea3c4ac4e5296e3fe957049d3d24ed536409b1008",
                     "WixUI_Bmp_Dialog": "ab097eab826add34f1f44d4fa1bf7ba93374640da04a6abd2684ce1037b23671",
                     "WixUI_Ico_Exclam": "593f94ef1405422b3e453f4422b22c990d84303668d60344c6fd257318e92428",
                     "WixUI_Ico_Info": "9ae4a96bf2a349667e844acc1e2ac4f89361a6182268438f4d063df3a6fc47bc",
                     "WixUI_Bmp_New": "4f92e804a11453382ebff7fb0958879bae88fe3366306911dec9d811cd306eed",
                     "WixUI_Bmp_Up": "573e3260eed63604f24f6f10ce5294e25e22fda9e5bfd9010134de6e684bab98"},
        "tables": {"ControlEvent", "Control", "CheckBox", "ListBox", "ControlCondition", "Dialog",
                   "TextStyle", "RadioButton", "EventMapping", "UIText", "InstallUISequence",
                   "AdminUISequence"},
        "doaction": {"WixUIPrintEula_X64"},
    },
}
# Tables every WiX package of this shape has. Any other table must be
# declared by an element in the rendered wxs (see _MSI_ELEMENT_TABLES), so a
# Registry, ServiceInstall, SelfReg, Shortcut or similar table that the
# builder did not ask for fails the gate.
_MSI_BASE_TABLES = {"_SummaryInformation", "_ForceCodepage", "_Validation", "Property", "Upgrade",
                    "LaunchCondition", "Directory", "File", "Component", "CreateFolder", "CustomAction",
                    "Feature", "FeatureComponents", "Binary", "AdminExecuteSequence",
                    "AdvtExecuteSequence", "InstallExecuteSequence", "Media", "MsiFileHash"}
_MSI_ELEMENT_TABLES = {"<Environment": "Environment", "<RegistryValue": "Registry",
                       "<RegistryKey": "Registry", "<ServiceInstall": "ServiceInstall",
                       "<ServiceControl": "ServiceControl", "<Shortcut": "Shortcut",
                       "<IniFile": "IniFile", "<RemoveFile": "RemoveFile"}


def _xml_attrs(text):
    return {k: html.unescape(a or b) for k, a, b in re.findall(r"(\w+)=(?:\"([^\"]*)\"|'([^']*)')", text)}


def _msi_expected_tables(driver):
    """Every CustomAction row (Type, Source, Target), every sequence row that
    runs a custom action, the Environment rows, and the allowed table set."""
    wxs = _rendered(driver, "msi")
    actions, sequence, doaction, binaries = {}, {}, set(), {}
    tables = set(_MSI_BASE_TABLES)
    for m in re.finditer(r"<CustomAction\b(.*?)/>", wxs, re.S):
        a = _xml_attrs(m.group(1))
        if set(a) - {"Id", "Directory", "ExeCommand", "Execute", "Impersonate", "Return"} or \
                "Directory" not in a or "ExeCommand" not in a:
            raise ManifestError("custom action %s uses a form the gate cannot compute" % a.get("Id"))
        t = _MSI_TYPE_EXE_IN_DIRECTORY + _MSI_EXECUTE[a.get("Execute", "immediate")] + _MSI_RETURN[a.get("Return", "check")]
        if a.get("Impersonate", "yes") == "no":
            t += _MSI_NO_IMPERSONATE
        actions[a["Id"]] = (t, a["Directory"], a["ExeCommand"])
    for block in re.finditer(r"<(%s)>(.*?)</\1>" % "|".join(_MSI_SEQUENCE_TABLES), wxs, re.S):
        for m in re.finditer(r"<Custom\b(.*?)/>", block.group(2), re.S):
            a = _xml_attrs(m.group(1))
            sequence[(block.group(1), a["Action"])] = a.get("Condition", "")
    for marker, ext in _WIX5_EXTENSIONS.items():
        if marker in wxs:
            actions.update(ext["actions"])
            sequence.update(ext["sequence"])
            doaction |= ext["doaction"]
            binaries.update(ext["binaries"])
            tables |= ext["tables"]
    for marker, table in _MSI_ELEMENT_TABLES.items():
        if marker in wxs:
            tables.add(table)
    env = {}
    for m in re.finditer(r"<Component\b[^>]*\bId=\"([^\"]+)\"(.*?)</Component>", wxs, re.S):
        for e in re.finditer(r"<Environment\b(.*?)/>", m.group(2), re.S):
            a = _xml_attrs(e.group(1))
            prefix = {"set": "=", "create": "+", "remove": "!"}[a.get("Action", "set")]
            if a.get("Permanent", "no") == "no":
                prefix += "-"
            if a.get("System", "no") == "yes":
                prefix += "*"
            value = {"all": "%s", "last": "[~];%s", "first": "%s;[~]"}[a.get("Part", "all")] % a["Value"]
            env[a["Id"]] = (prefix + a["Name"], value, m.group(1))
    return {"actions": actions, "sequence": sequence, "doaction": doaction, "binaries": binaries,
            "tables": tables, "environment": env}


# ---- #75: Directory, Component, File, FeatureComponents, Property, Upgrade --

_WXS_NS = "{http://wixtoolset.org/schemas/v4/wxs}"
# Rows WiX 5.0.2 always adds for this package shape (perMachine Package,
# MajorUpgrade, WixUI_FeatureTree with util:CloseApplication), pinned by the
# toolset version the build uses. Everything else must come from the wxs.
_WIX5_FIXED_DIRECTORIES = {"TARGETDIR": ("", "SourceDir")}
_WIX5_STANDARD_DIRECTORIES = {"ProgramFiles64Folder": "PFiles64"}
_WIX5_WIXUI_PROPERTIES = {"DefaultUIFont": "WixUI_Font_Normal", "ErrorDialog": "ErrorDlg",
                          "WixUIRMOption": "UseRM"}
_WIX5_SECURE_CUSTOM_PROPERTIES = ("BURNMSIMODIFY;BURNMSIREPAIR;BURNMSIUNINSTALL;"
                                  "WIX_DOWNGRADE_DETECTED;WIX_UPGRADE_DETECTED")
_MSI_LANGUAGE_DEFAULT = "1033"
_GUID = r"\{[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\}"


def _long_name(default_dir):
    """MSI short|long name pair -> the long name (target part before ':')."""
    target = default_dir.split(":", 1)[0]
    return target.split("|", 1)[-1]


def msi_expected_layout(driver):
    """Directory, Component, File, FeatureComponents, Property and Upgrade rows
    the rendered wxs declares, plus the install path of every file. A form the
    gate cannot compute raises, so the check fails closed."""
    import xml.etree.ElementTree as ET
    root = ET.fromstring(_rendered(driver, "msi"))
    pkg = root.find(_WXS_NS + "Package")
    if pkg is None:
        raise ManifestError("rendered wxs has no <Package>")
    local = lambda e: e.tag.split("}", 1)[-1]
    dirs = dict(_WIX5_FIXED_DIRECTORIES)

    def walk_dir(elem, parent):
        for child in elem:
            if local(child) == "Directory":
                dirs[child.get("Id")] = (parent, child.get("Name"))
                walk_dir(child, child.get("Id"))
            elif local(child) == "StandardDirectory":
                raise ManifestError("nested StandardDirectory is not supported by the gate")
    for sd in pkg.iter(_WXS_NS + "StandardDirectory"):
        sid = sd.get("Id")
        if sid not in _WIX5_STANDARD_DIRECTORIES:
            raise ManifestError("StandardDirectory %s is not pinned in the gate" % sid)
        dirs[sid] = ("TARGETDIR", _WIX5_STANDARD_DIRECTORIES[sid])
        walk_dir(sd, sid)

    def path_of(did):
        parts = []
        while did and did != "TARGETDIR":
            parent, name = dirs[did]
            parts.append(name)
            did = parent
        return "/".join(reversed(parts))

    components, files, paths = {}, {}, {}
    for c in pkg.iter(_WXS_NS + "Component"):
        cid, did = c.get("Id"), c.get("Directory")
        if did not in dirs:
            raise ManifestError("component %s uses undeclared directory %s" % (cid, did))
        key = ""
        for f in c.findall(_WXS_NS + "File"):
            files[f.get("Id")] = (cid, f.get("Name"))
            paths[path_of(did) + "/" + f.get("Name")] = html.unescape(f.get("Source"))
            if f.get("KeyPath") == "yes":
                key = f.get("Id")
        components[cid] = (did, key, "{%s}" % c.get("Guid").upper())
    feature_components = set()
    for feat in pkg.iter(_WXS_NS + "Feature"):
        for ref in feat.findall(_WXS_NS + "ComponentRef"):
            feature_components.add((feat.get("Id"), ref.get("Id")))
    props = {p.get("Id"): p.get("Value") for p in pkg.iter(_WXS_NS + "Property")}
    if pkg.get("Scope") != "perMachine":
        raise ManifestError("Package Scope %r is not supported by the gate" % pkg.get("Scope"))
    upgrade_code = "{%s}" % pkg.get("UpgradeCode").upper()
    props.update({"ALLUSERS": "1", "Manufacturer": pkg.get("Manufacturer"),
                  "ProductName": pkg.get("Name"), "UpgradeCode": upgrade_code,
                  "ProductLanguage": pkg.get("Language", _MSI_LANGUAGE_DEFAULT)})
    if "<ui:WixUI" in _rendered(driver, "msi"):
        props.update(_WIX5_WIXUI_PROPERTIES)
    major = pkg.find(_WXS_NS + "MajorUpgrade")
    if major is None or set(major.attrib) - {"DowngradeErrorMessage", "AllowSameVersionUpgrades"}:
        raise ManifestError("MajorUpgrade form not supported by the gate")
    props["SecureCustomProperties"] = _WIX5_SECURE_CUSTOM_PROPERTIES
    # ProductVersion: the package version with the build number as its third
    # field (SMARTWIRE_BUILD_NUMBER), so only major.minor come from the wxs.
    major_minor = re.escape(".".join(pkg.get("Version").split(".")[:2]))
    launch = {("NOT WIX_DOWNGRADE_DETECTED", major.get("DowngradeErrorMessage"))}
    return {"directories": dirs, "components": components, "files": files,
            "feature_components": feature_components, "properties": props,
            "product_version": r"%s\.\d{1,5}" % major_minor, "upgrade_code": upgrade_code,
            "allow_same_version": major.get("AllowSameVersionUpgrades") == "yes",
            "launch": launch, "paths": paths}


def _msi_actual_layout(artifact):
    rows = lambda t: _msi_rows(artifact, t)
    return {
        "directories": {r[0]: (r[1] if len(r) > 1 else "", _long_name(r[2] if len(r) > 2 else ""))
                        for r in rows("Directory")},
        "components": {r[0]: (r[2], r[5] if len(r) > 5 else "", r[1]) for r in rows("Component")},
        "files": {r[0]: (r[1], _long_name(r[2])) for r in rows("File")},
        "feature_components": {(r[0], r[1]) for r in rows("FeatureComponents")},
        "properties": {r[0]: r[1] if len(r) > 1 else "" for r in rows("Property")},
        "upgrade": [tuple(r + [""] * (7 - len(r)))[:7] for r in rows("Upgrade")],
        "launch": {(r[0], r[1] if len(r) > 1 else "") for r in rows("LaunchCondition")},
    }


def check_msi_layout(expected, actual):
    failures = []
    for name in ("directories", "components", "files"):
        want, got = expected[name], actual[name]
        for k in sorted(set(want) | set(got)):
            if k not in want:
                failures.append("MSI %s row %s not declared by the builder's wxs" % (name, k))
            elif k not in got:
                failures.append("MSI %s row %s missing" % (name, k))
            elif want[k] != got[k]:
                failures.append("MSI %s row %s is %r, the builder produces %r" % (name, k, got[k], want[k]))
    for fc in sorted(actual["feature_components"] ^ expected["feature_components"]):
        side = "not declared by the builder's wxs" if fc in actual["feature_components"] else "missing"
        failures.append("MSI FeatureComponents row %s %s" % (fc, side))
    want, got = expected["properties"], actual["properties"]
    pv = got.get("ProductVersion", "")
    if not re.fullmatch(expected["product_version"], pv):
        failures.append("MSI ProductVersion %r does not match the builder (%s)" % (pv, expected["product_version"]))
    if not re.fullmatch(_GUID, got.get("ProductCode", "")):
        failures.append("MSI ProductCode %r is not a GUID" % got.get("ProductCode"))
    for k in sorted(set(want) | set(got) - {"ProductVersion", "ProductCode"}):
        if k not in want:
            failures.append("MSI Property %s not declared by the builder's wxs" % k)
        elif got.get(k) != want[k]:
            failures.append("MSI Property %s is %r, the builder produces %r" % (k, got.get(k), want[k]))
    code = expected["upgrade_code"]
    # MajorUpgrade as WiX 5.0.2 writes it: an upgrade row for every version
    # up to ProductVersion (attributes 513 = MigrateFeatures 1 +
    # VersionMaxInclusive 512 with AllowSameVersionUpgrades, else 1) and a
    # detect-only downgrade row (attributes 2 = OnlyDetect).
    want_upgrade = sorted([(code, "", pv, "", "513" if expected["allow_same_version"] else "1", "", "WIX_UPGRADE_DETECTED"),
                           (code, pv, "", "", "2", "", "WIX_DOWNGRADE_DETECTED")])
    if sorted(actual["upgrade"]) != want_upgrade:
        failures.append("MSI Upgrade rows %r, the builder produces %r" % (sorted(actual["upgrade"]), want_upgrade))
    for lc in sorted(actual["launch"] ^ expected["launch"]):
        side = "not declared by the builder's wxs" if lc in actual["launch"] else "missing"
        failures.append("MSI LaunchCondition %r %s" % (lc[0], side))
    return failures


def _msi_rows(artifact, table):
    # msiinfo writes the streams of some tables (Binary, Icon) into its
    # working directory: run it in a throwaway directory, never the caller's.
    tmp = tempfile.mkdtemp(prefix="smartwire-msiinfo-")
    try:
        rows = subprocess.check_output(["msiinfo", "export", os.path.abspath(artifact), table],
                                       cwd=tmp).decode("utf-8", "replace").splitlines()[3:]
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return [r.split("\t") for r in rows if r.strip()]


_MSI_STREAM_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_.]{0,71}$")


def _msi_binary_hashes(artifact, rows):
    """{Binary row name: SHA-256 of its stream} (#82). Each stream is read with
    `msiinfo extract`; a row whose stream cannot be read maps to None, which
    never equals a pinned hash."""
    out = {}
    for r in rows:
        name = r[0]
        stream = r[1].strip() if len(r) > 1 else ""
        if not _MSI_STREAM_NAME.match(name) or stream != "Binary." + name:
            out[name] = None
            continue
        try:
            data = subprocess.check_output(["msiinfo", "extract", os.path.abspath(artifact), stream],
                                           stderr=subprocess.DEVNULL)
        except subprocess.CalledProcessError:
            out[name] = None
            continue
        out[name] = hashlib.sha256(data).hexdigest()
    return out


def _msi_actual_tables(artifact):
    if shutil.which("msiinfo") is None:
        raise ManifestError("msiinfo not found (part of msitools) -- needed to read the MSI tables")
    tables = set(subprocess.check_output(["msiinfo", "tables", artifact]).decode("utf-8", "replace").split())
    actions = {r[0]: (int(r[1]), r[2] if len(r) > 2 else "", r[3] if len(r) > 3 else "")
               for r in _msi_rows(artifact, "CustomAction")}
    sequence = {}
    for t in _MSI_SEQUENCE_TABLES:
        if t in tables:
            for r in _msi_rows(artifact, t):
                if r[0] in actions:
                    sequence[(t, r[0])] = r[1] if len(r) > 1 else ""
    doaction = set()
    if "ControlEvent" in tables:
        doaction = {r[3] for r in _msi_rows(artifact, "ControlEvent") if len(r) > 3 and r[2] == "DoAction"}
    binaries = _msi_binary_hashes(artifact, _msi_rows(artifact, "Binary")) if "Binary" in tables else {}
    env = {}
    if "Environment" in tables:
        env = {r[0]: (r[1], r[2], r[3]) for r in _msi_rows(artifact, "Environment")}
    return {"actions": actions, "sequence": sequence, "doaction": doaction, "binaries": binaries,
            "tables": tables, "environment": env}


def check_msi_tables(expected, actual):
    failures = []
    for k in sorted(set(actual["actions"]) | set(expected["actions"])):
        want, got = expected["actions"].get(k), actual["actions"].get(k)
        if want is None:
            failures.append("custom action %s not generated by the builder" % k)
        elif got is None:
            failures.append("custom action %s missing" % k)
        else:
            for i, field in enumerate(("Type", "Source", "Target")):
                if want[i] != got[i]:
                    failures.append("custom action %s %s is %r, the builder produces %r" % (k, field, got[i], want[i]))
    for k in sorted(set(actual["sequence"]) | set(expected["sequence"])):
        want, got = expected["sequence"].get(k), actual["sequence"].get(k)
        if want is None:
            failures.append("%s schedules custom action %s, the builder does not" % k)
        elif got is None:
            failures.append("%s does not schedule custom action %s" % k)
        elif want != got:
            failures.append("%s condition of %s is %r, the builder produces %r" % (k[0], k[1], got, want))
    for a in sorted(actual["doaction"] - expected["doaction"]):
        failures.append("ControlEvent DoAction %s not generated by the builder" % a)
    for b in sorted(set(actual["binaries"]) - set(expected["binaries"])):
        failures.append("Binary stream %s not generated by the builder" % b)
    for b in sorted(set(actual["binaries"]) & set(expected["binaries"])):
        got = actual["binaries"][b]
        if got != expected["binaries"][b]:
            failures.append("Binary stream %s has SHA-256 %s, the pinned WiX 5.0.2 value is %s"
                            % (b, got or "(unreadable)", expected["binaries"][b]))
    for t in sorted(actual["tables"] - expected["tables"]):
        failures.append("MSI table %s not declared by the builder's wxs" % t)
    for k in sorted(set(actual["environment"]) | set(expected["environment"])):
        want, got = expected["environment"].get(k), actual["environment"].get(k)
        if want != got:
            failures.append("Environment row %s is %r, the builder produces %r" % (k, got, want))
    return failures


def _walk_files(workdir):
    """All regular files under workdir as relative paths; a symlink, device,
    FIFO or socket is a failure (#69: payload resolution never follows links)."""
    files, bad = [], []
    for root, dirs, names in os.walk(workdir):
        for n in dirs + names:
            pth = os.path.join(root, n)
            mode = os.lstat(pth).st_mode
            rel = os.path.relpath(pth, workdir)
            if stat.S_ISDIR(mode):
                continue
            if stat.S_ISREG(mode):
                files.append(rel)
            else:
                bad.append(rel)
    return files, bad


UNVERIFIED_PREFIX = "UNVERIFIED: "


def inspect(driver, fmt, artifact_path):
    """Extract the artifact and bind every shipped file and install-time script.

    Returns (failures, shipped) where shipped is a list of (dest, repo_src,
    sha256 of the extracted file). The caller decides how to compare each
    repo_src (git-tracked file, local build output, or UNVERIFIED).
    """
    failures, shipped = [], []
    workdir = tempfile.mkdtemp(prefix="smartwire-inspect-")
    try:
        _EXTRACTORS[fmt](artifact_path, workdir)
        actual, bad = _walk_files(workdir)
        failures += ["non-regular member in package: %s" % b for b in bad]
        if fmt in ("rpm", "deb"):
            files, scripts = (_rpm_expected(driver) if fmt == "rpm" else _deb_expected(driver, fmt))
            got = {"/" + a: a for a in actual}
            for extra in sorted(set(got) - set(files)):
                failures.append("file not produced by the builder: %s" % extra)
            for dest in sorted(files):
                if dest not in got:
                    failures.append("MISSING in artifact: %s" % dest)
                else:
                    shipped.append((dest, files[dest], _sha256(os.path.join(workdir, got[dest]))))
            have = _rpm_actual_scripts(artifact_path) if fmt == "rpm" else _deb_actual_scripts(artifact_path, workdir)
            for k in sorted(set(have) | set(scripts)):
                want, is_ = scripts.get(k), have.get(k)
                if fmt == "deb" and is_ is None and k in have:
                    failures.append("maintainer script %s is not a regular file" % k)
                elif want is None:
                    failures.append("install-time script %s not generated by the builder" % k)
                elif is_ is None:
                    failures.append("install-time script %s missing" % k)
                elif (is_.strip() if fmt == "rpm" else is_) != (want.strip() if fmt == "rpm" else want):
                    failures.append("install-time script %s differs from the builder output" % k)
            if fmt == "rpm":
                # A forbidden tag the local rpm cannot read by name (rpm >= 4.20
                # *UNTRANS) is caught by number: any main-header tag the rpm
                # library cannot name fails.
                meta = _rpm_actual_meta(artifact_path)
                failures += check_rpm_meta(_rpm_expected_meta(driver), meta)
                failures += ["rpm header carries tag %d, unknown to the local rpm library; "
                             "it cannot be checked" % t for t in unknown_rpm_header_tags(artifact_path)]
            else:
                failures += check_deb_meta(_deb_expected_meta(driver, fmt), _deb_actual_meta(artifact_path))
        elif fmt == "msi":
            # #75: match every file by its full install path (Directory chain
            # of its Component), not by basename.
            layout = msi_expected_layout(driver)
            want = layout["paths"]
            got = set(actual)
            for extra in sorted(got - set(want)):
                failures.append("file not produced by the builder: %s" % extra)
            for rel in sorted(want):
                if rel not in got:
                    failures.append("MISSING in artifact: %s" % rel)
                else:
                    shipped.append((rel, want[rel], _sha256(os.path.join(workdir, rel))))
            failures += check_msi_tables(_msi_expected_tables(driver), _msi_actual_tables(artifact_path))
            failures += check_msi_layout(layout, _msi_actual_layout(artifact_path))
        elif fmt == "pkg":
            # #82: payload, scripts, PackageInfo and Distribution, read
            # without pkgutil (see read_pkg).
            f, shipped = _pkg_inspect(driver, artifact_path)
            failures += f
        else:
            raise ManifestError("inspect() does not support format %r" % fmt)
    finally:
        shutil.rmtree(workdir, ignore_errors=True)
    return failures, shipped


def verify(driver_key, fmt, artifact_path, manifest_path=_DEFAULT_MANIFEST, strict=True):
    """Returns (ok: bool, message: str). Never raises for a verification
    failure — only for a genuinely broken invocation (bad driver/format)."""
    drivers = load_manifest(manifest_path)
    if driver_key not in drivers:
        raise ManifestError("unknown driver %r" % driver_key)
    driver = drivers[driver_key]
    payloads = driver.payloads.get(fmt)
    if not payloads:
        raise ManifestError("driver %r has no payloads for format %r" % (driver_key, fmt))

    extractor = _EXTRACTORS.get(fmt)
    if extractor is None:
        raise ManifestError("no extractor implemented for format %r" % fmt)

    workdir = tempfile.mkdtemp(prefix="smartwire-verify-")
    try:
        resolve = extractor(artifact_path, workdir)
        mismatches = []
        missing = []
        for payload in payloads:
            source_path = os.path.join(_REPO_ROOT, payload.src)
            extracted_path = resolve(payload.dest)
            if not os.path.isfile(extracted_path):
                missing.append(payload.dest)
                continue
            source_hash = _sha256(source_path)
            extracted_hash = _sha256(extracted_path)
            if source_hash != extracted_hash:
                mismatches.append((payload.dest, source_hash, extracted_hash))
        problems, notes = [], []
        if fmt in ("rpm", "deb", "msi", "pkg"):
            # #69: bind the whole package, not only the manifest payloads. On a
            # build host every staged source is present, so each shipped file
            # is compared with its source on disk as well.
            problems, shipped = inspect(driver, fmt, artifact_path)
            notes = [p[len(UNVERIFIED_PREFIX):] for p in problems if p.startswith(UNVERIFIED_PREFIX)]
            problems = [p for p in problems if not p.startswith(UNVERIFIED_PREFIX)]
            if strict:
                problems += ["UNVERIFIED in --strict mode: " + n for n in notes]
                notes = []
            for dest, src, h in shipped:
                if _sha256(os.path.join(_REPO_ROOT, src)) != h:
                    problems.append("shipped file %s differs from %s" % (dest, src))
        if missing or mismatches or problems:
            lines = ["payload verification FAILED for %s %s (%s):" % (driver_key, fmt, artifact_path)]
            for pr in problems:
                lines.append("  " + pr)
            for dest in missing:
                lines.append("  MISSING in artifact: %s" % dest)
            for dest, src_h, art_h in mismatches:
                lines.append("  HASH MISMATCH: %s\n    source:   %s\n    artifact: %s" % (dest, src_h, art_h))
            return (False, "\n".join(lines))
        msg = ("payload verification OK for %s %s: %d file(s) match the source "
               "exactly%s." % (driver_key, fmt, len(payloads),
                               "; whole package and install-time scripts match the builder"
                               if fmt in ("rpm", "deb", "msi", "pkg") else ""))
        if notes:
            msg += "".join("\n  UNVERIFIED (not a pass; --strict fails): " + n for n in notes)
        return (True, msg)
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__,
                                  formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--driver", required=True)
    ap.add_argument("--format", dest="fmt", required=True, choices=["rpm", "deb", "msi", "pkg"])
    ap.add_argument("--artifact", required=True, help="path to the built artifact")
    ap.add_argument("--manifest", default=_DEFAULT_MANIFEST)
    ap.add_argument("--allow-unverified", action="store_true",
                    help="report checks the local tools cannot run as UNVERIFIED instead of failing")
    args = ap.parse_args(argv)

    if not os.path.isfile(args.artifact):
        print("no such artifact: %s" % args.artifact, file=sys.stderr)
        return 2

    try:
        ok, message = verify(args.driver, args.fmt, args.artifact, args.manifest, strict=not args.allow_unverified)
    except ManifestError as exc:
        print("verify error: %s" % exc, file=sys.stderr)
        return 2

    print(message)
    if ok is False:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
