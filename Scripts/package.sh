#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration=${1:-release}
case "$configuration" in
    release) name="SuperGem Desktop" ;;
    debug) name="SuperGem Desktop Debug" ;;
    *) echo "Use debug or release" >&2; exit 2 ;;
esac
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
./Scripts/bootstrap.sh
# Swift Build can link the executable with the deployment target as its SDK,
# putting AppKit in compatibility mode. Pass the real SDK to the linker.
minimum=$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)
sdk=$(xcrun --sdk macosx --show-sdk-version)
swift build -c "$configuration" -j "${JOBS:-5}" --sdk "$SDKROOT" \
    -Xlinker -platform_version -Xlinker macos -Xlinker "$minimum" -Xlinker "$sdk"
bin=$(swift build -c "$configuration" --show-bin-path)
app=".build/$name.app"
stage=$(mktemp -d .build/bundle.XXXXXX)
trap 'rm -rf "$stage"' EXIT
contents="$stage/$name.app/Contents"
mkdir -p "$contents"/{MacOS,Resources,Frameworks}
cp Resources/Info.plist "$contents"
if [[ $configuration == debug ]]; then
    plutil -replace CFBundleIdentifier -string com.khodyrev.supergemdesktop.debug "$contents/Info.plist"
    plutil -replace CFBundleName -string "$name" "$contents/Info.plist"
    plutil -replace CFBundleDisplayName -string "$name" "$contents/Info.plist"
fi
exe="$contents/MacOS/SuperGemDesktop"
cp "$bin/SuperGemDesktop" "$exe"
if codesign --display "$exe" 2>/dev/null; then codesign --remove-signature "$exe"; fi
# The package product comes with build-directory search paths, unnecessary in the standalone app.
while IFS= read -r path; do
    case "$path" in
        */PackageFrameworks|*/Xcode*.app/*|@loader_path) install_name_tool -delete_rpath "$path" "$exe" ;;
    esac
done < <(otool -l "$exe" | awk '/cmd LC_RPATH/{get=1; next} get && $1=="path" {sub(/^ +path /, ""); sub(/ \(offset .*$/, ""); print; get=0}')
framework="$contents/Frameworks/llama.framework"
ditto Vendor/llama.xcframework/macos-arm64_x86_64/llama.framework "$framework"
lipo "$framework/llama" -thin "$(uname -m)" -output "$stage/llama"
mv "$stage/llama" "$framework/Versions/A/llama"
assets=Vendor/SuperGem/Assets.xcassets
cp "$assets/Prism.imageset/Prism.png" "$contents/Resources/"
ditto Vendor/SuperGem/Skills/Bundled "$contents/Resources/Bundled"
# Desktop QR import uses a file picker instead of the phone camera.
sed -i '' -e 's/фото или камера/фото/' -e 's/с фото или камеры/с фото/' \
    "$contents/Resources/Bundled/qr/manifest.json" "$contents/Resources/Bundled/qr/skill.md"
sed -i '' 's/на одном телефоне/на одном Mac/g' "$contents/Resources/Bundled/quiz/"{manifest.json,skill.md,card.html}
ditto Vendor/SuperGem/Licenses "$contents/Resources/Licenses"
cp LICENSE "$contents/Resources/Licenses/SuperGem.txt"
if [[ -d "$bin/ZIPFoundation_ZIPFoundation.bundle" ]]; then
    ditto "$bin/ZIPFoundation_ZIPFoundation.bundle" "$contents/Resources/ZIPFoundation_ZIPFoundation.bundle"
fi
icons="$stage/AppIcon.iconset"
mkdir -p "$icons"
for n in 16 32 128 256 512; do
    sips -z "$n" "$n" "$assets/AppIcon.appiconset/Icon.png" --out "$icons/icon_${n}x${n}.png" >/dev/null
    sips -z "$((n*2))" "$((n*2))" "$assets/AppIcon.appiconset/Icon.png" --out "$icons/icon_${n}x${n}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$contents/Resources/AppIcon.icns"
codesign --force --sign "${SIGN_IDENTITY:--}" --timestamp=none "$framework"
codesign --force --sign "${SIGN_IDENTITY:--}" --timestamp=none "$stage/$name.app"
codesign --verify --deep --strict "$stage/$name.app"
rm -rf "$app"
mv "$stage/$name.app" "$app"
echo "$app"
