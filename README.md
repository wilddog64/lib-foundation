# lib-foundation

Shared Bash foundation library extracted from [`k3d-manager`](https://github.com/wilddog64/k3d-manager).

## Contents

| File | Purpose |
|---|---|
| `scripts/lib/core.sh` | Cluster lifecycle operations — create, destroy, deploy, provider abstraction |
| `scripts/lib/system.sh` | System utilities — `_run_command` privilege model, package helpers, OS detection, BATS install |
| `scripts/lib/agent_rigor.sh` | Agent audit tooling — `_agent_checkpoint`, `_agent_audit`, `_agent_lint`, pre-commit hook |
| `scripts/lib/acg/` | Optional ACG module — `acg_*` AWS sandbox lifecycle, `gcp_*` credential extraction, Playwright/CDP helpers |

## Integration

This library is embedded into consumers via **git subtree**. The core library stays zero-node; the
optional `scripts/lib/acg/` module is opt-in and installs its own Node deps only when needed:

```bash
# Add as subtree (first time)
git subtree add --prefix=scripts/lib/foundation \
  https://github.com/wilddog64/lib-foundation.git main --squash

# Pull updates
git subtree pull --prefix=scripts/lib/foundation \
  https://github.com/wilddog64/lib-foundation.git main --squash
```

## Consumers

- [`k3d-manager`](https://github.com/wilddog64/k3d-manager) — local Kubernetes platform manager
- `rigor-cli` — agent audit tooling (planned)
- `shopping-carts` — app cluster deployment (planned)

## Optional ACG Module

`scripts/lib/acg/` is the browser-automation module imported from lib-acg. Its public shell API is
`acg_*` for AWS sandbox lifecycle and `gcp_*` for GCP credential extraction. The module sources
`scripts/lib/system.sh` via `../system.sh`, keeps its Node/Playwright dependencies isolated in the
module directory, and uses `npm ci` from `package-lock.json` when you want to run the acg CI/tests.

- `npm run check` in `scripts/lib/acg/` runs `node --check` over the module JS files.
- `npm test` in `scripts/lib/acg/` runs the Jest unit tests.
- `npm run test:e2e` / `make credential-test` remain manual browser gates and are not part of core
  shellcheck/BATS validation.
- When reviewing changes under `scripts/lib/acg/playwright/**/*.js`, keep the Playwright helpers and
  fixtures isolated from the core Bash library.

### Session-check contract

`acg_session_check.js` is the unattended-login gate. It reports which path produced an
authenticated browser and never prints a credential value:

| Marker | Meaning |
|---|---|
| `ACG_SESSION_OK path=existing-session` | already authenticated; no login attempted |
| `ACG_SESSION_OK path=auto-login` | signed in unattended during this run |
| `ACG_SESSION_OK path=manual-login` | a human signed in interactively during this run; only reachable when `K3DM_NONINTERACTIVE` is unset **and** stdout is a TTY, so it never occurs in CI or an unattended gate |
| `ACG_CREDENTIALS: username=… password=…` | store health only — `present`, `empty` or `absent` |
| `ACG_CREDENTIALS_REQUIRED` | store unusable while `K3DM_ACG_REQUIRE_CREDENTIALS=1` |
| `ACG_LOGIN_FIELDS_MISSING` | the sign-in form did not yield its email or password step; `ACG_LOGIN_DIAG` adds `step=email` or `step=password` (`login_form_unavailable`), `step=password` (`password_step_unavailable`), or `step=submitted` (`login_failed`) |
| `ACG_LOGIN_MFA_REQUIRED` | MFA challenge detected and deliberately refused |
| `ACG_SESSION_EXPIRED` | unauthenticated; unattended login unavailable |

The `path=` suffix is load-bearing for callers that need to prove auto-login itself works:
without it, a run that merely reused a human's leftover browser session was indistinguishable
from a successful unattended login, which is how headless auto-login stayed broken while the
gate reported success. The three values above are the complete set emitted by
`acg_session_check.js` — a caller matching on `path=` should treat an unrecognized value as a
failure rather than as success, and a gate that must prove *unattended* login should accept
`auto-login` alone.

`K3DM_ACG_REQUIRE_CREDENTIALS=1` makes the check **fail closed** — it exits on
`ACG_CREDENTIALS_REQUIRED` when the credential store is unusable instead of falling back to a
pre-existing session. The default (unset) behavior is unchanged and still allows that fallback.
Consumers running the check as an acceptance gate should set it; interactive use generally
should not.

## Key Contracts

### `_run_command` (system.sh)

Privilege escalation wrapper. Never call `sudo` directly — use this instead.

```bash
_run_command --interactive-sudo -- apt-get install -y jq  # prompt for sudo if needed (install helpers)
_run_command --prefer-sudo -- some-cmd                     # sudo if available, else current user (non-interactive)
_run_command --require-sudo -- mkdir /etc/myapp            # fail if sudo unavailable
_run_command --probe 'config current-context' -- kubectl get nodes  # probe then decide
_run_command --quiet -- command_that_might_fail            # suppress stderr, return exit code
```

### `_detect_platform` (system.sh)

Single source of truth for OS detection. Returns: `mac`, `wsl`, `debian`, `redhat`, `linux`.

### `foundation_ensure_vcluster_cli <version>` (system.sh)

Ensures the requested vCluster CLI version (without a leading `v`) is available and returns its
absolute managed executable path on stdout. The verified binary is stored at
`${XDG_DATA_HOME:-$HOME/.local/share}/lib-foundation/vcluster/<version>/vcluster`.
The helper supports macOS and Linux on `arm64`/`amd64`, requires only the existing `curl`
prerequisite for acquisition, verifies the release SHA-256 before activation, and serializes
concurrent installs per version. An already verified managed binary is reused offline; there is
no package-manager installation or fallback to an arbitrary `vcluster` on `PATH`.

### `_cluster_provider` (core.sh)

Returns active provider string (`k3d`, `k3s`, `orbstack`). Controlled by
`CLUSTER_PROVIDER` / `K3D_MANAGER_PROVIDER` / `K3DMGR_PROVIDER`.

### `_agent_audit` (agent_rigor.sh)

The pre-commit hook (`scripts/hooks/pre-commit`) runs `_agent_audit` on the staged changes. Any
failed check blocks the commit, and the message names the file and the rule.

| Staged files | Check |
|---|---|
| `*.bats` | fewer `@test` blocks, or removed `assert_*` lines |
| `*.sh` | more `if` blocks per function than `AGENT_AUDIT_MAX_IF` (default 8); bare `sudo` (use `_run_command`); tab indentation |
| any | `kubectl exec` with an inline credential |
| `*.yaml`, `*.yml` | hardcoded IPv4 address (exempt paths listed in the file named by `AGENT_IP_ALLOWLIST`) |
| Python test files | fewer `def test_` functions, removed `assert` / `self.assert…` lines, or a deleted test file |
| Python files | syntax error in the staged version (skipped with a warning when the interpreter is missing) |
| Python, non-test | `shell=True`, `eval(`, `exec(`, a `"sudo"` string, or a `"--password"` / `"--token"` / `"--username"` string |

A **Python file** ends in `.py`, or has no extension and starts with a `python` shebang. A
**Python test file** matches `AGENT_AUDIT_PY_TEST_GLOB` (default `*/tests/* test_*.py *_test.py`)
on its path or file name. `AGENT_AUDIT_PYTHON` picks the interpreter for the syntax check
(default `python3`). Comment lines are ignored by the Python dangerous-call rules.

When a dangerous call is intended, mark the line with the rule name and a reason. A marker
without a reason does not count:

```python
subprocess.run(cmd, shell=True)  # agent-audit: allow shell-true cmd is a fixed literal
```

The rule names are `shell-true`, `eval`, `exec`, `sudo` and `sensitive-flag`. Shell scripts that
run a privileged command on another host use the trailing marker `# agent-audit: remote-sudo`.

An edited assertion counts as removed. If an assertion replacement is intentional, add the marker
to an added line in that file with a non-empty reason; it is visible in the audit output:

```python
assert value2  # agent-audit: allow assert-removed format changed
```

The marker does not exempt a decrease in Python test-function count.

`_agent_lint` (opt-in AI lint, `ENABLE_AGENT_LINT=1`) reviews staged files matching
`AGENT_LINT_GLOBS` (default `*.sh *.js *.md`).

## Contributed Scripts and Templates

Standalone tools for the spec-driven multi-agent workflow — copy into your repo or
Claude Code installation. Not part of the Bash library.

| File | Purpose | Install to |
|---|---|---|
| `scripts/etc/contrib/agent-pickup.sh` | Agent orientation on session start | `bin/agent-pickup.sh` in your repo |
| `scripts/etc/contrib/handoff-skill.md` | Claude Code `/handoff` skill template | `~/.claude/commands/handoff.md` |
| `scripts/etc/contrib/statusline.sh` | Claude Code status line | via `/statusline-setup` skill |

[Full contrib docs →](docs/contrib.md)

---

## Development

```bash
# Run BATS tests (requires bats ≥ 1.11) — always use env -i for clean environment
env -i PATH="/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin" HOME="$HOME" TMPDIR="$TMPDIR" \
  bash --norc --noprofile -c 'bats scripts/tests/lib/'

# shellcheck
shellcheck scripts/lib/core.sh scripts/lib/system.sh
```

## Code Style

- `set -euo pipefail` on all scripts
- Public functions: no leading underscore
- Private functions: prefix with `_`
- Double-quote all variable expansions
- No bare `sudo` — use `_run_command --interactive-sudo` for install helpers, `--prefer-sudo` for non-interactive contexts

---

## Releases

| Version | Date | Highlights |
|---|---|---|
| [v0.5.15](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.15) | 2026-12-05 | ACG tooling overrides transitive `cross-spawn` to `^7.1.1` (7.1.2): clears GHSA-ghv9-86vm-4v8m (critical) and GHSA-m6qr-m48x-3xhh / GHSA-w3gc-668g-rf8f (high), all Windows-only; guard test `dependency_pins.test.js` |
| [v0.5.14](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.14) | 2026-11-30 | ACG Pluralsight auto-login handles email-then-password and password-only sign-in screens, submits within the field's form (untyped submit buttons, formless fallback), reports a missing password step without a screenshot; `ACG_LOGIN_DIAG` adds `step=` |
| [v0.5.13](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.13) | 2026-11-29 | `_run_command` masks `--password`, `--token` and `--docker-password` values in failure messages; ACG Ghost State recovery and visible-browser launch are opt-out via `K3DM_ACG_NO_GHOST_RECOVERY=1` / `K3DM_NONINTERACTIVE=1` |
| [v0.5.12](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.12) | 2026-11-27 | ACG sandbox SSH hosts live in `~/.ssh/k3dm-sandbox.conf` (Include required before any Host block); teardown removes the sandbox aliases |
| [v0.5.11](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.11) | 2026-11-26 | `_install_tailscale_app` installs the Tailscale Standalone cask on macOS and refuses conflicting installs |

<details><summary>Older releases</summary>

| Version | Date | Highlights |
|---|---|---|
| [v0.5.10](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.10) | 2026-11-24 | `_istioctl_client_version` uses `version --remote=false`, so the pin check cannot hang on an unreachable cluster |
| [v0.5.9](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.9) | 2026-11-23 | `_install_istioctl` split into five `_istioctl_*` helpers to pass the agent audit's `if` limit; behaviour unchanged (17-test characterization suite) |
| [v0.5.8](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.8) | 2026-11-23 | `_install_istioctl` pins istioctl 1.31.4 from the GitHub release archive verified by pinned SHA-256, instead of Istio's `master` download script; other minors refused with a one-line fix |
| [v0.5.7](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.7) | 2026-11-18 | `_run_parallel_worker` and `_foundation_vcluster_lock` claim locks with `noclobber` files instead of `mkdir` (uutils `mkdir` on ubuntu-26.04 let two callers both win); `run_parallel.bats` flake fixes |
| [v0.5.6](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.6) | 2026-11-14 | ACG unattended login records which page it saw on failure (`ACG_LOGIN_DIAG`, 0600 screenshot only when no credential was filled, `fill_failed` without the call log that echoed the password); `_run_command` and `_run_command_resolve_sudo` run under macOS `/bin/bash` 3.2 with `set -u` |
| [v0.5.5](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.5) | 2026-11-12 | `_run_parallel` (bounded-concurrency NUL-item runner with per-item logs, results and retry) and `_install_promtool` (pinned 3.1.0, SHA-256 verified), plus `_install_macmon`, `_install_virtualbox`, `_install_vagrant`; ACG hub SSH key and fingerprint validation; vCluster CLI lock held under functrace; `brace-expansion` 1.1.21 |
| [v0.5.4](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.4) | 2026-10-17 | `acg_teardown` reports failure instead of success: returns 2 when the stack lookup fails (anything but "does not exist") and 3 when delete-stack or the delete wait fails, rather than reporting "nothing to tear down" or exiting the caller's shell |
| [v0.5.3](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.3) | 2026-10-16 | `_secret_store_data` (macOS) keeps the secret off argv: hex value sent over `security -i` stdin; a failed Keychain write now returns non-zero and keeps the existing item (`-U` update instead of delete-then-add); service/key names with whitespace, quotes or a backslash are rejected |
| [v0.5.2](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.2) | 2026-10-11 | `_agent_audit`: a replaced Python assertion can be committed with a per-file `# agent-audit: allow assert-removed <reason>` marker on an added line; unmarked removals now name the file and the removed lines; the test-count check keeps no escape |
| [v0.5.1](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.1) | 2026-10-06 | ACG watcher checks every 30 min (was 3.5 h, which missed the 65 min extend window); yesterday's shutdown time read as expired, not ~22 h left; extend waits for the button and the launchd wrapper runs Node by absolute path; sudo runs bare names from system dirs, not the user's PATH; self-contained CDP readiness wait; `_agent_audit` no longer flags `_run_command`'s `*-sudo` flags |
| [v0.5.0](https://github.com/wilddog64/lib-foundation/releases/tag/v0.5.0) | 2026-10-04 | `_agent_audit` audits staged Python files (test shrinkage, syntax, dangerous calls with `# agent-audit: allow` markers); `# agent-audit: remote-sudo` marker; session-check contract documented |
| [v0.4.18](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.18) | 2026-09-24 | `ACG_SESSION_OK path=` marker and `K3DM_ACG_REQUIRE_CREDENTIALS=1` fail-closed gate; headless login selector fixes; package renamed `lib-foundation-acg`; brace-expansion / js-yaml audit fixes |
| [v0.4.17](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.17) | 2026-09-12 | Explicit signed-out detection and Prism monogram login signal; chrome-cdp launchd agent uses the managed Chromium and `pw-profile`; credential-test no longer restarts a sandbox over a broken CLI; sign-in wait no longer targets the dead `id.pluralsight.com` host |
| [v0.4.16](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.16) | 2026-09-12 | `browserslist` family lockfile bump (GHSA-73wf-gq98-2v4g, GHSA-c83g-rgw3-j3cx) |
| [v0.4.15](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.15) | 2026-09-05 | `_install_hermes_agent` / `_uninstall_hermes_agent` read-only launchd installer; 5 BATS |
| [v0.4.14](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.14) | 2026-09-04 | ACG sandbox reveal/provision clicks use a dispatched MouseEvent (`_robustClick`) |
| [v0.4.13](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.13) | 2026-08-21 | `foundation_ensure_vcluster_cli` — checksum-verified, per-version vCluster CLI install; 7 BATS |
| [v0.4.12](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.12) | 2026-08-21 | Count-agnostic ACG agent fleet (`ACG_AGENT_COUNT`), numeric agent-IP discovery; `make shellcheck-lib` / `make bats` |
| [v0.4.11](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.11) | 2026-08-20 | `js-yaml` 3.15.1 (CVE-2026-59870) |
| [v0.4.10](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.10) | 2026-08-20 | ACG stale-route credential recovery; CDP listener reclaim on probe failure |
| [v0.4.9](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.9) | 2026-08-14 | `_dry_run_active` / `_dry_guard` DRY_RUN primitives |
| [v0.4.8](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.8) | 2026-07-25 | `brace-expansion` 1.1.16 (GHSA-3jxr-9vmj-r5cp) |
| [v0.4.7](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.7) | 2026-07-23 | `acg_check_ttl` exit-code capture made `set -e`-safe |
| [v0.4.6](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.6) | 2026-07-21 | `acg_restart` entrypoint restored; stale `playwright-artifacts-*` sweep |
| [v0.4.4](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.4) | 2026-07-13 | ACG Extend sandbox-tab routing fix; `js-yaml` 3.15.0 |
| [v0.4.3](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.3) | 2026-07-07 | Session-check render-timing race fix; parallel logged-in probes |
| [v0.4.2](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.2) | 2026-07-06 | Headless CDP auto-login with stale-browser reclaim/reuse; managed Chromium for CDP |
| [v0.4.1](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.1) | 2026-07-06 | Headless Pluralsight auto-login for unattended provisioning |
| [v0.4.0](https://github.com/wilddog64/lib-foundation/releases/tag/v0.4.0) | 2026-06-22 | lib-acg absorbed as the optional `scripts/lib/acg/` module; `_ensure_agy_cli`; `_run_command_resolve_sudo` no-TTY `sudo -n` fallback |
| [v0.3.19](https://github.com/wilddog64/lib-foundation/releases/tag/v0.3.19) | 2026-05-03 | `_copilot_auth_check` token/apps.json/gh fallback chain; `_copilot_review` deny-tool pattern fix; 6 BATS |
| [v0.3.17](https://github.com/wilddog64/lib-foundation/releases/tag/v0.3.17) | 2026-05-01 | `_ai_agent_review` dispatch wrapper (`AI_REVIEW_FUNC`/`AI_REVIEW_MODEL`); `_copilot_review` rename; `K3DM_ENABLE_AI` gate removed from backend; `_agent_lint` glob expanded to `.sh`/`.js`/`.md`; 3 BATS |
| [v0.3.16](https://github.com/wilddog64/lib-foundation/releases/tag/v0.3.16) | 2026-04-05 | `_agent_audit` IP allowlist: `grep -Fqx -- "$file"` prevents dash-prefix paths from being parsed as grep flags; 2 BATS |
| [v0.3.15](https://github.com/wilddog64/lib-foundation/releases/tag/v0.3.15) | 2026-03-31 | `_agent_audit` IP allowlist — `AGENT_IP_ALLOWLIST` env var skips IP check for listed paths; 2 BATS |
| [v0.3.14](https://github.com/wilddog64/lib-foundation/releases/tag/v0.3.14) | 2026-03-27 | `agy` binary detection, `_antigravity_browser_ready` curl fast-fail, NUL-safe tab scan, doc + CHANGE.md fixes; 78 BATS |
| [v0.3.13](https://github.com/wilddog64/lib-foundation/releases/tag/v0.3.13) | 2026-03-25 | `_antigravity_browser_ready` curl probe fix — `_run_command --soft -- curl` replaces `_curl` to allow polling retries |
| [v0.3.12](https://github.com/wilddog64/lib-foundation/releases/tag/v0.3.12) | 2026-03-25 | `_ensure_antigravity_ide`, `_ensure_antigravity_mcp_playwright`, `_antigravity_browser_ready` — Antigravity IDE install + Playwright MCP config helpers; 7 BATS |
| [v0.3.11](https://github.com/wilddog64/lib-foundation/releases/tag/v0.3.11) | 2026-03-25 | `_agent_audit` YAML hardcoded-IP check — staged `.yaml`/`.yml` files with IPv4 addresses fail pre-commit |
| [v0.3.8](https://github.com/wilddog64/lib-foundation/releases/tag/v0.3.8) | 2026-03-24 | `_agent_audit` tab indentation enforcement — staged `.sh` files with tab/mixed indent fail pre-commit; 15 BATS |
| [v0.3.7](https://github.com/wilddog64/lib-foundation/releases/tag/v0.3.7) | 2026-03-24 | `system.sh` if-count cleanup — extract `_run_command_handle_failure` + `_node_install_via_redhat`; clears k3d-manager allowlist |
| [v0.3.6](https://github.com/wilddog64/lib-foundation/releases/tag/v0.3.6) | 2026-03-23 | `doc_hygiene.sh`: exclude fenced code blocks from Check 2; add CoreDNS Check 4 (21 BATS) |

</details>

[Full release history →](docs/releases.md)
