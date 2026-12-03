#!/bin/sh
# 打包 TrollStore 用 .tipa（本地 ldid 签名，TrollStore 会再签一次）
set -e

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
BUILD=$ROOT/build
DIST=$ROOT/dist
APP=DeskView
LDID=${LDID:-ldid}

echo "== 1. compile"
sh "$ROOT/build.sh" >/dev/null

echo "== 2. local ad-hoc sign"
if [ -x "$LDID" ]; then
  "$LDID" -S "$BUILD/$APP.app/$APP"
  echo "   signed with $LDID"
else
  echo "   ldid not found, skip (TrollStore will sign on install)"
fi

echo "== 3. assemble"
rm -rf "$DIST"
mkdir -p "$DIST/Payload"
cp -R "$BUILD/$APP.app" "$DIST/Payload/"
chmod 755 "$DIST/Payload/$APP.app/$APP"
chmod 644 "$DIST/Payload/$APP.app/Info.plist"

echo "== 4. verify"
python3 - <<PY
import struct
b=open("$DIST/Payload/$APP.app/$APP","rb").read()
magic,cputype,cpusub,ftype,ncmds=struct.unpack('<IIIII', b[:20])
off=32; has_cs=False
for _ in range(ncmds):
    cmd,sz=struct.unpack('<II', b[off:off+8])
    if cmd==0x1d: has_cs=True
    off+=sz
print("   arm64" if cputype==0x100000c else "   NOT arm64", "| code signature:", has_cs, "| size:", len(b))
PY

echo "== 5. zip"
cd "$DIST"
rm -f "$APP.tipa"
zip -qr -X "$APP.tipa" Payload
ls -l "$APP.tipa"
