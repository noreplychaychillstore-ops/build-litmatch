#!/bin/sh
set -eu
cd "$(dirname "$0")"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
case "${1:-menu}" in
  menu) set -- Menu.m; output=LitmatchMenu.dylib ;;
  voice) set -- VoiceMenu.m VoiceRoutes.m VoicePCM.c; output=VoiceMenu.dylib ;;
  *) echo "Usage: sh build.sh [menu|voice]" >&2; exit 2 ;;
esac
xcrun --sdk iphoneos clang -arch arm64 -isysroot "$SDK" \
  -miphoneos-version-min=15.0 -fobjc-arc -dynamiclib \
  -framework UIKit -framework Foundation -framework CoreGraphics -framework QuartzCore -framework AVFoundation \
  -install_name "@rpath/$output" -o "$output" "$@"
xcrun --sdk iphoneos otool -hv "$output"
