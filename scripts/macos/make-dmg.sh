#!/bin/bash
set -euo pipefail
app=${1:?Azel.app is required}
image=${2:?output DMG path is required}
stage=$(mktemp -d)
trap 'rm -r "$stage"' EXIT
ditto "$app" "$stage/Azel.app"
ln -s /Applications "$stage/Applications"
hdiutil create -ov -fs HFS+ -format UDZO -volname Azel -srcfolder "$stage" "$image"
hdiutil verify "$image"
