#!/usr/bin/env bash
# Serves the sqlite3 prebuilt library from a loopback mirror.
#
# The sqlite3 build hook downloads the library from the GitHub release of
# `simolus3/sqlite3.dart` and refuses it unless it matches the SHA-256 pinned
# in the package. A single response from that release CDN occasionally comes
# back as something other than the asset (the hook reports it as a hash
# mismatch), which fails unrelated CI work. Fetch the pinned asset here with
# retries, verify it against the same pinned hash, and point the hook at the
# local copy through the documented `url_pattern` user define. The hook still
# hashes what it reads, so integrity is checked twice.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
cache=${PUB_CACHE:-$HOME/.pub-cache}
version=$(cd "$root" && yq -r '.packages.sqlite3.version' pubspec.lock)
pkg="$cache/hosted/pub.dev/sqlite3-$version"
[ -d "$pkg" ] || { echo "sqlite3 $version is not in $cache" >&2; exit 1; }

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) asset=libsqlite3.x64.linux.so ;;
  Linux-aarch64 | Linux-arm64) asset=libsqlite3.arm64.linux.so ;;
  Darwin-arm64) asset=libsqlite3.arm64.macos.dylib ;;
  Darwin-x86_64) asset=libsqlite3.x64.macos.dylib ;;
  *)
    echo "no sqlite3 mirror for $(uname -s)-$(uname -m)" >&2
    exit 1
    ;;
esac

expected=$(grep -F "'$asset':" "$pkg/lib/src/hook/asset_hashes.dart" |
  sed -E "s/.*'([0-9a-f]{64})'.*/\1/")
[ -n "$expected" ] || { echo "no pinned hash for $asset" >&2; exit 1; }

dir=$(mktemp -d)
url="https://github.com/simolus3/sqlite3.dart/releases/download/sqlite3-$version/$asset"

for attempt in 1 2 3 4 5; do
  if curl -fsSL --retry 3 --retry-all-errors --retry-delay 2 --max-time 180 \
    -o "$dir/$asset" "$url" &&
    [ "$(sha256sum "$dir/$asset" | cut -d' ' -f1)" = "$expected" ]; then
    break
  fi
  if [ "$attempt" = 5 ]; then
    echo "could not fetch $asset with the pinned hash $expected" >&2
    exit 1
  fi
  echo "attempt $attempt did not match the pinned hash, retrying" >&2
  sleep 3
done

port=$(python3 -c 'import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()')
nohup python3 -m http.server "$port" --bind 127.0.0.1 --directory "$dir" \
  >/dev/null 2>&1 &

for _ in $(seq 1 50); do
  curl -fsS -o /dev/null "http://127.0.0.1:$port/$asset" && break
  sleep 0.2
done
curl -fsS -o /dev/null "http://127.0.0.1:$port/$asset" || {
  echo "the sqlite3 mirror on port $port did not answer" >&2
  exit 1
}

# `$FILENAME` is literal: the hook substitutes it per asset.
yq -i ".hooks.user_defines.sqlite3.url_pattern = \"http://127.0.0.1:$port/\$FILENAME\"" \
  "$root/pubspec.yaml"
echo "no_proxy=127.0.0.1,localhost" >>"${GITHUB_ENV:-/dev/null}"
echo "sqlite3 $asset is served from 127.0.0.1:$port"
