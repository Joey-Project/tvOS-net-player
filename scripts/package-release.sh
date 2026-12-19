#!/usr/bin/env bash
set -euo pipefail

usage() { echo "usage: $0 app|server PAYLOAD OUTPUT_DIR ARCH [PLATFORM]" >&2; exit 2; }
[[ $# -ge 4 && $# -le 5 ]] || usage
kind="$1" payload="$2" output="$3" arch="$4" platform="${5:-}"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
[[ -e "$payload" ]] || { echo "missing payload: $payload" >&2; exit 1; }

case "$kind:$arch:$platform" in
  app:arm64:macos|app:x86_64:macos|app:arm64:tvos-device|app:arm64:tvos-simulator) ;;
  server:arm64:macos|server:x86_64:macos|server:arm64:linux|server:x86_64:linux) ;;
  *) echo "unsupported release target: $kind/$arch/$platform" >&2; exit 2 ;;
esac

if [[ "$kind" == app ]]; then
  [[ -d "$payload" && "$payload" == *.app ]] || { echo "app payload must be an .app bundle" >&2; exit 1; }
  if ! provisioning_path="$(find "$payload" \( -name embedded.mobileprovision -o -name embedded.provisionprofile \) -print -quit 2>/dev/null)"; then
    echo "unable to inspect app for embedded provisioning profiles" >&2; exit 1
  fi
  if [[ -n "$provisioning_path" ]]; then
    echo "preview app contains an embedded provisioning profile" >&2; exit 1
  fi
  if [[ -f "$payload/Contents/Info.plist" ]]; then
    info="$payload/Contents/Info.plist"
    executable_dir="$payload/Contents/MacOS"
  else
    info="$payload/Info.plist"
    executable_dir="$payload"
  fi
  [[ -f "$info" ]] || { echo "missing app Info.plist" >&2; exit 1; }
  executable=$(${PLISTBUDDY:-/usr/libexec/PlistBuddy} -c 'Print :CFBundleExecutable' "$info")
  binary="$executable_dir/$executable"
  [[ -s "$binary" ]] || { echo "missing app executable" >&2; exit 1; }
  archs="$("${LIPO:-lipo}" -archs "$binary")"
  [[ " $archs " == *" $arch "* ]] || { echo "app executable lacks $arch (found: $archs)" >&2; exit 1; }
  supported="$("${PLISTBUDDY:-/usr/libexec/PlistBuddy}" -c 'Print :CFBundleSupportedPlatforms:0' "$info")"
  case "$platform:$supported" in
    macos:MacOSX|tvos-device:AppleTVOS|tvos-simulator:AppleTVSimulator) ;;
    *) echo "app platform does not match $platform (found: $supported)" >&2; exit 1 ;;
  esac
  case "$platform" in
    macos) name="MacOSNetPlayer-macos-$arch-unsigned.zip" ;;
    tvos-device) name="TVOSNetPlayer-tvos-device-arm64-unsigned.zip" ;;
    tvos-simulator) name="TVOSNetPlayer-tvos-simulator-arm64-unsigned.zip" ;;
  esac
  (cd "$(dirname "$payload")" && "${DITTO:-ditto}" -c -k --norsrc --keepParent "$(basename "$payload")" "$output/$name")
else
  [[ -f "$payload" && -x "$payload" ]] || { echo "server payload must be an executable file" >&2; exit 1; }
  case "$platform:$arch" in
    macos:arm64) name="tvos-net-player-cache-server-macos-arm64.tar.gz"; expected='arm64' ;;
    macos:x86_64) name="tvos-net-player-cache-server-macos-x86_64.tar.gz"; expected='x86_64' ;;
    linux:arm64) name="tvos-net-player-cache-server-linux-arm64.tar.gz"; expected='aarch64' ;;
    linux:x86_64) name="tvos-net-player-cache-server-linux-x86_64.tar.gz"; expected='x86-64' ;;
  esac
  description="$(file -b "$payload")"
  [[ "$description" == *"$expected"* ]] || { echo "server architecture mismatch: $description" >&2; exit 1; }
  case "$platform:$description" in
    macos:*Mach-O*) ;;
    linux:*ELF*) ;;
    *) echo "server binary format does not match $platform: $description" >&2; exit 1 ;;
  esac
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  staging="$(mktemp -d)"
  trap 'rm -rf "$staging"' EXIT
  install -m 755 "$payload" "$staging/tvos-net-player-cache-server"
  install -m 644 "$root/LICENSE" "$staging/LICENSE"
  if [[ -f "$root/docs/RELEASING.md" ]]; then guide="$root/docs/RELEASING.md"; else guide="$root/README.md"; fi
  install -m 644 "$guide" "$staging/README.md"
  tar -czf "$output/$name" -C "$staging" tvos-net-player-cache-server LICENSE README.md
fi
[[ -s "$output/$name" ]] || { echo "archive is empty" >&2; exit 1; }
echo "$name"
