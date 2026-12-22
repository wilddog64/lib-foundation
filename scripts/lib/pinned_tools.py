#!/usr/bin/env python3
"""Verify and transactionally install schema-1 pinned tools."""
import fcntl
import hashlib
import json
import os
import platform
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import zlib

LOCK_WAIT_SECONDS = 60
NAME = re.compile(r"^[a-z0-9][a-z0-9@+._-]*$")
VERSION = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]*$")
PART = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]*$")
HEX = re.compile(r"^[0-9a-f]{64}$")
URL = re.compile(r"^https://[A-Za-z0-9.-]+(?::[0-9]+)?/[A-Za-z0-9._~%+/-]+$")

class Failure(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code

def fail(code, message):
    raise Failure(code, message)

def sha_bytes(data):
    return hashlib.sha256(data).hexdigest()

def sha_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(131072), b""):
            h.update(chunk)
    return h.hexdigest()

def object_pairs(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("repeated JSON key")
        result[key] = value
    return result

def valid_parts(path):
    return isinstance(path, str) and bool(path) and all(PART.fullmatch(part) for part in path.split("/"))

def validate_manifest(manifest, expected):
    if not isinstance(manifest, list) or not isinstance(expected, str) or not HEX.fullmatch(expected):
        return False
    try:
        if sha_bytes(json.dumps(manifest, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode()) != expected:
            return False
    except (TypeError, ValueError):
        return False
    paths = []
    lower_paths = set()
    by_path = {}
    for item in manifest:
        if not isinstance(item, dict) or item.get("type") not in ("file", "link") or not valid_parts(item.get("path")):
            return False
        p = item["path"]
        if p.lower() in lower_paths:
            return False
        lower_paths.add(p.lower())
        if item["type"] == "file":
            if set(item) != {"path", "type", "sha256", "executable"} or not isinstance(item.get("sha256"), str) or not HEX.fullmatch(item["sha256"]) or not isinstance(item.get("executable"), bool):
                return False
        else:
            if set(item) != {"path", "type", "to"} or not isinstance(item.get("to"), str) or "/" in item["to"] or not PART.fullmatch(item["to"]):
                return False
        paths.append(p)
        by_path[p] = item
    if paths != sorted(paths):
        return False
    for p, item in by_path.items():
        parts = p.split("/")
        for i in range(1, len(parts)):
            parent_item = by_path.get("/".join(parts[:i]))
            if parent_item:
                return False
        if item["type"] == "link":
            cursor = "/".join(parts[:-1] + [item["to"]])
            visited = {p}
            while cursor in by_path and by_path[cursor]["type"] == "link":
                if cursor in visited:
                    return False
                visited.add(cursor)
                cursor = "/".join(cursor.split("/")[:-1] + [by_path[cursor]["to"]])
            if cursor not in by_path or by_path[cursor]["type"] != "file":
                return False
        for other in by_path:
            if other != p and other.startswith(p + "/"):
                return False
    return True

def validate(data):
    if not isinstance(data, dict) or set(data) != {"schema", "tools"} or type(data.get("schema")) is not int or data["schema"] != 1 or not isinstance(data.get("tools"), dict):
        fail(3, "bad pins file")
    targets = []
    for name, tool in data["tools"].items():
        if not isinstance(name, str) or not NAME.fullmatch(name) or not isinstance(tool, dict):
            fail(3, "bad tool name or entry")
        if tool.get("kind") == "brew":
            if set(tool) != {"version", "kind"}:
                fail(3, "bad brew fields")
        else:
            if set(tool) - {"version", "kind", "target", "source", "platforms", "executable"}:
                fail(3, "unknown tool key")
            if not {"version", "kind", "target", "source", "platforms"}.issubset(tool):
                fail(3, "missing tool key")
        version, kind = tool.get("version"), tool.get("kind")
        if not isinstance(version, str) or not VERSION.fullmatch(version) or version.lower() in ("latest", "main", "master", "nightly"):
            fail(3, "bad version")
        if kind not in ("file", "archive", "brew"):
            fail(3, "bad kind")
        if kind == "brew":
            continue
        target = tool["target"]
        if not valid_parts(target):
            fail(3, "bad target")
        if kind == "file":
            if type(tool.get("executable")) is not bool:
                fail(3, "bad executable")
        elif "executable" in tool:
            fail(3, "unexpected executable")
        source = tool["source"]
        if not isinstance(source, dict):
            fail(3, "bad source")
        if set(source) == {"github", "tag"}:
            repo, tag = source["github"], source["tag"]
            if not isinstance(repo, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*", repo) or not isinstance(tag, str) or tag.count("{version}") != 1 or not re.fullmatch(r"(?:[A-Za-z0-9._+-]|\{version\})*", tag):
                fail(3, "bad github source")
        elif set(source) == {"huggingface", "revision"}:
            repo, revision = source["huggingface"], source["revision"]
            if not isinstance(repo, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*", repo) or not isinstance(revision, str) or not re.fullmatch(r"[0-9a-fA-F]{40}", revision):
                fail(3, "bad Hugging Face source")
        else:
            fail(3, "bad source keys")
        plats = tool["platforms"]
        if not isinstance(plats, dict) or not plats:
            fail(3, "bad platforms")
        for key, cfg in plats.items():
            if key not in {a + "-" + b for a in ("darwin", "linux") for b in ("arm64", "amd64")} or not isinstance(cfg, dict):
                fail(3, "bad platform key")
            base = {"url", "sha256", "proof"}
            if kind == "archive":
                base |= {"strip", "manifest", "manifest_sha256"}
            if set(cfg) - base or not {"url", "sha256"}.issubset(cfg):
                fail(3, "bad platform fields")
            url = cfg["url"]
            if not isinstance(url, str):
                fail(3, "bad URL")
            expanded = url.replace("{tag}", source.get("tag", "").replace("{version}", version)).replace("{version}", version).replace("{revision}", source.get("revision", ""))
            if "{" in expanded or "}" in expanded or not URL.fullmatch(expanded) or not isinstance(cfg["sha256"], str) or not HEX.fullmatch(cfg["sha256"]):
                fail(3, "bad URL or checksum")
            if "proof" in cfg and not isinstance(cfg["proof"], str):
                fail(3, "bad proof")
            if kind == "archive":
                if not isinstance(cfg.get("strip"), str) or not PART.fullmatch(cfg["strip"]) or not validate_manifest(cfg.get("manifest"), cfg.get("manifest_sha256")):
                    fail(3, "bad archive metadata")
        targets.append(target)
    for i, first in enumerate(targets):
        for second in targets[i+1:]:
            if first == second or first.startswith(second + "/") or second.startswith(first + "/"):
                fail(3, "overlapping targets")
    return data

def load(pins):
    try:
        with open(pins, "r", encoding="utf-8") as f:
            data = json.load(f, object_pairs_hook=object_pairs)
    except Exception as exc:
        fail(3, "bad pins file: " + str(exc))
    return validate(data)

def platform_key():
    os_name = {"Darwin": "darwin", "Linux": "linux"}.get(platform.system())
    arch = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "amd64", "amd64": "amd64"}.get(platform.machine())
    if not os_name or not arch:
        fail(3, "unsupported platform")
    return os_name + "-" + arch

def safe_parent(root, rel):
    cursor = root
    for part in rel.split("/")[:-1]:
        cursor = os.path.join(cursor, part)
        if os.path.lexists(cursor) and stat.S_ISLNK(os.lstat(cursor).st_mode):
            fail(2, "link in parent folder")

def check_archive(base, manifest):
    expected = {entry["path"]: entry for entry in manifest}
    allowed_dirs = set()
    for rel in expected:
        parts = rel.split("/")
        for i in range(1, len(parts)):
            allowed_dirs.add("/".join(parts[:i]))
    found = set()
    for current, dirs, files in os.walk(base, followlinks=False):
        for name in dirs + files:
            full = os.path.join(current, name)
            rel = os.path.relpath(full, base).replace(os.sep, "/")
            st = os.lstat(full)
            if stat.S_ISDIR(st.st_mode) and rel in allowed_dirs:
                continue
            if rel not in expected:
                return False
            item = expected[rel]
            if item["type"] == "file":
                if not stat.S_ISREG(st.st_mode) or stat.S_IMODE(st.st_mode) != (0o755 if item["executable"] else 0o644) or sha_file(full) != item["sha256"]:
                    return False
            elif not stat.S_ISLNK(st.st_mode) or os.readlink(full) != item["to"]:
                return False
            found.add(rel)
    return found == set(expected)

def verify(root, name, tool, key):
    if tool["kind"] == "brew":
        try:
            result = subprocess.run(["brew", "list", "--versions", name], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        except FileNotFoundError:
            fail(7, "brew not found")
        except OSError as exc:
            fail(7, "brew error: " + str(exc))
        words = result.stdout.strip().split()
        versions = words[1:] if words and words[0] == name else []
        if not versions:
            return 1, "missing"
        return (0, "ok") if versions == [tool["version"]] else (2, "installed " + ",".join(versions) + ", pinned " + tool["version"])
    target = os.path.join(root, tool["target"])
    safe_parent(root, tool["target"])
    if not os.path.lexists(target):
        return 1, "missing"
    st = os.lstat(target)
    cfg = tool["platforms"][key]
    if tool["kind"] == "file":
        if not stat.S_ISREG(st.st_mode):
            return 2, "different type"
        if stat.S_IMODE(st.st_mode) not in (0o755, 0o644):
            return 2, "different mode"
        good_mode = stat.S_IMODE(st.st_mode) == (0o755 if tool["executable"] else 0o644)
        try:
            good_hash = sha_file(target) == cfg["sha256"]
        except OSError as exc:
            fail(7, "cannot read installed file: " + str(exc))
        return (0, "ok") if good_mode and good_hash else (2, "different")
    if not stat.S_ISDIR(st.st_mode):
        return 2, "different type"
    try:
        good = check_archive(target, cfg["manifest"])
    except OSError as exc:
        fail(7, "cannot read installed archive: " + str(exc))
    return (0, "ok") if good else (2, "different")

def archive_extract(archive, dest, cfg):
    try:
        with tarfile.open(archive, "r:gz") as tar:
            members = tar.getmembers()
            payloads = {m.name: tar.extractfile(m).read() for m in members if m.type in (tarfile.REGTYPE, tarfile.AREGTYPE)}
    except (tarfile.TarError, OSError, EOFError, zlib.error) as exc:
        fail(5, "damaged archive: " + str(exc))
    names, lower = set(), set()
    kinds = {}
    for member in members:
        name = member.name
        parts = name.split("/")
        if name.startswith("/") or not all(PART.fullmatch(part) for part in parts):
            fail(5, "unsafe archive name")
        if name in names or name.lower() in lower:
            fail(5, "duplicate archive name")
        names.add(name); lower.add(name.lower())
        if name != cfg["strip"] and not name.startswith(cfg["strip"] + "/"):
            fail(5, "archive outside strip folder")
        if member.mode & 0o6000:
            fail(5, "set-id archive member")
        if member.type in (tarfile.REGTYPE, tarfile.AREGTYPE):
            kind = "file"
        elif member.type == tarfile.DIRTYPE:
            kind = "dir"
        elif member.issym():
            kind = "link"
        else:
            fail(5, "unsupported archive member")
        kinds[name] = kind
        if name == cfg["strip"] and kind != "dir":
            fail(5, "top member is not a folder")
    if cfg["strip"] not in kinds:
        fail(5, "missing top folder")
    for name in names:
        parts = name.split("/")
        for i in range(1, len(parts)):
            parent = "/".join(parts[:i])
            if parent in kinds and kinds[parent] != "dir":
                fail(5, "member below non-folder")
    member_by_name = {m.name: m for m in members}
    for member in members:
        if member.issym():
            link = member.linkname
            sibling = "/".join(member.name.split("/")[:-1] + [link])
            visited = {member.name}
            cursor = sibling
            while cursor in member_by_name and member_by_name[cursor].issym():
                if cursor in visited:
                    break
                visited.add(cursor)
                target = member_by_name[cursor].linkname
                cursor = "/".join(cursor.split("/")[:-1] + [target])
            if link.startswith("/") or "/" in link or link in ("", ".", "..") or cursor in visited or cursor not in member_by_name or member_by_name[cursor].type not in (tarfile.REGTYPE, tarfile.AREGTYPE):
                fail(5, "unsafe archive link")
    os.mkdir(dest)
    os.chmod(dest, 0o755)
    for member in members:
        if member.name == cfg["strip"]:
            continue
        rel = member.name[len(cfg["strip"])+1:]
        out = os.path.join(dest, *rel.split("/"))
        if member.type == tarfile.DIRTYPE:
            os.makedirs(out, mode=0o755, exist_ok=True)
            os.chmod(out, 0o755)
        elif member.type in (tarfile.REGTYPE, tarfile.AREGTYPE):
            os.makedirs(os.path.dirname(out), mode=0o755, exist_ok=True)
            os.chmod(os.path.dirname(out), 0o755)
            with open(out, "xb") as target:
                target.write(payloads[member.name])
            os.chmod(out, 0o755 if member.mode & 0o111 else 0o644)
        else:
            os.makedirs(os.path.dirname(out), mode=0o755, exist_ok=True)
            os.chmod(os.path.dirname(out), 0o755)
            os.symlink(member.linkname, out)

def remove_any(path):
    if os.path.islink(path) or (os.path.lexists(path) and not os.path.isdir(path)):
        os.unlink(path)
    elif os.path.isdir(path):
        shutil.rmtree(path)

def ensure_directory(path, mode):
    absolute = os.path.abspath(path)
    current = os.path.sep
    for part in absolute.split(os.path.sep):
        if not part:
            continue
        current = os.path.join(current, part)
        try:
            os.mkdir(current, mode)
        except FileExistsError:
            continue
        os.chmod(current, mode)

def install(pins, root, name, tool, key):
    ensure_directory(root, 0o755)
    if tool["kind"] == "brew":
        code, message = verify(root, name, tool, key)
        if code == 0:
            return
        if code == 2:
            fail(2, message)
        try:
            proc = subprocess.run(["brew", "install", "--formula", "--", name], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        except OSError as exc:
            fail(7, "brew error: " + str(exc))
        if proc.returncode:
            print(proc.stderr, file=sys.stderr, end="")
            fail(4, "brew install failed: " + str(proc.returncode))
        code, message = verify(root, name, tool, key)
        if code:
            fail(2, "installed " + (message.split(", pinned ")[0].replace("installed ", "")) + ", pinned " + tool["version"])
        return
    code, _ = verify(root, name, tool, key)
    if code == 0:
        return
    lock_file = open(os.path.join(root, ".pinned-tools.lock"), "a+")
    deadline = time.monotonic() + LOCK_WAIT_SECONDS
    while True:
        try:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            if time.monotonic() >= deadline:
                fail(6, "lock not free after 60 s")
            time.sleep(0.05)
    tmp_root = os.path.join(root, ".pinned-tools.tmp")
    old_root = os.path.join(root, ".pinned-tools.old")
    ensure_directory(tmp_root, 0o700); ensure_directory(old_root, 0o755)
    target = os.path.join(root, tool["target"])
    old = os.path.join(old_root, name)
    if not os.path.lexists(target) and os.path.lexists(old):
        ensure_directory(os.path.dirname(target), 0o755)
        os.replace(old, target)
    elif os.path.lexists(target) and os.path.lexists(old):
        remove_any(old)
    for item in os.listdir(tmp_root):
        remove_any(os.path.join(tmp_root, item))
    code, _ = verify(root, name, tool, key)
    if code == 0:
        return
    cfg = tool["platforms"][key]
    work = tempfile.mkdtemp(dir=tmp_root)
    try:
        source = tool["source"]
        url = cfg["url"]
        if "tag" in source:
            url = url.replace("{tag}", source["tag"].replace("{version}", tool["version"]))
        url = url.replace("{version}", tool["version"]).replace("{revision}", source.get("revision", ""))
        download = os.path.join(work, "download")
        args = ["curl", "-q", "--fail", "--location", "--silent", "--show-error", "--globoff", "--connect-timeout", "20", "--speed-limit", "1024", "--speed-time", "60", "--proto", "=https", "--proto-redir", "=https", "-o", download, "--", url]
        proc = subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if proc.returncode:
            fail(4, "curl failed: " + str(proc.returncode))
        if sha_file(download) != cfg["sha256"]:
            fail(5, "download checksum differs")
        stage = os.path.join(work, "stage")
        if tool["kind"] == "file":
            shutil.copyfile(download, stage)
            os.chmod(stage, 0o755 if tool["executable"] else 0o644)
        else:
            archive_extract(download, stage, cfg)
            if not check_archive(stage, cfg["manifest"]):
                fail(5, "archive manifest differs")
        ensure_directory(os.path.dirname(target), 0o755)
        moved = False
        if os.path.lexists(target) and (tool["kind"] == "archive" or not stat.S_ISREG(os.lstat(target).st_mode)):
            if os.path.lexists(old):
                remove_any(old)
            os.replace(target, old); moved = True
        try:
            os.replace(stage, target)
        except BaseException:
            if moved and not os.path.lexists(target):
                os.replace(old, target)
            raise
        if os.path.lexists(old):
            remove_any(old)
    finally:
        remove_any(work)

def main():
    if len(sys.argv) != 5 or sys.argv[1] not in ("verify", "install"):
        fail(3, "bad arguments")
    action, pins, root, name = sys.argv[1:]
    data = load(pins)
    if not isinstance(name, str) or not NAME.fullmatch(name) or name not in data["tools"]:
        fail(3, "unknown or invalid tool")
    tool = data["tools"][name]
    if tool["kind"] == "brew":
        key = "brew"
    else:
        key = platform_key()
        if key not in tool["platforms"]:
            fail(3, "unsupported tool platform")
    if action == "verify":
        code, message = verify(root, name, tool, key)
        if code == 1 and os.path.lexists(os.path.join(root, ".pinned-tools.old", name)):
            message = "interrupted install"
        if code:
            fail(code, message)
    else:
        install(pins, root, name, tool, key)

if __name__ == "__main__":
    try:
        main()
    except Failure as exc:
        name = sys.argv[-1] if len(sys.argv) > 1 else "pinned-tool"
        shown = repr(name) if not isinstance(name, str) or not NAME.fullmatch(name) else name
        print(shown + ": " + str(exc), file=sys.stderr)
        sys.exit(exc.code)
    except BaseException as exc:
        name = sys.argv[-1] if len(sys.argv) > 1 else "pinned-tool"
        print(repr(name) + ": " + str(exc), file=sys.stderr)
        sys.exit(7)
