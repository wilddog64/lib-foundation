# Neon review: pinned tools rev 1 (2026-12-22, blind)

# Blind Review: `docs/plans/v0.5.17-pinned-tool-install-and-upgrade.md` (rev 1)

**Host verified:** `m4-air.local` (`Darwin` arm64, `/bin/bash` 3.2.57, `/opt/homebrew/bin/bash` shadowing `/bin/bash`, `bsdtar 3.5.3`, `jq 1.8.2`, `curl 8.14.1`, `flock` absent).
**Branch head reviewed:** `df287bf` (`release/v0.5.16`).
**Mode:** Read-only review; no files modified, nothing installed, no other review briefs read.

---

## 1. Wrong file installed or passes `_pinned_tool_verify`

### 1.1 `tar -tvf` / `tar -tf` pre-unpack check is ambiguous and bypassable across `bsdtar` and GNU `tar`
- **Section:** Change (dependencies, item 2) — [v0.5.17-pinned-tool-install-and-upgrade.md:26], [L42-L45]
- **Why unsafe / not buildable:** The spec restricts dependencies to `bash 3.2 and 5; jq, curl, tar, shasum or sha256sum` and relies on listing the archive before unpacking (`tar -tvf` / `tar -tf`). Neither `bsdtar` (macOS) nor GNU `tar` (Ubuntu) provides a shared machine-readable listing format:
  1. **Symlink ` -> ` collision:** Two distinct tar entries produce byte-for-byte identical `bsdtar -tvf` lines. A parser splitting on the last ` -> ` accepts symlink `top/x` with absolute target `/etc/passwd -> safe` as `name="top/x -> /etc/passwd", target="safe"`; splitting on the first ` -> ` misparses filenames containing ` -> `.
  2. **Header `uname`/`gname` space injection + cross-OS column drift:** `bsdtar -tvf` emits 8 metadata tokens (`mode nlink uid gid size Mon DD YYYY`), GNU `tar -tvf` emits 5 (`mode owner/group size YYYY-MM-DD HH:MM`), and an attacker-controlled PAX/ustar `uname`/`gname` containing spaces shifts the column offset further.
  3. **Newline escaping mismatch:** `bsdtar -tf` and `bsdtar -tvf` escape a real newline in a filename as literal `\n` (single line) even on non-TTY pipes, while `bsdtar -xf` creates a filename containing an actual `<LF>` byte on disk. Any line-based check misses it, and any newline-delimited `find | while IFS= read -r` in bash 3.2 splits the filename across records.
  4. **Unstated archive hazards:** Change item 2 omits: (a) rejecting `link then file through it` (only mentioned in Test 4, [L63]), (b) rejecting hardlinks (`LNKTYPE`, `h... link to`), (c) rejecting symlink target `.` (a plain name with no `/` and not `..` that creates a directory symlink loop), (d) rejecting duplicate archive entries, (e) rejecting `./` prefixes or `0000`/`0500`/setuid modes (`--no-same-owner --no-same-permissions`), and (f) archive format support (GNU `tar` cannot list/unpack `.zip`, which `llama.cpp` has used on some releases).
- **Way to show it:** Verified locally with `bsdtar 3.5.3` on `m4-air.local`:
  - Two different entries (`name="top/x", linkname="/etc/passwd -> safe"` vs `name="top/x -> /etc/passwd", linkname="safe"`) both output:
    `lrw-r--r--  0 0      0           0 Dec 31  1969 top/x -> /etc/passwd -> safe`
  - Entry with `uname="u1 u2"`, `gname="g1 g2"` outputs 10 tokens before path:
    `lrw-r--r--  0 u1 u2  g1 g2       0 Dec 31  1969 top/x -> /etc/passwd`
  - Entry with literal newline `top/a<LF>b` prints `'top/a\\nb\n'` from `tar -tf`, NOT a line break.

### 1.2 `curl` redirects to `http://` (or `file://`) are not blocked
- **Section:** Change (Pins table, items 2–4), Tests (Test 7) — [v0.5.17-pinned-tool-install-and-upgrade.md:31], [L42-L53], [L66]
- **Why unsafe:** Checking that the pinned URL starts with `https://` does not stop `curl -fsSL` (the pattern used in [system.sh:911], [L987], [L1039]) from following a 301/302 redirect to `http://`. During `_pinned_tool_propose` when `publisher_sha256` is `"none"` (e.g. `prometheus` in Fact 1), an `https://` → `http://` redirect lets a network attacker tamper with the unpinned binary and have its hash written as the new pin.
- **Way to show it:** Serve an `https://` endpoint returning `302 Location: http://...` against `curl -fsSL` without `--proto '=https' --proto-redir '=https'`; `curl` follows the downgrade silently. Test 7 only tests an `http://` input URL, not `--proto '=https' --proto-redir '=https'`.

### 1.3 `_pinned_tool_propose` unpacks untrusted archives without the archive safety pre-check
- **Section:** Change (item 4) — [v0.5.17-pinned-tool-install-and-upgrade.md:50-53]
- **Why unsafe:** `_pinned_tool_propose` downloads an **unpinned** archive from upstream (possibly with `publisher_sha256: "none"`) and must unpack it to compute `manifest`. Item 4 omits the pre-unpack archive-entry check required in item 2, allowing a malicious release archive to escape the temp dir or create FIFOs/symlinks during `propose`.
- **Way to show it:** Run `_pinned_tool_propose` against a mock release tarball containing `../pwn` or an absolute path; item 4 never requires rejecting bad entries before unpacking.

### 1.4 Hostile `pins.json` bypasses (`target`, `strip`, `manifest`, `source`, `brew`, `sha256`)
- **Section:** Change (Pins table, items 1–4) — [v0.5.17-pinned-tool-install-and-upgrade.md:28-53]
- **Why unsafe:** A consumer repository controlling `<pins>` can exploit missing validations:
  1. **`target` edge cases ([L32]):** Forbidding only leading `/` and `..` still permits `""`, `.`, `./`, trailing `/`, newlines, internal names (`.lock`, `.tmp.*`), and pre-existing symlink parent components under `<root>` (e.g., `<root>/bin -> /etc` allows writing outside `<root>`).
  2. **`strip` unvalidated ([L33]):** If `strip` is a folder name (not a count) and a hostile pin sets `strip: ".."` or `"/etc"`, renaming `<tmp>/<strip>` moves `<root>` or outside directories.
  3. **`manifest` paths & `manifest_sha256` unchecked ([L33], [L40-L41]):** Spec does not require validating manifest entry paths (no leading `/`, no `..`, no duplicates) or checking `sha256(manifest) == manifest_sha256`. A hostile manifest entry `../../etc/passwd` causes `_pinned_tool_verify` to hash files outside `<root>`; mismatched `manifest` vs `manifest_sha256` lets `proof` stay equal while `manifest` changes.
  4. **`kind: file` symlink & FIFO bypass ([L40]):** Spec requires "a real folder" for `archive`, but NOT a regular non-symlink file for `file`. A symlink to an external file with matching bytes passes verify; a FIFO at `<root>/<target>` (or inside an archive folder) hangs `shasum` indefinitely.
  5. **Archive verify type/extra-entry gaps ([L40-L41]):** Spec does not require checking entry types (replacing a regular file with a symlink pointing to a file with identical bytes passes a hash-only check), broken symlinks (`[ -e ]` is false while `[ -L ]` is true), extra empty directories, or hidden dotfiles (missed by bare bash globs).
  6. **Hostile `kind: brew` ([L30], [L41], [L46]):** Passing an unvalidated tool `name` to `brew install` allows arbitrary Ruby code execution via URL (`https://evil/pwn.rb`), third-party tap (`evil/tap/pkg`), local `.rb` path, or option injection (`--HEAD`). Worse, `kind: brew` **contradicts Problem ([L13]) and `PT-N1` ([L94])**: verify only checks Homebrew's version string (no file hash), and `brew install <name>` installs whatever *latest* version is in Homebrew globally (outside `<root>`), leaving a wrong version installed if Homebrew moved past `version`.
  7. **Hostile `source` ([L34]):** No strict character allowlist for `<owner>/<repo>` or `<revision>`, enabling URL path traversal (`../`), query/fragment injection (`?`, `#`), or `curl` flag injection if `--` is omitted.
  8. **Unvalidated `sha256` format ([L31]):** If `sha256` is `""` or malformed, a failed/empty hash capture can falsely compare equal unless strict `^[0-9a-f]{64}$` validation is mandated.
- **Way to show it:** Construct a `pins.json` with `target: "."`, `strip: ".."`, `name: "https://example.com/evil.rb"` (`kind: "brew"`), or a regular file in an installed archive replaced by `ln -s other_same_content_file target_file` / `mkfifo target_file`.

### 1.5 Multi-platform archives cannot be represented in the Pins file schema (NOT BUILDABLE)
- **Section:** Change (Pins table) — [v0.5.17-pinned-tool-install-and-upgrade.md:28-35]
- **Why wrong / not buildable:** `platforms.<os>-<arch>` holds only `.url` and `.sha256`, while `strip`, `manifest`, `manifest_sha256`, and `proof` are top-level tool fields. Every real multi-platform archive in this repo and spec has **different top folders, filenames, and per-file SHA-256 hashes per platform**:
  - `promtool`: `prometheus-${version}.${os}-${arch}` ([system.sh:908], [L925])
  - `cargo-deny`: `cargo-deny-${version}-${target}` ([system.sh:1037], [L1044])
  - `llama.cpp`: `.dylib` libraries on `darwin-arm64` vs `.so` libraries on `linux-amd64`
- **Way to show it:** Attempt to write a single `pins.json` entry for `promtool` or `llama.cpp` supporting both `darwin-arm64` and `linux-amd64`; one top-level `strip` and `manifest` will fail `_pinned_tool_verify` on the other platform, and a single top-level `proof` can match at most one platform's digest.

### 1.6 Manifest format and `manifest_sha256` serialization are undefined (space/arrow collision risk)
- **Section:** Change (Pins table, items 1, 2, 4) — [v0.5.17-pinned-tool-install-and-upgrade.md:33], [L40-L45], [L52]
- **Why unsafe / not buildable:** The spec never defines the JSON structure of `manifest` (array of objects vs object map vs text string vs file path), what fields each entry carries (`type`, `path`, `sha256`, `link_target`, `mode`), or the canonical byte stream hashed to compute `manifest_sha256`. Any whitespace- or ` -> `-delimited text serialization breaks on filenames containing spaces or ` -> ` and allows entry spoofing.
- **Way to show it:** Two workers implementing the spec independently cannot verify each other's `pins.json`, and a line format like `link a -> b` cannot distinguish `name="a", target="b -> c"` from `name="a -> b", target="c"`.

---

## 2. Replace step safety (interruption, concurrency, stale locks)

### 2.1 Two-step directory `mv` breaks `PT-N3` on `SIGKILL` / crash, and the spec forbids atomic symlink swap
- **Section:** Change (items 1, 2), Acceptance (`PT-N3`) — [v0.5.17-pinned-tool-install-and-upgrade.md:40], [L44-L45], [L100-L102]
- **Why unsafe:** Because item 1 requires `<root>/<target>` to be "a real folder" (disallowing atomic symlink swap), POSIX cannot atomically replace a non-empty directory. The prescribed two-step move (`mv target backup`, then `mv new target`) has an unprotected window:
  1. A `SIGKILL` / power loss / crash between the two `mv` calls leaves `<root>/<target>` **absent** while the old working version sits orphaned in `<backup>`, directly violating `PT-N3`. No recovery mechanism (e.g. deterministic `.prev` / journal recovery on next verify/install) is specified.
  2. Setting `trap ... EXIT INT TERM` inside a sourced library function ([L26]) overwrites the caller's own traps unless isolated in a subshell or carefully saved/restored.
  3. If an existing `<root>/<target>` has the wrong type (e.g. existing directory when `kind: file`, or existing file/symlink when `kind: archive`), `mv` nests the new file/directory *inside* the existing directory instead of replacing it.
- **Way to show it:** Send `SIGKILL` to `_pinned_tool_install` immediately after `mv "$target" "$old"` and before `mv "$new" "$target"`; subsequent `_pinned_tool_verify` returns `1` (missing) and the consumer has no working tool.

### 2.2 Locking is unportable (`flock` absent on macOS) and stale locks permanently wedge installs
- **Section:** Change (dependencies, item 2) — [v0.5.17-pinned-tool-install-and-upgrade.md:26], [L42]
- **Why unsafe / not buildable:** Verified on `m4-air.local`: `flock` is not installed (`flock not found`), and it is not in the dependency list. A portable `mkdir`-based lock does **not** auto-release when the lock holder dies on `SIGKILL`/crash/reboot. The spec defines no lock path/granularity (root-wide vs per-tool), no wait timeout, no timeout exit code, and no stale-lock detection/recovery protocol — so one killed install wedges every future `_pinned_tool_install` on `<root>` indefinitely.
- **Way to show it:** `which flock` on macOS returns not found; create `<root>/.lock` (simulating a `SIGKILL`ed install) and invoke `_pinned_tool_install` — without stale-lock/timeout rules it either hangs forever or fails permanently.

### 2.3 Missing double-checked verify after lock acquisition (TOCTOU race on concurrent installs)
- **Section:** Change (item 2), Tests (Test 12) — [v0.5.17-pinned-tool-install-and-upgrade.md:42-45], [L71]
- **Why unsafe:** Line 42 states: "verify first; 0 means no request. Else, under a lock in the root: download...". When two installs run concurrently on an empty `<root>`, both verify outside the lock (`rc=1`), Process 1 acquires the lock and installs, then Process 2 acquires the lock and **redownloads and moves Process 1's active tool aside** unless verify is re-run *after* acquiring the lock. Furthermore, an unlocked `_pinned_tool_verify` running concurrently with an archive swap observes a half-moved or temporarily missing `<root>/<target>` and spuriously returns `1` or `2`.
- **Way to show it:** Launch two `_pinned_tool_install` calls simultaneously against an empty scratch root with a counting stub `curl`; without post-lock re-verify, `curl` is invoked twice and the second install briefly removes the working directory installed by the first.

---

## 3. Exit codes completeness and actionability

### 3.1 `_pinned_tool_install` and `_pinned_tool_propose` have virtually no defined exit codes
- **Section:** Change (items 1–4) — [v0.5.17-pinned-tool-install-and-upgrade.md:39-53]
- **Why wrong / not actionable:**
  1. **`_pinned_tool_install` ([L42-L46]):** Only exit `0` and brew's exit `2` (version mismatch) are defined. A consumer cannot distinguish: transient network failure (retryable), checksum/manifest/bad-archive integrity failure (security stop), invalid `pins.json`/unsupported platform (config bug), lock timeout (contention), or failed rollback (broken install state).
  2. **`_pinned_tool_propose` ([L50-L53]):** Zero exit codes are defined. A consumer cannot distinguish publisher digest mismatch (security failure) from 404/rate-limit/network error, invalid arguments (`<out-file>` resolving to `<pins>`, `latest`), or missing publisher digest (`publisher_sha256: "none"` warning — exit 0?).
  3. **`_pinned_tool_verify` ([L39-L41]):** Exit `3` conflates malformed/unsafe `pins.json` (or missing `<name>` / unsupported platform — unspecified) with runtime host errors (`EACCES`, missing `jq`/`brew`). Also unspecified whether a symlink at an `archive` target returns `2` or `3`.
  4. **`_pinned_tools_outdated` ([L47-L48]):** Exits `1` only when *no* source answered — so if 9 of 10 sources fail (rate-limited/403) and 1 answers, it still exits `0`. No distinct exit code is defined for invalid/unreadable `<pins>` vs network failure, or for a pins file with 0 remote sources (e.g., `brew`-only).
- **Way to show it:** Write a caller script that retries network errors but aborts on checksum mismatch or invalid `pins.json` — the spec defines no codes to branch on for `install` or `propose`.

---

## 4. `_pinned_tool_propose` (and `_pinned_tools_outdated`) for GitHub and Hugging Face

### 4.1 Unauthenticated GitHub rate limits conflict with "no global settings / no secret"
- **Section:** Change (items 3, 4, line 54) — [v0.5.17-pinned-tool-install-and-upgrade.md:47-54]
- **Why wrong / fragile:** Line 54 states `Every function uses the arguments only, no global settings. Messages name the tool; no secret is involved.` Unauthenticated GitHub API access is limited to 60 requests/hour per IP (frequently exhausted on NAT/CI runners) and returns HTTP `403`/`429`, while gated Hugging Face repos require a token. Neither an optional auth mechanism nor HTTP 403/429 rate-limit detection (`X-RateLimit-Remaining: 0`) is specified.
- **Way to show it:** Run `_pinned_tools_outdated` / `_pinned_tool_propose` repeatedly or from a shared IP against `api.github.com`; after 60 requests/hour GitHub returns HTTP 403 rate-limit exceeded with no way to pass a token under line 54.

### 4.2 GitHub tag prefix, non-version tags, asset matching, and pagination are unspecified (NOT BUILDABLE)
- **Section:** Facts (Fact 1), Change (Pins table, items 3–4) — [v0.5.17-pinned-tool-install-and-upgrade.md:17], [L31-L34], [L47-L53]
- **Why wrong / not buildable:**
  1. **Tag naming mismatch:** `prometheus` pins `version: "3.1.0"` with tag `v3.1.0` ([system.sh:909]), `cargo-deny` uses `0.22.3` with no `v` ([system.sh:1038]), and `llama.cpp` uses `b13368`. Calling `/releases/tags/<version>` 404s on `prometheus 3.1.0`, and comparing `tag_name` (`v3.1.0`) to `version` (`3.1.0`) in `outdated` falsely marks an up-to-date pin as outdated.
  2. **Non-version / prerelease tags:** `/releases` includes drafts, prereleases (`v3.18.0-rc.0`), and non-version tags (`nightly`, `latest`, monorepo tags). Spec does not specify using `/releases/latest` vs filtering `prerelease == false && draft == false` or rejecting non-version tags.
  3. **No asset-name template:** A `llama.cpp` release has 30+ assets (CUDA/Vulkan/Metal/CPU/OS/arch). `pins.json` stores only the old URL, not an asset pattern; naive string-replacing old `version` with new `version` in the URL breaks when the old version substring appears elsewhere in the URL (e.g. `1.0` or `b1`) or when updating all entries in `platforms.<os>-<arch>`.
  4. **Pagination:** `/releases` defaults to 30 items/page and `/releases/<id>/assets` paginates (`Link: <...>; rel="next"`). Looking up an older version or an asset beyond page 1 fails without following pagination.
  5. **GitHub `digest` format & `null`:** GitHub's `assets[].digest` is `"sha256:<64-hex>"` (algorithm-prefixed) or JSON `null` (not `""`). Spec does not specify stripping `sha256:`, rejecting unknown digest algorithms, or treating `null` as missing (`jq -r '.digest'` prints literal `"null"`).
- **Way to show it:** Query `GET /repos/prometheus/prometheus/releases/tags/3.1.0` (404; tag is `v3.1.0`) and inspect `assets[].digest` on `llama.cpp` (`"sha256:..."`) vs `prometheus` `v3.1.0` (`null`).

### 4.3 Hugging Face tree API misses subdirectories, pagination, non-LFS files, and revision updates
- **Section:** Facts (Fact 2), Change (Pins table, items 3–4) — [v0.5.17-pinned-tool-install-and-upgrade.md:18], [L34], [L47-L53]
- **Why wrong / not buildable:**
  1. `/api/models/<repo>/tree/<revision>` lists **top-level entries only** unless `?recursive=true` (or subpath) is requested, and paginates via `Link` headers — any model file in a subdirectory (e.g. `gguf/model.gguf`) or past page 1 is missed and falsely reported as missing digest.
  2. Non-LFS files in the tree response have no `lfs.oid` (only git blob SHA-1 in `oid`), which must NOT be confused with SHA-256.
  3. The spec never defines how `<version>` maps to Hugging Face `<revision>` in `source: huggingface:<owner>/<repo>@<revision>` or to `/resolve/<revision>/<path>` in `url`, whether `propose` updates `@<revision>` in `source`, whether floating branches (`@main`) are forbidden like `latest`, or what endpoint `_pinned_tools_outdated` queries for Hugging Face.
- **Way to show it:** Query `/api/models/<repo>/tree/<rev>` on a repo whose `.gguf` resides inside a subdirectory — the file is omitted from the response unless `?recursive=true` or the subdirectory path is appended.

### 4.4 `publisher_sha256: "none"` is undocumented in the pins schema, and `<out-file>` same-file check is underspecified
- **Section:** Change (Pins table, item 4) — [v0.5.17-pinned-tool-install-and-upgrade.md:28-35], [L50-L53]
- **Why wrong / unsafe:**
  1. Line 51 requires `publisher_sha256: "none" in the output`, but `publisher_sha256` does not appear in the Pins file schema ([L28-L35]): unclear whether it is stdout text or a JSON field in `<out-file>` (top-level or per-platform), and whether `_pinned_tool_verify` accepts or rejects it.
  2. Line 52 ("never writes the pins file in use") needs canonical/inode equivalence (`-ef`) and symlink refusal; a string check `"$pins" == "$out"` is bypassed by `./pins.json` or a symlink to `<pins>`.

---

## 5. `must_not` test coverage, offline sandbox, and Ubuntu CI compatibility

### 5.1 Test 14 (`bash 3.2 with set -u`) cannot run under bash 3.2 on Ubuntu CI
- **Section:** Tests (Test 14), CI — [v0.5.17-pinned-tool-install-and-upgrade.md:73], [.github/workflows/ci.yaml:28-47]
- **Why not buildable / false green:** CI runs on `ubuntu-latest`, which ships GNU Bash 5.2 only (no bash 3.2 binary exists). Even on macOS (`m4-air.local`), `which -a bash` resolves `/opt/homebrew/bin/bash` (Bash 5.x) ahead of `/bin/bash` (3.2.57). If Test 14 requires bash 3.2 it fails on Ubuntu CI; if it falls back to `bash` on `PATH` it silently tests Bash 5.x, which hides bash 3.2 + `set -u` failures (such as empty-array `"${arr[@]}"` unbound variable errors).
- **Way to show it:** On `ubuntu-latest`, `bash --version` is 5.2; on `m4-air.local`, `which -a bash` prints `/opt/homebrew/bin/bash` before `/bin/bash`.

### 5.2 Test 13 (`failure in the last step`) and Test 12 (`no lock`) cannot reliably kill their mutants as specified
- **Section:** Tests (intro, Tests 12–13, Mutants) — [v0.5.17-pinned-tool-install-and-upgrade.md:58], [L71-L72], [L76]
- **Why wrong / flaky:**
  1. **Test 13:** Line 58 specifies stubbing only `curl` and `brew` on `PATH`. Without also stubbing `mv` (or a failure hook), there is no way to let the first `mv` (moving old aside) succeed and make only the second `mv` (moving new into place) fail — making `<root>` read-only fails the *first* `mv`, so the `"no way back"` mutant would **still pass**!
  2. **Test 12:** For `kind: file`, two concurrent unlocked installs using separate `<root>/.tmp.XXXXXX` dirs and atomic `mv -f` still leave one good copy, so mutant `no lock -> 12` **passes** unless Test 12 specifically exercises an `archive` install with a synchronization barrier in stub `curl` (or asserts lock serialization / single download).
- **Way to show it:** Run two unlocked `file` installs concurrently into a scratch root with separate `mktemp` staging paths — both succeed and leave one valid file, passing Test 12 even with locking completely removed.

### 5.3 `must_not` gaps (`PT-N1`, `PT-N2`, `PT-N3`) and `red_on_current` inaccuracy
- **Section:** Acceptance (`must_not`, `PT-E1`), Tests — [v0.5.17-pinned-tool-install-and-upgrade.md:58-76], [L84], [L93-L108]
- **Why wrong / incomplete:**
  1. **`PT-N1` `red_on_current` ([L95-L96]):** Cites the three installers in `scripts/lib/system.sh`, which this plan explicitly forbids modifying ([L84]), so no test turns red-on-current to green-on-new without relying on new-file absence.
  2. **`PT-N1` untested failure paths:** No named test or mutant covers: (a) archive sha256 matches but unpacked contents differ from `manifest` (or `manifest_sha256` disagrees with `manifest`), (b) `target` is a symlink for `archive` ("real folder") or `file`, (c) a regular file inside an archive replaced by a symlink to identical bytes, (d) extra broken symlink / hidden dotfile / empty dir, (e) `curl` redirect to `http://`, or (f) `brew install` installing a different version than pinned.
  3. **`PT-N2` untested failure path:** No test checks `_pinned_tool_propose` refusing when `<out-file>` resolves to `<pins>` (same path, `./pins.json`, or symlink).
  4. **`PT-N3` untested failure paths:** No test verifies old version preservation when an archive fails the bad-entry check (Test 4) or post-unpack manifest check, nor verifies zero leftover `.tmp.*` files after failure (Tests 3, 4, 13), nor tests stale-lock / interrupted-swap recovery.
  5. **`PT-E1` command ([L108]):** Uses bare `bats scripts/tests/lib/pinned_tools.bats` instead of the repo/CI clean-env gate `env -i HOME="$HOME" PATH="$PATH" bats ...` ([.github/workflows/ci.yaml:47]).
  6. **Test 4 archive synthesis across macOS/Ubuntu:** Building tarballs with absolute paths, `..`, and link-then-file-through-it portably without `python3` (not in spec deps [L26]) differs between `bsdtar` and GNU `tar` (which strip `/` and refuse `..` without `-P` / raw tar generation).

---

## 6. Open items that force the worker to guess

Every item below is left unspecified in [v0.5.17-pinned-tool-install-and-upgrade.md] and changes the public contract or security boundary:

1. **Top-level JSON structure of `<pins>` ([L28-L35]):** Array `[ {...} ]`, object keyed by tool name `{ "llama": {...} }`, or wrapped `{ "tools": [...] }`?
2. **Exact `manifest` schema & `manifest_sha256` hash algorithm/canonicalization ([L33]):** Inline JSON vs external file, entry fields (`type`, `path`, `sha256`, `target`, `mode`), empty directories, and per-platform placement.
3. **Executable permissions for `kind: file` ([L30-L32]):** Whether installed files are `chmod 0755` (binaries like `rustup-init`) or `0644` (data like `.gguf` models) — no `mode`/`executable` field exists.
4. **Role of `proof` ([L35]):** Whether `_pinned_tool_verify` / `_pinned_tool_install` ignores `proof`, warns on mismatch, or fails with exit 3.
5. **Exact stdout/stderr format of `_pinned_tools_outdated` ([L47-L48]):** Delimiter (tab vs space), column order, reason quoting, and behavior for `brew` and `huggingface` entries.
6. **Multi-platform behavior of `_pinned_tool_propose` ([L50-L53]):** Does it update only the host `<os>-<arch>` (leaving stale URLs/hashes for other platforms under the new `version`) or all platforms in `platforms`? And how does it handle `kind: brew`?
7. **Archive format & nested subdirectories ([L26], [L33], [L43-L44]):** Supported compressions/formats (`.tar.gz`, `.tar.xz`, `.tar.bz2`, `.zip`?), whether `strip` is a folder name or integer count, and whether subfolders below the one top folder are allowed (and how "same folder" symlink targets behave inside subfolders).
8. **Lock design ([L42]):** Lock file/dir name, per-root vs per-tool scope, wait timeout, stale-lock breaking policy, and exit code on timeout.
9. **Complete exit code table for all four functions ([L39-L53]).**
10. **Relationship to `scripts/lib/system.sh` / repo gates:** Whether `pinned_tools.sh` is completely standalone (no `_run_command` / `_err` / `_warn` dependency from `system.sh`), and how `AGENT_AUDIT_MAX_IF=8` ([scripts/lib/agent_rigor.sh:121]) and default-severity `shellcheck` ([.github/workflows/ci.yaml:25]) apply (not mentioned in the spec's gates).

---

## Files Changed

- **None** (read-only review; `git status --short` confirmed empty, `memory-bank/` untouched, no secrets or credentials introduced, no tests modified).


