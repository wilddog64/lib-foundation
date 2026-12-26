#!/usr/bin/env bats
# shellcheck shell=bash disable=SC2016,SC2030,SC2031

setup() {
  export COPYFILE_DISABLE=1
  LIB="$BATS_TEST_DIRNAME/../../lib/pinned_tools.sh"
  ARCH_HELPER="$BATS_TEST_DIRNAME/pinned_tools_archives.py"
  # shellcheck source=/dev/null
  source "$LIB"
  SCRATCH="$BATS_TEST_TMPDIR/root"; BIN="$BATS_TEST_TMPDIR/bin"; LOG="$BATS_TEST_TMPDIR/calls"
  mkdir -p "$SCRATCH" "$BIN"
  export LOG
  API_RESPONSE="$BATS_TEST_TMPDIR/api-response"; printf '{}' > "$API_RESPONSE"; export API_RESPONSE
  API_TABLE="$BATS_TEST_TMPDIR/curl-table"; : > "$API_TABLE"; export API_TABLE
  cat > "$BIN/curl" <<'EOF'
#!/bin/bash
printf 'curl %s\n' "$*" >> "$LOG"
if [[ -n "${CURL_WAIT_MARKER:-}" ]]; then : > "$CURL_WAIT_MARKER"; while [[ ! -e "$CURL_RELEASE" ]]; do :; done; fi
if [[ "${CURL_FAIL:-0}" == 1 ]]; then exit 22; fi
out=""; url=""
while [[ $# -gt 0 ]]; do
  case "$1" in -o) out="$2"; shift 2 ;; --) url="$2"; break ;; *) shift ;; esac
done
row="$(awk -F '\t' -v u="$url" '$1==u {print; exit}' "$API_TABLE")"
if [[ -z "$row" ]]; then printf 'curl unknown address: %s\n' "$url" >> "$LOG"; exit 22; fi
IFS=$'\t' read -r address status body <<< "$row"
if [[ -n "$out" ]]; then cp "$body" "$out"; else cat "$body"; printf '\n%s' "$status"; fi
if [[ "$status" != 200 && -n "$out" ]]; then exit 22; fi
EOF
  cat > "$BIN/brew" <<'EOF'
#!/bin/bash
printf 'brew %s\n' "$*" >> "$LOG"
case "$1" in list) [[ -f "$BREW_STATE" ]] && printf 'fake %s\n' "$(cat "$BREW_STATE")" ;; install) printf '%s' "${BREW_INSTALL_VERSION:-1.0}" > "$BREW_STATE" ;; info) [[ "${BREW_FAIL_INFO:-0}" == 1 ]] && exit 1; case "$3" in brewsame|other) printf '{"formulae":[{"versions":{"stable":"1.0"}}]}';; bnew) printf '{"formulae":[{"versions":{"stable":"2.0"}}]}';; badbrew) printf '{"formulae":[{"versions":{"stable":"latest"}}]}';; revone|revoneold) printf '{"formulae":[{"versions":{"stable":"1.0"},"revision":1}]}';; revzero) printf '{"formulae":[{"versions":{"stable":"1.0"},"revision":0}]}';; revmissing) printf '{"formulae":[{"versions":{"stable":"1.0"}}]}';; revtext) printf '{"formulae":[{"versions":{"stable":"1.0"},"revision":"1"}]}';; revbool) printf '{"formulae":[{"versions":{"stable":"1.0"},"revision":true}]}';; revneg) printf '{"formulae":[{"versions":{"stable":"1.0"},"revision":-1}]}';; *) printf '{}';; esac ;; esac
EOF
  chmod +x "$BIN/curl" "$BIN/brew"; PATH="$BIN:$PATH"; export PATH
  FIXTURE="$BATS_TEST_TMPDIR/file"; printf 'new-file' > "$FIXTURE"; export FIXTURE
  SHA="$(shasum -a 256 "$FIXTURE" | awk '{print $1}')"
  BREW_STATE="$BATS_TEST_TMPDIR/brew-state"; export BREW_STATE
  OS="$(uname -s | tr '[:upper:]' '[:lower:]')"; ARCH="$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')"; PLATFORM="$OS-$ARCH"
  PINS="$BATS_TEST_TMPDIR/pins.json"
  printf 'https://example.invalid/v1.0\t200\t%s\n' "$FIXTURE" >> "$API_TABLE"
  printf 'https://example.invalid/x\t200\t%s\n' "$FIXTURE" >> "$API_TABLE"
  python3 - "$PINS" "$SHA" "$PLATFORM" <<'PY'
import json,sys
p,sha,key=sys.argv[1:]
json.dump({'schema':1,'tools':{'fake':{'version':'1.0','kind':'file','target':'bin/fake','executable':True,'source':{'github':'owner/repo','tag':'v{version}'},'platforms':{key:{'url':'https://example.invalid/{tag}','sha256':sha}}}}},open(p,'w'))
PY
}
curl_answer() {
  local address="$1" status="$2" body="$3" temp="$API_TABLE.tmp"
  awk -F '\t' -v u="$address" '$1!=u' "$API_TABLE" > "$temp"; mv "$temp" "$API_TABLE"
  if [[ "$address" == *api.github.com* || "$address" == *huggingface.co/api* ]]; then
    body="$API_TABLE.body.$(wc -l < "$API_TABLE" | tr -d ' ')"; cp "$3" "$body"
  fi
  printf '%s\t%s\t%s\n' "$address" "$status" "$body" >> "$API_TABLE"
}
curl_json() { printf '%s' "$3" > "$API_RESPONSE"; curl_answer "$1" "$2" "$API_RESPONSE"; }
archive_fixture() {
  local root="$1"; mkdir -p "$root"; printf 'hello' > "$root/a"
  ln -s a "$root/alias"
  python3 - "$root" <<'PY'
import os,sys
os.chmod(os.path.join(sys.argv[1],'a'),0o755)
PY
  (cd "$root/.." && tar -czf "$FIXTURE" "$(basename "$root")")
}
write_archive_pins() {
  local manifest="$1"; local sha
  sha="$(shasum -a 256 "$FIXTURE" | awk '{print $1}')"
  python3 - "$PINS" "$sha" "$PLATFORM" "$manifest" <<'PY'
import hashlib,json,sys
p,sha,key,m=sys.argv[1:]
manifest=json.loads(m); encoded=json.dumps(manifest,sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()
json.dump({'schema':1,'tools':{'fake':{'version':'1.0','kind':'archive','target':'pkgroot','source':{'github':'owner/repo','tag':'v{version}'},'platforms':{key:{'url':'https://example.invalid/x','sha256':sha,'strip':'pkg','manifest':manifest,'manifest_sha256':hashlib.sha256(encoded).hexdigest()}}}}},open(p,'w'))
PY
}
write_install_driver() {
  INSTALL_DRIVER="$BATS_TEST_TMPDIR/install_driver.py"
  cat > "$INSTALL_DRIVER" <<'PY'
import importlib.util, os, sys
sys.dont_write_bytecode = True
lib, mode, pins, root = sys.argv[1:5]
spec = importlib.util.spec_from_file_location("pt", lib)
pt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pt)
real, target = os.replace, os.path.join(root, "pkgroot")
def fake(src, dst):
    if dst == target and os.path.basename(src) == "stage":
        if mode == "fail": raise OSError("made-up failure")
        if mode == "kill": os.kill(os.getpid(), 9)
    return real(src, dst)
pt.os.replace = fake
if mode == "lock": pt.LOCK_WAIT_SECONDS = 1
data = pt.load(pins)
try: pt.install(pins, root, "fake", data["tools"]["fake"], pt.platform_key())
except pt.Failure as exc: sys.exit(exc.code)
except OSError: sys.exit(7)
PY
}
@test "install puts the verified file, archive and brew tool in place" {
  run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]; [ -x "$SCRATCH/bin/fake" ]; [ -s "$LOG" ]
  : > "$LOG"; printf 'pkg\tdir\t\t755\npkg/a\tfile\thello\t755\npkg/alias\tlink\ta\t777\n' > "$BATS_TEST_TMPDIR/entries"; python3 "$ARCH_HELPER" "$FIXTURE" "$BATS_TEST_TMPDIR/entries"
  write_archive_pins '[{"path":"a","type":"file","sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","executable":true},{"path":"alias","type":"link","to":"a"}]'
  run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ] || { echo "install archive status=$status output=$output"; return 1; }; [ -x "$SCRATCH/pkgroot/a" ]; [ -L "$SCRATCH/pkgroot/alias" ]; [ -s "$LOG" ]
  : > "$LOG"; python3 - "$PINS" <<'PY'
import json,sys
json.dump({'schema':1,'tools':{'fake':{'version':'1.0','kind':'brew'}}},open(sys.argv[1],'w'))
PY
  run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]; [ "$(cat "$BREW_STATE")" = 1.0 ]; [[ "$(cat "$LOG")" == *'brew install'* ]]
}
@test "a second install makes no request" {
  local private="$BATS_TEST_TMPDIR/private" failed="$BATS_TEST_TMPDIR/failed" created="$BATS_TEST_TMPDIR/created" mode
  mkdir -p "$private/bin" "$failed/bin" "$created"; chmod 700 "$private" "$private/bin" "$failed" "$failed/bin" "$created"
  run _pinned_tool_install "$PINS" "$private" fake; [ "$status" -eq 0 ]
  mode="$(python3 -c 'import os,stat,sys;print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$private")"; [ "$mode" = 0o700 ]
  mode="$(python3 -c 'import os,stat,sys;print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$private/bin")"; [ "$mode" = 0o700 ]
  export CURL_FAIL=1; run _pinned_tool_install "$PINS" "$failed" fake; [ "$status" -eq 4 ]; unset CURL_FAIL
  mode="$(python3 -c 'import os,stat,sys;print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$failed")"; [ "$mode" = 0o700 ]
  mode="$(python3 -c 'import os,stat,sys;print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$failed/bin")"; [ "$mode" = 0o700 ]
  python3 - "$PINS" "$BATS_TEST_TMPDIR/new-pins" <<'PY'
import json,sys
p=json.load(open(sys.argv[1])); p['tools']['fake']['target']='newparent/fake'; json.dump(p,open(sys.argv[2],'w'))
PY
  local previous_umask; previous_umask="$(umask)"; umask 077
  run _pinned_tool_install "$BATS_TEST_TMPDIR/new-pins" "$created" fake
  umask "$previous_umask"
  [ "$status" -eq 0 ]; mode="$(python3 -c 'import os,stat,sys;print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$created/newparent")"; [ "$mode" = 0o755 ]
}
@test "a wrong checksum installs nothing, keeps the old version and leaves no temporary file" {
  mkdir -p "$SCRATCH/bin"; printf old > "$SCRATCH/bin/fake"; chmod 755 "$SCRATCH/bin/fake"
  python3 - "$PINS" <<'PY'
import json,sys
p=json.load(open(sys.argv[1])); p['tools']['fake']['platforms'][next(iter(p['tools']['fake']['platforms']))]['sha256']='a'*64; json.dump(p,open(sys.argv[1]+'.bad','w'))
PY
  run _pinned_tool_install "$PINS.bad" "$SCRATCH" fake; [ "$status" -eq 5 ]; [ "$(cat "$SCRATCH/bin/fake")" = old ]; [ -z "$(find "$SCRATCH/.pinned-tools.tmp" -mindepth 1 -print 2>/dev/null)" ]
  rm -rf "$SCRATCH/bin" "$SCRATCH/.pinned-tools.tmp" "$SCRATCH/.pinned-tools.old"; mkdir -p "$BATS_TEST_TMPDIR/arc"; archive_fixture "$BATS_TEST_TMPDIR/arc/pkg"
  write_archive_pins '[{"path":"a","type":"file","sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","executable":true},{"path":"alias","type":"link","to":"a"}]'
  run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]; printf 'bad' > "$BATS_TEST_TMPDIR/arc/pkg/a"; (cd "$BATS_TEST_TMPDIR/arc" && tar -czf "$FIXTURE" pkg); python3 - "$PINS" "$FIXTURE" <<'PY'
import json,hashlib,sys
p=json.load(open(sys.argv[1])); c=next(iter(p['tools']['fake']['platforms'].values())); c['sha256']=hashlib.sha256(open(sys.argv[2],'rb').read()).hexdigest(); c['manifest'][0]['sha256']='0'*64; c['manifest_sha256']=hashlib.sha256(json.dumps(c['manifest'],sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()).hexdigest(); json.dump(p,open(sys.argv[1]+'.bad','w'))
PY
  python3 - "$PINS" "$FIXTURE" <<'PY2'
import json,hashlib,sys
p=json.load(open(sys.argv[1])); c=next(iter(p['tools']['fake']['platforms'].values())); c['sha256']=hashlib.sha256(open(sys.argv[2],'rb').read()).hexdigest(); c['manifest'][0]['sha256']='0'*64; c['manifest_sha256']=hashlib.sha256(json.dumps(c['manifest'],sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()).hexdigest(); json.dump(p,open(sys.argv[1]+'.bad','w'))
PY2
  run _pinned_tool_install "$PINS.bad" "$SCRATCH" fake; [ "$status" -eq 5 ]; [ "$(cat "$SCRATCH/pkgroot/a")" = hello ]
}
@test "each unsafe archive entry is refused and the old version stays" {
  local kinds='absolute dotdot dot other-top two-top hard fifo duplicate case abslink dotlink missinglink folderlink linkloop belowlink belowfile suid arrow damaged cut'
  printf 'pkg\tdir\t\t755\npkg/a\tfile\thello\t755\npkg/alias\tlink\ta\t777\n' > "$BATS_TEST_TMPDIR/entries"; python3 "$ARCH_HELPER" "$FIXTURE" "$BATS_TEST_TMPDIR/entries"; write_archive_pins '[{"path":"a","type":"file","sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","executable":true},{"path":"alias","type":"link","to":"a"}]'
  cp "$PINS" "$PINS.good"; run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]; [ -s "$LOG" ]
  for kind in $kinds; do
    local row="$BATS_TEST_TMPDIR/rows"; case "$kind" in absolute) printf '/tmp/escape\tfile\tx\t644\n' > "$row";; dotdot) printf 'pkg/../escape\tfile\tx\t644\n' > "$row";; dot) printf 'pkg/./x\tfile\tx\t644\n' > "$row";; other-top) printf 'other/x\tfile\tx\t644\n' > "$row";; two-top) printf 'pkg\tdir\t\t755\nother\tdir\t\t755\nother/b\tfile\ty\t644\n' > "$row";; hard) printf 'pkg/a\tfile\tx\t644\npkg/b\thard\tpkg/a\t644\n' > "$row";; fifo) printf 'pkg/f\tfifo\t\t644\n' > "$row";; duplicate) printf 'pkg/a\tfile\tx\t644\npkg/a\tfile\ty\t644\n' > "$row";; case) printf 'pkg/a\tfile\tx\t644\npkg/A\tfile\ty\t644\n' > "$row";; abslink) printf 'pkg/a\tfile\tx\t644\npkg/l\tlink\t/tmp/x\t777\n' > "$row";; dotlink) printf 'pkg/a\tfile\tx\t644\npkg/l\tlink\t..\t777\n' > "$row";; missinglink) printf 'pkg/l\tlink\tnope\t777\n' > "$row";; folderlink) printf 'pkg/d\tdir\t\t755\npkg/l\tlink\td\t777\n' > "$row";; linkloop) printf 'pkg/l\tlink\tm\t777\npkg/m\tlink\tl\t777\n' > "$row";; belowlink) printf 'pkg/a\tfile\tx\t644\npkg/l\tlink\ta\t777\npkg/l/x\tfile\tx\t644\n' > "$row";; belowfile) printf 'pkg/a\tfile\tx\t644\npkg/a/b\tfile\ty\t644\n' > "$row";; suid) printf 'pkg/a\tfile\tx\t4755\n' > "$row";; arrow) printf 'pkg/a -> b\tfile\tx\t644\n' > "$row";; damaged|cut) printf 'pkg\tdir\t\t755\npkg/a\tfile\thello\t755\n' > "$row";; esac
    python3 "$ARCH_HELPER" "$FIXTURE" "$row"
    if [[ "$kind" == cut ]]; then local n; n="$(wc -c < "$FIXTURE")"; head -c "$((n / 2))" "$FIXTURE" > "$FIXTURE.cut"; cp "$FIXTURE.cut" "$FIXTURE"; fi
    if [[ "$kind" == damaged ]]; then printf damaged > "$FIXTURE"; fi
    python3 - "$PINS" "$FIXTURE" <<'PY'
import json,hashlib,sys
p=json.load(open(sys.argv[1]+'.good')); c=next(iter(p['tools']['fake']['platforms'].values())); c['sha256']=hashlib.sha256(open(sys.argv[2],'rb').read()).hexdigest(); c['manifest'][0]['sha256']='0'*64; c['manifest_sha256']=hashlib.sha256(json.dumps(c['manifest'],sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()).hexdigest(); json.dump(p,open(sys.argv[1],'w'))
PY
    local reason; case "$kind" in absolute|dotdot|dot|arrow) reason='unsafe archive name';; other-top|two-top) reason='archive outside strip folder';; hard|fifo) reason='unsupported archive member';; duplicate|case) reason='duplicate archive name';; abslink|dotlink|missinglink|folderlink|linkloop) reason='unsafe archive link';; belowlink|belowfile) reason='member below non-folder';; suid) reason='set-id archive member';; *) reason='damaged archive';; esac
    run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 5 ]; [[ "$output" == *"$reason"* ]]; [ -z "$(find "$SCRATCH/.pinned-tools.tmp" -mindepth 1 -print)" ]; run _pinned_tool_verify "$PINS.good" "$SCRATCH" fake; [ "$status" -eq 0 ]
  done
  printf 'pkg\tdir\t\t755\npkg/a\tfile\thello\t755\npkg/m\tlink\ta\t777\npkg/l\tlink\tm\t777\n' > "$BATS_TEST_TMPDIR/rows"
  python3 "$ARCH_HELPER" "$FIXTURE" "$BATS_TEST_TMPDIR/rows"
  write_archive_pins '[{"path":"a","type":"file","sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","executable":true},{"path":"l","type":"link","to":"m"},{"path":"m","type":"link","to":"a"}]'
  run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]; run _pinned_tool_verify "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]
}
@test "verify finds every kind of change" {
  run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]; printf changed > "$SCRATCH/bin/fake"; run _pinned_tool_verify "$PINS" "$SCRATCH" fake; [ "$status" -eq 2 ]
  local mode; for mode in 0777 4755; do cp "$FIXTURE" "$SCRATCH/bin/fake"; chmod "$mode" "$SCRATCH/bin/fake"; if [[ "$mode" == 4755 ]]; then run /usr/bin/python3 -c 'import os,stat,sys;print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$SCRATCH/bin/fake"; if [[ "$output" != *4755* ]]; then echo '# skip 4755'; continue; fi; fi; run _pinned_tool_verify "$PINS" "$SCRATCH" fake; [ "$status" -eq 2 ]; done
  printf 'pkg\tdir\t\t755\npkg/a\tfile\thello\t755\npkg/other\tfile\thello\t755\npkg/alias\tlink\ta\t777\n' > "$BATS_TEST_TMPDIR/entries"; python3 "$ARCH_HELPER" "$FIXTURE" "$BATS_TEST_TMPDIR/entries"; write_archive_pins '[{"path":"a","type":"file","sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","executable":true},{"path":"alias","type":"link","to":"a"},{"path":"other","type":"file","sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","executable":true}]'; rm -rf "$SCRATCH/pkgroot"; run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]
  for kind in changed missing extra hidden empty broken linktarget filelink fifo; do case "$kind" in changed) printf bad > "$SCRATCH/pkgroot/a";; missing) rm "$SCRATCH/pkgroot/a";; extra) touch "$SCRATCH/pkgroot/extra";; hidden) touch "$SCRATCH/pkgroot/.hidden";; empty) mkdir "$SCRATCH/pkgroot/empty";; broken) rm "$SCRATCH/pkgroot/alias"; ln -s absent "$SCRATCH/pkgroot/alias";; linktarget) rm "$SCRATCH/pkgroot/alias"; ln -s other "$SCRATCH/pkgroot/alias";; filelink) rm "$SCRATCH/pkgroot/a"; ln -s other "$SCRATCH/pkgroot/a";; fifo) rm "$SCRATCH/pkgroot/a"; mkfifo "$SCRATCH/pkgroot/a";; esac; run /usr/bin/python3 -c 'import subprocess,sys;sys.exit(subprocess.run(sys.argv[1:],timeout=3).returncode)' /usr/bin/python3 -I "$BATS_TEST_DIRNAME/../../lib/pinned_tools.py" verify "$PINS" "$SCRATCH" fake; [ "$status" -eq 2 ]; rm -rf "$SCRATCH/pkgroot"; run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]; done
}
@test "verify makes no request and changes nothing" {
  run _pinned_tool_verify "$PINS" "$SCRATCH" fake; [ "$status" -eq 1 ]; [ ! -s "$LOG" ]; [ ! -e "$SCRATCH/.pinned-tools.lock" ]
}
@test "each bad pins value is refused before any action" {
  local good="$BATS_TEST_TMPDIR/good-file.json" good_archive="$BATS_TEST_TMPDIR/good-archive.json" other="$BATS_TEST_TMPDIR/other-root" action expected source
  cp "$PINS" "$good"; run _pinned_tool_install "$good" "$other" fake; [ "$status" -eq 0 ]; run _pinned_tool_verify "$good" "$other" fake; [ "$status" -eq 0 ]; : > "$LOG"
  printf 'pkg\tdir\t\t755\npkg/a\tfile\thello\t755\n' > "$BATS_TEST_TMPDIR/rows"; python3 "$ARCH_HELPER" "$FIXTURE" "$BATS_TEST_TMPDIR/rows"
  write_archive_pins '[{"path":"a","type":"file","sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","executable":true}]'; cp "$PINS" "$good_archive"; run _pinned_tool_install "$good_archive" "$BATS_TEST_TMPDIR/archive-root" fake; [ "$status" -eq 0 ]; : > "$LOG"
  local cases='schema-true extra-top repeated bad-name latest slash-version brew-target unknown-key target-dotdot target-abs target-empty target-hidden equal-target nested-target executable bad-repo tag-missing tag-twice revision39 http unknown-placeholder query sha63 platform-key platform-field strip-dotdot manifest-sha path-below-file case-path missing-link link-loop unsorted'
  for action in $cases; do
    source="$good"; case "$action" in strip-dotdot|manifest-sha|path-below-file|case-path|missing-link|link-loop|unsorted) source="$good_archive";; esac
    expected='bad'; case "$action" in schema-true|extra-top|repeated) expected='bad pins file';; bad-name) expected='bad tool name';; latest|slash-version) expected='bad version';; brew-target) expected='bad brew fields';; unknown-key) expected='unknown tool key';; target-*) expected='bad target';; equal-target|nested-target) expected='overlapping targets';; executable) expected='bad executable';; bad-repo|tag-missing|tag-twice) expected='bad github source';; revision39) expected='bad Hugging Face source';; http|unknown-placeholder|query|sha63) expected='bad URL or checksum';; platform-key) expected='bad platform key';; platform-field) expected='bad platform fields';; strip-dotdot|manifest-sha|path-below-file|case-path|missing-link|link-loop|unsorted) expected='bad archive metadata';; esac
    python3 - "$source" "$PINS.case" "$action" <<'PY'
import json,sys
src,dst,action=sys.argv[1:]; raw=open(src).read()
if action=='repeated': open(dst,'w').write(raw.replace('"schema": 1,','"schema": 1, "schema": 1,',1)); sys.exit(0)
p=json.loads(raw); tools=p['tools']; t=tools['fake']; platform=next(iter(t.get('platforms',{})),None); c=t.get('platforms',{}).get(platform,{})
if action=='schema-true': p['schema']=True
elif action=='extra-top': p['unexpected']=1
elif action=='bad-name': tools['bad/name']=tools.pop('fake')
elif action=='latest': t['version']='latest'
elif action=='slash-version': t['version']='v/1'
elif action=='brew-target': t.clear(); t.update({'version':'1','kind':'brew','target':'x'})
elif action=='unknown-key': t['extra']=1
elif action=='target-dotdot': t['target']='../x'
elif action=='target-abs': t['target']='/x'
elif action=='target-empty': t['target']=''
elif action=='target-hidden': t['target']='.hidden'
elif action=='equal-target': tools['other']=dict(t); tools['other']['target']=t['target']
elif action=='nested-target': tools['other']=dict(t); tools['other']['target']=t['target']+'/inside'
elif action=='executable': t['executable']='yes'
elif action=='bad-repo': t['source']['github']='bad/repo/path'
elif action=='tag-missing': t['source']['tag']='release'
elif action=='tag-twice': t['source']['tag']='{version}-{version}'
elif action=='revision39': t['source']={'huggingface':'owner/repo','revision':'a'*39}
elif action=='http': c['url']=c['url'].replace('https:','http:')
elif action=='unknown-placeholder': c['url']='https://example.invalid/{what}'
elif action=='query': c['url']='https://example.invalid/file?x=1'
elif action=='sha63': c['sha256']='a'*63
elif action=='platform-key': t['platforms']['darwin-nope']=t['platforms'].pop(platform)
elif action=='platform-field': c['surprise']=1
elif action=='strip-dotdot': c['strip']='..'
elif action=='manifest-sha': c['manifest_sha256']='0'*64
elif action=='path-below-file': c['manifest'].append({'path':'a/child','type':'file','sha256':'0'*64,'executable':False}); c['manifest'].sort(key=lambda x:x['path']); c['manifest_sha256']=__import__('hashlib').sha256(json.dumps(c['manifest'],sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()).hexdigest()
elif action=='case-path': c['manifest'].append({'path':'A','type':'file','sha256':'0'*64,'executable':False}); c['manifest'].sort(key=lambda x:x['path']); c['manifest_sha256']=__import__('hashlib').sha256(json.dumps(c['manifest'],sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()).hexdigest()
elif action=='missing-link': c['manifest'].append({'path':'l','type':'link','to':'missing'}); c['manifest'].sort(key=lambda x:x['path']); c['manifest_sha256']=__import__('hashlib').sha256(json.dumps(c['manifest'],sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()).hexdigest()
elif action=='link-loop': c['manifest']=[{'path':'l','type':'link','to':'m'},{'path':'m','type':'link','to':'l'}]; c['manifest_sha256']=__import__('hashlib').sha256(json.dumps(c['manifest'],sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()).hexdigest()
elif action=='unsorted': c['manifest']=[{'path':'z','type':'file','sha256':'0'*64,'executable':False},{'path':'a','type':'file','sha256':'0'*64,'executable':False}]; c['manifest_sha256']=__import__('hashlib').sha256(json.dumps(c['manifest'],sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()).hexdigest()
json.dump(p,open(dst,'w'))
PY
    run _pinned_tool_install "$PINS.case" "$BATS_TEST_TMPDIR/case-root" fake
    [ "$status" -eq 3 ] && [[ "$output" == *"$expected"* ]] && [ ! -s "$LOG" ] && [ ! -e "$BATS_TEST_TMPDIR/case-root" ] || { echo "action=$action expected=$expected status=$status output=$output"; return 1; }
  done
}
@test "curl gets the https-only flags" {
  run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]; [[ "$(cat "$LOG")" == *'curl -q '* ]]; [[ "$(cat "$LOG")" == *'--globoff'* ]]; [[ "$(cat "$LOG")" == *'--speed-time 60'* ]]; [[ "$(cat "$LOG")" == *'--proto-redir =https'* ]]; [[ "$(cat "$LOG")" == *' -- https://'* ]]
}
@test "an archive that differs from its manifest is refused" {
  printf 'pkg\tdir\t\t755\npkg/a\tfile\thello\t755\n' > "$BATS_TEST_TMPDIR/entries"; python3 "$ARCH_HELPER" "$FIXTURE" "$BATS_TEST_TMPDIR/entries"; write_archive_pins '[{"path":"a","type":"file","sha256":"0000000000000000000000000000000000000000000000000000000000000000","executable":true}]'
  printf 'old archive' > "$SCRATCH/pkgroot"; run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 5 ]; [ "$(cat "$SCRATCH/pkgroot")" = 'old archive' ]
}
@test "a link in a parent folder is refused" {
  mkdir "$BATS_TEST_TMPDIR/behind"; ln -s "$BATS_TEST_TMPDIR/behind" "$SCRATCH/bin"; run _pinned_tool_verify "$PINS" "$SCRATCH" fake; [ "$status" -eq 2 ]; run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 2 ]; [ -z "$(find "$BATS_TEST_TMPDIR/behind" -mindepth 1 -print)" ]
}
@test "a brew tool with another version is an error that names both" {
  python3 - "$PINS" <<'PY'
import json,sys
json.dump({'schema':1,'tools':{'fake':{'version':'1.0','kind':'brew'}}},open(sys.argv[1],'w'))
PY
  printf 2.0 > "$BREW_STATE"; run _pinned_tool_verify "$PINS" "$SCRATCH" fake; [ "$status" -eq 2 ]; [[ "$output" == *'2.0'* && "$output" == *'1.0'* ]]; : > "$LOG"
  run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 2 ]; [[ "$output" == *'2.0'* && "$output" == *'1.0'* ]]; [[ "$(cat "$LOG")" == *'brew list'* ]]
}
@test "two archive installs at the same time make one request" {
  printf 'pkg\tdir\t\t755\npkg/a\tfile\thello\t755\n' > "$BATS_TEST_TMPDIR/entries"; python3 "$ARCH_HELPER" "$FIXTURE" "$BATS_TEST_TMPDIR/entries"; write_archive_pins '[{"path":"a","type":"file","sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","executable":true}]'
  export CURL_WAIT_MARKER="$BATS_TEST_TMPDIR/marker" CURL_RELEASE="$BATS_TEST_TMPDIR/release"; _pinned_tool_install "$PINS" "$SCRATCH" fake & local first=$!; local deadline=$((SECONDS + 10)); while [[ ! -e "$CURL_WAIT_MARKER" && "$SECONDS" -lt "$deadline" ]]; do :; done; [ -e "$CURL_WAIT_MARKER" ]
  _pinned_tool_install "$PINS" "$SCRATCH" fake & local second=$!; deadline=$((SECONDS + 10)); while [[ "$(grep -c '^curl ' "$LOG")" -ne 1 && "$SECONDS" -lt "$deadline" ]]; do :; done; [ "$(grep -c '^curl ' "$LOG")" -eq 1 ]; kill -0 "$second"; : > "$CURL_RELEASE"; wait "$first"; local rc1=$?; wait "$second"; local rc2=$?; [ "$rc1" -eq 0 ]; [ "$rc2" -eq 0 ]; [ "$(grep -c '^curl ' "$LOG")" -eq 1 ]
}
@test "a failed replace brings the old version back" {
  printf 'pkg\tdir\t\t755\npkg/a\tfile\told\t755\n' > "$BATS_TEST_TMPDIR/rows"; python3 "$ARCH_HELPER" "$FIXTURE" "$BATS_TEST_TMPDIR/rows"; write_archive_pins '[{"path":"a","type":"file","sha256":"cba06b5736faf67e54b07b561eae94395e774c517a7d910a54369e1263ccfbd4","executable":true}]'; cp "$PINS" "$PINS.A"
  run _pinned_tool_install "$PINS.A" "$SCRATCH" fake; [ "$status" -eq 0 ]
  printf 'pkg\tdir\t\t755\npkg/a\tfile\tnew\t755\n' > "$BATS_TEST_TMPDIR/rows"; python3 "$ARCH_HELPER" "$FIXTURE" "$BATS_TEST_TMPDIR/rows"; write_archive_pins '[{"path":"a","type":"file","sha256":"11507a0e2f5e69d5dfa40a62a1bd7b6ee57e6bcd85c67c9b8431b36fff21c437","executable":true}]'
  write_install_driver
  run /usr/bin/python3 -I "$INSTALL_DRIVER" "$BATS_TEST_DIRNAME/../../lib/pinned_tools.py" fail "$PINS" "$SCRATCH"
  [ "$status" -eq 7 ]; run _pinned_tool_verify "$PINS.A" "$SCRATCH" fake; [ "$status" -eq 0 ]; [ -z "$(find "$SCRATCH/.pinned-tools.tmp" -mindepth 1 -print)" ]
  local ready="$BATS_TEST_TMPDIR/lock-ready" release="$BATS_TEST_TMPDIR/lock-release"; /usr/bin/python3 -c 'import fcntl,sys,time; f=open(sys.argv[1],"a+"); fcntl.flock(f,fcntl.LOCK_EX); open(sys.argv[2],"w").close(); end=time.monotonic()+10
while not __import__("os").path.exists(sys.argv[3]) and time.monotonic()<end: pass' "$SCRATCH/.pinned-tools.lock" "$ready" "$release" & local holder=$!
  local deadline=$((SECONDS + 10)); while [[ ! -e "$ready" && "$SECONDS" -lt "$deadline" ]]; do :; done; [ -e "$ready" ]
  run /usr/bin/python3 -I "$INSTALL_DRIVER" "$BATS_TEST_DIRNAME/../../lib/pinned_tools.py" lock "$PINS" "$SCRATCH"; [ "$status" -eq 6 ]; : > "$release"; wait "$holder"
}
@test "the next install repairs an interrupted one" {
  printf 'pkg\tdir\t\t755\npkg/a\tfile\told\t755\n' > "$BATS_TEST_TMPDIR/rows"; python3 "$ARCH_HELPER" "$FIXTURE" "$BATS_TEST_TMPDIR/rows"; write_archive_pins '[{"path":"a","type":"file","sha256":"cba06b5736faf67e54b07b561eae94395e774c517a7d910a54369e1263ccfbd4","executable":true}]'; cp "$PINS" "$PINS.A"
  run _pinned_tool_install "$PINS.A" "$SCRATCH" fake; [ "$status" -eq 0 ]
  printf 'pkg\tdir\t\t755\npkg/a\tfile\tnew\t755\n' > "$BATS_TEST_TMPDIR/rows"; python3 "$ARCH_HELPER" "$FIXTURE" "$BATS_TEST_TMPDIR/rows"; write_archive_pins '[{"path":"a","type":"file","sha256":"11507a0e2f5e69d5dfa40a62a1bd7b6ee57e6bcd85c67c9b8431b36fff21c437","executable":true}]'
  write_install_driver
  run /usr/bin/python3 -I "$INSTALL_DRIVER" "$BATS_TEST_DIRNAME/../../lib/pinned_tools.py" kill "$PINS" "$SCRATCH"
  [ "$status" -eq 137 ]; run _pinned_tool_verify "$PINS" "$SCRATCH" fake; [ "$status" -eq 1 ]; [[ "$output" == *'interrupted install'* ]]
  export CURL_FAIL=1; run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 4 ]; run _pinned_tool_verify "$PINS.A" "$SCRATCH" fake; [ "$status" -eq 0 ]; unset CURL_FAIL
  run _pinned_tool_install "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]; run _pinned_tool_verify "$PINS" "$SCRATCH" fake; [ "$status" -eq 0 ]; [ ! -e "$SCRATCH/.pinned-tools.old/fake" ]; [ -z "$(find "$SCRATCH/.pinned-tools.tmp" -mindepth 1 -print)" ]
}
@test "all functions run under /bin/bash with set -u" {
  run /bin/bash -uc 'source "$1"; if _pinned_tool_verify "$2" "$3" fake; then verify_rc=0; else verify_rc=$?; fi; if _pinned_tool_install "$2" "$3" fake; then install_rc=0; else install_rc=$?; fi; printf "BASH_VERSION=%s verify=%s install=%s\\n" "$BASH_VERSION" "$verify_rc" "$install_rc"; [ "$verify_rc" -eq 1 ] && [ "$install_rc" -eq 0 ]' _ "$LIB" "$PINS" "$SCRATCH"
  [ "$status" -eq 0 ]; [[ "$output" == *'verify=1 install=0'* ]]; if [[ "$(uname -s)" == Darwin ]]; then [[ "$output" == *'BASH_VERSION=3.2'* ]]; fi
  local moved="$BATS_TEST_TMPDIR/moved-lib"; mkdir "$moved"; cp "$LIB" "$moved/pinned_tools.sh"
  run /bin/bash -uc 'source "$1"; for f in _pinned_tool_verify _pinned_tool_install _pinned_tools_outdated _pinned_tool_propose; do case "$f" in _pinned_tool_verify|_pinned_tool_install) if "$f" "$2" "$3" fake; then rc=0; else rc=$?; fi;; _pinned_tools_outdated) if "$f" "$2"; then rc=0; else rc=$?; fi;; *) if "$f" "$2" fake 1 "$4"; then rc=0; else rc=$?; fi;; esac; [ "$rc" -eq 7 ] || exit 1; done' _ "$moved/pinned_tools.sh" "$PINS" "$SCRATCH" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]; [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 4 ]
}
@test "outdated lists newer, current and unknown and changes nothing" {
  python3 - "$PINS" <<'PY'
import json,sys
p=json.load(open(sys.argv[1])); t=p['tools']['fake']; key=next(iter(t['platforms'])); other='linux-amd64' if key!='linux-amd64' else 'darwin-arm64'
p['tools']['current']=json.loads(json.dumps(t)); p['tools']['current']['version']='2.0'; p['tools']['current']['target']='bin/current'
p['tools']['unknown']=json.loads(json.dumps(t)); p['tools']['unknown']['target']='bin/unknown'; p['tools']['unknown']['platforms'][key]['url']='https://example.invalid/absent'
p['tools']['otheronly']=json.loads(json.dumps(t)); p['tools']['otheronly']['target']='bin/other'; p['tools']['otheronly']['platforms']={other:{'url':'https://example.invalid/{tag}','sha256':'0'*64}}
for name,path in [('hfcur','same.bin'),('hfnew','new.bin')]:
 p['tools'][name]={'version':'a'*12,'kind':'file','target':'bin/'+name,'executable':False,'source':{'huggingface':'owner/model','revision':'a'*40},'platforms':{key:{'url':'https://hf.invalid/resolve/{revision}/'+path,'sha256':('0'*63+'1')}}}
p['tools']['brewsame']={'version':'1.0','kind':'brew'}; p['tools']['bnew']={'version':'1.0','kind':'brew'}
json.dump(p,open(sys.argv[1],'w'))
PY
  local before; before="$(shasum -a 256 "$PINS" | awk '{print $1}')"
  printf '{"tag_name":"v2.0","assets":[{"name":"v2.0","digest":null}]}' > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/latest' 200 "$API_RESPONSE"
  local rev; rev="$(printf 'b%.0s' {1..40})"; printf '{"sha":"%s"}' "$rev" > "$API_RESPONSE"; curl_answer 'https://huggingface.co/api/models/owner/model' 200 "$API_RESPONSE"
  printf '[{"path":"same.bin","lfs":{"oid":"%064d"}},{"path":"new.bin","lfs":{"oid":"%064d"}}]' 1 2 > "$API_RESPONSE"; curl_answer "https://huggingface.co/api/models/owner/model/tree/$rev?recursive=true" 200 "$API_RESPONSE"
  run _pinned_tools_outdated "$PINS"; [ "$status" -eq 0 ] || { echo "status=$status output=$output"; return 1; }; [[ "$output" == *$'fake\t1.0\t2.0\tnewer\tdifferent version'* && "$output" == *$'current\t2.0\t2.0\tcurrent\tsame version'* && "$output" == *$'unknown\t1.0\t1.0\tunknown\trelease v2.0 has no absent'* && "$output" == *$'otheronly\t1.0\t2.0\tnewer\tdifferent version'* && "$output" == *$'hfcur\t'*$'current\tsame checksum'* && "$output" == *$'hfnew\t'*$'newer\tdifferent checksum'* && "$output" == *$'brewsame\t1.0\t1.0\tcurrent\tsame version'* && "$output" == *$'bnew\t1.0\t2.0\tnewer\tdifferent version'* ]] || { echo "$output"; return 1; }; [[ -s "$LOG" ]]
  [ "$before" = "$(shasum -a 256 "$PINS" | awk '{print $1}')" ]
}
@test "outdated reports a rate limit, another tag form and a missing file as unknown" {
  printf '{"tag_name":"v2.0","assets":[]}' > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/latest' 403 "$API_RESPONSE"
  run _pinned_tools_outdated "$PINS"; [ "$status" -eq 4 ]; [[ "$output" == *'rate limit'* && "$output" == *"pinned-tools: $PINS: all tools unknown"* ]]
  printf '{"tag_name":"release-2.0","assets":[]}' > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/latest' 200 "$API_RESPONSE"
  run _pinned_tools_outdated "$PINS"; [ "$status" -eq 4 ]; [[ "$output" == *'other tag form'* ]]
  printf '{"tag_name":"v2.0","assets":[]}' > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/latest' 200 "$API_RESPONSE"
  run _pinned_tools_outdated "$PINS"; [ "$status" -eq 4 ]; [[ "$output" == *'release v2.0 has no v2.0'* ]]
  python3 - "$PINS.special" <<'PY'
import json,sys
key='darwin-arm64'
base=lambda target,url:{'version':'1.0','kind':'file','target':target,'executable':False,'source':{'github':'owner/multi','tag':'v{version}'},'platforms':{'darwin-arm64':{'url':url+'-arm','sha256':'0'*64},'linux-amd64':{'url':url+'-amd','sha256':'0'*64}}}
hf=lambda target,path:{'version':'a'*12,'kind':'file','target':target,'executable':False,'source':{'huggingface':'owner/hfrepo','revision':'a'*40},'platforms':{key:{'url':'https://hf.invalid/resolve/{revision}/'+path,'sha256':'0'*64}}}
p={'schema':1,'tools':{'multi':base('bin/multi','https://files.invalid/f-{tag}'),'h_missing':hf('bin/hmissing','missing.bin'),'h_null':hf('bin/hnull','null.bin'),'brewfail':{'version':'1.0','kind':'brew'},'badbrew':{'version':'1.0','kind':'brew'},'good':{'version':'1.0','kind':'file','target':'bin/good','executable':False,'source':{'github':'owner/multi','tag':'v{version}'},'platforms':{key:{'url':'https://files.invalid/f-{tag}-arm','sha256':'0'*64}}}}}; json.dump(p,open(sys.argv[1],'w'))
PY
  printf '{"tag_name":"v2.0","assets":[{"name":"f-v2.0-arm","digest":null}]}' > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/multi/releases/latest' 200 "$API_RESPONSE"
  local rev; rev="$(printf 'b%.0s' {1..40})"; printf '{"sha":"%s"}' "$rev" > "$API_RESPONSE"; curl_answer 'https://huggingface.co/api/models/owner/hfrepo' 200 "$API_RESPONSE"
  printf '[{"path":"null.bin","lfs":null}]' > "$API_RESPONSE"; curl_answer "https://huggingface.co/api/models/owner/hfrepo/tree/$rev?recursive=true" 200 "$API_RESPONSE"
  mkdir "$BATS_TEST_TMPDIR/no-brew"; ln -s "$BIN/curl" "$BATS_TEST_TMPDIR/no-brew/curl"
  run env PATH="$BATS_TEST_TMPDIR/no-brew:/usr/bin:/bin" /usr/bin/python3 -I "$BATS_TEST_DIRNAME/../../lib/pinned_tools.py" outdated "$PINS.special"
  [ "$status" -eq 0 ] || { echo "special status=$status output=$output"; return 1; }; [[ "$output" == *'release v2.0 has no f-v2.0-amd'* && "$output" == *"revision ${rev:0:12} has no missing.bin"* && "$output" == *"revision ${rev:0:12} has no checksum for null.bin"* && "$output" == *$'brewfail\t1.0\t1.0\tunknown\tbrew not found'* && "$output" == *$'badbrew\t1.0\t1.0\tunknown\tbrew not found'* && "$output" == *$'good\t1.0\t2.0\tnewer'* ]] || { echo "$output"; return 1; }; [[ "$(cat "$LOG")" == *'--max-filesize 20971520'* ]]
  run env PATH="$BIN:/usr/bin:/bin" /usr/bin/python3 -I "$BATS_TEST_DIRNAME/../../lib/pinned_tools.py" outdated "$PINS.special"
  [ "$status" -eq 0 ] || { echo "brew shape status=$status output=$output"; return 1; }; [[ "$output" == *$'badbrew\t1.0\t1.0\tunknown\tbad value'* ]] || { echo "$output"; return 1; }
  python3 - "$PINS.special" <<'PY'
import json,sys
json.dump({'schema':1,'tools':{}},open(sys.argv[1],'w'))
PY
  : > "$LOG"; run _pinned_tools_outdated "$PINS.special"; [ "$status" -eq 0 ]; [ -z "$output" ]; [ ! -s "$LOG" ]
  run "$BIN/curl" -q -- "https://unlisted.invalid/file"; [ "$status" -eq 22 ]; [[ "$(cat "$LOG")" == *'curl unknown address: https://unlisted.invalid/file'* ]]
}
@test "outdated includes positive Homebrew revisions and defaults zero or missing revisions" {
  python3 - "$PINS.revisions" <<'PY'
import json,sys
tools={}
for name,version in [('revone','1.0_1'),('revoneold','1.0'),('revzero','1.0'),('revmissing','1.0')]: tools[name]={'kind':'brew','version':version}
tools['other']={'kind':'brew','version':'1.0'}
json.dump({'schema':1,'tools':tools},open(sys.argv[1],'w'))
PY
  run _pinned_tools_outdated "$PINS.revisions"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *$'revone\t1.0_1\t1.0_1\tcurrent\tsame version'* && "$output" == *$'revoneold\t1.0\t1.0_1\tnewer\tdifferent version'* && "$output" == *$'revzero\t1.0\t1.0\tcurrent\tsame version'* && "$output" == *$'revmissing\t1.0\t1.0\tcurrent\tsame version'* && "$output" == *$'other\t1.0\t1.0\tcurrent\tsame version'* ]] || { echo "$output"; return 1; }
}
@test "outdated rejects invalid Homebrew revisions and continues listing other tools" {
  python3 - "$PINS.revisions" <<'PY'
import json,sys
tools={name:{'kind':'brew','version':'1.0'} for name in ('revtext','revbool','revneg','other')}
json.dump({'schema':1,'tools':tools},open(sys.argv[1],'w'))
PY
  run _pinned_tools_outdated "$PINS.revisions"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *$'revtext\t1.0\t1.0\tunknown\tbad value'* && "$output" == *$'revbool\t1.0\t1.0\tunknown\tbad value'* && "$output" == *$'revneg\t1.0\t1.0\tunknown\tbad value'* && "$output" == *$'other\t1.0\t1.0\tcurrent\tsame version'* ]] || { echo "$output"; return 1; }
}
@test "propose covers every platform, removes the proof and leaves the pins file" {
  local base="$BATS_TEST_TMPDIR/batch-pins.json" new="$BATS_TEST_TMPDIR/proposed.json" archivepins="$BATS_TEST_TMPDIR/archive-pins.json" hfout="$BATS_TEST_TMPDIR/hf-pins.json" brewout="$BATS_TEST_TMPDIR/brew-pins.json" before log_before
  python3 - "$base" "$BATS_TEST_TMPDIR" <<'PY'
import hashlib,json,os,sys,tarfile
p,root=sys.argv[1:]; old='0'*64; rev='a'*40
def mf(data): return hashlib.sha256(json.dumps(data,sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()).hexdigest()
manifest=[{'path':'a','type':'file','sha256':hashlib.sha256(b'old').hexdigest(),'executable':False}]
with tarfile.open(root+'/pkg-2.0.tar.gz','w:gz') as t:
 x=tarfile.TarInfo('pkg-2.0'); x.type=tarfile.DIRTYPE; t.addfile(x)
 x=tarfile.TarInfo('pkg-2.0/a'); x.size=7; t.addfile(x,__import__('io').BytesIO(b'archive'))
for filename,body in [('arm.bin',b'arm-new'),('amd.bin',b'amd-new'),('model.bin',b'hf-new')]: open(root+'/'+filename,'wb').write(body)
key=os.uname().sysname.lower()+'-'+({'arm64':'arm64','aarch64':'arm64','x86_64':'amd64'}.get(os.uname().machine,os.uname().machine))
other='linux-amd64' if key!='linux-amd64' else 'darwin-arm64'
tools={
 'files':{'kind':'file','version':'1.0','target':'bin/files','executable':False,'source':{'github':'owner/repo','tag':'v{version}'},'platforms':{key:{'url':'https://file.invalid/f-{version}-arm','sha256':old,'proof':'arm-proof'},other:{'url':'https://file.invalid/f-{version}-amd','sha256':old,'proof':'amd-proof'}}},
 'archive':{'kind':'archive','version':'1.0','target':'bin/archive','source':{'github':'owner/repo','tag':'v{version}'},'platforms':{key:{'url':'https://archive.invalid/pkg-{version}.tar.gz','sha256':old,'strip':'pkg-1','manifest':manifest,'manifest_sha256':mf(manifest),'proof':'archive-proof'}}},
 'hf':{'kind':'file','version':rev[:12],'target':'bin/hf','executable':False,'source':{'huggingface':'owner/model','revision':rev},'platforms':{key:{'url':'https://hf.invalid/resolve/{revision}/model.bin','sha256':old,'proof':'hf-proof'}}},
 'brewtool':{'kind':'brew','version':'1.0'}}
json.dump({'schema':1,'tools':tools},open(p,'w'))
PY
  before="$(shasum -a 256 "$base" | awk '{print $1}')"
  printf '{"tag_name":"v2.0","assets":[{"name":"f-2.0-arm","digest":null},{"name":"f-2.0-amd","digest":null},{"name":"pkg-2.0.tar.gz","digest":null}]}' > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/tags/v2.0' 200 "$API_RESPONSE"
  curl_answer 'https://file.invalid/f-2.0-arm' 200 "$BATS_TEST_TMPDIR/arm.bin"; curl_answer 'https://file.invalid/f-2.0-amd' 200 "$BATS_TEST_TMPDIR/amd.bin"; curl_answer 'https://archive.invalid/pkg-2.0.tar.gz' 200 "$BATS_TEST_TMPDIR/pkg-2.0.tar.gz"
  run _pinned_tool_propose "$base" files 2.0 "$new"; [ "$status" -eq 0 ]; [ "$before" = "$(shasum -a 256 "$base" | awk '{print $1}')" ]
  python3 - "$new" <<'PY'
import hashlib,json,sys
x=json.load(open(sys.argv[1]))['tools']; f=x['files']; assert f['version']=='2.0'; assert len(f['platforms'])==2
assert {c['sha256'] for c in f['platforms'].values()}=={hashlib.sha256(b'arm-new').hexdigest(),hashlib.sha256(b'amd-new').hexdigest()}
assert all('proof' not in c for c in f['platforms'].values()); assert x['brewtool']=={'kind':'brew','version':'1.0'}
PY
  run _pinned_tool_propose "$base" archive 2.0 "$archivepins"; [ "$status" -eq 0 ]
  python3 - "$archivepins" <<'PY'
import hashlib,json,sys
x=json.load(open(sys.argv[1]))['tools']['archive']['platforms']; c=next(iter(x.values())); assert c['strip']=='pkg-2.0'; assert c['manifest'][0]['sha256']==hashlib.sha256(b'archive').hexdigest(); assert c['manifest_sha256']==hashlib.sha256(json.dumps(c['manifest'],sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()).hexdigest(); assert 'proof' not in c
PY
  run _pinned_tool_install "$archivepins" "$SCRATCH" archive; [ "$status" -eq 0 ]; run _pinned_tool_verify "$archivepins" "$SCRATCH" archive; [ "$status" -eq 0 ]
  local revision='bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' hfsha
  hfsha="$(shasum -a 256 "$BATS_TEST_TMPDIR/model.bin" | awk '{print $1}')"
  printf '{"sha":"%s"}' "$revision" > "$API_RESPONSE"; curl_answer 'https://huggingface.co/api/models/owner/model' 200 "$API_RESPONSE"
  printf '[{"path":"model.bin","lfs":{"oid":"%s"}}]' "$hfsha" > "$API_RESPONSE"; curl_answer "https://huggingface.co/api/models/owner/model/tree/$revision?recursive=true" 200 "$API_RESPONSE"
  curl_answer "https://hf.invalid/resolve/$revision/model.bin" 200 "$BATS_TEST_TMPDIR/model.bin"
  run _pinned_tool_propose "$base" hf "$revision" "$hfout"; [ "$status" -eq 0 ]
  python3 - "$hfout" <<'PY'
import json,sys
t=json.load(open(sys.argv[1]))['tools']['hf']; assert t['source']['revision']=='b'*40 and t['version']=='b'*12; assert 'proof' not in next(iter(t['platforms'].values()))
PY
  [[ "$(cat "$LOG")" == *"https://hf.invalid/resolve/$revision/model.bin"* ]]
  printf '[]' > "$API_RESPONSE"; curl_answer "https://huggingface.co/api/models/owner/model/tree/$revision?recursive=true" 200 "$API_RESPONSE"
  run _pinned_tool_propose "$base" hf "$revision" "$BATS_TEST_TMPDIR/hf-missing.json"; [ "$status" -eq 4 ]; [[ "$output" == *"revision ${revision:0:12} has no model.bin"* ]]; [ ! -e "$BATS_TEST_TMPDIR/hf-missing.json" ]
  : > "$LOG"; run _pinned_tool_propose "$base" brewtool 2.0 "$brewout"; [ "$status" -eq 0 ]; [ ! -s "$LOG" ]
}
@test "propose stops when the publisher checksum differs and warns when there is none" {
  local out="$BATS_TEST_TMPDIR/mismatch.json" digest; digest="$(shasum -a 256 "$FIXTURE" | awk '{print $1}')"
  printf '{"tag_name":"v2.0","assets":[{"name":"v2.0","digest":"sha256:%064d"}]}' 0 > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/tags/v2.0' 200 "$API_RESPONSE"; curl_answer 'https://example.invalid/v2.0' 200 "$FIXTURE"
  run _pinned_tool_propose "$PINS" fake 2.0 "$out"; [ "$status" -eq 5 ]; [[ "$output" == *'publisher checksum differs'* ]]; [ ! -e "$out" ]
  printf '{"tag_name":"v2.0","assets":[{"name":"v2.0","digest":null}]}' > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/tags/v2.0' 200 "$API_RESPONSE"; curl_answer 'https://example.invalid/v2.0' 200 "$FIXTURE"
  run _pinned_tool_propose "$PINS" fake 2.0 "$out"; [ "$status" -eq 0 ]; [[ "$output" == *'publisher lists no checksum'* ]]; [ -n "$digest" ]
  printf '{"tag_name":"v2.0","assets":[{"name":"v2.0","digest":"sha256:%s"}]}' "$digest" > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/tags/v2.0' 200 "$API_RESPONSE"
  run _pinned_tool_propose "$PINS" fake 2.0 "$BATS_TEST_TMPDIR/equal.json"; [ "$status" -eq 0 ]; [[ "$output" != *'publisher lists no checksum'* ]]
  printf '{"tag_name":"v2.0","assets":[{"name":"v2.0","digest":"sha512:%s"}]}' "$digest" > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/tags/v2.0' 200 "$API_RESPONSE"
  run _pinned_tool_propose "$PINS" fake 2.0 "$BATS_TEST_TMPDIR/wrong-form.json"; [ "$status" -eq 5 ]; [[ "$output" == *'bad publisher checksum'* ]]
  local rev; rev="$(printf 'b%.0s' {1..40})"
  python3 - "$BATS_TEST_TMPDIR/hf-pins.json" <<'PY'
import json,sys
key='darwin-arm64'; json.dump({'schema':1,'tools':{'hf':{'version':'a'*12,'kind':'file','target':'bin/hf','executable':False,'source':{'huggingface':'owner/hf','revision':'a'*40},'platforms':{key:{'url':'https://hf.invalid/resolve/{revision}/hf.bin','sha256':'0'*64}}}}},open(sys.argv[1],'w'))
PY
  printf '[{"path":"hf.bin","lfs":null}]' > "$API_RESPONSE"; curl_answer "https://huggingface.co/api/models/owner/hf/tree/$rev?recursive=true" 200 "$API_RESPONSE"; curl_answer "https://hf.invalid/resolve/$rev/hf.bin" 200 "$FIXTURE"
  run _pinned_tool_propose "$BATS_TEST_TMPDIR/hf-pins.json" hf "$rev" "$BATS_TEST_TMPDIR/hf-null.json"; [ "$status" -eq 0 ] || { echo "HF null status=$status output=$output"; return 1; }; [[ "$output" == *'hf darwin-arm64: publisher lists no checksum'* ]] || { echo "$output"; return 1; }
  printf '[]' > "$API_RESPONSE"; curl_answer "https://huggingface.co/api/models/owner/hf/tree/$rev?recursive=true" 200 "$API_RESPONSE"
  run _pinned_tool_propose "$BATS_TEST_TMPDIR/hf-pins.json" hf "$rev" "$BATS_TEST_TMPDIR/hf-missing.json"; [ "$status" -eq 4 ]; [[ "$output" == *"revision ${rev:0:12} has no hf.bin"* ]]; [ ! -e "$BATS_TEST_TMPDIR/hf-missing.json" ]
}
@test "propose refuses an existing file, the pins file and a link" {
  printf '{"tag_name":"v2.0","assets":[{"name":"v2.0","digest":null}]}' > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/tags/v2.0' 200 "$API_RESPONSE"; curl_answer 'https://example.invalid/v2.0' 200 "$FIXTURE"
  local before; before="$(shasum -a 256 "$PINS" | awk '{print $1}')"
  run _pinned_tool_propose "$PINS" fake 2.0 "$PINS"; [ "$status" -eq 7 ]; [[ "$output" == *'output already exists'* ]]; [ "$before" = "$(shasum -a 256 "$PINS" | awk '{print $1}')" ]
  touch "$BATS_TEST_TMPDIR/existing"; run _pinned_tool_propose "$PINS" fake 2.0 "$BATS_TEST_TMPDIR/existing"; [ "$status" -eq 7 ]; [[ "$output" == *'output already exists'* ]]
  ln -s "$BATS_TEST_TMPDIR/existing" "$BATS_TEST_TMPDIR/link"; run _pinned_tool_propose "$PINS" fake 2.0 "$BATS_TEST_TMPDIR/link"; [ "$status" -eq 7 ]; [[ "$output" == *'output already exists'* ]]
  ln -s "$BATS_TEST_TMPDIR/not-created" "$BATS_TEST_TMPDIR/dangling-link"; run _pinned_tool_propose "$PINS" fake 2.0 "$BATS_TEST_TMPDIR/dangling-link"; [ "$status" -eq 7 ]; [[ "$output" == *'output already exists'* ]]
  printf '{"tag_name":"vlatest","assets":[{"name":"vlatest","digest":null}]}' > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/tags/vlatest' 200 "$API_RESPONSE"; curl_answer 'https://example.invalid/vlatest' 200 "$FIXTURE"
  printf '{"tag_name":"vMAIN","assets":[{"name":"vMAIN","digest":null}]}' > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/tags/vMAIN' 200 "$API_RESPONSE"; curl_answer 'https://example.invalid/vMAIN' 200 "$FIXTURE"
  : > "$LOG"; run _pinned_tool_propose "$PINS" fake latest "$BATS_TEST_TMPDIR/latest.json"; [ "$status" -eq 3 ]; [[ "$output" == *'bad version'* ]]; [ ! -s "$LOG" ]; [ ! -e "$BATS_TEST_TMPDIR/latest.json" ]
  run _pinned_tool_propose "$PINS" fake MAIN "$BATS_TEST_TMPDIR/main.json"; [ "$status" -eq 3 ]; [[ "$output" == *'bad version'* ]]; [ ! -s "$LOG" ]; [ ! -e "$BATS_TEST_TMPDIR/main.json" ]
}
@test "propose refuses an unsafe archive" {
  local out="$BATS_TEST_TMPDIR/unsafe.json" kind before after
  before="$(find "$TMPDIR" -maxdepth 1 -name 'pinned-tools-propose-*' -print 2>/dev/null | sort)"
  for kind in damaged traversal two-top; do
    python3 - "$FIXTURE" "$kind" <<'PY'
import io,sys,tarfile
path,kind=sys.argv[1:]
if kind=='damaged':
 open(path,'wb').write(b'not an archive')
else:
 with tarfile.open(path,'w:gz') as t:
  names=['pkg/../escape'] if kind=='traversal' else ['pkg/a','other/b']
  for name in names:
   x=tarfile.TarInfo(name); x.size=1; t.addfile(x,io.BytesIO(b'x'))
PY
    write_archive_pins '[{"path":"a","type":"file","sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","executable":true}]'
    printf '{"tag_name":"v2.0","assets":[{"name":"x","digest":null}]}' > "$API_RESPONSE"; curl_answer 'https://api.github.com/repos/owner/repo/releases/tags/v2.0' 200 "$API_RESPONSE"; curl_answer 'https://example.invalid/v2.0' 200 "$FIXTURE"
    run _pinned_tool_propose "$PINS" fake 2.0 "$out"; [ "$status" -eq 5 ] || { echo "$kind status=$status output=$output"; return 1; }; [ ! -e "$out" ]; [[ "$output" == *'damaged archive'* || "$output" == *'unsafe archive name'* || "$output" == *'archive outside strip folder'* || "$output" == *'more than one top folder'* ]] || { echo "$kind output=$output"; return 1; }
  done
  after="$(find "$TMPDIR" -maxdepth 1 -name 'pinned-tools-propose-*' -print 2>/dev/null | sort)"; [ "$before" = "$after" ]
}
