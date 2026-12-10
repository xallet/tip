#!/usr/bin/env bash
# Build signed macOS binaries, then seal them and write the Ext registry index.
set -euo pipefail

die() { echo "window_darwin release: $*" >&2; exit 1; }
[[ "$(uname -s)" == Darwin ]] || die "macOS is required"
[[ $# -ge 1 ]] || die "usage: scripts/release.sh <new-output-directory> [arm64|amd64 ...]"
[[ -n "${EXT_SIGN_IDENTITY:-}" ]] || die "set EXT_SIGN_IDENTITY to a Developer ID Application identity (use - for local testing)"
timestamp=(--timestamp)
verify_signature=(--verify --strict)
if [[ "$EXT_SIGN_IDENTITY" == - ]]; then
  timestamp=(--timestamp=none)
else
  # Apple TN3127 identifies the Developer ID issuer and Developer ID Application leaf.
  developer_id_requirement='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
  verify_signature+=(-R "=$developer_id_requirement")
fi
if [[ -n "${EXT_DARWIN_SDK:-}" ]]; then
  [[ "$EXT_SIGN_IDENTITY" == - ]] || die "a local SDK override is only supported for ad-hoc test builds"
  [[ "$EXT_DARWIN_SDK" == /* && -f "$EXT_DARWIN_SDK/Package.swift" ]] || die "EXT_DARWIN_SDK must be an absolute Swift package path"
fi

root=$(cd "$(dirname "$0")/.." && pwd)
ext=${EXT:-ext}
output=$1
shift
[[ ! -e "$output" ]] || die "$output already exists"
mkdir -p "$(dirname "$output")"
output="$(cd "$(dirname "$output")" && pwd)/$(basename "$output")"
if [[ $# -eq 0 ]]; then
  case "$(uname -m)" in
    arm64) set -- arm64 ;;
    x86_64) set -- amd64 ;;
    *) die "unsupported host architecture" ;;
  esac
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/ext-window-release.XXXXXX")
assets=$(mktemp -d "$(dirname "$output")/.ext-window-assets.XXXXXX")
trap 'rm -rf "$work" "$assets"' EXIT
mkdir -p "$work/source"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$work/clang-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$work/swift-cache}"
cp -R "$root/Package.swift" "$root/Sources" "$root/Tests" "$work/source/"
if [[ -f "$root/Package.resolved" ]]; then
  cp "$root/Package.resolved" "$work/source/"
fi

archives=()
for arch in "$@"; do
  case "$arch" in
    arm64) swift_arch=arm64 ;;
    amd64) swift_arch=x86_64 ;;
    *) die "unsupported architecture $arch" ;;
  esac
  [[ ! -e "$work/package-$arch" ]] || die "architecture $arch was specified twice"
  build=(xcrun swift build --package-path "$work/source" --scratch-path "$work/build-$arch" -c release --arch "$swift_arch")
  "${build[@]}" --product ExtWindowDarwin >&2
  bin=$("${build[@]}" --show-bin-path)/ExtWindowDarwin
  signed="$work/ExtWindowDarwin-$arch"
  install -m 755 "$bin" "$signed"
  codesign --force --options runtime --identifier app.xallet.window-darwin \
    --sign "$EXT_SIGN_IDENTITY" "${timestamp[@]}" "$signed"
  codesign "${verify_signature[@]}" "$signed" || die "the $arch binary signature does not satisfy the build's signing requirement"
  "$signed" descriptor > "$work/descriptor-$arch.json"
  version=$(/usr/bin/python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["identity"]["version"])' "$work/descriptor-$arch.json")
  archive="$assets/window_darwin-$version-darwin-$arch.zip"
  "$ext" package pack --descriptor "$work/descriptor-$arch.json" --protocol ext.system.surface.session/v1 \
    --binary "$signed" --output "$work/package-$arch" --os darwin --arch "$arch"
  cp "$root/THIRD_PARTY_NOTICES.txt" "$work/package-$arch/"
  /usr/bin/python3 - "$work/package-$arch/ext.json" <<'PYMANIFEST'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
manifest = json.loads(path.read_text())
manifest["entrypoints"][0]["protocols"].append("ext.io.pc/v1")
manifest["artifacts"].append({"name": "notices", "path": "THIRD_PARTY_NOTICES.txt", "sha256": ""})
path.write_text(json.dumps(manifest, indent=2) + "\n")
PYMANIFEST
  "$ext" package pack "$work/package-$arch" --output "$archive" --os darwin --arch "$arch"
  archives+=("$archive")
done
"$ext" package index "$assets/index.json" "${archives[@]}"
mv "$assets" "$output"
ls -1 "$output"
