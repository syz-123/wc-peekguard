#!/bin/zsh
# Builds WC PeekGuard as a universal (arm64 + x86_64) macOS app.
#
#   ./build.sh                # 1.0.0 (build 10)
#   ./build.sh 1.2.0 12       # custom version / build number
#
# Output: dist/WC PeekGuard.app  and  dist/WCPeekGuard-<version>.zip
set -eu
cd "${0:A:h}"

VERSION="${1:-1.0.0}"
BUILD="${2:-10}"
MIN_MACOS="14.0"
DIST="dist"
CACHE="/tmp/wc-peekguard-module-cache"
# Build outside the synced/Documents tree: Finder and iCloud re-apply
# com.apple.FinderInfo to bundle directories here, which makes codesign
# refuse the bundle as "resource fork, Finder information, or similar detritus".
STAGE="$(mktemp -d /tmp/wc-peekguard-stage.XXXXXX)"
APP="$STAGE/WC PeekGuard.app"

rm -rf "$DIST"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$STAGE/SeeNoEvil.iconset"

cp -R Resources/*.lproj "$APP/Contents/Resources/"

echo "==> compiling (swiftc, universal)"
for arch in arm64 x86_64; do
  xcrun swiftc -swift-version 5 -O \
    -target "${arch}-apple-macos${MIN_MACOS}" \
    -module-cache-path "$CACHE" \
    Sources/WCPeekGuard.swift \
    -o "$STAGE/WCPeekGuard-$arch" \
    -framework AppKit -framework SwiftUI -framework LocalAuthentication \
    -framework LocalAuthenticationEmbeddedUI -framework CoreGraphics -framework CoreAudio
done
lipo -create -output "$APP/Contents/MacOS/WCPeekGuard" \
  "$STAGE/WCPeekGuard-arm64" "$STAGE/WCPeekGuard-x86_64"

echo "==> rendering app icon"
xcrun swift -module-cache-path "$CACHE" tools/make-icon.swift "$STAGE/SeeNoEvil.iconset"

echo "==> packing .icns"
python3 - "$STAGE" "$APP" <<'ICON'
import struct, sys
from pathlib import Path
stage, app = Path(sys.argv[1]), Path(sys.argv[2])
iconset = stage / 'SeeNoEvil.iconset'
entries = [('icp4', 'icon_16x16.png'), ('icp5', 'icon_32x32.png'), ('icp6', 'icon_32x32@2x.png'),
           ('ic07', 'icon_128x128.png'), ('ic08', 'icon_256x256.png'), ('ic09', 'icon_512x512.png'),
           ('ic10', 'icon_512x512@2x.png')]
chunks = []
for kind, name in entries:
    data = (iconset / name).read_bytes()
    chunks.append(kind.encode('ascii') + struct.pack('>I', len(data) + 8) + data)
body = b''.join(chunks)
(app / 'Contents/Resources/SeeNoEvil.icns').write_bytes(b'icns' + struct.pack('>I', len(body) + 8) + body)
ICON

echo "==> writing Info.plist"
python3 - "$APP" "$VERSION" "$BUILD" "$MIN_MACOS" <<'PLIST'
import plistlib, sys
from pathlib import Path
app, version, build, minimum = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
info = {
    'CFBundleDevelopmentRegion': 'en',
    'CFBundleIdentifier': 'local.wc.peekguard',
    'CFBundleName': 'WC PeekGuard',
    'CFBundleDisplayName': 'WC PeekGuard',
    'CFBundleExecutable': 'WCPeekGuard',
    'CFBundlePackageType': 'APPL',
    'CFBundleShortVersionString': version,
    'CFBundleVersion': build,
    'LSMinimumSystemVersion': minimum,
    'CFBundleIconFile': 'SeeNoEvil.icns',
    'LSUIElement': True,
    'NSHighResolutionCapable': True,
}
(app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
PLIST

echo "==> signing (ad-hoc)"
find "$APP" -name '.DS_Store' -delete 2>/dev/null || true
xattr -cr "$APP"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

echo "==> self-test"
"$APP/Contents/MacOS/WCPeekGuard" --self-test

echo "==> zipping"
mkdir -p "$DIST"
ditto -c -k --norsrc --noextattr --keepParent "$APP" "$DIST/WCPeekGuard-$VERSION.zip"
# A convenience copy for local double-click testing; strip xattrs on the way out.
ditto --norsrc --noextattr "$APP" "$DIST/WC PeekGuard.app"

lipo -info "$APP/Contents/MacOS/WCPeekGuard"
du -sh "$DIST/WCPeekGuard-$VERSION.zip"
echo "==> done: $DIST/WCPeekGuard-$VERSION.zip"
