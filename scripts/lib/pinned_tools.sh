#!/usr/bin/env bash

_pinned_tools_python() {
  local _pt_dir="${BASH_SOURCE[0]}"
  case "$_pt_dir" in */*) _pt_dir="${_pt_dir%/*}" ;; *) _pt_dir="." ;; esac
  printf '%s/pinned_tools.py\n' "$_pt_dir"
}

_pinned_tool_verify() {
  if [[ $# -ne 3 ]]; then printf '%s\n' "_pinned_tool_verify: expected 3 arguments" >&2; return 3; fi
  local _pt_py
  _pt_py="$(_pinned_tools_python)"
  if [[ ! -f "$_pt_py" ]]; then printf '%s\n' "$3: pinned_tools.py not found" >&2; return 7; fi
  /usr/bin/python3 -I "$_pt_py" verify "$1" "$2" "$3"
}

_pinned_tool_install() {
  if [[ $# -ne 3 ]]; then printf '%s\n' "_pinned_tool_install: expected 3 arguments" >&2; return 3; fi
  local _pt_py
  _pt_py="$(_pinned_tools_python)"
  if [[ ! -f "$_pt_py" ]]; then printf '%s\n' "$3: pinned_tools.py not found" >&2; return 7; fi
  /usr/bin/python3 -I "$_pt_py" install "$1" "$2" "$3"
}

_pinned_tools_outdated() {
  if [[ $# -ne 1 ]]; then printf '%s\n' "_pinned_tools_outdated: expected 1 argument" >&2; return 3; fi
  local _pt_py
  _pt_py="$(_pinned_tools_python)"
  if [[ ! -f "$_pt_py" ]]; then printf '%s\n' "pinned-tools: pinned_tools.py not found" >&2; return 7; fi
  /usr/bin/python3 -I "$_pt_py" outdated "$1"
}

_pinned_tool_propose() {
  if [[ $# -ne 4 ]]; then printf '%s\n' "_pinned_tool_propose: expected 4 arguments" >&2; return 3; fi
  local _pt_py
  _pt_py="$(_pinned_tools_python)"
  if [[ ! -f "$_pt_py" ]]; then printf '%s\n' "$2: pinned_tools.py not found" >&2; return 7; fi
  /usr/bin/python3 -I "$_pt_py" propose "$1" "$2" "$3" "$4"
}
