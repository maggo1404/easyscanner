#!/bin/bash
# Builds the unsigned IPA that SideInstaller (or SideStore) signs on the phone:
# the native libraries when they are missing, a Release build for iphoneos with
# signing off, a few checks on the app and the app zipped into Payload/.
#
#   ios/scripts/build-ipa.sh
#
# Needs a Mac with Xcode 27 and Rust. Config, by environment:
#   VERSION       CFBundleShortVersionString (default: the project's)
#   BUILD_NUMBER  CFBundleVersion (default: the project's)
#   OUTPUT        the IPA (default: ios/build/EasyScanner.ipa)
#   DERIVED_DATA  Xcode's build folder (default: ios/build/DerivedData)
set -euo pipefail

ios="$(cd "$(dirname "$0")/.." && pwd)"
output="${OUTPUT:-$ios/build/EasyScanner.ipa}"
derived="${DERIVED_DATA:-$ios/build/DerivedData}"
version="${VERSION:-}"
build_number="${BUILD_NUMBER:-}"
bundle_id=io.github.maggo1404.easyscanner
min_ios=27.0

die() { echo "error: $*" >&2; exit 1; }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$2"; }

case "$output" in /*) ;; *) output="$PWD/$output" ;; esac
case "$derived" in /*) ;; *) derived="$PWD/$derived" ;; esac
number='^[0-9]+(\.[0-9]+){0,2}$'
[ -z "$version" ] || [[ "$version" =~ $number ]] || die "VERSION must be up to three numbers (got: $version)"
[ -z "$build_number" ] || [[ "$build_number" =~ $number ]] || die "BUILD_NUMBER must be up to three numbers (got: $build_number)"

if [ ! -f "$ios/build/native/libeasyscanner_ios.a" ] || [ ! -d "$ios/build/native/opencv2.framework" ]; then
  "$ios/scripts/build-native.sh"
fi

overrides=()
[ -z "$version" ] || overrides+=("MARKETING_VERSION=$version")
[ -z "$build_number" ] || overrides+=("CURRENT_PROJECT_VERSION=$build_number")

# a stale product must not pass for this build
rm -rf "$derived/Build/Products/Release-iphoneos"
xcodebuild build \
  -project "$ios/EasyScanner.xcodeproj" -scheme EasyScanner -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$derived" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  ${overrides[@]+"${overrides[@]}"}

app="$derived/Build/Products/Release-iphoneos/EasyScanner.app"
[ -d "$app" ] || die "no EasyScanner.app in $derived/Build/Products/Release-iphoneos"
info="$app/Info.plist"
binary="$app/$(plist CFBundleExecutable "$info")"

[ "$(plist CFBundleIdentifier "$info")" = "$bundle_id" ] || die "the bundle id is not $bundle_id"
[ "$(plist MinimumOSVersion "$info")" = "$min_ios" ] || die "MinimumOSVersion is $(plist MinimumOSVersion "$info"), not $min_ios"
[ -z "$version" ] || [ "$(plist CFBundleShortVersionString "$info")" = "$version" ] || die "the app's version is not $version"
archs="$(lipo -archs "$binary")"
[ "$archs" = arm64 ] || die "the binary is $archs, not arm64"

# every library the binary asks for is the system's or inside the app
while read -r lib; do
  case "$lib" in
    /usr/lib/* | /System/Library/*) ;;
    @rpath/libswift*) ;; # the Swift runtime, part of iOS
    @rpath/* | @executable_path/Frameworks/*)
      name="${lib#@rpath/}"
      name="${name#@executable_path/Frameworks/}"
      [ -f "$app/Frameworks/$name" ] || die "missing from the app: $lib"
      ;;
    *) die "a library that no phone has: $lib" ;;
  esac
done < <(otool -L "$binary" | tail -n +2 | awk '{ print $1 }')

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/Payload" "$(dirname "$output")"
ditto "$app" "$stage/Payload/EasyScanner.app"
find "$stage" -name .DS_Store -delete
rm -f "$output" # zip would add to an old archive
(cd "$stage" && zip -qryX "$output" Payload)

echo "IPA: $output"
echo "version: $(plist CFBundleShortVersionString "$info") ($(plist CFBundleVersion "$info")), unsigned"
echo "size: $(stat -f %z "$output")"
echo "sha256: $(shasum -a 256 "$output" | cut -d' ' -f1)"
