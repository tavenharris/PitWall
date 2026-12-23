#!/bin/bash
# Restore the exact bundled Shaka Player release from its verified npm archive.
set -euo pipefail
app=$(cd "$(dirname "$0")/../Sources/App/Resources" && pwd)
tmp=$(mktemp -d)
trap 'rm -f "$tmp/shaka.tgz" "$tmp/package/dist/shaka-player.compiled.js" "$tmp/package/LICENSE"
      rmdir "$tmp/package/dist" "$tmp/package" "$tmp" 2>/dev/null || true' EXIT
cd "$tmp"
curl -fsSL --max-time 60 https://registry.npmjs.org/shaka-player/-/shaka-player-5.3.10.tgz -o shaka.tgz
expected='oNXWKUgX8kLJXKwR/0fCQaFG0f7PEfMkyaDAZDW4cKVgdzKjMHZml9t/jHoYnHC1Wwwf3U67OomIjwLuh6Hhew=='
test "$(openssl dgst -sha512 -binary shaka.tgz | openssl base64 -A)" = "$expected"
tar -xzf shaka.tgz package/dist/shaka-player.compiled.js package/LICENSE
cp package/dist/shaka-player.compiled.js "$app/"
cp package/LICENSE "$app/Shaka-LICENSE.txt"
