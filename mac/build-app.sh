#!/bin/zsh
# Builds build/DeskBridge.app; with "install", moves it to /Applications and starts it;
# with "dmg", builds for Apple and Intel Macs and packs it for download.
# A stable signature keeps the Accessibility permission across rebuilds.
set -euo pipefail
cd "$(dirname "$0")"
arch=(); [[ "${1:-}" != dmg ]] || arch=(--arch arm64 --arch x86_64)
swift build -c release --product DeskBridge $arch
app=build/DeskBridge.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$(swift build -c release $arch --show-bin-path)/DeskBridge" "$app/Contents/MacOS/"
cat > "$app/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.deskbridge.mac</string>
<key>CFBundleName</key><string>DeskBridge</string>
<key>CFBundleExecutable</key><string>DeskBridge</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.4</string>
<key>CFBundleVersion</key><string>4</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
P
id=$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')
[[ -n "$id" ]] || echo "서명 인증서가 없어 임시 서명합니다. 다시 빌드하면 손쉬운 사용 권한을 다시 허용해야 합니다."
codesign --force --options runtime --sign "${id:--}" "$app"
codesign --verify --strict "$app"
echo "완료: $PWD/$app"

if [[ "${1:-}" == install ]]; then
  target=/Applications/DeskBridge.app
  if [[ -e "$target" && "$(defaults read "$target/Contents/Info" CFBundleIdentifier 2>/dev/null)" != local.deskbridge.mac ]]; then
    echo "$target 은(는) 다른 앱이라 설치하지 않았습니다."; exit 1
  fi
  pkill -x -f '.*/DeskBridge\.app/Contents/MacOS/DeskBridge.*' || true
  sleep 1
  rm -rf "$target"
  mv "$app" "$target"   # a second copy with the same id would confuse login items
  open "$target"
  echo "설치: $target"
fi

if [[ "${1:-}" == dmg ]]; then
  archs=$(lipo -archs "$app/Contents/MacOS/DeskBridge")
  [[ "$archs" == *arm64* && "$archs" == *x86_64* ]] || { echo "두 종류의 맥용으로 빌드되지 않았습니다: $archs"; exit 1; }
  stage=$(mktemp -d)
  cp -R "$app" "$stage/"
  ln -s /Applications "$stage/Applications"
  rm -f build/DeskBridge.dmg
  hdiutil create -quiet -volname DeskBridge -srcfolder "$stage" -format UDZO build/DeskBridge.dmg
  rm -rf "$stage"
  echo "배포 파일: $PWD/build/DeskBridge.dmg"
fi
