#!/usr/bin/env bash

_pinned_tools_python() {
  local _pt_dir="${BASH_SOURCE[0]}"
  case "$_pt_dir" in */*) _pt_dir="${_pt_dir%/*}" ;; *) _pt_dir="." ;; esac
  printf '%s/pinned_tools.py\n' "$_pt_dir"
}

_pinned_tool_verify() {
  if [[ $# -ne 3 ]]; then printf '%s\n' "_pinned_tool_verify: expected 3 arguments" >&2; return 3; fi
  /usr/bin/python3 -I "$(_pinned_tools_python)" verify "$1" "$2" "$3"
}

_pinned_tool_install() {
  if [[ $# -ne 3 ]]; then printf '%s\n' "_pinned_tool_install: expected 3 arguments" >&2; return 3; fi
  /usr/bin/python3 -I "$(_pinned_tools_python)" install "$1" "$2" "$3"
}
