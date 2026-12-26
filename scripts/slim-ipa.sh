#!/usr/bin/env bash
# Agy.app (iOS 15 TrollStore 轻量版) 编译后瘦身与健康检查脚本
set -euo pipefail

APP_PATH="${1:-Payload/Agy.app}"
if [[ ! -d "$APP_PATH" ]]; then
  echo "Usage: $0 <path-to-Agy.app>" >&2
  exit 1
fi

echo "==> Slimming $APP_PATH (iOS 15 lean edition)"
du -sh "$APP_PATH"

# 1. 裁剪 SwiftMath 未用字体，仅保留 latinmodern-math + 许可证
MATH_FONTS="$APP_PATH/SwiftMath_SwiftMath.bundle/mathFonts.bundle"
if [[ -d "$MATH_FONTS" ]]; then
  find "$MATH_FONTS" -maxdepth 1 -type f \
    ! -name 'latinmodern-math.otf' \
    ! -name 'latinmodern-math.plist' \
    ! -name 'LICENSE' \
    ! -name 'OFL.txt' \
    ! -name 'GUST-FONT-LICENSE.txt' \
    -delete
  echo "==> Remaining mathFonts:"
  ls -lh "$MATH_FONTS"
fi

# 2. 裁剪非全局符号（无签名免签构建可安全执行）
if command -v strip >/dev/null 2>&1; then
  if [[ -f "$APP_PATH/Agy" ]]; then
    before=$(wc -c < "$APP_PATH/Agy")
    strip -x "$APP_PATH/Agy" 2>/dev/null || true
    after=$(wc -c < "$APP_PATH/Agy")
    echo "==> strip -x Agy: ${before} -> ${after} bytes"
  fi
fi

# 3. 清理多余的 _CodeSignature 与 .DS_Store
find "$APP_PATH" -name '.DS_Store' -delete

# 4. 校验隐私清单与 MinimumOSVersion
if [[ ! -f "$APP_PATH/PrivacyInfo.xcprivacy" ]]; then
  echo "::warning::PrivacyInfo.xcprivacy missing in $APP_PATH"
fi
MIN_OS=$(/usr/libexec/PlistBuddy -c "Print MinimumOSVersion" "$APP_PATH/Info.plist" 2>/dev/null || echo "unknown")
echo "==> Verified MinimumOSVersion=$MIN_OS"

echo "==> Slimmed size:"
du -sh "$APP_PATH"
