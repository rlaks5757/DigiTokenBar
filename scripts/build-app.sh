#!/bin/bash
# DigiTokenBar.app 번들 조립 + /Applications 설치
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="2.5.4"
APP_NAME="DigiTokenBar"
BUILD_DIR="build"
APP="$BUILD_DIR/$APP_NAME.app"

echo "==> swift build -c release"
swift build -c release

echo "==> $APP 조립"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/release/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
# 심볼 strip — 릴리스 바이너리 1.84MB → 0.80MB(-57%). codesign 전에 수행(서명 무효화 방지).
strip -rSTx "$APP/Contents/MacOS/$APP_NAME" 2>/dev/null || strip -rSx "$APP/Contents/MacOS/$APP_NAME"
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# 디지몬 진화 데이터(EVOLUTION.md §6) — DigimonData 가 Bundle.main 에서 찾는다.
# codesign 전에 복사해야 한다: 서명 seal 은 Contents/ 전체를 봉인하므로 서명 후 추가하면 무효화된다.
cp Resources/digimon.json "$APP/Contents/Resources/digimon.json"
[[ -s "$APP/Contents/Resources/digimon.json" ]] || { echo "✗ digimon.json 복사 실패" >&2; exit 1; }
# 디지몬 상세 데이터(레벨/속성/필살기/한국어 소개) — DigimonDetailsLoader 가 Bundle.main 에서 찾는다.
cp Resources/digimon_details.json "$APP/Contents/Resources/digimon_details.json"
[[ -s "$APP/Contents/Resources/digimon_details.json" ]] || { echo "✗ digimon_details.json 복사 실패" >&2; exit 1; }
# 진화 다이어그램(라인별 12장, archify workflow) — 정적 HTML, Bundle.main 에서 찾아 브라우저로 연다.
# 라인 키는 Resources/digimon.json 의 lines[].key 에서 직접 뽑는다 — 12개를 여기 다시
# 하드코딩하면 Swift 쪽(DigimonLineChapter)·생성 스크립트와 별개인 세 번째 목록이 생긴다.
LINE_KEYS=$(python3 -c "import json; print(' '.join(l['key'] for l in json.load(open('Resources/digimon.json'))['lines']))")
for key in $LINE_KEYS; do
    cp "Resources/digivolution.$key.html" "$APP/Contents/Resources/digivolution.$key.html"
    [[ -s "$APP/Contents/Resources/digivolution.$key.html" ]] || { echo "✗ digivolution.$key.html 복사 실패" >&2; exit 1; }
done
# MIT 라이선스 고지 — chattymin/PokeTokenBar 포크이므로 원저작권 고지를 배포물에 동반해야 한다.
# codesign 전에 복사해야 한다: 서명 seal 은 Contents/ 전체를 봉인하므로 서명 후 추가하면 무효화된다.
cp LICENSE "$APP/Contents/Resources/LICENSE"
[[ -s "$APP/Contents/Resources/LICENSE" ]] || { echo "✗ LICENSE 복사 실패" >&2; exit 1; }

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>io.github.rlaks5757.digitokenbar</string>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# 크래시/OOM(exit≠0) 시 자동 재실행 LaunchAgent(KeepAlive) — SMAppService.agent 가 등록해 launchd 가
# 워치독으로 동작. 정상 종료(exit 0: 사용자 종료·업데이트)엔 재실행 안 함(SuccessfulExit=false).
# ProgramArguments 는 brew 설치 경로(/Applications) 고정. codesign 전에 생성해 서명 seal 에 포함.
mkdir -p "$APP/Contents/Library/LaunchAgents"
cat > "$APP/Contents/Library/LaunchAgents/io.github.rlaks5757.digitokenbar.login.plist" <<AGENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>io.github.rlaks5757.digitokenbar.login</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/$APP_NAME.app/Contents/MacOS/$APP_NAME</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key><false/>
    </dict>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
AGENT

echo "==> codesign"
# 서명 신원은 환경변수로 받는다. 저장소가 공개라 실명·Team ID 를 커밋하지 않는다 —
# 자기 신원은 `security find-identity -v -p codesigning` 로 확인해 빌드할 때 넘긴다:
#   CODESIGN_IDENTITY="Developer ID Application: ..." ./scripts/build-app.sh
# 쉘 프로필에 export 하지 말 것 — release.sh 도 같은 변수를 읽는데 그쪽은 자체 서명
# 인증서의 leaf 를 핀 검증하므로, 전역 설정은 다음 릴리스를 신원 불일치로 중단시킨다.
SIGN_IDENTITY="${CODESIGN_IDENTITY:-DigiTokenBar Local}"
# 안정적 Keychain ACL 을 위해서는 인증서 존재가 아니라 유효한 codesigning identity 가 필요하다.
if security find-identity -v -p codesigning | grep -F "\"$SIGN_IDENTITY\"" >/dev/null; then
    # 안정적 자체 서명 신원 → 재빌드해도 Keychain "항상 허용" 유지
    codesign --force -s "$SIGN_IDENTITY" "$APP"
else
    # 인증서 없음 → ad-hoc (빌드마다 cdhash 변경 = Keychain 재프롬프트 가능)
    if [[ "${PTB_REQUIRE_STABLE_SIGN:-0}" == "1" ]]; then
        # 릴리스 경로(release.sh 가 세팅). ad-hoc 릴리스는 사용자 Keychain 승인을 깨므로 절대 금지.
        echo "   ✗ PTB_REQUIRE_STABLE_SIGN=1 인데 '$SIGN_IDENTITY' 유효 identity 없음 → ad-hoc 금지, 중단." >&2
        echo "     ./scripts/create-signing-cert.sh 실행 후 다시 시도하세요." >&2
        exit 1
    fi
    # ad-hoc 으로 조용히 떨어지면 안 된다 — cdhash 가 매 빌드 바뀌어 Keychain "항상 허용"이
    # 무효화되고, 자동 한도 갱신의 무프롬프트 읽기(무장)가 다음 빌드에서 깨진다.
    # 그게 2026-12-23 에 고친 버그 자체이므로 원인을 명시해 둔다.
    if [[ -z "${CODESIGN_IDENTITY:-}" ]]; then
        echo "   ⚠ CODESIGN_IDENTITY 미설정 → ad-hoc 서명" >&2
    else
        echo "   ⚠ CODESIGN_IDENTITY='$CODESIGN_IDENTITY' 는 유효 codesigning identity 가 아님 → ad-hoc 서명" >&2
    fi
    echo "     ad-hoc 은 재빌드마다 cdhash 가 바뀌어 Keychain '항상 허용'이 매번 깨집니다" >&2
    echo "     (= 자동 한도 갱신이 멈추고 갱신 버튼을 계속 눌러야 함)." >&2
    echo "     해결: security find-identity -v -p codesigning 으로 신원 확인 후" >&2
    echo "           CODESIGN_IDENTITY=\"<그 신원>\" ./scripts/build-app.sh" >&2
    echo "           (쉘 프로필에 export 금지 — release.sh 의 신원 핀 검증과 충돌)" >&2
    echo "           또는 개발자 계정이 없으면 ./scripts/create-signing-cert.sh" >&2
    codesign --force -s - "$APP"
fi

echo "==> 기존 인스턴스 종료 + /Applications 설치"
pkill -x "$APP_NAME" 2>/dev/null || true
rm -rf "/Applications/$APP_NAME.app"
cp -R "$APP" /Applications/

echo "완료: open /Applications/$APP_NAME.app"
