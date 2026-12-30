#!/bin/sh
# Builds TinyRadi.app for armv7 / iOS 6 with a current Xcode.
# Its SDK has headers but no armv7 libraries, so link against generated stubs and
# leave the symbols to be looked up at launch (flat namespace).
set -eu
cd "$(dirname "$0")"
rm -rf build
mkdir -p build/stubs build/TinyRadi.app
SDK=$(xcrun --sdk iphoneos --show-sdk-path)

# UIKit reads the linked versions to choose between old and new behavior: with a version
# below iOS 6 it ignores supportedInterfaceOrientations. These are the ones of iOS 6.1.
stub() { # name, install name, version, symbols
    cat > "build/stubs/$1.tbd" <<EOF
--- !tapi-tbd
tbd-version: 4
targets: [ armv7-ios ]
install-name: '$2'
current-version: $3
exports:
  - targets: [ armv7-ios ]
    symbols: [ $4 ]
...
EOF
}
stub libSystem /usr/lib/libSystem.B.dylib 173.8 dyld_stub_binder
stub libobjc /usr/lib/libobjc.A.dylib 228 _objc_msgSend
LIBS="build/stubs/libSystem.tbd build/stubs/libobjc.tbd"
for lib in CoreFoundation:793 Foundation:993 CoreGraphics:600 UIKit:2380.17 AVFoundation:2 \
    MediaPlayer:1 Security:1; do
    f=${lib%:*}
    stub "$f" "/System/Library/Frameworks/$f.framework/$f" "${lib#*:}" "_stub_$f"
    LIBS="$LIBS build/stubs/$f.tbd"
done

# -marm: current ld drops the Thumb bit from pointers in armv7 data (methods, blocks,
# main), so Thumb code would be entered in ARM mode and crash.
# -Wunguarded-availability catches every API newer than iOS 6
for f in main API StreamProxy; do
    xcrun clang -arch armv7 -marm -miphoneos-version-min=6.0 -isysroot "$SDK" -fobjc-arc -Os \
        -Wall -Werror=unguarded-availability -Wno-deprecated-declarations \
        -c "$f.m" -o "build/$f.o"
done
xcrun ld -arch armv7 -platform_version ios 6.0 6.0 -flat_namespace -undefined suppress \
    -o build/TinyRadi.app/TinyRadi build/main.o build/API.o build/StreamProxy.o $LIBS \
    "$(xcrun clang -print-resource-dir)/lib/darwin/libclang_rt.ios.a"

cp Info.plist build/TinyRadi.app/
plutil -convert binary1 build/TinyRadi.app/Info.plist
cp Icon*.png certs/*.der build/TinyRadi.app/
printf 'APPL????' > build/TinyRadi.app/PkgInfo
# iOS 6 only understands SHA-1; codesign insists on adding SHA-256 next to it
codesign -f -s - --digest-algorithm=sha1,sha256 build/TinyRadi.app

mkdir -p build/Payload
cp -R build/TinyRadi.app build/Payload/
(cd build && zip -qr TinyRadi.ipa Payload)
rm -rf build/Payload
echo "built build/TinyRadi.app and build/TinyRadi.ipa"
