#!/usr/bin/env python3
"""Create deterministic test archives without invoking tar."""
import io
import hashlib
import tarfile
import sys

def write(path, entries):
    with tarfile.open(path, "w:gz") as archive:
        for name, kind, value, mode in entries:
            item = tarfile.TarInfo(name)
            item.mode = mode
            if kind == "file":
                payload = value if isinstance(value, bytes) else value.encode()
                item.size = len(payload)
                archive.addfile(item, io.BytesIO(payload))
            elif kind == "dir":
                item.type = tarfile.DIRTYPE
                archive.addfile(item)
            elif kind == "link":
                item.type = tarfile.SYMTYPE
                item.linkname = value
                archive.addfile(item)

if __name__ == "__main__":
    # TSV rows: name, kind, value, octal mode. `hard` names its target.
    rows = []
    with open(sys.argv[2], encoding="utf-8") as source:
        for line in source:
            name, kind, value, mode = line.rstrip("\n").split("\t")
            rows.append((name, kind, value, int(mode, 8)))
    if not any(name == "pkg" for name, _, _, _ in rows):
        rows.insert(0, ("pkg", "dir", "", 0o755))
    with tarfile.open(sys.argv[1], "w:gz") as archive:
        for name, kind, value, mode in rows:
            item = tarfile.TarInfo(name)
            item.mode = mode
            if kind == "file":
                payload = value.encode()
                item.size = len(payload)
                archive.addfile(item, io.BytesIO(payload))
            elif kind == "dir":
                item.type = tarfile.DIRTYPE
                archive.addfile(item)
            elif kind == "link":
                item.type = tarfile.SYMTYPE
                item.linkname = value
                archive.addfile(item)
            elif kind == "hard":
                item.type = tarfile.LNKTYPE
                item.linkname = value
                archive.addfile(item)
            elif kind == "fifo":
                item.type = tarfile.FIFOTYPE
                archive.addfile(item)

def write_pins(path, kind, archive_path, archive_sha, manifest_json, file_sha, platform_key):
    import json
    if kind == "brew":
        data = {"schema": 1, "tools": {"fake": {"version": "1.0", "kind": "brew"}}}
    elif kind == "archive":
        manifest = json.loads(manifest_json)
        encoded = json.dumps(manifest, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode()
        cfg = {"url": "https://example.invalid/archive", "sha256": archive_sha, "strip": "pkg", "manifest": manifest, "manifest_sha256": hashlib.sha256(encoded).hexdigest()}
        data = {"schema": 1, "tools": {"fake": {"version": "1.0", "kind": "archive", "target": "pkgroot", "source": {"github": "owner/repo", "tag": "v{version}"}, "platforms": {platform_key: cfg}}}}
    else:
        cfg = {"url": "https://example.invalid/{tag}", "sha256": file_sha}
        data = {"schema": 1, "tools": {"fake": {"version": "1.0", "kind": "file", "target": "bin/fake", "executable": True, "source": {"github": "owner/repo", "tag": "v{version}"}, "platforms": {platform_key: cfg}}}}
    with open(path, "w", encoding="utf-8") as out:
        json.dump(data, out, separators=(",", ":"))
