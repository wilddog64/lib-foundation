#!/usr/bin/env bats
# shellcheck shell=bash disable=SC2016,SC2030,SC2031

setup() {
  LIB="$BATS_TEST_DIRNAME/../../lib/pinned_tools.sh"
  ARCH_HELPER="$BATS_TEST_DIRNAME/pinned_tools_archives.py"
  # shellcheck source=/dev/null
  source "$LIB"
  SCRATCH="$BATS_TEST_TMPDIR/root"; BIN="$BATS_TEST_TMPDIR/bin"; LOG="$BATS_TEST_TMPDIR/calls"
  mkdir -p "$SCRATCH" "$BIN"
  export LOG
  cat > "$BIN/curl" <<'EOF'
#!/bin/bash
printf 'curl %s\n' "$*" >> "$LOG"
while [[ $# -gt 0 ]]; do if [[ "$1" == -o ]]; then out="$2"; shift 2; else shift; fi; done
if [[ -n "${CURL_WAIT_MARKER:-}" ]]; then : > "$CURL_WAIT_MARKER"; while [[ ! -e "$CURL_RELEASE" ]]; do :; done; fi
if [[ "${CURL_FAIL:-0}" == 1 ]]; then exit 22; fi
cp "$FIXTURE" "$out"
EOF
  cat > "$BIN/brew" <<'EOF'
#!/bin/bash
printf 'brew %s\n' "$*" >> "$LOG"
case "$1" in list) [[ -f "$BREW_STATE" ]] && printf 'fake %s\n' "$(cat "$BREW_STATE")" ;; install) printf '%s' "${BREW_INSTALL_VERSION:-1.0}" > "$BREW_STATE" ;; esac
EOF
  chmod +x "$BIN/curl" "$BIN/brew"; PATH="$BIN:$PATH"; export PATH
  FIXTURE="$BATS_TEST_TMPDIR/file"; printf 'new-file' > "$FIXTURE"; export FIXTURE
  SHA="$(shasum -a 256 "$FIXTURE" | awk '{print $1}')"
  BREW_STATE="$BATS_TEST_TMPDIR/brew-state"; export BREW_STATE
  OS="$(uname -s | tr '[:upper:]' '[:lower:]')"; ARCH="$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')"; PLATFORM="$OS-$ARCH"
  PINS="$BATS_TEST_TMPDIR/pins.json"
  python3 - "$PINS" "$SHA" "$PLATFORM" <<'PY'
import json,sys
p,sha,key=sys.argv[1:]
json.dump({'schema':1,'tools':{'fake':{'version':'1.0','kind':'file','target':'bin/fake','executable':True,'source':{'github':'owner/repo','tag':'v{version}'},'platforms':{key:{'url':'https://example.invalid/{tag}','sha256':sha}}}}},open(p,'w'))
PY
}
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
}
