#!/bin/bash
# Build the Wharf rclone c-archive for the iOS simulator and device.
# Only the local, sftp, and smb backends are imported.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
RCLONE_SHA="c0cef5e872f937727c89bfab71d6be11480f4d40"
mkdir -p Engine/out Engine/src

if command -v airbuild-cache >/dev/null 2>&1; then
  airbuild-cache restore --key wharf-go --path "$HOME/go/pkg/mod" --path "$HOME/Library/Caches/go-build" --path Engine/src || true
  airbuild-cache restore --key wharf-lib --path Engine/out || true
fi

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
    if p.suffix != ".go":
        continue
    h.update(p.relative_to(root).as_posix().encode())
    h.update(b"\0")
    h.update(p.read_bytes())
print(h.hexdigest())
PY
)"

if [[ -f Engine/out/STAMP && "$(cat Engine/out/STAMP)" == "$STAMP" && -f Engine/out/iphoneos/libwharf.a && -f Engine/out/iphonesimulator/libwharf.a && -f Engine/out/verify ]]; then
  echo "wharf engine cache hit"
  exit 0
fi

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

rm -rf "$SRC/wharfbridge" "$SRC/wharfverify"
mkdir -p "$SRC/wharfbridge/engine" "$SRC/wharfverify"
cp Engine/core/engine.go "$SRC/wharfbridge/engine/engine.go"
cp Engine/bridge/main.go "$SRC/wharfbridge/main.go"
cp Engine/verify/main.go "$SRC/wharfverify/main.go"

build_slice() {
  local slice="$1" sdk="$2" target="$3"
  local wrapper="$ROOT/Engine/out/cc-$slice"
  mkdir -p "$ROOT/Engine/out/$slice"
  printf '#!/bin/bash\nexec %q -isysroot %q -target %q "$@"\n' \
    "$(xcrun --sdk "$sdk" --find clang)" \
    "$(xcrun --sdk "$sdk" --show-sdk-path)" \
    "$target" > "$wrapper"
  chmod +x "$wrapper"
  (
    cd "$SRC"
    CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$wrapper" \
      go build -trimpath -ldflags='-s -w' -buildmode=c-archive \
      -o "$ROOT/Engine/out/$slice/libwharf.a" ./wharfbridge
  )
  ls -lh "$ROOT/Engine/out/$slice/libwharf.a"
}

build_slice iphoneos iphoneos arm64-apple-ios26.0
build_slice iphonesimulator iphonesimulator arm64-apple-ios26.0-simulator

(
  cd "$SRC"
  CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 \
    go build -trimpath -ldflags='-s -w' -o "$ROOT/Engine/out/verify" ./wharfverify
)
"$ROOT/Engine/out/verify" -ping

printf '%s\n' "$STAMP" > Engine/out/STAMP
if command -v airbuild-cache >/dev/null 2>&1; then
  airbuild-cache save --key wharf-go --path "$HOME/go/pkg/mod" --path "$HOME/Library/Caches/go-build" --path Engine/src || true
  airbuild-cache save --key wharf-lib --path Engine/out || true
fi
