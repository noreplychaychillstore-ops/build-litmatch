#!/bin/sh
set -eu
cd "$(dirname "$0")"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
assets="${2:-}"
case "${1:-menu}" in
  menu) set -- Menu.m; output=LitmatchMenu.dylib ;;
  voice)
    # Vendored Signalsmith Stretch 1.4.0 and Signalsmith Linear 0.6.4 (MIT).
    set -- VoiceMenu.m VoiceRoutes.m VoicePCM.c VoicePreview.cpp SeedVoiceClient.m \
      -O2 -Ithird_party -Ithird_party/signalsmith-stretch -lc++ -framework Security
    if [ -n "$assets" ]; then
      test -s "$assets"
      set -- "$@" VoiceNeural.mm -DLM_OPENVOICE_ASSETS=1 -framework CoreML \
        -Xlinker -sectcreate -Xlinker __DATA -Xlinker __lm_openvoice -Xlinker "$assets"
    fi
    output=VoiceMenu.dylib ;;
  *) echo "Usage: sh build.sh [menu|voice]" >&2; exit 2 ;;
esac
xcrun --sdk iphoneos clang -arch arm64 -isysroot "$SDK" \
  -miphoneos-version-min=15.0 -fobjc-arc -dynamiclib \
  -framework UIKit -framework Foundation -framework CoreGraphics -framework QuartzCore -framework AVFoundation \
  -install_name "@rpath/$output" -o "$output" "$@"
xcrun --sdk iphoneos otool -hv "$output"
