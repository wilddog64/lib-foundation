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
    except (tarfile.TarError, OSError, EOFError, zlib.error) as exc:
        fail(5, "damaged archive: " + str(exc))
    names, lower = set(), set()
    kinds = {}
    total_size = 0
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
            total_size += member.size
            if total_size > 4 * 1024 * 1024 * 1024:
                fail(5, "archive too large")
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
    try:
        with tarfile.open(archive, "r:gz") as tar:
            payloads = {m.name: tar.extractfile(m).read() for m in members if m.type in (tarfile.REGTYPE, tarfile.AREGTYPE)}
    except (tarfile.TarError, OSError, EOFError, zlib.error) as exc:
        fail(5, "damaged archive: " + str(exc))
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

def download_file(url, destination=None, api=False):
    """Shared HTTPS-only downloader for artifacts and publisher APIs."""
    args = ["curl", "-q", "--location", "--silent", "--show-error", "--globoff", "--connect-timeout", "20", "--speed-limit", "1024", "--speed-time", "60", "--proto", "=https", "--proto-redir", "=https"]
    if api:
        args += ["--max-filesize", "20971520", "--write-out", "\\n%{http_code}"]
    else:
        args += ["--fail"]
    if destination:
        args += ["-o", destination]
    args += ["--", url]
    try:
        proc = subprocess.run(args, stdout=subprocess.PIPE if api else subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=None)
    except OSError as exc:
        fail(4, "curl failed: " + str(exc))
    if proc.returncode:
        if api and proc.returncode == 63:
            fail(4, "unknown: response too large")
        fail(4, "curl failed: " + str(proc.returncode))
    if not api:
        return None
    raw = proc.stdout
    if len(raw) > 20 * 1024 * 1024:
        fail(4, "unknown: response too large")
    try:
        body, status = raw.rsplit(b"\n", 1)
        code = status.decode("ascii")
    except (ValueError, UnicodeDecodeError):
        fail(4, "unknown: bad HTTP response")
    if code in ("403", "429"):
        fail(4, "rate limit")
    if code == "404":
        fail(4, "not found")
    if code != "200":
        fail(4, "HTTP " + code)
    try:
        return json.loads(body.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        fail(4, "unknown: response is not JSON")

def expanded_url(tool, cfg, version=None, revision=None):
    source = tool["source"]
    result = cfg["url"]
    if "tag" in source:
        tag = source["tag"].replace("{version}", version or tool["version"])
        result = result.replace("{tag}", tag)
    return result.replace("{version}", version or tool["version"]).replace("{revision}", revision or source.get("revision", ""))

def source_api(tool, latest=True, value=None):
    source = tool["source"]
    if "github" in source:
        suffix = "latest" if latest else "tags/" + value
        return "https://api.github.com/repos/" + source["github"] + "/releases/" + suffix
    repo = source["huggingface"]
    if latest:
        return "https://huggingface.co/api/models/" + repo
    return "https://huggingface.co/api/models/" + repo + "/tree/" + value + "?recursive=true"

def api_data(tool, latest=True, value=None):
    return download_file(source_api(tool, latest, value), api=True)

def file_digest_from_release(data, wanted):
    assets = data.get("assets", []) if isinstance(data, dict) else []
    for asset in assets:
        if isinstance(asset, dict) and asset.get("name") == wanted:
            digest = asset.get("digest")
            return digest
    return "missing"

def hf_path(cfg):
    try:
        return cfg["url"].split("/resolve/", 1)[1].split("/", 1)[1]
    except (IndexError, AttributeError):
        return ""

def archive_top_folder(archive):
    try:
        with tarfile.open(archive, "r:gz") as tar:
            members = tar.getmembers()
    except (tarfile.TarError, OSError, EOFError, zlib.error) as exc:
        fail(5, "damaged archive: " + str(exc))
    tops = {member.name.split("/", 1)[0] for member in members if member.name}
    if len(tops) != 1:
        fail(5, "archive has more than one top folder")
    top = next(iter(tops))
    if not PART.fullmatch(top):
        fail(5, "unsafe archive top folder")
    return top

def outdated(pins):
    data = load(pins)
    unknown = 0
    for name, tool in data["tools"].items():
        pinned = tool["version"]
        newest, state, reason = pinned, "unknown", "unknown"
        try:
            if tool["kind"] == "brew":
                try:
                    proc = subprocess.run(["brew", "info", "--json=v2", name], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
                except FileNotFoundError:
                    raise Failure(4, "brew not found")
                if proc.returncode:
                    raise Failure(4, "brew info failed")
                info = json.loads(proc.stdout)["formulae"][0]
                candidate = info["versions"]["stable"]
                if not isinstance(candidate, str):
                    raise Failure(4, "bad value")
                revision = info.get("revision", 0)
                if type(revision) is not int or revision < 0:
                    raise Failure(4, "bad value")
                if revision > 0:
                    candidate += "_" + str(revision)
                if not VERSION.fullmatch(candidate) or candidate.lower() in ("latest", "main", "master", "nightly"):
                    raise Failure(4, "bad value")
                newest = candidate
                state, reason = ("current", "same version") if newest == pinned else ("newer", "different version")
            elif "github" in tool["source"]:
                release = api_data(tool)
                tag = release.get("tag_name", "") if isinstance(release, dict) else ""
                template = tool["source"]["tag"]
                before, after = template.split("{version}")
                if not tag.startswith(before) or (after and not tag.endswith(after)):
                    raise Failure(4, "other tag form")
                candidate = tag[len(before):len(tag)-len(after) if after else None]
                if not VERSION.fullmatch(candidate) or candidate.lower() in ("latest", "main", "master", "nightly"):
                    raise Failure(4, "bad value")
                missing = [expanded_url(tool, cfg, candidate).rsplit("/", 1)[-1] for cfg in tool["platforms"].values() if file_digest_from_release(release, expanded_url(tool, cfg, candidate).rsplit("/", 1)[-1]) == "missing"]
                if missing:
                    raise Failure(4, "release " + tag + " has no " + ", ".join(missing))
                newest = candidate
                state, reason = ("current", "same version") if candidate == pinned else ("newer", "different version")
            else:
                head = api_data(tool)
                revision = head.get("sha", "") if isinstance(head, dict) else ""
                if not re.fullmatch(r"[0-9a-fA-F]{40}", revision):
                    raise Failure(4, "bad value")
                tree = api_data(tool, False, revision)
                newest = revision[:12]
                statuses = []
                for cfg in tool["platforms"].values():
                    wanted = hf_path(cfg)
                    entry = next((x for x in tree if isinstance(x, dict) and x.get("path") == wanted), None)
                    if entry is None:
                        statuses.append(("unknown", "revision " + newest + " has no " + wanted))
                    else:
                        lfs = entry.get("lfs")
                        oid = lfs.get("oid") if isinstance(lfs, dict) else None
                        if oid is None:
                            statuses.append(("unknown", "revision " + newest + " has no checksum for " + wanted))
                        else:
                            statuses.append(("current", "same checksum") if oid == cfg["sha256"] else ("newer", "different checksum"))
                state, reason = statuses[0]
                if any(s == "unknown" for s, _ in statuses):
                    state, reason = next(pair for pair in statuses if pair[0] == "unknown")
                elif any(s == "newer" for s, _ in statuses):
                    state, reason = next(pair for pair in statuses if pair[0] == "newer")
        except Failure as exc:
            if exc.code == 3:
                raise
            reason = str(exc)
            if "rate limit" in reason: newest = pinned
        except (KeyError, IndexError, TypeError, ValueError, OSError, subprocess.SubprocessError):
            reason = "unknown: bad value"
        if state == "unknown": unknown += 1
        print("\t".join((name, pinned, newest, state, reason)))
    if data["tools"] and unknown == len(data["tools"]):
        fail(4, "all tools unknown")

def propose(pins, name, value, out_file):
    data = load(pins)
    if name not in data["tools"]:
        fail(3, "unknown or invalid tool")
    tool = data["tools"][name]
    if not NAME.fullmatch(name): fail(3, "unknown or invalid tool")
    if tool["kind"] == "brew":
        if not VERSION.fullmatch(value): fail(3, "bad version")
        tool["version"] = value
    else:
        if "github" in tool["source"] and not VERSION.fullmatch(value): fail(3, "bad version")
        if "huggingface" in tool["source"] and not re.fullmatch(r"[0-9a-fA-F]{40}", value): fail(3, "bad revision")
        if "github" in tool["source"]:
            tool["version"] = value
        else:
            tool["source"]["revision"] = value
            tool["version"] = value[:12]
        validate(data)
        work = tempfile.mkdtemp(prefix="pinned-tools-propose-")
        try:
            keydata = {}
            for key, cfg in tool["platforms"].items():
                url = expanded_url(tool, cfg, tool["version"], value if "huggingface" in tool["source"] else None)
                path = os.path.join(work, "download-" + key)
                download_file(url, path)
                digest = sha_file(path)
                publisher = None
                if "github" in tool["source"]:
                    tag = tool["source"]["tag"].replace("{version}", value)
                    rel = api_data(tool, False, tag)
                    publisher = file_digest_from_release(rel, url.rsplit("/", 1)[-1])
                    if publisher == "missing": fail(4, "release " + tag + " has no " + url.rsplit("/", 1)[-1])
                    if publisher is not None:
                        if not re.fullmatch(r"sha256:[0-9a-fA-F]{64}", str(publisher)): fail(5, "bad publisher checksum")
                        if publisher[7:].lower() != digest: fail(5, "publisher checksum differs")
                else:
                    tree = api_data(tool, False, value)
                    wanted = hf_path(cfg)
                    entry = next((x for x in tree if isinstance(x, dict) and x.get("path") == wanted), None)
                    if entry is None:
                        fail(4, "revision " + value[:12] + " has no " + wanted)
                    lfs = entry.get("lfs")
                    publisher = lfs.get("oid") if isinstance(lfs, dict) else None
                    if publisher is not None and not re.fullmatch(r"[0-9a-fA-F]{64}", publisher): fail(5, "bad publisher checksum")
                    if publisher is not None and publisher.lower() != digest: fail(5, "publisher checksum differs")
                if publisher is None: print(name + " " + key + ": publisher lists no checksum", file=sys.stderr)
                updated = dict(cfg); updated["sha256"] = digest; updated.pop("proof", None)
                if tool["kind"] == "archive":
                    stage = os.path.join(work, "stage-" + key)
                    new_cfg = dict(cfg)
                    new_cfg["strip"] = archive_top_folder(path)
                    archive_extract(path, stage, new_cfg)
                    entries = []
                    for current, dirs, files in os.walk(stage, followlinks=False):
                        for leaf in dirs + files:
                            full = os.path.join(current, leaf); rel = os.path.relpath(full, stage).replace(os.sep, "/"); st = os.lstat(full)
                            if stat.S_ISDIR(st.st_mode): continue
                            if stat.S_ISLNK(st.st_mode): entries.append({"path":rel,"type":"link","to":os.readlink(full)})
                            else: entries.append({"path":rel,"type":"file","sha256":sha_file(full),"executable":bool(st.st_mode & 0o111)})
                    entries.sort(key=lambda x:x["path"])
                    if not validate_manifest(entries, sha_bytes(json.dumps(entries,sort_keys=True,separators=(",",":"),ensure_ascii=True).encode())): fail(5,"unsafe proposed manifest")
                    total = sum(os.path.getsize(os.path.join(stage,*x["path"].split("/"))) for x in entries if x["type"] == "file")
                    if total > 4 * 1024 * 1024 * 1024: fail(5,"archive too large")
                    updated["manifest"] = entries; updated["manifest_sha256"] = sha_bytes(json.dumps(entries,sort_keys=True,separators=(",",":"),ensure_ascii=True).encode())
                    updated["strip"] = new_cfg["strip"]
                keydata[key] = updated
            tool["platforms"] = keydata
        finally:
            shutil.rmtree(work, ignore_errors=True)
    validate(data)
    encoded = json.dumps(data, indent=2, ensure_ascii=True) + "\n"
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_NOFOLLOW"): flags |= os.O_NOFOLLOW
    created = False
    try:
        fd = os.open(out_file, flags, 0o600)
        created = True
        with os.fdopen(fd, "w", encoding="utf-8") as stream: stream.write(encoded)
    except FileExistsError:
        fail(7, "output already exists")
    except OSError as exc:
        if created:
            try: os.unlink(out_file)
            except OSError: pass
        fail(7, "cannot write output: " + str(exc))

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
        url = expanded_url(tool, cfg)
        download = os.path.join(work, "download")
        download_file(url, download)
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
    if len(sys.argv) < 3:
        fail(3, "bad arguments")
    action = sys.argv[1]
    if action == "outdated" and len(sys.argv) == 3:
        outdated(sys.argv[2]); return
    if action == "propose" and len(sys.argv) == 6:
        propose(*sys.argv[2:]); return
    if len(sys.argv) != 5 or action not in ("verify", "install"):
        fail(3, "bad arguments")
    _, pins, root, name = sys.argv[1:]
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
        action = sys.argv[1] if len(sys.argv) > 1 else ""
        if action == "outdated":
            shown = "pinned-tools: " + sys.argv[2] if len(sys.argv) > 2 else "pinned-tools"
        elif action == "propose" and len(sys.argv) > 5:
            name = sys.argv[3]
            shown = (name if NAME.fullmatch(name) else repr(name)) + " (" + sys.argv[5] + ")"
        else:
            name = sys.argv[-1] if len(sys.argv) > 1 else "pinned-tool"
            shown = name if isinstance(name, str) and NAME.fullmatch(name) else repr(name)
        print(shown + ": " + str(exc), file=sys.stderr)
        sys.exit(exc.code)
    except BaseException as exc:
        action = sys.argv[1] if len(sys.argv) > 1 else ""
        if action == "outdated":
            shown = "pinned-tools: " + sys.argv[2] if len(sys.argv) > 2 else "pinned-tools"
        elif action == "propose" and len(sys.argv) > 5:
            shown = sys.argv[3] + " (" + sys.argv[5] + ")"
        else:
            shown = repr(sys.argv[-1] if len(sys.argv) > 1 else "pinned-tool")
        print(shown + ": " + str(exc), file=sys.stderr)
        sys.exit(7)
