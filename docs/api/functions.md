# lib-foundation API Reference

Source the relevant files and call functions directly:

```bash
source "$(dirname "$0")/lib/system.sh"
source "$(dirname "$0")/lib/core.sh"
source "$(dirname "$0")/lib/agent_rigor.sh"
```

## system.sh — Command Execution & Platform Utilities

### Command Execution

| Function | Description |
|---|---|
| `_run_command [--prefer-sudo|--require-sudo|--interactive-sudo|--probe '<subcmd>'|--quiet|--soft] -- <cmd> [args...]` | Core wrapper for every privileged or traced command. Honors `--prefer-sudo` (attempt non-interactive sudo first), `--require-sudo` (fail if sudo unavailable), `--interactive-sudo` (allow password prompts), `--probe` to test a subcommand before deciding on sudo, `--quiet` to suppress wrapper errors, and `--soft` to return exit codes instead of exiting. Example: `_run_command --prefer-sudo -- apt-get update`. |
| `_run_command_resolve_sudo <prog> <prefer> <require> <interactive> [probe_args...]` | Internal helper invoked by `_run_command`; resolves `_RCRS_RUNNER` to either the raw program or `sudo` with the correct flags, returning 127 when sudo is required but unavailable. A bare program name is run under sudo from `/usr/bin`, `/bin`, `/usr/sbin` or `/sbin` when it exists there, so a PATH entry such as GNU coreutils cannot shadow the binary a sudoers rule names. |
| `_command_exist <prog>` | Returns 0 if `<prog>` is found on `PATH`, 1 otherwise. |
| `_args_have_sensitive_flag <args...>` | Returns 0 when CLI args contain `--password`, `--token`, or `--username` (either `--flag value` or `--flag=value` form); used to disable tracing. |

### Platform Detection

| Function | Description |
|---|---|
| `_detect_platform` | Prints the current platform to stdout: one of `mac`, `wsl`, `debian`, `redhat`, or `linux`. Calls `_err` on unsupported platforms. Does not cache — use `_is_mac` / `_is_linux` etc. for repeated checks. |
| `_is_mac` / `_is_linux` / `_is_wsl` / `_is_redhat_family` / `_is_debian_family` | Predicates returning 0 when the current system matches the given platform family. |
| `foundation_ensure_vcluster_cli <version>` | Validate, acquire, SHA-256 verify, and return the absolute path to the versioned managed vCluster CLI. Supports Darwin/Linux `arm64`/`amd64`; uses `${XDG_DATA_HOME:-$HOME/.local/share}/lib-foundation/vcluster/<version>/vcluster`, requires `curl` only when acquisition is needed, and reuses verified binaries offline without PATH fallback. |

### Logging & Trace Control

| Function | Description |
|---|---|
| `_info <msg>` | Print `INFO: <msg>` to stderr. |
| `_warn <msg>` | Print `WARN: <msg>` to stderr. |
| `_err <msg>` | Print `ERROR: <msg>` and exit 1. |
| `_no_trace <cmd...>` | Execute a block with `set +x` to avoid leaking secrets in traces. |

### Security & PATH Safety

| Function | Description |
|---|---|
| `_safe_path` | Validates the current `PATH` for unsafe entries (world-writable directories or relative path components). Calls `_err` with the list of offending entries if any are found. |
| `_is_world_writable_dir <dir>` | Returns 0 if `<dir>` is world-writable. |
| `_set_sensitive_var <name> <value>` | Assign sensitive data to a variable without leaving traces in history. |
| `_write_sensitive_file <path> <data>` | Write a secret to disk using `0600` permissions. |
| `_remove_sensitive_file <path>` | Securely remove a previously written sensitive file. |

### Tool Wrappers (inherit `_run_command` semantics)

| Function | Description |
|---|---|
| `_kubectl ...` | Ensure `kubectl` is installed and forward arguments through `_run_command`. |
| `_helm ...` | Run `helm` with `_run_command` safety wrappers. |
| `_istioctl ...` | Run `istioctl` via `_run_command`. |
| `_k3d ...` | Run `k3d` command with logging/sudo guardrails. |
| `_curl ...` | Ensures `curl` is installed, injects `--max-time` (default: 30 s via `CURL_MAX_TIME`) when not already specified, and forwards all arguments through `_run_command --quiet`. |
| `_ip ...` | Wrapper for `ip` / `ifconfig` depending on platform. |

### Secret / Credential Store

| Function | Description |
|---|---|
| `_secret_tool ...` | Linux `secret-tool` wrapper; installs prerequisites automatically. |
| `_security ...` | macOS `security` tool wrapper. |
| `_secret_store_data <service> <key> <value>` | Persist a secret in the platform credential store. |
| `_secret_load_data <service> <key>` | Load a secret from the credential store. |
| `_secret_clear_data <service> <key>` | Remove a secret from the credential store. |
| `_store_registry_credentials <registry>` | Store OCI registry credentials securely. |
| `_load_registry_credentials <registry>` | Retrieve a stored OCI registry credential set. |
| `_registry_login <registry>` | Log into an OCI registry using stored credentials. |

### Installers (require `--interactive-sudo`)

| Function | Description |
|---|---|
| `_install_helm` | Install Helm via apt/dnf/homebrew depending on platform. |
| `_install_macmon` | Install macmon with Homebrew on Apple Silicon macOS; skips other platforms. |
| `_install_virtualbox` | Install VirtualBox with its Homebrew cask on macOS when `VBoxManage` is missing. |
| `_install_vagrant` | Install Vagrant with its Homebrew cask on macOS when `vagrant` is missing. |
| `_tailscale_app_bundle_id <app_dir>` | Print the Tailscale app bundle ID, or nothing when it cannot be read. |
| `_install_tailscale_app` | Install the Tailscale Standalone cask on macOS after refusing the Homebrew formula, App Store app, or an unrecognized existing bundle. Does not call sudo itself; Homebrew's installer may prompt. Set `TAILSCALE_APP_DIR` to override the default `/Applications/Tailscale.app` path. |
| `_install_promtool` | Install the pinned Prometheus `promtool` release after verifying its platform-specific SHA-256 checksum. |
| `_install_istioctl` | Install Istio `istioctl` 1.31.4 from its release archive after verifying the platform-specific SHA-256 checksum; accepts an existing build with the pinned minor. Set `ISTIOCTL_VERSION` to select a version with a recorded checksum. |
| `_istioctl_pinned_sha256 <version> <os> <arch>` | Print the pinned Istio `istioctl` SHA-256 checksum for a supported version and platform. |
| `_istioctl_find_existing <install_dir>` | Find an existing `istioctl` in the install directory or PATH; stores the result in the private `_ISTIOCTL_FOUND_PATH` variable. |
| `_istioctl_client_version <path>` | Read the client version from an `istioctl` binary; stores the parsed version (or `unknown`) in `_ISTIOCTL_FOUND_VERSION`. |
| `_istioctl_platform` | Detect supported istioctl OS and architecture; stores them in `_ISTIOCTL_OS` and `_ISTIOCTL_ARCH`, and exits on unsupported platforms. |
| `_istioctl_fetch_verified <version> <os> <arch> <checksum> <base_url> <tmp_dir>` | Download, verify, and extract the pinned istioctl archive into the temporary directory; removes it on failure. |
| `_istioctl_copy_into <tmp_dir> <install_dir>` | Create the install directory if needed and copy the extracted istioctl, using the configured privilege wrapper when required. |
| `_install_kubernetes_cli` | Install `kubectl` (Debian/RedHat/mac). |
| `_install_orbstack` | Install OrbStack on macOS. |
| `_install_bats_from_source` | Build and install BATS from source tarball. |
| `_ensure_bats` | Ensure BATS is installed via package manager/source. |
| `_ensure_node` | Install Node.js + npm for CLI tooling. |
| `_ensure_cargo` | Install Rust `cargo` via apt/dnf/homebrew. |
| `_ensure_copilot_cli` | Ensures the Copilot CLI binary is installed (via `brew install copilot-cli` or the official release installer) and authenticated (`_copilot_auth_check`). Exits via `_err` if installation fails. |

### Parallel Command Runner

`_run_parallel [--jobs N] --out DIR [--order-by FILE] [--retry-failed] [--flaky-ok] -- CMD [ARG...]`

Reads NUL-separated items from stdin and runs `CMD ARG... <item>` with bounded concurrency. It writes per-item logs, return codes and elapsed seconds under `DIR`, then prints a sorted summary and writes `times.txt` for later ordering. Failed items can be retried once; flaky results count as success only with `--flaky-ok`.

### Copilot CLI Integration

`_copilot_auth_check` runs unconditionally — no feature gate. Checks `COPILOT_GITHUB_TOKEN`/`GH_TOKEN`/`GITHUB_TOKEN` env tokens, then `~/.config/github-copilot/apps.json`, then `gh auth status`. Callers are responsible for feature-gating if needed.

| Function | Description |
|---|---|
| `_copilot_auth_check` | Verify Copilot auth: checks env tokens → `apps.json` → `gh auth status`; calls `_err` if all checks fail. |
| `_copilot_scope_prompt <text>` | Prepend a k3d-manager repo scope statement to `<text>` before passing to Copilot. |
| `_copilot_prompt_guard <text>` | Block prompts containing forbidden fragments (`shell(git push)`, `shell(rm`, `shell(eval`, `shell(sudo`, `shell(curl`, `shell(wget`, `shell(cd`). Calls `_err` on match. |
| `_copilot_review [--prompt\|-p <text>] [--model <id>] [<flags>...]` | Sandboxed Copilot CLI wrapper. Scopes the prompt, applies the prompt guard, runs from repo root, and passes `--deny-tool` flags for all forbidden shell operations. Returns Copilot's exit code. |
| `_ai_agent_review [--prompt\|-p <text>] [<flags>...]` | Generic AI dispatch wrapper. Reads `AI_REVIEW_FUNC` (default: `copilot`) to select backend and `AI_REVIEW_MODEL` (default: `gpt-5.4-mini`) for model. Currently supports `copilot` only; additional backends are added as new `case` branches. Passes all args through to the selected backend. |

**`_copilot_review` usage:**

```bash
source scripts/lib/system.sh

# Basic prompt
_copilot_review --prompt "Explain the _agent_lint flow in this repo."

# With model override
_copilot_review --prompt "Review staged shell changes for injection risks." \
  --model claude-sonnet-4-5

# Pipe external context into the prompt
context="$(kubectl describe pod -n vault vault-0 2>&1)"
_copilot_review --prompt "Diagnose this pod failure:\n\n${context}"
```

**`_ai_agent_review` env vars:**

| Env Var | Default | Description |
|---|---|---|
| `AI_REVIEW_FUNC` | `copilot` | AI backend to use. Currently only `copilot` is supported. |
| `AI_REVIEW_MODEL` | `gpt-5.4-mini` | Default model passed to the backend. An explicit `--model` in args takes precedence over this env default. |

**Using in another project via subtree:**

```bash
# Pull lib-foundation
git subtree add --prefix scripts/lib/foundation \
  https://github.com/wilddog64/lib-foundation.git main --squash

# Source and use
source scripts/lib/foundation/scripts/lib/system.sh
_ai_agent_review --prompt "Your prompt here."
```

> **Note:** `_copilot_scope_prompt` hardcodes "k3d-manager repository" in the scope header it prepends to every prompt. When using lib-foundation in another project, the AI receives incorrect repo context. Override `_copilot_scope_prompt` in your consumer shell to customize the scope statement.

**Wire AI lint in a pre-commit hook:**

```bash
# In your pre-commit hook, before calling _agent_lint:
export AGENT_LINT_AI_FUNC="_copilot_review"
export ENABLE_AGENT_LINT=1
```

`_agent_lint` reads `AGENT_LINT_AI_FUNC` and calls it with staged `.sh`, `.js`, and `.md` files. The AI step is skipped when `AGENT_LINT_AI_FUNC` is unset or the named function is not defined. The gate variable defaults to `ENABLE_AGENT_LINT`; set `AGENT_LINT_GATE_VAR` to use a different env var name.

### Utilities

| Function | Description |
|---|---|
| `_sha256_12 <data>` | Output the first 12 chars of the SHA-256 of `<data>`. |
| `_version_ge <verA> <verB>` | Return 0 when `verA ≥ verB` using semantic version comparison. |
| `_failfast_on` / `_failfast_off` | Toggle `set -e` for the current shell. |
| `_add_exit_trap <handler>` / `_cleanup_register <handler>` | Register a cleanup handler invoked on script exit. |
| `_k3dm_repo_root` | Return the repo root directory (via git or script location). |
| `_detect_cluster_name` | Derive cluster name from current kubeconfig context. |

### Internal Helpers (not for direct use)

`_install_debian_kubernetes_client`, `_install_redhat_kubernetes_client`, `_install_debian_docker`, `_install_redhat_docker`, `_install_mac_helm`, `_install_redhat_helm`, `_install_debian_helm`, `_install_debian_kubectl`, `_install_redhat_kubectl` — platform-specific installers invoked by the higher-level workflows.

## pinned_tools.sh — Pinned Tool Installs

| Function | Description |
|---|---|
| `_pinned_tool_verify <pins> <root> <name>` | Verify the installed file, archive tree, or Homebrew formula against a schema 1 pins file without network access or writes. |
| `_pinned_tool_install <pins> <root> <name>` | Verify an existing install or download, check, and transactionally install the pinned tool. |
| `_pinned_tools_outdated <pins>` | List each pin, newest publisher version or revision (including Homebrew revisions), state, and reason without changing the pins or installed tools. |
| `_pinned_tool_propose <pins> <name> <version-or-revision> <out-file>` | Validate downloads for every pinned platform and write a new pins file for review; never installs or overwrites an output file. |

## core.sh — Cluster Lifecycle

### Public Functions

| Function | Signature | Description |
|---|---|---|
| `deploy_cluster [--provider k3d\|k3s\|orbstack] [--force-k3s] [cluster_name]` | Provider-aware cluster bootstrap including Istio and provider exports; resolves provider interactively or via env. |
| `destroy_cluster [cluster_name]` | Destroy the active provider cluster. |
| `create_cluster [cluster_name] [http_port=8000] [https_port=8443] [--dry-run\|-n] [-h\|--help]` | Create infrastructure for the active provider. `--dry-run` resolves the provider and prints intent without creating. |
| `create_k3d_cluster` / `create_k3s_cluster` | Create provider-specific clusters. |
| `destroy_k3d_cluster` / `destroy_k3s_cluster` | Destroy provider-specific clusters. |
| `deploy_k3d_cluster` / `deploy_k3s_cluster` | Deploy full cluster stacks for k3d/k3s. |
| `deploy_ldap` | Deploy OpenLDAP directory to the active cluster. |
| `expose_ingress [setup|status|remove]` | Expose cluster ingress externally or manage ingress forwarding. |
| `setup_ingress_forward` / `status_ingress_forward` / `remove_ingress_forward` | Manage ingress port-forwarding for local access. |

### Stable Internal Utilities

| Function | Description |
|---|---|
| `_cluster_provider` | Resolves the active provider in precedence order: `K3D_MANAGER_PROVIDER` → `K3DMGR_PROVIDER` → `CLUSTER_PROVIDER` → auto-detected (`k3d` binary → `k3s` binary → `k3d` default). Normalizes to lowercase; exits via `_err` on unsupported values. |
| `_deploy_cluster_resolve_provider <platform> <provider_cli> <force_k3s>` | Sets the `_DCRS_PROVIDER` global to the resolved provider: CLI flag → `--force-k3s` → env overrides → mac/interactive/k3d default. Does not print or return a value. |
| `_deploy_cluster_prompt_provider` | Interactive prompt for provider selection (TTY only). |
| `_resolve_script_dir` | Portable symlink-aware `SCRIPT_DIR` helper. |
| `_ensure_path_exists <dir>` | Ensure a directory exists, creating it with sudo if required. |
| `_ensure_port_available <port>` | Fail fast if a TCP port is already bound locally. |

## agent_rigor.sh — Agent Safety Checks

| Function | Signature | Description |
|---|---|---|
| `_agent_checkpoint <label>` | Commit the working tree with a checkpoint message before a risky change (no-op if clean). |
| `_agent_audit` | Audits staged diffs for BATS and Python test/assertion removal, Python syntax errors (including extensionless Python shebang files), dangerous Python calls, if-count threshold violations (default: 8, configurable via `AGENT_AUDIT_MAX_IF`), bare `sudo` calls (a `sudo` command word only — `_run_command`'s own `--prefer-sudo`/`--require-sudo`/`--interactive-sudo` flags are not flagged, and a privileged command run on another host may carry a trailing `# agent-audit: remote-sudo` marker), `kubectl exec` commands with inline credentials, and hardcoded IPv4 literals in staged `.yaml`/`.yml` files. An intentional Python assertion replacement may add `# agent-audit: allow assert-removed <reason>` on an added line in that file; the marker does not exempt a test-function count decrease. Python dangerous-call findings may use the marker `# agent-audit: allow <rule> <reason>`. `AGENT_AUDIT_PY_TEST_GLOB` customizes Python test globs; `AGENT_AUDIT_PYTHON` selects the syntax-check interpreter. Set `AGENT_IP_ALLOWLIST` to a regular file path listing repo-relative paths to exempt from the IP check (one path per line; lines beginning with `#` are ignored). Returns non-zero if any check fails. |
| `_agent_lint` | AI-based lint pass on staged files matching `AGENT_LINT_GLOBS` (default: `*.sh *.js *.md`). Gated by `AGENT_LINT_GATE_VAR` (default: `ENABLE_AGENT_LINT=1`). Invokes the function named by `AGENT_LINT_AI_FUNC` with staged file names and rules from `scripts/etc/agent/lint-rules.md`. No-op when gate is off or no matching files are staged. |

## Global Variables

| Variable | Description |
|---|---|
| `_RCRS_RUNNER` | Populated by `_run_command_resolve_sudo` with the final runner array. |
| `_DCRS_PROVIDER` | Helper scratch variable set by `_deploy_cluster_resolve_provider` for downstream use.

## Installation Helpers

### `_ensure_antigravity_ide`

Installs the Antigravity IDE if not already present.

| Platform | Method |
|---|---|
| macOS | `brew install --cask antigravity` |
| Debian/Ubuntu | `apt-get install -y antigravity` |
| RedHat/Fedora | `dnf install -y antigravity` |

Returns 0 if installed; calls `_err` if all methods fail.

### `_ensure_antigravity_mcp_playwright`

Ensures Antigravity is configured to launch the Playwright MCP server. Requires `jq`.
- Determines `mcp_config.json` path via `_antigravity_mcp_config_path()`
- Creates the file if missing
- Adds the `playwright` entry `{ "command": "npx", "args": ["-y", "@playwright/mcp@<version>"] }` if not already present; version comes from the `PLAYWRIGHT_MCP_VERSION` env var (defaults to a pinned release — does **not** use `latest`)

### `_antigravity_browser_ready`

Waits for Antigravity (launched with `--remote-debugging-port=9222`) to expose the WebSocket endpoint.

```
_antigravity_browser_ready [timeout_seconds]
```

Returns 0 when port 9222 responds to `curl -sf http://localhost:9222/json`; otherwise calls `_err` after the timeout.

### `_browser_launch`

Ensures the Playwright-managed Chromium CDP endpoint is available, launching it when needed and then running the ACG session check.

### `_cdp_browser_ready`

Waits for the CDP endpoint used by `_browser_launch` to respond.

```
_cdp_browser_ready [timeout_seconds]
```

Uses `PLAYWRIGHT_CDP_HOST` and `PLAYWRIGHT_CDP_PORT` (defaulting to `127.0.0.1:9222`) and calls `_err` after the timeout.
