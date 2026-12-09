#!/bin/zsh
# Agua(옛 이름 AppBar)를 빌드해 ~/Applications/Agua.app 으로 설치한다.
# 번들 ID는 build.local(git에 안 올라감)의 BUNDLE_ID로 바꿀 수 있다. 한 번 정하면 그대로 둔다:
# 바꾸면 설정과 손쉬운 사용·화면 기록 권한이 처음부터 다시 필요하다.
set -euo pipefail
cd "$(dirname "$0")"
[ -f build.local ] && source ./build.local
BUNDLE_ID="${BUNDLE_ID:-local.agua.Agua}"
APP="$HOME/Applications/Agua.app"
OLD_APP="$HOME/Applications/AppBar.app"
BUILD=build/Agua.app
rm -rf build && mkdir -p "$BUILD/Contents/MacOS"
swiftc -O -target arm64-apple-macos14 -o "$BUILD/Contents/MacOS/Agua" Sources/*.swift
# 에이전트·스크립트용 설정 CLI (Tools/aguactl.swift)
swiftc -O -target arm64-apple-macos14 -o "$BUILD/Contents/MacOS/aguactl" Tools/aguactl.swift
# 지금 재생 도우미: /usr/bin/perl이 불러 MediaRemote를 대신 읽는 라이브러리
mkdir -p "$BUILD/Contents/Resources"
clang -dynamiclib -fobjc-arc -framework Foundation -arch arm64 -mmacosx-version-min=14.0 -Wno-deprecated-declarations \
  Helper/NowPlaying.m -o "$BUILD/Contents/Resources/libnowplaying.dylib"
cp Helper/nowplaying.pl "$BUILD/Contents/Resources/"
# 앱 아이콘: Resources/AppIcon-source.png를 824px 타일로 다듬어 만든 icns
cp Resources/AppIcon.icns "$BUILD/Contents/Resources/"
cat > "$BUILD/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>Agua</string>
  <key>CFBundleDisplayName</key><string>Agua</string>
  <key>CFBundleExecutable</key><string>Agua</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>잠자기·로그아웃 메뉴에 사용합니다.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>시작 메뉴에 오늘 남은 일정과 회의 참가 버튼을 보여 주는 데 씁니다.</string>
  <key>NSCalendarsUsageDescription</key><string>시작 메뉴에 오늘 남은 일정과 회의 참가 버튼을 보여 주는 데 씁니다.</string>
  <key>NSScreenCaptureUsageDescription</key><string>아이콘에 마우스를 올렸을 때 창 썸네일을 보여 주는 데 씁니다.</string>
</dict></plist>
EOF
# 키체인에 로컬 서명 인증서가 있으면 그걸로 서명한다.
# ad-hoc 서명은 빌드마다 해시가 바뀌어 접근성·화면 기록 권한이 풀리기 때문이다.
IDENTITY=$(security find-identity -v -p codesigning | awk -F'"' '/"/{print $2; exit}')
codesign --force --sign "${IDENTITY:--}" --identifier "$BUNDLE_ID.aguactl" "$BUILD/Contents/MacOS/aguactl"
codesign --force --sign "${IDENTITY:--}" --identifier "$BUNDLE_ID" "$BUILD"
pkill -x AppBar 2>/dev/null || true
pkill -x Agua 2>/dev/null || true
rm -rf "$APP" "$OLD_APP" && cp -R "$BUILD" "$APP"
echo "installed: $APP (signed: ${IDENTITY:-adhoc})"
# 설정 문서: SettingsSpec.swift → docs/settings-schema.json, docs/SETTINGS.md
"$APP/Contents/MacOS/Agua" --dump-schema "$PWD/docs"
# aguactl을 PATH에
mkdir -p "$HOME/.local/bin" && ln -sf "$APP/Contents/MacOS/aguactl" "$HOME/.local/bin/aguactl" && rm -f "$HOME/.local/bin/appbarctl"
echo "docs: docs/SETTINGS.md · cli: ~/.local/bin/aguactl"
