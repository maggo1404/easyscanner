#!/bin/bash
# Fetches OpenCV's iOS framework and builds the Rust engine against it:
#   ios/build/native/opencv2.framework, ios/build/native/libeasyscanner_ios.a
# For a device only (arm64). The simulator runs the app without the engine.
set -euo pipefail

OPENCV_VERSION=4.14.0   # the Android app's (android/app/build.gradle.kts)
OPENCV_SHA256=f4f428fa9270adf95b3ed4705eb18ba3028ed2c2777a4f1a002739b869986a6a
MIN_IOS=27.0

here="$(cd "$(dirname "$0")/.." && pwd)"
core="$here/../android/core"
out="$here/build/native"
mkdir -p "$out"

if [ ! -d "$out/opencv2.framework" ]; then
  zip="$out/opencv.zip"
  curl -fsSL --retry 6 --retry-all-errors --retry-delay 10 -o "$zip" \
    "https://github.com/opencv/opencv/releases/download/$OPENCV_VERSION/opencv-$OPENCV_VERSION-ios-framework.zip"
  echo "$OPENCV_SHA256  $zip" | shasum -a 256 -c -
  unzip -q "$zip" -d "$out"
  rm "$zip"
fi
# the binding generator looks for opencv2/core.hpp
mkdir -p "$out/include"
ln -sfn ../opencv2.framework/Headers "$out/include/opencv2"

sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
clangxx="$(xcrun --sdk iphoneos --find clang++)"
toolchain="$(dirname "$(dirname "$clangxx")")"
triple="arm64-apple-ios$MIN_IOS"

rustup target add aarch64-apple-ios
export IPHONEOS_DEPLOYMENT_TARGET=$MIN_IOS
export LIBCLANG_PATH="${LIBCLANG_PATH:-$toolchain/lib}"
export OPENCV_DISABLE_PROBES="pkg_config,cmake,vcpkg_cmake,vcpkg"
export OPENCV_INCLUDE_PATHS="$out/include"
export OPENCV_LINK_PATHS="$out"
export OPENCV_LINK_LIBS="opencv2.framework"
export OPENCV_CLANG_ARGS="--target=$triple -isysroot $sdk -resource-dir $("$clangxx" -print-resource-dir)"
export CXXFLAGS_aarch64_apple_ios="-isysroot $sdk --target=$triple"
( cd "$core" && cargo rustc --release --target aarch64-apple-ios -p easyscanner-ios --crate-type staticlib )
cp "$core/target/aarch64-apple-ios/release/libeasyscanner_ios.a" "$out/"
ls -la "$out"
