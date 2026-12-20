#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="SuperGem Desktop.app"
id="com.khodyrev.supergemdesktop"
dest="$HOME/Applications"
source_app=".build/$app"
codesign --verify --deep --strict "$source_app"
if [[ $(plutil -extract CFBundleIdentifier raw "$source_app/Contents/Info.plist") != "$id" ]]; then
    echo "Expected a release build." >&2
    exit 1
fi
if [[ -L "$dest/$app" ]] || { [[ -e "$dest/$app" ]] && [[ $(plutil -extract CFBundleIdentifier raw "$dest/$app/Contents/Info.plist") != "$id" ]]; }; then
    echo "Another application already uses $dest/$app." >&2
    exit 1
fi
if lsappinfo find bundleID="$id" | grep -q 'ASN:'; then
    echo "Quit SuperGem Desktop before installing the update." >&2
    exit 1
fi
mkdir -p "$dest"
stage=$(mktemp -d "$dest/.supergem.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
ditto "$source_app" "$stage/$app"
codesign --verify --deep --strict "$stage/$app"
if [[ -e "$dest/$app" ]]; then
    mv "$dest/$app" "$stage/Previous.app"
fi
if ! mv "$stage/$app" "$dest/$app"; then
    if [[ -d "$stage/Previous.app" ]]; then mv "$stage/Previous.app" "$dest/$app" || trap - EXIT; fi
    exit 1
fi
echo "$dest/$app"
