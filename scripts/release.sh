#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

case ${1:-package} in
    package) signing=(--sign - --timestamp=none) ;;
    release)
        : "${DEVELOPER_ID_APPLICATION:?Set the full Developer ID Application certificate name}"
        : "${NOTARY_PROFILE:?Set the notarytool keychain profile name}"
        if [[ $DEVELOPER_ID_APPLICATION != 'Developer ID Application: '?* ]]; then
            echo 'Expected a Developer ID Application: Name (TEAMID) identity.' >&2
            exit 1
        fi
        signing=(--sign "$DEVELOPER_ID_APPLICATION" --options runtime --timestamp)
        ;;
    *) echo 'Usage: scripts/release.sh [package|release]' >&2; exit 2 ;;
esac

export MACOSX_DEPLOYMENT_TARGET=13.0
build=(cargo build --locked --offline --release --target-dir target)
if [[ ${UNIVERSAL:-0} == 1 ]]; then
    "${build[@]}" --target aarch64-apple-darwin --target x86_64-apple-darwin
else
    "${build[@]}"
fi
mkdir -p dist
stage=$(mktemp -d dist/.relaytab.XXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/RelayTab.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources" "$stage/RelayTab.iconset"
if [[ ${UNIVERSAL:-0} == 1 ]]; then
    xcrun lipo -create target/{aarch64,x86_64}-apple-darwin/release/relaytab -output "$contents/MacOS/RelayTab"
    xcrun lipo "$contents/MacOS/RelayTab" -verify_arch arm64 x86_64
else
    install -m 755 target/release/relaytab "$contents/MacOS/RelayTab"
fi
install -m 644 resources/Info.plist "$contents/Info.plist"
install -m 644 COPYING NOTICE "$contents/Resources/"
for language in resources/*.lproj; do
    cp -R "$language" "$contents/Resources/"
done
# Keep the exact source with each binary, including local installations.
source_dir="$stage/source/RelayTab"
mkdir -p "$source_dir"
cp -R COPYING NOTICE Cargo.toml Cargo.lock Makefile build.rs src native resources scripts tools vendor "$source_dir/"
ditto -c -k --norsrc --keepParent "$source_dir" "$contents/Resources/RelayTab-source.zip"
plutil -lint "$contents/Info.plist"
xcrun swift resources/icon.swift "$stage/RelayTab.iconset"
iconutil -c icns -o "$contents/Resources/RelayTab.icns" "$stage/RelayTab.iconset"

codesign --force "${signing[@]}" "$app"
codesign --verify --strict --verbose=2 "$app"
if [[ ${1:-package} == release ]]; then
    ditto -c -k --keepParent "$app" "$stage/submission.zip"
    xcrun notarytool submit "$stage/submission.zip" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    codesign --verify --strict --verbose=2 "$app"
    spctl --assess --type execute --verbose=2 "$app"
fi

ditto -c -k --norsrc --keepParent "$app" "$stage/RelayTab.zip"
(cd "$stage" && shasum -a 256 RelayTab.zip > RelayTab.zip.sha256)

# Replace only our generated bundle, after all checks pass.
if [[ -e dist/RelayTab.app ]]; then
    id=$(plutil -extract CFBundleIdentifier raw dist/RelayTab.app/Contents/Info.plist)
    [[ $id == dev.relaytab.switcher ]] || { echo 'Refusing to replace another app.' >&2; exit 1; }
    mv dist/RelayTab.app "$stage/previous.app"
fi
mv "$app" "$stage/RelayTab.zip" "$stage/RelayTab.zip.sha256" dist/
echo "${1:-package}: dist/RelayTab.app, dist/RelayTab.zip, dist/RelayTab.zip.sha256"
