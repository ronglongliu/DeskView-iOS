#!/bin/sh
# 编译 DeskView.app（标准沙盒 App，可被 TrollStore / 签名证书安装）
set -e

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SDK=${SDK:-${IOS_SDK:-/root/.ios-sdk/iPhoneOS16.5.sdk}}
OUT=$ROOT/build
APP=$OUT/DeskView.app
MINIOS=15.0

rm -rf "$OUT"
mkdir -p "$APP"

CFLAGS="-target arm64-apple-ios${MINIOS} -isysroot $SDK -fobjc-arc -O2 -Wall -Wno-unused-parameter -I$ROOT/src"
LDFLAGS="-target arm64-apple-ios${MINIOS} -isysroot $SDK -fuse-ld=lld"

echo "== compile"
OBJS=""
for f in "$ROOT"/src/*.m; do
  o="$OUT/$(basename "$f" .m).o"
  clang $CFLAGS -c "$f" -o "$o"
  OBJS="$OBJS $o"
done

echo "== link"
clang $LDFLAGS -o "$APP/DeskView" $OBJS \
  -framework UIKit -framework Foundation -framework CoreGraphics -framework ImageIO \
  -framework QuartzCore -framework AVFoundation -framework VideoToolbox -framework CoreMedia \
  -framework CoreVideo

echo "== assemble"
cp "$ROOT/resources/Info.plist" "$APP/Info.plist"
cp "$ROOT"/resources/AppIcon*.png "$APP/" 2>/dev/null || true
cp "$ROOT"/icons/icon40.png  "$APP/AppIcon20x20@2x.png"
cp "$ROOT"/icons/icon60.png  "$APP/AppIcon20x20@3x.png"
cp "$ROOT"/icons/icon58.png  "$APP/AppIcon29x29@2x.png"
cp "$ROOT"/icons/icon87.png  "$APP/AppIcon29x29@3x.png"
cp "$ROOT"/icons/icon80.png  "$APP/AppIcon40x40@2x.png"
cp "$ROOT"/icons/icon120.png "$APP/AppIcon40x40@3x.png"
chmod 755 "$APP/DeskView"
chmod 644 "$APP/Info.plist" "$APP"/*.png

echo "== done: $APP"
ls -l "$APP" | head -4
