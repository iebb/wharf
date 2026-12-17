#!/bin/bash
# Build the Wharf rclone c-archive for the iOS simulator and device.
# Only the verified local, SFTP, SMB, WebDAV, S3 and FTP backends are imported.
# Read-only IMAP is a separate bridge transport, not an rclone filesystem.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
RCLONE_SHA="c0cef5e872f937727c89bfab71d6be11480f4d40"
mkdir -p Engine/out Engine/src
# Every build and test recipe runs this script before xcodebuild.
bash Engine/trust-package-macros.sh

# Scripts may invoke this builder several times in the same disposable checkout.
# Restore once: re-extracting the module cache hits readonly Go module files and
# can overwrite newly built slices/diagnostics with the previous cache snapshot.
if command -v airbuild-cache >/dev/null 2>&1 && [[ ! -f Engine/out/.restored-this-builder ]]; then
  airbuild-cache restore --key wharf-go --path "$HOME/go/pkg/mod" --path "$HOME/Library/Caches/go-build" --path Engine/src || true
  airbuild-cache restore --key wharf-lib --path Engine/out || true
  touch Engine/out/.restored-this-builder
fi
# Module inspection tools can preserve read-only module permissions in cached diagnostics.
# Keep restored outputs writable so the disposable Builder can clean up its work tree.
chmod -R u+w Engine/out 2>/dev/null || true

STAMP="$(python3 - <<'PY'
import hashlib, pathlib
h = hashlib.sha256()
h.update(b"c0cef5e872f937727c89bfab71d6be11480f4d40\n")
root = pathlib.Path("Engine")
for p in sorted(root.rglob("*")):
    if not p.is_file():
        continue
    if any(part in {"src", "out"} for part in p.parts):
        continue
    if not (p.suffix == ".go" or p.name in {"go.mod", "go.sum"} or
            p == root / "build-library.sh" or "third_party" in p.parts):
        continue
    h.update(p.relative_to(root).as_posix().encode())
    h.update(b"\0")
    h.update(p.read_bytes())
print(h.hexdigest())
PY
)"


command -v go >/dev/null 2>&1 || brew install go
go version

SRC="$ROOT/Engine/src/rclone"
if [[ ! -d "$SRC/.git" ]] || [[ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)" != "$RCLONE_SHA" ]]; then
  rm -rf "$SRC"
  mkdir -p "$SRC"
  git -C "$SRC" init
  git -C "$SRC" remote add origin https://github.com/rclone/rclone.git
  git -C "$SRC" fetch --depth 1 origin "$RCLONE_SHA"
  git -C "$SRC" checkout --detach FETCH_HEAD
fi
test "$(git -C "$SRC" rev-parse HEAD)" = "$RCLONE_SHA"

# Only the explicitly attached music stream uses this companion. Keep the
# upstream Open (including its pacer, range validation and auth) untouched.
# Regenerate even on cache hits, and require review if the pinned method drifts.
python3 - "$SRC" "$RCLONE_SHA" <<'PY'
import hashlib, pathlib, subprocess, sys
src, pin = pathlib.Path(sys.argv[1]), sys.argv[2]
name = 'backend/webdav/webdav.go'
pinned = subprocess.check_output(['git', 'show', pin + ':' + name], cwd=src)
if (src/name).read_bytes() != pinned:
    raise SystemExit('Unexpected local WebDAV source changes')
source = pinned.decode()
signature = 'func (o *Object) Open(ctx context.Context, options ...fs.OpenOption)'
if source.count(signature) != 1:
    raise SystemExit('Expected one WebDAV Object.Open')
start = source.index(signature)
method = source[start:source.index('\n}', start)+2]
if hashlib.sha256(method.encode()).hexdigest() != 'a36ab8ed0e55ca4f483c9559989ffc47fd636b197042f33e67e271c45ea83231':
    raise SystemExit('Review WebDAV Object.Open before updating the pin')
# A retry still runs normally but disqualifies the fill. Inspect only the
# validated final response; never retain headers or change what Open returns.
for before, after in [
    (signature, 'func (o *Object) WharfMusicOpen(ctx context.Context, observe func(*http.Response), options ...fs.OpenOption)'),
    ('var resp *http.Response', 'var resp *http.Response\n\tattempts := 0'),
    ('resp, err = o.fs.srv.Call(ctx, &opts)', 'attempts++\n\t\tresp, err = o.fs.srv.Call(ctx, &opts)'),
    ('return resp.Body, err', 'if attempts == 1 { observe(resp) }\n\treturn resp.Body, err'),
]:
    if method.count(before) != 1:
        raise SystemExit('Unexpected WebDAV companion anchor')
    method = method.replace(before, after)
out = src/'backend/webdav/wharf_music_open.go'
if subprocess.check_output(['git', 'ls-tree', pin, '--', out.relative_to(src).as_posix()], cwd=src):
    raise SystemExit('WebDAV companion collides with upstream source')
out.unlink(missing_ok=True)
out.write_text('''// Code generated from pinned rclone WebDAV Object.Open by Wharf. DO NOT EDIT.
package webdav

import (
    "context"
    "errors"
    "io"
    "net/http"

    "github.com/rclone/rclone/fs"
    "github.com/rclone/rclone/fs/fserrors"
    "github.com/rclone/rclone/lib/rest"
)

''' + method + '\n')
PY

# Reset build dependency control from the immutable pin on every invocation.
# Cached checkouts must not revive a previous module graph or local replacement.
git -C "$SRC" show "$RCLONE_SHA:go.mod" > "$SRC/go.mod"
git -C "$SRC" show "$RCLONE_SHA:go.sum" > "$SRC/go.sum"
python3 - "$ROOT" "$SRC" <<'PY'
import json, pathlib, subprocess, sys
root, src = map(pathlib.Path, sys.argv[1:])
control = json.loads(subprocess.check_output(['go','mod','edit','-json'], cwd=root/'Engine'))
for requirement in control.get('Require', []):
    subprocess.check_call(['go','mod','edit','-require='+requirement['Path']+'@'+requirement['Version']], cwd=src)
for replacement in control.get('Replace', []):
    old, new = replacement['Old'], replacement['New']
    if new.get('Version'):
        raise SystemExit('Wharf replacement must be local checked-in source')
    local = (root/'Engine'/new['Path']).resolve()
    if not local.is_dir() or root/'Engine/third_party' not in local.parents:
        raise SystemExit('Wharf replacement must live inside Engine/third_party')
    subprocess.check_call(['go','mod','edit','-replace='+old['Path']+'='+str(local)], cwd=src)
# Merge the checked-in checksums without allowing a conflicting entry in
# either source. Preserve rclone's pinned checksums as well as Wharf's pins.
sums = {}
for sums_file in (src/'go.sum', root/'Engine/go.sum'):
    for line in sums_file.read_text().splitlines():
        mod, ver, checksum = line.split()
        if sums.setdefault((mod, ver), checksum) != checksum:
            raise SystemExit(f'Conflicting module checksum: {mod} {ver}')
(src/'go.sum').write_text(''.join(f'{m} {v} {sums[m, v]}\n' for m, v in sorted(sums)))
PY

# Resolve only from the checked-in graph; do not mutate dependency controls
# or accept overrides from a workspace configuration.
export GOWORK=off
export GOFLAGS=-mod=readonly

rm -rf "$SRC/wharfbridge" "$SRC/wharfverify"
mkdir -p "$SRC/wharfbridge/engine" "$SRC/wharfverify"
cp Engine/core/*.go "$SRC/wharfbridge/engine/"
cp Engine/bridge/main.go "$SRC/wharfbridge/main.go"
cp Engine/verify/main.go "$SRC/wharfverify/main.go"

build_slice() {
  local slice="$1" sdk="$2" target="$3" output="${4:-$ROOT/Engine/out}" tags="${5:-}"
  local wrapper="$output/cc-$slice"
  mkdir -p "$output/$slice"
  printf '#!/bin/bash\nexec %q -isysroot %q -target %q "$@"\n' \
    "$(xcrun --sdk "$sdk" --find clang)" \
    "$(xcrun --sdk "$sdk" --show-sdk-path)" \
    "$target" > "$wrapper"
  chmod +x "$wrapper"
  (
    cd "$SRC"
    CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$wrapper" \
      go build -tags "$tags" -trimpath -ldflags='-s -w' -buildmode=c-archive \
      -o "$output/$slice/libwharf.a" ./wharfbridge
  )
  ls -lh "$output/$slice/libwharf.a"
}

build_https_fixture_slice() {
  [[ "${WHARF_OFFLINE_HTTPS_QA:-}" == 1 ]] || return 0
  # The tagged archive is never written into the normal cache or SDK slice paths.
  local output="$ROOT/Engine/qa-https-out" tag=wharf_offline_https_qa
  local stamp="$STAMP/$tag/GOOS=ios/iphonesimulator"
  if [[ -f "$output/STAMP" && "$(cat "$output/STAMP")" == "$stamp" && -f "$output/iphonesimulator/libwharf.a" ]]; then
    echo "wharf QA HTTPS Simulator engine cache hit (local only)"
    return 0
  fi
  rm -f "$output/STAMP"
  build_slice iphonesimulator iphonesimulator arm64-apple-ios26.0-simulator "$output" "$tag"
  printf '%s\n' "$stamp" > "$output/STAMP"
}

if [[ -f Engine/out/STAMP && "$(cat Engine/out/STAMP)" == "$STAMP" && -f Engine/out/iphoneos/libwharf.a && -f Engine/out/iphonesimulator/libwharf.a && -f Engine/out/verify && -f Engine/out/fork-verification.json ]]; then
  echo "wharf engine cache hit"
  build_https_fixture_slice
  exit 0
fi

build_slice iphoneos iphoneos arm64-apple-ios26.0
build_slice iphonesimulator iphonesimulator arm64-apple-ios26.0-simulator

(
  cd "$SRC"
  CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 \
    go build -trimpath -ldflags='-s -w' -o "$ROOT/Engine/out/verify" ./wharfverify
)
"$ROOT/Engine/out/verify" -ping

# Check the compiled package graph and final c-archives, not only source imports.
python3 - "$ROOT" "$SRC" <<'PY'
import hashlib, json, os, pathlib, subprocess, sys
root, src = map(pathlib.Path, sys.argv[1:]); fork = (root/'Engine/third_party/go-smb2').resolve()
result = {'slices': {}, 'excludedModule': 'github.com/cloudsoda/sddl'}
control = json.loads(subprocess.check_output(['go','mod','edit','-json'], cwd=root/'Engine'))
email_pins = {r['Path']: r['Version'] for r in control['Require'] if r['Path'] in {
    'github.com/emersion/go-imap/v2', 'github.com/emersion/go-message', 'github.com/emersion/go-sasl'}}
if len(email_pins) != 3: raise SystemExit('Expected all read-only IMAP module pins')
for slice_name in ('iphoneos', 'iphonesimulator'):
    env = dict(os.environ, GOOS='ios', GOARCH='arm64', CGO_ENABLED='1', CC=str(root/'Engine/out'/('cc-'+slice_name)))
    raw = subprocess.check_output(['go','list','-tags=','-deps','-json','./wharfbridge'], cwd=src, env=env).decode()
    (root/'Engine/out'/('fork-packages-'+slice_name+'.json')).write_text(raw)
    decoder=json.JSONDecoder(); pos=0; packages=[]
    while pos<len(raw):
        while pos<len(raw) and raw[pos].isspace(): pos+=1
        if pos==len(raw): break
        obj,pos=decoder.raw_decode(raw,pos); packages.append(obj)
    if any('github.com/cloudsoda/sddl' in p['ImportPath'] for p in packages): raise SystemExit('SDDL remains in compiled dependency graph')
    smb=[p for p in packages if p['ImportPath']=='github.com/cloudsoda/go-smb2']
    if len(smb)!=1 or pathlib.Path(smb[0]['Dir']).resolve()!=fork: raise SystemExit('SMB local replacement is not active')
    imap_packages = [p for p in packages if p['ImportPath'].startswith('github.com/emersion/go-imap/v2/')]
    if not any(p['ImportPath']=='github.com/emersion/go-imap/v2/imapclient' for p in imap_packages): raise SystemExit('IMAP client missing from compiled dependency graph')
    if any(p['ImportPath'].startswith('github.com/emersion/go-imap/v2/imapserver') for p in imap_packages): raise SystemExit('IMAP server or fixture code in compiled dependency graph')
    email_modules = {p.get('Module', {}).get('Path'): p['Module'] for p in packages if p.get('Module', {}).get('Path') in email_pins}
    if any(email_modules.get(m, {}).get('Version') != v or 'Replace' in email_modules[m] for m, v in email_pins.items()): raise SystemExit('IMAP module pin missing, superseded, or replaced')
    archive=root/'Engine/out'/slice_name/'libwharf.a'
    strings=subprocess.check_output(['strings',str(archive)])
    matches=[line.decode(errors='replace') for line in strings.splitlines() if b'cloudsoda/sddl' in line or b'sddl.' in line]
    if matches: raise SystemExit('SDDL symbols/code metadata retained in '+slice_name+': '+str(matches[:10]))
    result['slices'][slice_name]={'compiledPackages':len(packages),'localSMBDirectory':str(fork),'module':smb[0]['Module'],'sddlInDependencyGraph':False,'sddlArchiveStringMatches':matches,'emailModules':email_pins,'imapServerInDependencyGraph':False,'archiveSHA256':hashlib.sha256(archive.read_bytes()).hexdigest()}
(root/'Engine/out/fork-verification.json').write_text(json.dumps(result,indent=2)+'\n')
print('Verified local SMB fork, read-only IMAP module pins, and no SDDL packages or code/symbol metadata in either iOS archive')
PY

printf '%s\n' "$STAMP" > Engine/out/STAMP
if command -v airbuild-cache >/dev/null 2>&1; then
  airbuild-cache save --key wharf-go --path "$HOME/go/pkg/mod" --path "$HOME/Library/Caches/go-build" --path Engine/src || true
  airbuild-cache save --key wharf-lib --path Engine/out || true
fi

build_https_fixture_slice
