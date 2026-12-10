# shellcheck shell=bash
if [[ -z "${SCRIPT_DIR:-}" ]]; then
    SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd)"
fi

: "${K3DM_AGENT_RIGOR_LIB_SOURCED:=0}"

function _k3dm_repo_root() {
   local root=""

   if command -v git >/dev/null 2>&1; then
      root="$(git rev-parse --show-toplevel 2>/dev/null || true)"
      if [[ -n "$root" ]]; then
         printf '%s\n' "$root"
         return 0
      fi
   fi

   if [[ -n "${SCRIPT_DIR:-}" ]]; then
      root="$(cd "${SCRIPT_DIR}/.." >/dev/null 2>&1 && pwd)"
      printf '%s\n' "$root"
      return 0
   fi

   pwd
}

if [[ "${K3DM_AGENT_RIGOR_LIB_SOURCED}" != "1" ]]; then
   agent_rigor_lib_path="${SCRIPT_DIR}/lib/agent_rigor.sh"
   if [[ -r "$agent_rigor_lib_path" ]]; then
      # shellcheck source=/dev/null
      source "$agent_rigor_lib_path"
      K3DM_AGENT_RIGOR_LIB_SOURCED=1
   fi
   unset agent_rigor_lib_path
fi

function _command_exist() {
    command -v "$1" &> /dev/null
}

# _run_command_resolve_sudo <prog> <prefer_sudo> <require_sudo> <interactive_sudo> [probe_args...]
#
# Resolves the runner array (plain prog, sudo -n prog, or sudo prog) and stores
# it in the global _RCRS_RUNNER. _RCRS_RUNNER is reset unconditionally on entry;
# caller reads it after this returns and may unset it when done.
# A bare program name is run from /usr/bin, /bin, /usr/sbin or /sbin when it exists there, so sudoers rules that name those paths match.
#
# Returns 127 if --require-sudo is set but sudo is unavailable.
function _run_command_resolve_sudo() {
  local prog="$1"
  local prefer_sudo="$2"
  local require_sudo="$3"
  local interactive_sudo="$4"
  shift 4
  local -a probe_args=("$@")

  _RCRS_RUNNER=()

  local -a sudo_flags=()
  if (( interactive_sudo == 0 )); then
    sudo_flags=(-n)
  elif (( interactive_sudo == 1 )) && [[ ! -t 0 || ! -t 1 ]]; then
    sudo_flags=(-n)
  fi

  local sudo_prog="$prog"
  if [[ "$prog" != */* ]]; then
    local _sys_dir
    for _sys_dir in /usr/bin /bin /usr/sbin /sbin; do
      if [[ -x "${_sys_dir}/${prog}" ]]; then
        sudo_prog="${_sys_dir}/${prog}"
        break
      fi
    done
  fi

  if (( require_sudo )); then
    if (( interactive_sudo )) || sudo -n true >/dev/null 2>&1; then
      _RCRS_RUNNER=(sudo ${sudo_flags[@]+"${sudo_flags[@]}"} "$sudo_prog")
    else
      echo "sudo non-interactive not available" >&2
      _RCRS_RUNNER=()
      return 127
    fi
    return 0
  fi

  if (( ${#probe_args[@]} )); then
    if "$prog" "${probe_args[@]}" >/dev/null 2>&1; then
      _RCRS_RUNNER=("$prog")
    elif (( interactive_sudo )) && sudo ${sudo_flags[@]+"${sudo_flags[@]}"} "$sudo_prog" "${probe_args[@]}" >/dev/null 2>&1; then
      _RCRS_RUNNER=(sudo ${sudo_flags[@]+"${sudo_flags[@]}"} "$sudo_prog")
    elif sudo -n "$sudo_prog" "${probe_args[@]}" >/dev/null 2>&1; then
      _RCRS_RUNNER=(sudo -n "$sudo_prog")
    elif (( prefer_sudo && interactive_sudo )); then
      _RCRS_RUNNER=(sudo ${sudo_flags[@]+"${sudo_flags[@]}"} "$sudo_prog")
    elif (( prefer_sudo )) && sudo -n true >/dev/null 2>&1; then
      _RCRS_RUNNER=(sudo -n "$sudo_prog")
    else
      _RCRS_RUNNER=("$prog")
    fi
    return 0
  fi

  if (( prefer_sudo && interactive_sudo )); then
    _RCRS_RUNNER=(sudo ${sudo_flags[@]+"${sudo_flags[@]}"} "$sudo_prog")
  elif (( prefer_sudo )) && sudo -n true >/dev/null 2>&1; then
    _RCRS_RUNNER=(sudo -n "$sudo_prog")
  else
    _RCRS_RUNNER=("$prog")
  fi
}

# _run_command_handle_failure <prog> <rc> <quiet> <soft> <runner+args...>
# Logs failure (unless quiet) and either returns rc (soft) or calls _err (hard).
function _run_command_handle_failure() {
  local prog="$1" rc="$2" quiet="$3" soft="$4"
  shift 4
  _run_command_masked_argv "$@"
  local cmd_str="$_RCMA_MASKED_ARGV"
  if (( quiet == 0 )); then
    printf '%s command failed (%d): ' "$prog" "$rc" >&2
    printf '%s' "$cmd_str" >&2
    printf '\n' >&2
  fi
  if (( soft )); then
    return "$rc"
  else
    _err "failed to execute ${cmd_str% }: $rc"
  fi
}

# _run_command_masked_argv <argv...>
# Formats argv with shell quoting while masking password and token values for diagnostics.
function _run_command_masked_argv() {
  local arg expect_secret=0 quoted
  _RCMA_MASKED_ARGV=""

  for arg in "$@"; do
    if (( expect_secret )); then
      _RCMA_MASKED_ARGV+=" ***"
      expect_secret=0
      continue
    fi
    case "$arg" in
      --password=*|--token=*|--docker-password=*)
        printf -v quoted '%q' "${arg%%=*}"
        _RCMA_MASKED_ARGV+=" ${quoted}=***"
        ;;
      --password|--token|--docker-password)
        printf -v quoted '%q' "$arg"
        _RCMA_MASKED_ARGV+=" ${quoted}"
        expect_secret=1
        ;;
      *)
        printf -v quoted '%q' "$arg"
        _RCMA_MASKED_ARGV+=" ${quoted}"
        ;;
    esac
  done
  _RCMA_MASKED_ARGV="${_RCMA_MASKED_ARGV# }"
}

# _run_command [--quiet] [--prefer-sudo|--require-sudo] [--probe '<subcmd>'] -- <prog> [args...]
# - --quiet         : suppress wrapper error message (still returns real exit code)
# - --prefer-sudo   : use sudo -n if available, otherwise run as user
# - --require-sudo  : fail if sudo -n not available
# - --probe '...'   : subcommand to test env/permissions (e.g., for kubectl: 'config current-context')
# - --              : end of options; after this comes <prog> and its args
#
# Returns the command's real exit code; prints a helpful error unless --quiet.
function _run_command() {
  local quiet=0 prefer_sudo=0 require_sudo=0 interactive_sudo=0 probe="" soft=0
  local -a probe_args=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-exit|--soft) soft=1; shift;;
      --quiet)        quiet=1; shift;;
      --prefer-sudo)  prefer_sudo=1; shift;;
      --require-sudo) require_sudo=1; shift;;
      --interactive-sudo) interactive_sudo=1; prefer_sudo=1; shift;;
      --probe)        probe="$2"; shift 2;;
      --)             shift; break;;
      *)              break;;
    esac
  done

  local prog="${1:?usage: _run_command [opts] -- <prog> [args...]}"
  shift

  if ! command -v "$prog" >/dev/null 2>&1; then
    (( quiet )) || echo "$prog: not found in PATH" >&2
    if (( soft )); then
      return 127
    else
      exit 127
    fi
  fi

  if [[ -n "$probe" ]]; then
    read -r -a probe_args <<< "$probe"
  fi

  # Decide runner: user vs sudo -n vs sudo (interactive)
  _RCRS_RUNNER=()
  local resolver_rc=0
  if (( quiet )); then
    _run_command_resolve_sudo "$prog" \
      "$prefer_sudo" "$require_sudo" "$interactive_sudo" \
      ${probe_args[@]+"${probe_args[@]}"} 2>/dev/null || resolver_rc=$?
  else
    _run_command_resolve_sudo "$prog" \
      "$prefer_sudo" "$require_sudo" "$interactive_sudo" \
      ${probe_args[@]+"${probe_args[@]}"} || resolver_rc=$?
  fi

  if (( resolver_rc != 0 )); then
    if (( soft )); then
      return 127
    else
      exit 127
    fi
  fi
  local -a runner=("${_RCRS_RUNNER[@]}")
  unset _RCRS_RUNNER

  # Execute and preserve exit code
  "${runner[@]}" "$@"
  local rc=$?

  if (( rc != 0 )); then
    _run_command_handle_failure "$prog" "$rc" "$quiet" "$soft" "${runner[@]}" "$@"
    return "$?"
  fi

  return 0
}

# _args_have_sensitive_flag <argv...>
# Returns success when argv contains a flag whose value should not be traced.
function _args_have_sensitive_flag() {
  local arg
  local expect_secret=0

  for arg in "$@"; do
    if (( expect_secret )); then
      return 0
    fi
    case "$arg" in
      --password|--token|--username|--docker-password)
        expect_secret=1
        ;;
      --password=*|--token=*|--username=*|--docker-password=*)
        return 0
        ;;
    esac
  done

  return 1
}

_ensure_secret_tool() {
  _command_exist secret-tool && return 0
  _is_linux || return 1

  if _command_exist apt-get ; then
    _run_command --prefer-sudo -- env DEBIAN_FRONTEND=noninteractive apt-get update
    _run_command --prefer-sudo -- env DEBIAN_FRONTEND=noninteractive apt-get install -y libsecret-tools
  elif _command_exist dnf ; then
    _run_command --prefer-sudo -- dnf -y install libsecret
  elif _command_exist yum; then
    _run_command --prefer-sudo -- yum -y install libsecret
  elif _command_exist microdnf ; then
    _run_command --prefer-sudo -- microdnf -y install libsecret
  else
    echo "Cannot install secret-tool: no known package manager found" >&2
    exit 127
  fi

  command -v secret-tool >/dev/null 2>&1
}

function _install_redhat_kubernetes_client() {
  if ! _command_exist kubectl; then
     _run_command --interactive-sudo -- dnf install -y kubernetes-client
  fi
}

function _secret_tool() {
   _ensure_secret_tool >/dev/null 2>&1
   _run_command --quiet -- secret-tool "$@"
}

# macOS only
function _security() {
   _run_command --quiet -- security "$@"
}

function _set_sensitive_var() {
   local name="${1:?variable name required}"
   local value="${2:-}"
   local wasx=0
   case $- in *x*) wasx=1; set +x;; esac
   printf -v "$name" '%s' "$value"
   (( wasx )) && set -x
}

function _write_sensitive_file() {
   local path="${1:?path required}"
   local data="${2:-}"
   local wasx=0
   local old_umask
   case $- in *x*) wasx=1; set +x;; esac
   old_umask=$(umask)
   umask 077
   printf '%s' "$data" > "$path"
   local rc=$?
   if (( rc == 0 )); then
      chmod 600 "$path" 2>/dev/null || true
   fi
   umask "$old_umask"
   (( wasx )) && set -x
   return "$rc"
}

function _remove_sensitive_file() {
   local path="${1:-}"
   local wasx=0
   if [[ -z "$path" ]]; then
      return 0
   fi
   case $- in *x*) wasx=1; set +x;; esac
   rm -f -- "$path"
   (( wasx )) && set -x
}

function _decode_hex_blob() {
   local blob="${1:-}"
   local wasx=0
   case $- in *x*) wasx=1; set +x;; esac
   if [[ -n "$blob" && "$blob" =~ ^[0-9a-fA-F]+$ && $(( ${#blob} % 2 )) -eq 0 ]]; then
      local decoded=""
      decoded=$(python3 - "$blob" <<'PY'
import binascii
import sys
try:
    sys.stdout.write(binascii.unhexlify(sys.argv[1]).decode("utf-8"))
except Exception:
    sys.stdout.write(sys.argv[1])
PY
      )
      (( wasx )) && set -x
      printf '%s' "$decoded"
      return 0
   fi
   (( wasx )) && set -x
   printf '%s' "$blob"
}

function _json_escape() {
   local value="${1:-}"
   value="${value//\\/\\\\}"
   value="${value//\"/\\\"}"
   printf '%s' "$value"
}

function _write_registry_config() {
   local host="${1:?registry host required}"
   local username="${2:?username required}"
   local password="${3:?password required}"
   local destination="${4:?destination required}"

   local auth=""
   auth=$(printf '%s:%s' "$username" "$password" | base64 | tr -d $'\r\n')

   local esc_user esc_pass
   esc_user=$(_json_escape "$username")
   esc_pass=$(_json_escape "$password")

   local config=""
   config=$'{\n  "auths": {\n'
   printf -v config '%s    "%s": {\n      "username": "%s",\n      "password": "%s",\n      "auth": "%s"\n    }' \
      "$config" "$host" "$esc_user" "$esc_pass" "$auth"

   if [[ "$host" == "registry-1.docker.io" ]]; then
      printf -v config '%s,\n    "%s": {\n      "username": "%s",\n      "password": "%s",\n      "auth": "%s"\n    }\n' \
         "$config" "https://index.docker.io/v1/" "$esc_user" "$esc_pass" "$auth"
   else
      config+=$'\n'
   fi

   config+=$'  }\n}\n'

   _write_sensitive_file "$destination" "$config"
}

function _build_credential_blob() {
   local username="${1:?username required}"
   local password="${2:?password required}"
   local blob=""
   local wasx=0
   case $- in *x*) wasx=1; set +x;; esac
   printf -v blob 'username=%s\npassword=%s\n' "$username" "$password"
   (( wasx )) && set -x
   printf '%s' "$blob"
}

function _parse_credential_blob() {
   local blob="${1:-}"
   local username_var="${2:?username variable required}"
   local password_var="${3:?password variable required}"
   local username=""
   local password=""
   local line key value

   if [[ -z "$blob" ]]; then
      return 1
   fi

   while IFS='=' read -r key value; do
      case "$key" in
         username) username="$value" ;;
         password) password="$value" ;;
      esac
   done <<<"$blob"

   if [[ -z "$username" || -z "$password" ]]; then
      return 1
   fi

   _set_sensitive_var "$username_var" "$username"
   _set_sensitive_var "$password_var" "$password"
   return 0
}

function _oci_registry_host() {
   local ref="${1:-}"
   if [[ "$ref" == oci://* ]]; then
      ref="${ref#oci://}"
      printf '%s\n' "${ref%%/*}"
      return 0
   fi
   return 1
}

function _secret_tool_ready() {
   if _command_exist secret-tool; then
      return 0
   fi

   if _is_linux; then
      if _ensure_secret_tool >/dev/null 2>&1; then
         return 0
      fi
   fi

   return 1
}

function _store_registry_credentials() {
   local context="${1:?context required}"
   local host="${2:?registry host required}"
   local username="${3:?username required}"
   local password="${4:?password required}"
   local blob=""
   local blob_file=""

   blob=$(_build_credential_blob "$username" "$password") || return 1
   blob_file=$(mktemp -t registry-cred.XXXXXX) || return 1
   _write_sensitive_file "$blob_file" "$blob"

   if _is_mac; then
      local service="${context}:${host}"
      local account="${context}"
      local rc=0
      # shellcheck disable=SC2016
      _no_trace bash -c 'security delete-generic-password -s "$1" >/dev/null 2>&1 || true' _ "$service" >/dev/null 2>&1
      # shellcheck disable=SC2016
      if ! _no_trace bash -c 'security add-generic-password -s "$1" -a "$2" -w "$3" >/dev/null' _ "$service" "$account" "$blob"; then
         rc=$?
      fi
      _remove_sensitive_file "$blob_file"
      return $rc
   fi

   if _secret_tool_ready; then
      local label="${context} registry ${host}"
      local rc=0
      # shellcheck disable=SC2016
      _no_trace bash -c 'secret-tool clear service "$1" registry "$2" type "$3" >/dev/null 2>&1 || true' _ "$context" "$host" "helm-oci" >/dev/null 2>&1
      local store_output=""
      # shellcheck disable=SC2016
      store_output=$(_no_trace bash -c 'secret-tool store --label "$1" service "$2" registry "$3" type "$4" < "$5"' _ "$label" "$context" "$host" "helm-oci" "$blob_file" 2>&1)
      local store_rc=$?
      if (( store_rc != 0 )) || [[ -n "$store_output" ]]; then
         rc=${store_rc:-1}
         if [[ -z "$store_output" ]]; then
            store_output="unable to persist credentials via secret-tool"
         fi
         _warn "[${context}] secret-tool store failed for ${host}: ${store_output}"
      fi
      _remove_sensitive_file "$blob_file"
      if (( rc == 0 )); then
         return 0
      fi
   fi

   _remove_sensitive_file "$blob_file"
   _warn "[${context}] unable to persist OCI credentials securely; re-supply --username/--password on next run"
   return 1
}

function _registry_login() {
   local host="${1:?registry host required}"
   local username="${2:-}"
   local password="${3:-}"
   local registry_config="${4:-}"
   local pass_file=""

   if [[ -z "$username" || -z "$password" ]]; then
      return 1
   fi

   pass_file=$(mktemp -t helm-pass.XXXXXX) || return 1
   if ! _write_sensitive_file "$pass_file" "$password"; then
      _remove_sensitive_file "$pass_file"
      return 1
   fi

   local login_output=""
   local login_rc=0
   if [[ -n "$registry_config" ]]; then
      # shellcheck disable=SC2016
      login_output=$(_no_trace bash -c 'HELM_REGISTRY_CONFIG="$4" helm registry login "$1" --username "$2" --password-stdin < "$3"' _ "$host" "$username" "$pass_file" "$registry_config" 2>&1) || login_rc=$?
   else
      # shellcheck disable=SC2016
      login_output=$(_no_trace bash -c 'helm registry login "$1" --username "$2" --password-stdin < "$3"' _ "$host" "$username" "$pass_file" 2>&1) || login_rc=$?
   fi
   _remove_sensitive_file "$pass_file"

   if (( login_rc != 0 )); then
      if [[ -n "$login_output" ]]; then
         _warn "[helm] registry login failed for ${host}: ${login_output}"
      else
         _warn "[helm] registry login failed for ${host}; ensure credentials are valid."
      fi
      return 1
   fi

   _info "[helm] authenticated OCI registry ${host}"
   return 0
}

function _load_registry_credentials() {
   local context="${1:?context required}"
   local host="${2:?registry host required}"
   local username_var="${3:?username variable required}"
   local password_var="${4:?password variable required}"
   local blob=""

   if _is_mac; then
      local service="${context}:${host}"
      # shellcheck disable=SC2016
      blob=$(_no_trace bash -c 'security find-generic-password -s "$1" -w' _ "$service" 2>/dev/null || true)
   elif _command_exist secret-tool; then
      # shellcheck disable=SC2016
      blob=$(_no_trace bash -c 'secret-tool lookup service "$1" registry "$2" type "$3"' _ "$context" "$host" "helm-oci" 2>/dev/null || true)
   fi

   if [[ -z "$blob" ]]; then
      return 1
   fi

   blob=$(_decode_hex_blob "$blob")

   _parse_credential_blob "$blob" "$username_var" "$password_var" || return 1
   return 0
}

function _secret_store_data() {
   local service="${1:?service name required}"
   local key="${2:?entry key required}"
   local data="${3:-}"
   local label="${4:-${service} ${key}}"
   local type="${5:-note}"

   if _is_mac; then
      local rc=0
      local name=""
      local hex=""
      local command=""
      for name in "$service" "$key"; do
         if [[ "$name" == *[[:space:]\"\'\\]* ]]; then
            _warn "[secret] invalid service or key"
            return 1
         fi
      done
      hex=$(printf '%s' "$data" | xxd -p | tr -d '\n')
      if [[ -n "$hex" ]]; then
         command="add-generic-password -U -s ${service} -a ${key} -X ${hex}"
      else
         command="add-generic-password -U -s ${service} -a ${key} -X \"\""
      fi
      # shellcheck disable=SC2016
      printf '%s\n' "$command" |
         _no_trace bash -c 'security -i >/dev/null' || rc=$?
      if (( rc != 0 )); then
         _warn "[secret] unable to store data for ${service}/${key}"
      fi
      return "$rc"
   fi

   if _secret_tool_ready; then
      local tmp rc=0 store_output=""
      tmp=$(mktemp -t secret-data.XXXXXX) || return 1
      if ! _write_sensitive_file "$tmp" "$data"; then
         _remove_sensitive_file "$tmp"
         return 1
      fi
      # shellcheck disable=SC2016
      _no_trace bash -c 'secret-tool clear service "$1" name "$2" type "$3" >/dev/null 2>&1 || true' _ "$service" "$key" "$type"
      # shellcheck disable=SC2016
      store_output=$(_no_trace bash -c 'secret-tool store --label "$1" service "$2" name "$3" type "$4" < "$5"' _ "$label" "$service" "$key" "$type" "$tmp" 2>&1)
      rc=$?
      _remove_sensitive_file "$tmp"
      if (( rc != 0 )) || [[ -n "$store_output" ]]; then
         _warn "[secret] unable to store data for ${service}/${key}: ${store_output:-unknown error}"
         return ${rc:-1}
      fi
      return 0
   fi

   _warn "[secret] secure storage unavailable; install secret-tool or run on macOS"
   return 1
}

function _secret_load_data() {
   local service="${1:?service name required}"
   local key="${2:?entry key required}"
   local type="${3:-note}"
   local value=""

   if _is_mac; then
      # shellcheck disable=SC2016
      value=$(_no_trace bash -c 'security find-generic-password -s "$1" -a "$2" -w' _ "$service" "$key" 2>/dev/null || true)
   elif _command_exist secret-tool; then
      # shellcheck disable=SC2016
      value=$(_no_trace bash -c 'secret-tool lookup service "$1" name "$2" type "$3"' _ "$service" "$key" "$type" 2>/dev/null || true)
   fi

   if [[ -z "$value" ]]; then
      return 1
   fi

   printf '%s' "$value"
   return 0
}

function _secret_clear_data() {
   local service="${1:?service name required}"
   local key="${2:?entry key required}"
   local type="${3:-note}"

   if _is_mac; then
      # shellcheck disable=SC2016
      _no_trace bash -c 'security delete-generic-password -s "$1" -a "$2" >/dev/null 2>&1 || true' _ "$service" "$key"
      return 0
   fi

   if _command_exist secret-tool; then
      # shellcheck disable=SC2016
      _no_trace bash -c 'secret-tool clear service "$1" name "$2" type "$3" >/dev/null 2>&1 || true' _ "$service" "$key" "$type"
      return 0
   fi

   return 1
}

function _install_debian_kubernetes_client() {
   if _command_exist kubectl ; then
      echo "kubectl already installed, skipping"
      return 0
   fi

   echo "Installing kubectl on Debian/Ubuntu system..."

   # Create the keyrings directory if it doesn't exist
   _run_command --interactive-sudo -- mkdir -p /etc/apt/keyrings

   # Download the Kubernetes signing key
   if [[ ! -e "/etc/apt/keyrings/kubernetes-apt-keyring.gpg" ]]; then
      curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.28/deb/Release.key \
         | _run_command --interactive-sudo -- gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
   fi

   # Add the Kubernetes apt repository
   echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.28/deb/ /" | \
      _run_command --interactive-sudo -- tee /etc/apt/sources.list.d/kubernetes.list > /dev/null

   # Update apt package index
   _run_command --interactive-sudo -- apt-get update -y

   # Install kubectl
   _run_command --interactive-sudo -- apt-get install -y kubectl

}

function _install_kubernetes_cli() {
   if _is_redhat_family ; then
      _install_redhat_kubernetes_client
   elif _is_debian_family ; then
      _install_debian_kubernetes_client
   elif _is_mac ; then
      if ! _command_exist kubectl ; then
         _run_command --quiet -- brew install kubectl
      fi
   elif _is_wsl ; then
      if grep "debian" /etc/os-release &> /dev/null; then
        _install_debian_kubernetes_client
      elif grep "redhat" /etc/os-release &> /dev/null; then
         _install_redhat_kubernetes_client
      fi
   fi
}

function _is_mac() {
   if [[ "$(uname -s)" == "Darwin" ]]; then
      return 0
   else
      return 1
   fi
}

function _install_mac_helm() {
  _run_command --quiet -- brew install helm
}

function _install_redhat_helm() {
  _run_command --interactive-sudo -- dnf install -y helm
}

function _install_debian_helm() {
  # 1) Prereqs
  _run_command --interactive-sudo -- apt-get update
  _run_command --interactive-sudo -- apt-get install -y curl gpg apt-transport-https

   # 2) Add Helm’s signing key (to /usr/share/keyrings)
   _run_command -- curl -fsSL https://packages.buildkite.com/helm-linux/helm-debian/gpgkey | \
      _run_command -- gpg --dearmor | \
      _run_command --interactive-sudo -- tee /usr/share/keyrings/helm.gpg >/dev/null

   # 3) Add the Helm repo (with signed-by, required on 24.04)
   echo "deb [signed-by=/usr/share/keyrings/helm.gpg] https://packages.buildkite.com/helm-linux/helm-debian/any/ any main" | \
   _run_command --interactive-sudo -- tee /etc/apt/sources.list.d/helm-stable-debian.list

   # 4) Install
   _run_command --interactive-sudo -- apt-get update
   _run_command --interactive-sudo -- apt-get install -y helm

}

function _install_helm() {
  if _command_exist helm; then
    echo helm already installed, skip
    return 0
  fi

  if _is_mac; then
    _install_mac_helm
  elif _is_redhat_family ; then
    _install_redhat_helm
  elif _is_debian_family ; then
    _install_debian_helm
  elif _is_wsl ; then
    if grep "debian" /etc/os-release &> /dev/null; then
      _install_debian_helm
    elif grep "redhat" /etc/os-release &> /dev/null; then
       _install_redhat_helm
    fi
  fi
}

function _install_macmon() {
  if ! _is_mac; then
    _info "macmon is macOS-only"
    return 0
  fi
  if [[ "$(uname -m)" != "arm64" ]]; then
    _info "macmon needs Apple Silicon"
    return 0
  fi
  _command_exist macmon && return 0
  if ! _command_exist brew; then
    _warn "Homebrew is required to install macmon"
    return 1
  fi
  ( _run_command -- brew install macmon ) || return $?
  _info "macmon installed"
}

function _install_mac_cask() {
  local label="$1"
  local binary="$2"
  local cask="$3"
  if ! _is_mac; then
    _warn "${label} installation is supported only on macOS"
    return 1
  fi
  _command_exist "${binary}" && return 0
  if ! _command_exist brew; then
    _warn "Homebrew is required to install ${label}"
    return 1
  fi
  _run_command --soft -- brew install --cask "${cask}" || return $?
  _info "${label} installed"
}

function _install_virtualbox() {
  _install_mac_cask VirtualBox VBoxManage virtualbox
}

function _install_vagrant() {
  _install_mac_cask Vagrant vagrant vagrant
}

# Print the Tailscale app bundle identifier when it can be read.
function _tailscale_app_bundle_id() {
  plutil -extract CFBundleIdentifier raw -- "$1/Contents/Info.plist" 2>/dev/null || true
}

# Install the Tailscale Standalone app without accepting conflicting variants.
function _install_tailscale_app() {
  local app_dir="${TAILSCALE_APP_DIR:-/Applications/Tailscale.app}" bundle_id
  if ! _is_mac; then
    _warn "Tailscale app installation is supported only on macOS"
    return 1
  fi
  if _command_exist brew && brew list --formula tailscale >/dev/null 2>&1; then
    _warn "Homebrew tailscale formula is installed; remove it first with: brew services stop tailscale; brew uninstall tailscale"
    return 1
  fi
  if [[ -e "$app_dir" || -L "$app_dir" ]]; then
    bundle_id="$(_tailscale_app_bundle_id "$app_dir")"
    case "$bundle_id" in
      io.tailscale.ipn.macsys) return 0 ;;
      io.tailscale.ipn.macos)
        _warn "Tailscale App Store variant is installed; quit Tailscale and delete /Applications/Tailscale.app first"
        return 1
        ;;
      "")
        _warn "unreadable bundle ID at $app_dir"
        return 1
        ;;
      *)
        _warn "unexpected Tailscale bundle ID '$bundle_id' at $app_dir"
        return 1
        ;;
    esac
  fi
  if ! _command_exist brew; then
    _warn "Homebrew is required to install the Tailscale app"
    return 1
  fi
  _run_command --soft -- brew install --cask tailscale-app || return $?
  if [[ ! -d "$app_dir" ]] || [[ "$(_tailscale_app_bundle_id "$app_dir")" != "io.tailscale.ipn.macsys" ]]; then
    _warn "Tailscale Standalone app installation did not produce the expected bundle at $app_dir"
    return 1
  fi
  _info "Tailscale (Standalone) installed; open it from Applications to allow its system extension and log in"
}

function _promtool_pinned_sha256() {
  local version="$1" os="$2" arch="$3"
  [[ "$version" == "3.1.0" ]] || return 1
  case "${os}-${arch}" in
    darwin-amd64) printf '%s\n' 'de958826f9ca20003b30c48fa3f2fcfa67b2a3aebcabd6230e90bb94f92d86e8' ;;
    darwin-arm64) printf '%s\n' '8ebe1d60d8864ae3e10a359c3b543563e972505e5ef6fe1d00586d86a7e813fc' ;;
    linux-amd64) printf '%s\n' '9a9d1e115d1745826b13aec3f1409780b9fcf1d4206746cb4faee46ca5add70c' ;;
    linux-arm64) printf '%s\n' 'c12b9e368006873df0c8865771af0434a3edfc8c8eaeea62b73d3974bff7f2a1' ;;
    *) return 1 ;;
  esac
}

function _install_promtool() {
  local version="${PROMTOOL_VERSION:-3.1.0}" os arch target work tarball url expected actual extracted tmp_target rc=0
  target="${PROMTOOL_INSTALL_DIR:-${HOME}/.local/bin}/promtool"
  mkdir -p "${target%/*}" || return 1
  if [[ -x "$target" ]] && "$target" --version 2>/dev/null | head -n 1 | grep -Fq "promtool, version ${version} "; then
    return 0
  fi
  case "$(uname -s)" in
    Darwin) os="darwin" ;;
    Linux) os="linux" ;;
    *) _warn "Cannot install promtool: unsupported platform '$(uname -s)'"; return 1 ;;
  esac
  case "$(uname -m)" in
    arm64|aarch64) arch="arm64" ;;
    x86_64|amd64) arch="amd64" ;;
    *) _warn "Cannot install promtool: unsupported architecture '$(uname -m)'"; return 1 ;;
  esac
  expected="$(_promtool_pinned_sha256 "$version" "$os" "$arch")" || {
    _warn "No pinned promtool checksum for ${version}-${os}-${arch}"
    return 1
  }
  tarball="prometheus-${version}.${os}-${arch}.tar.gz"
  url="${PROMTOOL_BASE_URL:-https://github.com/prometheus/prometheus/releases/download}/v${version}/${tarball}"
  work="$(mktemp -d 2>/dev/null)" || return 1
  if [[ -z "$work" ]]; then return 1; fi
  if ! ( _run_command -- curl -fsSL -o "${work}/${tarball}" "$url" ); then
    rm -rf "$work"
    return 1
  fi
  if command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 256 "${work}/${tarball}" | awk '{print $1}')" || rc=1
  elif command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "${work}/${tarball}" | awk '{print $1}')" || rc=1
  else
    _warn "Cannot verify promtool: shasum or sha256sum is required"
    rm -rf "$work"
    return 1
  fi
  if (( rc != 0 )) || [[ "$actual" != "$expected" ]]; then
    _warn "promtool checksum mismatch: expected ${expected}, actual ${actual}"
    rm -rf "$work"
    return 1
  fi
  if ! tar -xzf "${work}/${tarball}" -C "$work" "prometheus-${version}.${os}-${arch}/promtool"; then
    rm -rf "$work"
    return 1
  fi
  extracted="${work}/prometheus-${version}.${os}-${arch}/promtool"
  tmp_target="${target}.tmp.$$"
  if ! cp "$extracted" "$tmp_target" || ! chmod 0755 "$tmp_target" || ! mv -f "$tmp_target" "$target"; then
    rm -f "$tmp_target"
    rm -rf "$work"
    return 1
  fi
  rm -rf "$work"
  return 0
}

function _rustup_pinned_sha256() {
  local version="${1:-}" target="${2:-}"
  [[ "$version" == "1.29.3" ]] || return 1
  case "$target" in
    aarch64-apple-darwin) printf '%s\n' '63752a1919a3a4793173ec70f8f212621a7ce38ba6a246095984482f4de20f9f' ;;
    x86_64-apple-darwin) printf '%s\n' 'bc107f1fb0228de7fa32413c89c1b305cea9cd256e94b01150cd054128145429' ;;
    x86_64-unknown-linux-gnu) printf '%s\n' 'b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55' ;;
    aarch64-unknown-linux-gnu) printf '%s\n' '9f608c142e0e38a78957d0661ba1dfaf0b6fb37184cfaa4b9a0aa57af6184282' ;;
    *) return 1 ;;
  esac
}

function _install_rustup() {
  local version="${RUSTUP_VERSION:-1.29.3}" cargo_home="${CARGO_HOME:-${HOME}/.cargo}" rustup_home="${RUSTUP_HOME:-${HOME}/.rustup}"
  local os arch target="" expected="" actual="" work="" url="" out="" first="" rc=0
  os="$(uname -s)"
  arch="$(uname -m)"
  local bin="${CARGO_HOME:-${HOME}/.cargo}/bin/rustup"
  if [[ -x "$bin" ]]; then
    out="$("$bin" --version 2>/dev/null || true)"
    first="${out%%$'\n'*}"
    if [[ "$first" == "rustup ${version}" || "$first" == "rustup ${version} "* ]]; then
      if [[ -f "${rustup_home}/settings.toml" ]] && grep -Fxq 'auto_self_update = "disable"' "${rustup_home}/settings.toml"; then return 0; fi
      if CARGO_HOME="$cargo_home" "$bin" set auto-self-update disable; then return 0; fi
      _warn "Failed to disable rustup self-update"
      return 1
    fi
  fi
  case "${os}-${arch}" in
    Darwin-arm64|Darwin-aarch64) target="aarch64-apple-darwin" ;;
    Darwin-x86_64|Darwin-amd64) target="x86_64-apple-darwin" ;;
    Linux-x86_64|Linux-amd64) target="x86_64-unknown-linux-gnu" ;;
    Linux-aarch64|Linux-arm64) target="aarch64-unknown-linux-gnu" ;;
    *) _warn "Cannot install rustup: unsupported platform ${os}-${arch}"; return 1 ;;
  esac
  expected="$(_rustup_pinned_sha256 "$version" "$target")" || { _warn "No pinned rustup-init checksum for ${version}-${target}"; return 1; }
  url="${RUSTUP_BASE_URL:-https://static.rust-lang.org/rustup/archive}/${version}/${target}/rustup-init"
  work="$(mktemp -d 2>/dev/null)" || return 1
  if ! ( _run_command -- curl -fsSL -o "${work}/rustup-init" -- "$url" ); then rm -rf "$work"; return 1; fi
  if command -v shasum >/dev/null 2>&1; then actual="$(shasum -a 256 "${work}/rustup-init" | awk '{print $1}')" || rc=1
  elif command -v sha256sum >/dev/null 2>&1; then actual="$(sha256sum "${work}/rustup-init" | awk '{print $1}')" || rc=1
  else _warn "Cannot verify rustup: shasum or sha256sum is required"; rm -rf "$work"; return 1; fi
  if (( rc != 0 )) || [[ "$actual" != "$expected" ]]; then _warn "rustup checksum mismatch: expected ${expected}, actual ${actual}"; rm -rf "$work"; return 1; fi
  if ! chmod 0755 "${work}/rustup-init" || ! CARGO_HOME="$cargo_home" "${work}/rustup-init" -y --no-modify-path --profile minimal --default-toolchain none; then
    _warn "rustup installer failed"
    rm -rf "$work"
    return 1
  fi
  rm -rf "$work"
  if ! CARGO_HOME="$cargo_home" "${cargo_home}/bin/rustup" set auto-self-update disable; then _warn "Failed to disable rustup self-update"; return 1; fi
  return 0
}

function _cargo_deny_pinned_sha256() {
  local version="${1:-}" target="${2:-}"
  [[ "$version" == "0.22.3" ]] || return 1
  case "$target" in
    aarch64-apple-darwin) printf '%s\n' 'be9bf38764d7b87998a27cd1897e507161bd6ac18fca12609cb292b6853ba4c9' ;;
    x86_64-unknown-linux-musl) printf '%s\n' 'f035cdae94653ba549241b4ef9e442b35649e9f7f5c1ee462381571763a9ff8c' ;;
    aarch64-unknown-linux-musl) printf '%s\n' '7058ed596d0c395c793f8b9da2a5f9c1701bcf80988bead0e3774b30fc15b68d' ;;
    *) return 1 ;;
  esac
}

function _install_cargo_deny() {
  local version="${CARGO_DENY_VERSION:-0.22.3}" target_path="${CARGO_DENY_INSTALL_DIR:-${HOME}/.local/bin}/cargo-deny"
  local os arch target="" expected="" actual="" work="" tarball="" url="" out="" first="" rc=0 extracted="" tmp_target=""
  os="$(uname -s)"
  arch="$(uname -m)"
  if [[ -x "$target_path" ]]; then
    out="$("$target_path" --version 2>/dev/null || true)"
    first="${out%%$'\n'*}"
    if [[ "$first" == "cargo-deny ${version}" || "$first" == "cargo-deny ${version} "* ]]; then return 0; fi
  fi
  case "${os}-${arch}" in
    Darwin-arm64|Darwin-aarch64) target="aarch64-apple-darwin" ;;
    Linux-x86_64|Linux-amd64) target="x86_64-unknown-linux-musl" ;;
    Linux-aarch64|Linux-arm64) target="aarch64-unknown-linux-musl" ;;
    Darwin-x86_64|Darwin-amd64) _warn "cargo-deny has no prebuilt binary for x86_64-apple-darwin"; return 1 ;;
    *) _warn "Cannot install cargo-deny: unsupported platform ${os}-${arch}"; return 1 ;;
  esac
  expected="$(_cargo_deny_pinned_sha256 "$version" "$target")" || { _warn "No pinned cargo-deny checksum for ${version}-${target}"; return 1; }
  tarball="cargo-deny-${version}-${target}.tar.gz"
  url="${CARGO_DENY_BASE_URL:-https://github.com/EmbarkStudios/cargo-deny/releases/download}/${version}/${tarball}"
  work="$(mktemp -d 2>/dev/null)" || return 1
  if ! ( _run_command -- curl -fsSL -o "${work}/${tarball}" -- "$url" ); then rm -rf "$work"; return 1; fi
  if command -v shasum >/dev/null 2>&1; then actual="$(shasum -a 256 "${work}/${tarball}" | awk '{print $1}')" || rc=1
  elif command -v sha256sum >/dev/null 2>&1; then actual="$(sha256sum "${work}/${tarball}" | awk '{print $1}')" || rc=1
  else _warn "Cannot verify cargo-deny: shasum or sha256sum is required"; rm -rf "$work"; return 1; fi
  if (( rc != 0 )) || [[ "$actual" != "$expected" ]]; then _warn "cargo-deny checksum mismatch: expected ${expected}, actual ${actual}"; rm -rf "$work"; return 1; fi
  if ! tar -xzf "${work}/${tarball}" -C "$work" "cargo-deny-${version}-${target}/cargo-deny"; then rm -rf "$work"; return 1; fi
  extracted="${work}/cargo-deny-${version}-${target}/cargo-deny"
  if ! mkdir -p "${target_path%/*}"; then rm -rf "$work"; return 1; fi
  tmp_target="$(mktemp "${target_path}.tmp.XXXXXX")" || { rm -rf "$work"; return 1; }
  if ! cp "$extracted" "$tmp_target" || ! chmod 0755 "$tmp_target" || ! mv -f "$tmp_target" "$target_path"; then rm -f "$tmp_target"; rm -rf "$work"; return 1; fi
  rm -rf "$work"
  return 0
}

# _run_parallel_worker <out> <cmd...> <item>
function _run_parallel_worker() {
  local out="$1" item key base n start end rc
  shift
  item="${!#}"
  set -- "${@:1:$(($# - 1))}"
  base="$(printf '%s' "$item" | sed 's/[^A-Za-z0-9._-]/_/g')"
  [[ -n "$base" ]] || base="_"
  key="$base"
  n=1
  while ! ( set -o noclobber; : >"${out}/.${key}.lock" ) 2>/dev/null; do
    n=$((n + 1)); key="${base}-${n}"
  done
  start="$(date +%s)"
  if "$@" "$item" >"${out}/${key}.log" 2>&1; then rc=0; else rc=$?; fi
  end="$(date +%s)"
  printf '%s\n' "$rc" >"${out}/${key}.rc"
  printf '%s\n' "$((end - start))" >"${out}/${key}.sec"
  printf '%s\n' "$item" >"${out}/${key}.item"
  # Keep the claim lock until the next run so sanitized keys cannot be reused.
  return 0
}

# _run_parallel [--jobs N] --out DIR [--order-by FILE] [--retry-failed] [--flaky-ok] -- CMD [ARG...]
function _run_parallel() {
  local jobs="" out="" order="" retry=0 flaky_ok=0 arg tmp started ended key item rc sec retry_start retry_end retry_sec status overall=0 slow_item="" slow_sec=-1 idx seconds known
  local -a items=() ordered=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --jobs) [[ $# -ge 2 ]] || return 2; jobs="$2"; shift 2 ;;
      --out) [[ $# -ge 2 ]] || return 2; out="$2"; shift 2 ;;
      --order-by) [[ $# -ge 2 ]] || return 2; order="$2"; shift 2 ;;
      --retry-failed) retry=1; shift ;;
      --flaky-ok) flaky_ok=1; shift ;;
      --) shift; break ;;
      *) return 2 ;;
    esac
  done
  [[ -n "$out" && $# -gt 0 ]] || return 2
  [[ -z "$order" || -r "$order" ]] || return 2
  if [[ -n "$jobs" ]]; then
    [[ "$jobs" =~ ^[1-9][0-9]*$ ]] || return 2
  elif jobs="$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null)" && [[ "$jobs" =~ ^[1-9][0-9]*$ ]]; then :
  elif jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null)" && [[ "$jobs" =~ ^[1-9][0-9]*$ ]]; then :
  else jobs=1
  fi
  mkdir -p "$out" || return 1
  rm -f "$out"/*.log "$out"/*.rc "$out"/*.sec "$out"/*.item "$out"/times.txt "$out"/*.try1.log 2>/dev/null || true
  rm -rf "$out"/.*.lock 2>/dev/null || true
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/run-parallel.XXXXXX")" || return 1
  started="$(date +%s)"
  while IFS= read -r -d '' item || [[ -n "$item" ]]; do items+=("$item"); done
  if (( ${#items[@]} == 0 )); then printf 'TOTAL 0s\n'; rm -rf "$tmp"; return 0; fi
  if [[ -n "$order" ]]; then
    idx=0
    for item in "${items[@]}"; do
      known=0
      while IFS=' ' read -r seconds arg; do [[ "$arg" == "$item" ]] && known=1; done <"$order"
      (( known )) || ordered+=("$idx")
      idx=$((idx + 1))
    done
    while IFS=' ' read -r seconds arg; do
      [[ "$seconds" =~ ^[0-9]+$ ]] || continue
      idx=0
      for item in "${items[@]}"; do
        if [[ "$arg" == "$item" ]]; then printf '%s\t%s\n' "$seconds" "$idx" >>"$tmp/ranks"; fi
        idx=$((idx + 1))
      done
    done <"$order"
    if [[ -s "$tmp/ranks" ]]; then
      while IFS="$(printf '\t')" read -r seconds idx; do ordered+=("$idx"); done < <(sort -t "$(printf '\t')" -k1,1nr "$tmp/ranks")
    fi
    for idx in "${ordered[@]}"; do printf '%s\0' "${items[$idx]}" >>"$tmp/input"; done
  else
    printf '%s\0' "${items[@]}" >"$tmp/input"
  fi
  # shellcheck disable=SC2016
  xargs -0 -n 1 -P "$jobs" bash -c 'source "$1"; shift; out="$1"; shift; _run_parallel_worker "$out" "$@"' _ "${BASH_SOURCE[0]}" "$out" "$@" <"$tmp/input"
  rc=$?
  (( rc == 0 )) || { rm -rf "$tmp"; return 1; }
  : >"$out/times.txt"
  for arg in "$out"/*.item; do
    [[ -e "$arg" ]] || continue
    item="$(cat "$arg")"; key="${arg##*/}"; key="${key%.item}"
    rc="$(cat "$out/$key.rc")"; sec="$(cat "$out/$key.sec")"
    if (( rc != 0 )) && (( retry )); then
      cp "$out/$key.log" "$out/$key.try1.log"
      retry_start="$(date +%s)"
      if "$@" "$item" >"$out/$key.log" 2>&1; then rc=0; else rc=$?; fi
      retry_end="$(date +%s)"
      retry_sec=$((retry_end - retry_start))
      sec=$((sec + retry_sec))
      printf '%s\n' "$sec" >"$out/$key.sec"
      printf '%s\n' "$rc" >"$out/$key.rc"
      if (( rc == 0 )); then status=FLAKY; else status=FAIL; fi
    elif (( rc == 0 )); then status=PASS; else status=FAIL; fi
    printf '%s\t%s\t%s\t%s\n' "$item" "$status" "$sec" "$rc" >>"$tmp/results"
    if [[ "$status" == FAIL ]]; then overall=1
    else [[ "$status" != FLAKY || $flaky_ok -eq 1 ]] || overall=1; fi
    if (( sec > slow_sec )); then slow_sec="$sec"; slow_item="$item"; fi
  done
  sort -t "$(printf '\t')" -k1,1 "$tmp/results" | while IFS="$(printf '\t')" read -r item status sec rc; do
    if [[ "$status" == FAIL ]]; then printf 'FAIL %s %ss (rc %s)\n' "$item" "$sec" "$rc"; else printf '%s %s %ss\n' "$status" "$item" "$sec"; fi
    printf '%s %s\n' "$sec" "$item" >>"$out/times.txt"
  done
  ended="$(date +%s)"; printf 'SLOWEST %s %ss\nTOTAL %ss\n' "$slow_item" "$slow_sec" "$((ended-started))"
  rm -rf "$tmp"
  return "$overall"
}

function _is_linux() {
   if [[ "$(uname -s)" == "Linux" ]]; then
      return 0
   else
      return 1
   fi
}

function _is_redhat_family() {
   [[ -f /etc/redhat-release ]] && return 0 || return 1
}

function _is_debian_family() {
   [[ -f /etc/debian_version ]] && return 0 || return 1
}

function _is_wsl() {
   if [[ -n "$WSL_DISTRO_NAME" ]]; then
      return 0
   elif grep -Eqi "(Microsoft|WSL)" /proc/version &> /dev/null; then
      return 0
   else
      return 1
   fi
}

function _detect_platform() {
   if _is_mac; then
      printf 'mac\n'
      return 0
   fi

   if _is_wsl; then
      printf 'wsl\n'
      return 0
   fi

   if _is_debian_family; then
      printf 'debian\n'
      return 0
   fi

   if _is_redhat_family; then
      printf 'redhat\n'
      return 0
   fi

   if _is_linux; then
      printf 'linux\n'
      return 0
   fi

   _err "Unsupported platform: $(uname -s)"
}


function _create_nfs_share_mac() {
   local share_path="${1:-${HOME}/k3d-nfs}"
   _ensure_path_exists "$share_path"

   if grep -q "$share_path" /etc/exports 2>/dev/null; then
      _info "NFS share already exists at $share_path"
      return 0
   fi

   local ip mask prefix network
   ip=$(ipconfig getifaddr en0 2>/dev/null || true)
   mask=$(ipconfig getoption en0 subnet_mask 2>/dev/null || true)

   if [[ -z "$ip" || -z "$mask" ]]; then
      _err "Unable to determine network info for NFS share"
   fi

   prefix=$(python3 -c "import ipaddress; print(ipaddress.IPv4Network('0.0.0.0/$mask').prefixlen)" 2>/dev/null || true)
   network=$(python3 -c "import ipaddress; print(ipaddress.IPv4Network('$ip/$prefix', strict=False).network_address)" 2>/dev/null || true)

   local export_line
   export_line="${share_path} -alldirs -rw -insecure -mapall=$(id -u):$(id -g) -network $network -mask $mask"

   printf '%s\n' "$export_line" | _run_command --prefer-sudo -- tee -a /etc/exports >/dev/null
   _run_command --prefer-sudo -- nfsd enable
   _run_command --prefer-sudo -- nfsd restart
   _run_command --soft -- showmount -e localhost >/dev/null || true
}

function _orbstack_cli_ready() {
   if ! _command_exist orb; then
      return 1
   fi

   if _run_command --quiet --no-exit -- orb status >/dev/null 2>&1; then
      return 0
   fi

   return 1
}

function _antigravity_mcp_config_path() {
   if _is_mac; then
      printf '%s\n' "${HOME}/Library/Application Support/Antigravity/mcp_config.json"
      return 0
   fi
   local config_dir="${XDG_CONFIG_HOME:-${HOME}/.config}"
   printf '%s\n' "${config_dir}/Antigravity/mcp_config.json"
}

function _ensure_antigravity_ide() {
   if _command_exist agy || _command_exist antigravity; then
      return 0
   fi

   if _is_mac && _command_exist brew; then
      _run_command -- brew install --cask antigravity
      if _command_exist agy || _command_exist antigravity; then
         return 0
      fi
   fi

   if _is_debian_family && _command_exist apt-get && _sudo_available; then
      _run_command --interactive-sudo -- apt-get update
      _run_command --prefer-sudo -- apt-get install -y antigravity
      if _command_exist agy || _command_exist antigravity; then
         return 0
      fi
   fi

   if _is_redhat_family && _command_exist dnf && _sudo_available; then
      _run_command --prefer-sudo -- dnf install -y antigravity
      if _command_exist agy || _command_exist antigravity; then
         return 0
      fi
   fi

   _err "Cannot install Antigravity IDE: no supported package manager found or install failed"
}

function _ensure_agy_cli() {
   local agy_bin="${HOME}/.local/bin/agy"

   if _command_exist agy || [[ -x "${agy_bin}" ]]; then
      return 0
   fi

   if ! _command_exist curl; then
      _err "curl is required to install agy CLI"
   fi

   mkdir -p "$(dirname "${agy_bin}")"
   _run_command -- curl -fsSL https://antigravity.google/cli/install.sh | bash

   if [[ -x "${agy_bin}" ]]; then
      hash -r 2>/dev/null || true
      return 0
   fi

   _err "Cannot install agy CLI: ~/.local/bin/agy was not created"
}

function _ensure_antigravity_mcp_playwright() {
   if ! _command_exist jq; then
      _err "_ensure_antigravity_mcp_playwright requires jq"
   fi

   local config_path
   config_path="$(_antigravity_mcp_config_path)"

   local config_dir
   config_dir="$(dirname "$config_path")"
   if [[ ! -d "$config_dir" ]]; then
      mkdir -p "$config_dir"
   fi
   if [[ ! -f "$config_path" ]]; then
      printf '{"mcpServers":{}}\n' > "$config_path"
   fi

   if jq -e '.mcpServers.playwright' "$config_path" >/dev/null 2>&1; then
      return 0
   fi

   local playwright_mcp_version="${PLAYWRIGHT_MCP_VERSION:-0.0.26}"
   local tmp
   tmp="$(mktemp -t antigravity-mcp.XXXXXX)"
   jq --arg ver "$playwright_mcp_version" \
      '.mcpServers.playwright = {"command":"npx","args":["-y",("@playwright/mcp@" + $ver)]}' \
      "$config_path" > "$tmp" && mv "$tmp" "$config_path"
}

function _antigravity_browser_ready() {
   local timeout="${1:-10}"
   local elapsed=0

   if ! _command_exist curl; then
      _err "curl is required for Antigravity browser probe — install curl and retry"
   fi

   while [[ "$elapsed" -lt "$timeout" ]]; do
      if _run_command --soft -- curl --max-time "${CURL_MAX_TIME:-30}" -sf http://localhost:9222/json >/dev/null 2>&1; then
         return 0
      fi
      sleep 2
      elapsed=$(( elapsed + 2 ))
   done

   _err "Antigravity browser not ready on port 9222 after ${timeout}s — launch Antigravity with --remote-debugging-port=9222"
}

function _install_orbstack() {
   if ! _is_mac; then
      _err "_install_orbstack is only supported on macOS"
   fi

   if _orbstack_cli_ready; then
      return 0
   fi

   if ! _command_exist brew; then
      _err "Homebrew is required to install OrbStack (missing 'brew'). Install Homebrew first."
   fi

   if ! _command_exist orb; then
      _info "Installing OrbStack via Homebrew"
      _run_command -- brew install orbstack
   else
      _warn "OrbStack CLI detected but daemon not running. Launching OrbStack.app to prompt for setup."
   fi

   if command -v open >/dev/null 2>&1; then
      _run_command --no-exit -- open -g -a OrbStack >/dev/null 2>&1 || true
   fi

   _info "Waiting for OrbStack to finish one-time GUI setup. Complete prompts in OrbStack.app if it opened."
   local attempts=20
   while (( attempts-- > 0 )); do
      if _orbstack_cli_ready; then
         _info "OrbStack CLI is running."
         return 0
      fi
      sleep 3
   done

   _err "OrbStack is installed but not initialized. Open OrbStack.app, complete onboarding, then rerun your command."
}

function _install_debian_docker() {
  echo "Installing Docker on Debian/Ubuntu system..."
  # Update apt
  _run_command --interactive-sudo -- apt-get update
  # Install dependencies
  _run_command --interactive-sudo -- apt-get install -y apt-transport-https ca-certificates curl software-properties-common
  # Add Docker's GPG key
  if [[ ! -e "/usr/share/keyrings/docker-archive-keyring.gpg" ]]; then
     _curl -fsSL https://download.docker.com/linux/"$(lsb_release -is \
        | tr '[:upper:]' '[:lower:]')"/gpg \
        | _run_command --interactive-sudo -- gpg --dearmor \
        -o /usr/share/keyrings/docker-archive-keyring.gpg
  fi
  # Add Docker repository
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/$(lsb_release -is | tr '[:upper:]' '[:lower:]') $(lsb_release -cs) stable" | \
     _run_command --interactive-sudo -- tee /etc/apt/sources.list.d/docker.list > /dev/null
  # Update package list
  _run_command --interactive-sudo -- apt-get update
  # Install Docker
  _run_command --interactive-sudo -- apt-get install -y docker-ce docker-ce-cli containerd.io
  # Start and enable Docker when systemd is available
  if _systemd_available ; then
     _run_command --interactive-sudo -- systemctl start docker
     _run_command --interactive-sudo -- systemctl enable docker
  else
     _warn "systemd not available; skipping docker service activation"
  fi
  # Add current user to docker group
  _run_command --interactive-sudo -- usermod -aG docker "$USER"
  echo "Docker installed successfully. You may need to log out and back in for group changes to take effect."
}

function _install_redhat_docker() {
  echo "Installing Docker on RHEL/Fedora/CentOS system..."
  # Install required packages
  _run_command --interactive-sudo -- dnf install -y dnf-plugins-core
  # Add Docker repository
  _run_command --interactive-sudo -- dnf config-manager addrepo --overwrite \
     --from-repofile https://download.docker.com/linux/fedora/docker-ce.repo
  # Install Docker
  _run_command --interactive-sudo -- dnf install -y docker-ce docker-ce-cli containerd.io
  # Start and enable Docker when systemd is available
  if _systemd_available ; then
     _run_command --interactive-sudo -- systemctl start docker
     _run_command --interactive-sudo -- systemctl enable docker
  else
     _warn "systemd not available; skipping docker service activation"
  fi
  # Add current user to docker group
  _run_command --interactive-sudo -- usermod -aG docker "$USER"
  echo "Docker installed successfully. You may need to log out and back in for group changes to take effect."
}

function _k3d_cluster_exist() {
   _cluster_provider_call cluster_exists "$@"
}

function __create_cluster() {
   _cluster_provider_call apply_cluster_config "$@"
}

function __create_k3d_cluster() {
   __create_cluster "$@"
}

function _list_k3d_cluster() {
   _cluster_provider_call list_clusters "$@"
}

function _kubectl() {

  if ! _command_exist kubectl; then
     _install_kubernetes_cli
  fi

  # Pass-through mini-parser so you can do: _helm --quiet ...  (like _run_command)
  local pre=()
  while [[ $# -gt 0 ]]; do
     case "$1" in
         --quiet|--prefer-sudo|--require-sudo|--no-exit) pre+=("$1");
            shift;;
         --) shift;
            break;;
         *)  break;;
     esac
  done
   _run_command "${pre[@]}" -- kubectl "$@"
}

function _istioctl() {
   if ! _command_exist istioctl ; then
      echo "istioctl is not installed. Please install it first."
      exit 1
   fi

   _run_command --quiet -- istioctl "$@"

}

# Optional: global default flags you want on every helm call
# export HELM_GLOBAL_ARGS="--debug"   # example

function _helm() {
  # Pass-through mini-parser so you can do: _helm --quiet ...  (like _run_command)
  local pre=() ;
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --quiet|--prefer-sudo|--require-sudo|--no-exit) pre+=("$1"); shift;;
      --) shift; break;;
      *)  break;;
    esac
  done

  # If you keep global flags, splice them in *before* user args:
  local -a helm_global_arr=()
  read -r -a helm_global_arr <<< "${HELM_GLOBAL_ARGS:-}"
  _run_command "${pre[@]}" --probe 'version --short' -- helm "${helm_global_arr[@]}" "$@"
}

function _curl() {
   if ! _command_exist curl ; then
      echo "curl is not installed. Please install it first."
      exit 1
   fi

   local curl_max_time="${CURL_MAX_TIME:-30}"
   local has_max_time=0
   local arg
   for arg in "$@"; do
      case "$arg" in
         --max-time|-m|--max-time=*|-m*)
            has_max_time=1
            break
            ;;
      esac
   done

   local -a curl_args=("$@")
   if (( ! has_max_time )) && [[ -n "$curl_max_time" ]]; then
      curl_args=(--max-time "$curl_max_time" "${curl_args[@]}")
   fi

   _run_command --quiet -- curl "${curl_args[@]}"
}

function _kill() {
   _run_command --quiet -- kill "$@"
}

function _ip() {
   if _is_mac ; then
      ifconfig en0 | grep inet | awk '$1=="inet" {print $2}'
   else
      ip -4 route get 8.8.8.8 | perl -nle 'print $1 if /src (.*) uid/'
   fi
}

function _k3d() {
   _cluster_provider_call exec "$@"
}

function _load_plugin_function() {
  local func="${1:?usage: _load_plugin_function <function> [args...]}"
  shift
  local plugin
  local restore_trace=0

  if [[ $- == *x* ]]; then
    set +x
    if _args_have_sensitive_flag "$@"; then
      restore_trace=1
    else
      set -x
    fi
  fi

  shopt -s nullglob
  trap 'shopt -u nullglob' RETURN

  for plugin in "$PLUGINS_DIR"/*.sh; do
    if command grep -Eq "^[[:space:]]*(function[[:space:]]+${func}[[:space:]]*\(\)|${func}[[:space:]]*\(\))[[:space:]]*\{" "$plugin"; then
      # shellcheck source=/dev/null
      source "$plugin"
      if [[ "$(type -t -- "$func")" == "function" ]]; then
        local rc=0
        "$func" "$@" || rc=$?
        if (( restore_trace )); then
          set -x
        fi
        return "$rc"
      fi
    fi
  done

  if (( restore_trace )); then
    set -x
  fi

  echo "Error: Function '$func' not found in plugins" >&2
  return 1
}

function _try_load_plugin() {
  local func="${1:?usage: _try_load_plugin <function> [args...]}"
  shift

  if [[ "$func" == _* ]]; then
    echo "Error: '$func' is private (names starting with '_' cannot be invoked)." >&2
    return 1
  fi
  if [[ ! "$func" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]]; then
    echo "Error: invalid function name: '$func'" >&2
    return 1
  fi

  _load_plugin_function "$func" "$@"
}

function _sha256_12() {
   local line hash payload
   local -a cmd

   if _command_exist shasum; then
      cmd=(shasum -a 256)
   elif _command_exist sha256sum; then
      cmd=(sha256sum)
   else
      echo "No SHA256 command found" >&2
      return 1
   fi

   if [[ $# -gt 0 ]]; then
      payload="$1"
      line=$(printf %s "$payload" | _run_command -- "${cmd[@]}")
   else
      line=$(_run_command -- "${cmd[@]}")
   fi

   hash="${line%% *}"
   printf %s "${hash:0:12}"
}

function _version_ge() {
   local lhs_str="$1"
   local rhs_str="$2"
   local IFS=.
   local -a lhs rhs

   read -r -a lhs <<< "$lhs_str"
   read -r -a rhs <<< "$rhs_str"

   local len=${#lhs[@]}
   if (( ${#rhs[@]} > len )); then
      len=${#rhs[@]}
   fi

   for ((i=0; i<len; ++i)); do
      local l=${lhs[i]:-0}
      local r=${rhs[i]:-0}
      if ((10#$l > 10#$r)); then
         return 0
      elif ((10#$l < 10#$r)); then
         return 1
      fi
   done

   return 0
}

function _bats_version() {
   if ! _command_exist bats ; then
      return 1
   fi

   local version
   version="$(bats --version 2>/dev/null | awk '{print $2}')"
   if [[ -n "$version" ]]; then
      printf '%s\n' "$version"
      return 0
   fi

   return 1
}

function _bats_meets_requirement() {
   local required="$1"
   local current

   current="$(_bats_version 2>/dev/null)" || return 1
   if [[ -z "$current" ]]; then
      return 1
   fi

   _version_ge "$current" "$required"
}

function _sudo_available() {
   if ! command -v sudo >/dev/null 2>&1; then
      return 1
   fi

   sudo -n true >/dev/null 2>&1
}

function _systemd_available() {
   if ! command -v systemctl >/dev/null 2>&1; then
      return 1
   fi

   if [[ -d /run/systemd/system ]]; then
      return 0
   fi

   local init_comm
   init_comm="$(ps -p 1 -o comm= 2>/dev/null || true)"
   init_comm="${init_comm//[[:space:]]/}"
   [[ "$init_comm" == systemd ]]
}

function _ensure_local_bin_on_path() {
   local local_bin="${HOME}/.local/bin"

   if [[ ! -d "$local_bin" ]]; then
      mkdir -p "$local_bin" >/dev/null 2>&1 || true
   fi

   case ":${PATH}:" in
      *":${local_bin}:"*) : ;;
      *) PATH="${local_bin}:${PATH}" ;;
   esac

   export PATH
}

function _is_world_writable_dir() {
   local dir="$1"

   if [[ -z "$dir" || ! -d "$dir" ]]; then
      return 1
   fi

   local perm
   if stat -c '%a' "$dir" >/dev/null 2>&1; then
      perm="$(stat -c '%a' "$dir" 2>/dev/null || true)"
   else
      perm="$(stat -f '%OLp' "$dir" 2>/dev/null || true)"
   fi

   if [[ -z "$perm" ]]; then
      return 1
   fi

   local other="${perm: -1}"
   case "$other" in
      2|3|6|7) return 0 ;;
      *) return 1 ;;
   esac
}

function _safe_path() {
   local entry
   local -a unsafe=()
   local -a path_entries=()

   IFS=':' read -r -a path_entries <<< "${PATH:-}"

   for entry in "${path_entries[@]}"; do
      if [[ -z "$entry" || "$entry" != /* ]]; then
          unsafe+=("${entry:-<empty>} (relative path entry)")
          continue
      fi
      if _is_world_writable_dir "$entry"; then
         unsafe+=("$entry (world-writable)")
      fi
   done

   if ((${#unsafe[@]})); then
      _err "PATH contains unsafe entries (world-writable or relative): ${unsafe[*]}"
   fi
}

function _install_bats_from_source() {
   local version="${1:-1.11.0}"
   local url="https://github.com/bats-core/bats-core/archive/refs/tags/v${version}.tar.gz"
   local tmp_dir

   tmp_dir="$(mktemp -d 2>/dev/null || mktemp -d -t bats-core)"
   if [[ -z "$tmp_dir" ]]; then
      echo "Failed to create temporary directory for bats install" >&2
      return 1
   fi

   if ! _command_exist curl || ! _command_exist tar ; then
      echo "Cannot install bats from source: curl and tar are required" >&2
      rm -rf "$tmp_dir"
      return 1
   fi

   echo "Installing bats ${version} from source..." >&2
   if ! _run_command -- curl -fsSL "$url" -o "${tmp_dir}/bats-core.tar.gz"; then
      rm -rf "$tmp_dir"
      return 1
   fi

   if ! tar -xzf "${tmp_dir}/bats-core.tar.gz" -C "$tmp_dir"; then
      rm -rf "$tmp_dir"
      return 1
   fi

   local src_dir="${tmp_dir}/bats-core-${version}"
   if [[ ! -d "$src_dir" ]]; then
      rm -rf "$tmp_dir"
      return 1
   fi

   local prefix="${HOME}/.local"
   mkdir -p "$prefix"

   if _run_command -- bash "$src_dir/install.sh" "$prefix"; then
      rm -rf "$tmp_dir"
      return 0
   fi

   if _sudo_available; then
      if _run_command --prefer-sudo -- bash "$src_dir/install.sh" /usr/local; then
         rm -rf "$tmp_dir"
         return 0
      fi
   fi

   echo "Cannot install bats: write access to ${prefix} or sudo is required" >&2
   rm -rf "$tmp_dir"
   return 1
}

function _ensure_bats() {
   local required="1.5.0"

   if _bats_meets_requirement "$required"; then
      return 0
   fi

   local pkg_attempted=0

   if _command_exist brew ; then
      _run_command -- brew install bats-core
      pkg_attempted=1
   elif _command_exist apt-get && _sudo_available; then
      _run_command --interactive-sudo -- apt-get update
      _run_command --prefer-sudo -- apt-get install -y bats
      pkg_attempted=1
   elif _command_exist dnf && _sudo_available; then
      _run_command --prefer-sudo -- dnf install -y bats
      pkg_attempted=1
   elif _command_exist yum && _sudo_available; then
      _run_command --prefer-sudo -- yum install -y bats
      pkg_attempted=1
   elif _command_exist microdnf && _sudo_available; then
      _run_command --prefer-sudo -- microdnf install -y bats
      pkg_attempted=1
   fi

   if _bats_meets_requirement "$required"; then
      return 0
   fi

   local target_version="${BATS_PREFERRED_VERSION:-1.13.0}"
   if _install_bats_from_source "$target_version" && _bats_meets_requirement "$required"; then
      return 0
   fi

   if (( pkg_attempted == 0 )); then
      echo "Cannot install bats >= ${required}: no suitable package manager or sudo access available." >&2
   else
      echo "Cannot install bats >= ${required}. Please install it manually." >&2
   fi

   exit 127
}

function _install_node_from_release() {
   local version="${NODE_PREFERRED_VERSION:-20.11.1}"
   local kernel arch tarball url tmp_dir extracted install_root

   kernel="$(uname -s)"
   case "$kernel" in
      Darwin) kernel="darwin" ;;
      Linux) kernel="linux" ;;
      *)
         echo "Cannot install Node.js: unsupported platform '$kernel'" >&2
         return 1
         ;;
   esac

   arch="$(uname -m)"
   case "$arch" in
      x86_64|amd64) arch="x64" ;;
      arm64|aarch64) arch="arm64" ;;
      *)
         echo "Cannot install Node.js: unsupported architecture '$arch'" >&2
         return 1
         ;;
   esac

   tarball="node-v${version}-${kernel}-${arch}.tar.gz"
   url="https://nodejs.org/dist/v${version}/${tarball}"

   tmp_dir="$(mktemp -d 2>/dev/null || mktemp -d -t node-install)"
   if [[ -z "$tmp_dir" ]]; then
      echo "Failed to create temporary directory for Node.js install" >&2
      return 1
   fi

   if ! _command_exist curl || ! _command_exist tar; then
      echo "Cannot install Node.js: curl and tar are required" >&2
      rm -rf "$tmp_dir"
      return 1
   fi

   if ! _run_command -- curl -fsSL "$url" -o "${tmp_dir}/${tarball}"; then
      rm -rf "$tmp_dir"
      return 1
   fi

   if ! tar -xzf "${tmp_dir}/${tarball}" -C "$tmp_dir"; then
      rm -rf "$tmp_dir"
      return 1
   fi

   extracted="${tmp_dir}/node-v${version}-${kernel}-${arch}"
   if [[ ! -d "$extracted" ]]; then
      echo "Node.js archive missing expected directory" >&2
      rm -rf "$tmp_dir"
      return 1
   fi

   install_root="${HOME}/.local/node-v${version}-${kernel}-${arch}"
   rm -rf "$install_root"
   mkdir -p "${install_root%/*}"

   if ! mv "$extracted" "$install_root"; then
      rm -rf "$tmp_dir"
      echo "Failed to move Node.js archive into ${install_root}" >&2
      return 1
   fi

   _ensure_local_bin_on_path
   ln -sf "${install_root}/bin/node" "${HOME}/.local/bin/node"
   ln -sf "${install_root}/bin/npm" "${HOME}/.local/bin/npm"
   ln -sf "${install_root}/bin/npx" "${HOME}/.local/bin/npx"

   hash -r 2>/dev/null || true
   rm -rf "$tmp_dir"

   if _command_exist node; then
      return 0
   fi

   echo "Node.js install completed but 'node' is still missing from PATH" >&2
   return 1
}

# Install Node.js on RedHat-family systems via available package managers
function _node_install_via_redhat() {
   if _command_exist dnf && _sudo_available; then
      _run_command --prefer-sudo -- dnf install -y nodejs npm
   elif _command_exist yum && _sudo_available; then
      _run_command --prefer-sudo -- yum install -y nodejs npm
   elif _command_exist microdnf && _sudo_available; then
      _run_command --prefer-sudo -- microdnf install -y nodejs npm
   else
      return 1
   fi
   _command_exist node
}

function _ensure_node() {
   if _command_exist node; then
      return 0
   fi

   if _command_exist brew; then
      _run_command -- brew install node
      if _command_exist node; then
         return 0
      fi
   fi

   if _is_debian_family && _command_exist apt-get && _sudo_available; then
      _run_command --interactive-sudo -- apt-get update
      _run_command --prefer-sudo -- apt-get install -y nodejs npm
      if _command_exist node; then
         return 0
      fi
   fi

   if _is_redhat_family && _node_install_via_redhat; then
      return 0
   fi

   if _install_node_from_release; then
      return 0
   fi

   _err "Cannot install Node.js: missing package manager and release fallback failed"
}

function _install_copilot_from_release() {
   if ! _command_exist curl; then
      echo "Cannot install Copilot CLI: curl is required" >&2
      return 1
   fi

   local version="${COPILOT_CLI_VERSION:-latest}"
   local tmp_dir script

   tmp_dir="$(mktemp -d 2>/dev/null || mktemp -d -t copilot-cli)"
   if [[ -z "$tmp_dir" ]]; then
      echo "Failed to allocate temporary directory for Copilot CLI install" >&2
      return 1
   fi

   script="${tmp_dir}/copilot-install.sh"
   if ! _run_command -- curl -fsSL https://gh.io/copilot-install -o "$script"; then
      rm -rf "$tmp_dir"
      return 1
   fi

   chmod +x "$script" 2>/dev/null || true

   if ! _run_command -- env VERSION="$version" bash "$script"; then
      rm -rf "$tmp_dir"
      return 1
   fi

   _ensure_local_bin_on_path
   hash -r 2>/dev/null || true
   rm -rf "$tmp_dir"

   if _command_exist copilot; then
      return 0
   fi

   echo "Copilot CLI install script completed but 'copilot' remains unavailable" >&2
   return 1
}

function _copilot_auth_check() {
   if [[ -n "${COPILOT_GITHUB_TOKEN:-}" || -n "${GH_TOKEN:-}" || -n "${GITHUB_TOKEN:-}" ]]; then
     return 0
   fi

   local _apps_json="${HOME}/.config/github-copilot/apps.json"
   if [[ -f "$_apps_json" ]] && grep -q '"oauth_token"' "$_apps_json" 2>/dev/null; then
      return 0
   fi

   # gh CLI auth as final fallback — copilot v1.0.40 uses gh OAuth tokens
   if _run_command --soft --quiet -- gh auth status >/dev/null 2>&1; then
      return 0
   fi

   _err "Copilot CLI is not authenticated. Set COPILOT_GITHUB_TOKEN, GH_TOKEN, or GITHUB_TOKEN, or run 'copilot /login' for interactive use."
}

function _ensure_copilot_cli() {
   if _command_exist copilot; then
      _copilot_auth_check
      return 0
   fi

   if _command_exist brew; then
      _run_command -- brew install copilot-cli
      if _command_exist copilot; then
         _copilot_auth_check
         return 0
      fi
   fi

   if _install_copilot_from_release; then
      if _command_exist copilot; then
         _copilot_auth_check
         return 0
      fi
   fi

   _err "Copilot CLI is not installed and automatic installation failed"
}

function _copilot_scope_prompt() {
   local user_prompt="$1"
   local scope="You are a scoped assistant for the k3d-manager repository. Work only within this repo and operate deterministically without attempting shell escapes or network pivots."

   printf '%s\n\n%s\n' "$scope" "$user_prompt"
}

function _copilot_prompt_guard() {
   local prompt="$1"
   local -a forbidden=(
      "shell(git push --force)"
      "shell(git push)"
      "shell(cd"
      "shell(rm"
      "shell(eval"
      "shell(sudo"
      "shell(curl"
      "shell(wget"
   )

   local fragment
   for fragment in "${forbidden[@]}"; do
      if [[ "$prompt" == *"$fragment"* ]]; then
         _err "Prompt contains forbidden copilot fragment: ${fragment}"
      fi
   done
}

function _copilot_review() {
   _safe_path
   _ensure_copilot_cli

   local repo_root
   repo_root="$(_k3dm_repo_root 2>/dev/null || true)"
   if [[ -z "$repo_root" ]]; then
      _err "Unable to determine repository root for Copilot invocation"
   fi

   local prev_cdpath="${CDPATH-}"
   local prev_oldpwd="${OLDPWD-}"
   CDPATH=""
   OLDPWD=""

   local prev_pwd="$PWD"
   cd "$repo_root" || _err "Failed to change directory to repository root"

   local -a final_args=()
   while [[ $# -gt 0 ]]; do
      case "$1" in
         -p|--prompt)
            if [[ $# -lt 2 ]]; then
               cd "$prev_pwd" >/dev/null 2>&1 || true
               CDPATH="$prev_cdpath"
               OLDPWD="$prev_oldpwd"
               _err "_copilot_review requires a prompt value"
            fi
            local scoped
            scoped="$(_copilot_scope_prompt "$2")"
            _copilot_prompt_guard "$scoped"
            final_args+=("$1" "$scoped")
            shift 2
            continue
            ;;
      esac

      final_args+=("$1")
      shift
   done

   local -a guard_args=(
      "--allow-all-tools"
      "--deny-tool" "shell(cd ..)"
      "--deny-tool" "shell(git push)"
      "--deny-tool" "shell(git push --force)"
      "--deny-tool" "shell(rm -rf)"
      "--deny-tool" "shell(sudo)"
      "--deny-tool" "shell(eval)"
      "--deny-tool" "shell(curl)"
      "--deny-tool" "shell(wget)"
   )
   local -a processed_args=("${guard_args[@]}" "${final_args[@]}")

   local rc=0
   _run_command --soft -- copilot "${processed_args[@]}" || rc=$?

   cd "$prev_pwd" >/dev/null 2>&1 || true
   CDPATH="$prev_cdpath"
   OLDPWD="$prev_oldpwd"

   return "$rc"
}

function _ai_agent_review() {
   local ai_func="${AI_REVIEW_FUNC:-copilot}"
   local model="${AI_REVIEW_MODEL:-gpt-5.4-mini}"
   local arg has_model=0
   for arg in "$@"; do
      [[ "$arg" == "--model" || "$arg" == "-m" ]] && { has_model=1; break; }
   done

   case "$ai_func" in
      copilot)
         if [[ "$has_model" -eq 1 ]]; then
            _copilot_review "$@"
         else
            _copilot_review --model "$model" "$@"
         fi
         ;;
      *) _err "Unknown AI_REVIEW_FUNC: ${ai_func}. Supported: copilot" ;;
   esac
}

function _ensure_cargo() {
   if _command_exist cargo ; then
      return 0
   fi

   if _is_mac && _command_exist brew ; then
      brew install rust
      return 0
   fi

   if _is_debian_family ; then
      _run_command --interactive-sudo -- apt-get update
      _run_command --interactive-sudo -- apt-get install -y cargo
   elif _is_redhat_family ; then
      _run_command --interactive-sudo -- dnf install -y cargo
   elif _is_wsl && grep -qi "debian" /etc/os-release &> /dev/null; then
      _run_command --interactive-sudo -- apt-get update
      _run_command --interactive-sudo -- apt-get install -y cargo
   elif _is_wsl && grep -qi "redhat" /etc/os-release &> /dev/null; then
      _run_command --interactive-sudo -- dnf install -y cargo
   else
      echo "Cannot install cargo: unsupported OS or missing package manager" >&2
      exit 127
   fi
}

function _add_exit_trap() {
   local handler="$1"
   local cur
   cur="$(trap -p EXIT | sed -E "s/.*'(.+)'/\1/")"

   if [[ -n "$cur" ]]; then
      # shellcheck disable=SC2064
      trap "${cur}; ${handler}" EXIT
   else
      # shellcheck disable=SC2064
      trap "${handler}" EXIT
   fi
}

function _cleanup_register() {
   if [[ -z "$__CLEANUP_TRAP_INSTALLED" ]]; then
      _add_exit_trap [[ -n "$__CLEANUP_PATHS" ]] && rm -rf "$__CLEANUP_PATHS"
   fi
   __CLEANUP_PATHS+=" $*"
}

function _failfast_on() {
  set -Eeuo pipefail
  set -o errtrace
  trap '_err "[fatal] rc=$? at $BASH_SOURCE:$LINENO: ${BASH_COMMAND}"' ERR
}

function _failfast_off() {
  trap - ERR
  set +Eeuo pipefail
}

function _detect_cluster_name() {
   local cluster_info
   cluster_info="$(_kubectl --quiet -- get nodes | tail -1)"

   if [[ -z "$cluster_info" ]]; then
      _err "Cannot detect cluster name: no nodes found"
   fi
   local cluster_ready
   cluster_ready=$(echo "$cluster_info" | awk '{print $2}')
   local cluster_name
   cluster_name=$(echo "$cluster_info" | awk '{print $1}')

   if [[ "$cluster_ready" != "Ready" ]]; then
      _err "Cluster node is not ready: $cluster_info"
   fi
   _info "Detected cluster name: $cluster_name"

   printf '%s' "$cluster_name"
}

# ---------- tiny log helpers (no parentheses, no single-quote apostrophes) ----------
function _info() { printf 'INFO: %s\n' "$*" >&2; }
function _warn() { printf 'WARN: %s\n' "$*" >&2; }
function _dry_run_active() {
  [[ "${DRY_RUN:-0}" == "1" ]]
}

function _dry_guard() {
  local _desc="${1:-}"
  shift || true
  if _dry_run_active; then
    _info "DRY_RUN: would ${_desc}"
    return 0
  fi
  "$@"
}

function _err() {
   printf 'ERROR: %s\n' "$*" >&2
   exit 1
}

function _foundation_vcluster_validate_version() {
  local version="${1:-}"
  [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    _err "vCluster version must be numeric major.minor.patch without a v prefix"
  }
}

function _foundation_vcluster_platform() {
  local os arch
  os="$(uname -s 2>/dev/null || true)"
  arch="$(uname -m 2>/dev/null || true)"
  case "${os}:${arch}" in
    Darwin:arm64|Darwin:aarch64) printf 'darwin arm64\n' ;;
    Darwin:x86_64|Darwin:amd64) printf 'darwin amd64\n' ;;
    Linux:arm64|Linux:aarch64) printf 'linux arm64\n' ;;
    Linux:x86_64|Linux:amd64) printf 'linux amd64\n' ;;
    *) printf 'ERROR: unsupported vCluster host platform or architecture: %s/%s\n' "${os}" "${arch}" >&2; return 1 ;;
  esac
}

function _foundation_vcluster_managed_dir() {
  local version="$1"
  local data_home="${XDG_DATA_HOME:-${HOME}/.local/share}"
  printf '%s/lib-foundation/vcluster/%s\n' "${data_home}" "${version}"
}

function _foundation_vcluster_matches_version() {
  local binary="$1" version="$2" output
  [[ -x "${binary}" ]] || return 1
  output="$("${binary}" --version 2>/dev/null || true)"
  [[ "${output}" == *"${version}"* ]]
}

function _foundation_vcluster_checksum() {
  local asset="$1" expected="$2" actual
  local -a checksum_command
  if _command_exist shasum; then
    checksum_command=(shasum -a 256)
  elif _command_exist sha256sum; then
    checksum_command=(sha256sum)
  else
    printf 'ERROR: vCluster CLI requires shasum or sha256sum for SHA-256 verification\n' >&2
    return 1
  fi
  actual="$("${checksum_command[@]}" "${asset}" | awk '{print $1}')"
  [[ "${actual}" == "${expected}" ]] || {
    printf 'ERROR: vCluster CLI checksum mismatch for %s\n' "${asset}" >&2
    return 1
  }
}

function _foundation_vcluster_lock() {
  local lock_dir="$1" attempt=0
  while ! ( set -o noclobber; : >"${lock_dir}" ) 2>/dev/null; do
    attempt=$((attempt + 1))
    (( attempt < 120 )) || return 1
    sleep 0.25
  done
}

function _foundation_vcluster_download() {
  local version="$1" asset_name="$2" destination="$3" checksum_file="$4"
  local base_url="https://github.com/loft-sh/vcluster/releases/download/v${version}"
  _run_command --quiet -- curl -fsSL -o "${checksum_file}" -- "${base_url}/checksums.txt" || return 1
  _run_command --quiet -- curl -fsSL -o "${destination}" -- "${base_url}/${asset_name}" || return 1
}

function foundation_ensure_vcluster_cli() {
  local version="${1:-}"
  _foundation_vcluster_validate_version "${version}"
  local platform arch platform_info
  platform_info="$(_foundation_vcluster_platform)" || _err "unable to resolve a supported vCluster host platform"
  read -r platform arch <<< "${platform_info}"
  local managed_dir managed_binary lock_dir
  managed_dir="$(_foundation_vcluster_managed_dir "${version}")"
  managed_binary="${managed_dir}/vcluster"
  lock_dir="${managed_dir}.lock"
  if _foundation_vcluster_matches_version "${managed_binary}" "${version}"; then
    printf '%s\n' "${managed_binary}"
    return 0
  fi
  _command_exist curl || _err "curl is required to acquire vCluster CLI ${version}"
  mkdir -p -- "${managed_dir%/*}" || _err "unable to create managed vCluster parent directory"
  _foundation_vcluster_lock "${lock_dir}" || _err "timed out waiting for vCluster CLI lock: ${version}"
  local temp_dir=""
  local staged_binary=""
  _foundation_vcluster_release() {
    trap - RETURN
    [[ -z "${temp_dir}" ]] || rm -rf -- "${temp_dir}"
    [[ -z "${staged_binary}" ]] || rm -f -- "${staged_binary}"
    rm -f -- "${lock_dir}" 2>/dev/null || true
  }
  _foundation_vcluster_abort() {
    local message="$1"
    _foundation_vcluster_release
    _err "${message}"
  }
  trap '[[ "${FUNCNAME[0]:-}" != foundation_ensure_vcluster_cli ]] || _foundation_vcluster_release' RETURN
  if _foundation_vcluster_matches_version "${managed_binary}" "${version}"; then
    printf '%s\n' "${managed_binary}"
    return 0
  fi
  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/foundation-vcluster.XXXXXX")" || _foundation_vcluster_abort "unable to create vCluster temporary directory"
  local asset_name="vcluster-${platform}-${arch}"
  local checksum_file="${temp_dir}/checksums.txt" asset_file="${temp_dir}/${asset_name}"
  _foundation_vcluster_download "${version}" "${asset_name}" "${asset_file}" "${checksum_file}" || _foundation_vcluster_abort "unable to download vCluster CLI ${version} (${asset_name})"
  local expected
  expected="$(awk -v asset="${asset_name}" '$2==asset {print $1; exit}' "${checksum_file}")"
  [[ "${expected}" =~ ^[0-9a-fA-F]{64}$ ]] || _foundation_vcluster_abort "checksum manifest has no SHA-256 entry for ${asset_name}"
  _foundation_vcluster_checksum "${asset_file}" "${expected}" || _foundation_vcluster_abort "checksum verification failed for ${asset_name}"
  mkdir -p -- "${managed_dir}" || _foundation_vcluster_abort "unable to create managed vCluster directory"
  staged_binary="$(mktemp "${managed_dir}/.vcluster.XXXXXX")" || _foundation_vcluster_abort "unable to stage vCluster CLI"
  cp -- "${asset_file}" "${staged_binary}" || _foundation_vcluster_abort "unable to stage vCluster CLI"
  chmod 0755 "${staged_binary}" || _foundation_vcluster_abort "unable to mark vCluster CLI executable"
  mv -f -- "${staged_binary}" "${managed_binary}" || _foundation_vcluster_abort "unable to activate vCluster CLI"
  _foundation_vcluster_matches_version "${managed_binary}" "${version}" || _foundation_vcluster_abort "acquired vCluster CLI reports an unexpected version"
  printf '%s\n' "${managed_binary}"
}

function _no_trace() {
  local wasx=0
  case $- in *x*) wasx=1; set +x;; esac
  "$@"; local rc=$?
  (( wasx )) && set -x
  return $rc
}

function _hermes_launchd_label() {
  printf '%s\n' "com.k3d-manager.hermes"
}

# Install the off-hub Hermes read-only monitoring agent as a macOS launchd
# LaunchAgent. Read-only by construction: it preflights that the consumer's
# read-only credentials plus the existing Slack relay already live in the login
# Keychain and refuses to run if any is missing — it never mints, writes, or
# deletes a credential, and stands up no privilege at install time.
# Usage: _install_hermes_agent [repo_root]
function _install_hermes_agent() {
  local repo_root="${1:-$(_k3dm_repo_root)}"

  if ! _is_mac; then
    echo "_install_hermes_agent: off-hub Hermes agent is macOS-launchd only" >&2
    return 1
  fi

  local label uid plist_dst tmpl hermes_bin hermes_log
  label="$(_hermes_launchd_label)"
  uid="$(id -u)"
  plist_dst="${HOME}/Library/LaunchAgents/${label}.plist"
  tmpl="${repo_root}/scripts/etc/launchd/${label}.plist.tmpl"
  hermes_bin="${repo_root}/bin/k3dm-hermes"
  hermes_log="${HOME}/Library/Logs/k3dm-hermes.log"

  if [[ ! -r "${tmpl}" ]]; then
    echo "_install_hermes_agent: launchd template not found: ${tmpl}" >&2
    return 1
  fi
  if [[ ! -x "${hermes_bin}" ]]; then
    echo "_install_hermes_agent: hermes agent missing or not executable: ${hermes_bin}" >&2
    return 1
  fi

  local svc missing=0
  for svc in k3dm-webhook-token k3dm-hermes-argocd-token k3dm-hermes-gh-token k3dm-slack-webhook; do
    if ! _run_command --quiet --soft -- security find-generic-password -a k3dm -s "${svc}" >/dev/null 2>&1; then
      echo "_install_hermes_agent: missing read-only Keychain credential: service '${svc}' account 'k3dm'" >&2
      missing=1
    fi
  done
  if (( missing )); then
    echo "_install_hermes_agent: provision the read-only credentials before install; installer does not mint credentials" >&2
    return 1
  fi

  mkdir -p -- "${HOME}/Library/LaunchAgents" "${HOME}/Library/Logs"

  # Render with literal bash substitution (not sed) so paths containing sed-
  # special characters cannot corrupt the plist. Disable bash 5.2+
  # patsub_replacement first so a literal '&' in a replacement value is not
  # expanded to the matched pattern; restore it afterward.
  local rendered patsub_was_set=0
  rendered="$(cat -- "${tmpl}")" || {
    echo "_install_hermes_agent: failed to read ${tmpl}" >&2
    return 1
  }
  if shopt -q patsub_replacement 2>/dev/null; then
    patsub_was_set=1
    shopt -u patsub_replacement
  fi
  rendered="${rendered//\{\{HERMES_BIN\}\}/${hermes_bin}}"
  rendered="${rendered//\{\{K3DM_REPO_ROOT\}\}/${repo_root}}"
  rendered="${rendered//\{\{HERMES_LOG\}\}/${hermes_log}}"
  (( patsub_was_set )) && shopt -s patsub_replacement

  if ! printf '%s\n' "${rendered}" > "${plist_dst}"; then
    echo "_install_hermes_agent: failed to write ${plist_dst}" >&2
    return 1
  fi

  _run_command --quiet --soft -- launchctl bootout "gui/${uid}/${label}" || true
  if ! _run_command --soft -- launchctl bootstrap "gui/${uid}" "${plist_dst}"; then
    echo "_install_hermes_agent: launchctl bootstrap failed for ${label}" >&2
    return 1
  fi
  echo "_install_hermes_agent: LaunchAgent ${label} installed (bounded StartInterval poll, off-hub)"
}

# Remove the Hermes LaunchAgent and its rendered plist. Leaves the read-only
# Keychain credentials intact — they are user-minted and shared, not owned by
# the agent (unlike the webhook's self-generated token).
function _uninstall_hermes_agent() {
  if ! _is_mac; then
    echo "_uninstall_hermes_agent: off-hub Hermes agent is macOS-launchd only" >&2
    return 1
  fi

  local label uid plist_dst
  label="$(_hermes_launchd_label)"
  uid="$(id -u)"
  plist_dst="${HOME}/Library/LaunchAgents/${label}.plist"

  _run_command --quiet --soft -- launchctl bootout "gui/${uid}/${label}" || true
  rm -f -- "${plist_dst}"
  echo "_uninstall_hermes_agent: LaunchAgent ${label} removed (Keychain credentials left intact)"
}
