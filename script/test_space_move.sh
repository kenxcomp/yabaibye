#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
if pgrep -x Yabaibye >/dev/null; then
    echo "请先退出正在运行的 Yabaibye，再运行隔离移窗回归。" >&2
    exit 2
fi
FIXTURE_APP="$ROOT_DIR/.build/SpaceMoveFixture.app"
mkdir -p "$FIXTURE_APP/Contents/MacOS"
xcrun clang -fobjc-arc -framework AppKit Tests/Fixtures/SpaceMoveFixture.m -o "$FIXTURE_APP/Contents/MacOS/Fixture"
python3 - "$FIXTURE_APP" <<'PY'
import pathlib, plistlib, sys
(pathlib.Path(sys.argv[1]) / 'Contents/Info.plist').write_bytes(plistlib.dumps({
    'CFBundleExecutable': 'Fixture', 'CFBundleIdentifier': 'com.kenxcomp.yabaibye.nativefixture',
    'CFBundlePackageType': 'APPL', 'CFBundleName': 'Yabaibye Space Move Fixture',
    'LSUIElement': True, 'NSPrincipalClass': 'NSApplication'}))
PY
codesign --force --options runtime --sign - "$FIXTURE_APP"
YABAIBYE_RUN_SPACE_INTEGRATION=1 YABAIBYE_MOVE_FIXTURE_APP="$FIXTURE_APP" \
    swift test --filter NativeSpaceMoverTests/testLiveMoveToSpaceTwoAndOtherDisplay
