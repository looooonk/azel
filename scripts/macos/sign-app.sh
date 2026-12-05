#!/bin/bash
# Sign nested code first so the outer bundle seals its final designated requirements.
set -euo pipefail
app=${1:?Azel.app is required}
identity=${2:?signing identity or - is required}
here=$(cd "$(dirname "$0")" && pwd)
sign=(codesign --force --options runtime --sign "$identity")
if [[ "$identity" != - ]]; then
    sign+=(--timestamp)
fi
for name in codex azel-desktop-server codex-exec-server rg; do
    "${sign[@]}" --identifier "io.github.looooonk.azel.$name" "$app/Contents/Helpers/$name"
done
"${sign[@]}" --identifier io.github.looooonk.azel.codex-code-mode-host \
    --entitlements "$here/../../apps/macos/Distribution/CodeMode.entitlements" \
    "$app/Contents/Helpers/codex-code-mode-host"
"${sign[@]}" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
