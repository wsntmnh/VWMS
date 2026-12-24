#!/bin/bash
# verify-clean.sh — pre-build hygiene checks for 上汽仓储 VWMS-iOS.
#
# Usage: bash scripts/verify-clean.sh  (run from the repo root)
# Checks:
#   1. No TODO / FIXME / try! / as! / fatalError left in Swift sources.
#   2. Every file referenced by project.pbxproj exists on disk.
#   3. AppIcon exists and is a valid PNG.
#   4. Version in pbxproj matches 说明.txt.
set -euo pipefail

cd "$(dirname "$0")/.."

echo "=== 1. 禁用写法检查 ==="
if grep -rn --include='*.swift' -E 'TODO|FIXME|try!|as!|fatalError' VWMS; then
  echo "❌ 源码里有 TODO / FIXME / try! / as! / fatalError，请清理后再构建"
  exit 1
fi
echo "✅ 干净"

echo "=== 2. pbxproj 引用文件检查 ==="
MISSING=0
while IFS= read -r path; do
  if [ ! -e "$path" ]; then
    echo "❌ 缺少文件：$path"
    MISSING=1
  fi
done <<'EOF'
VWMS/VWMSApp.swift
VWMS/ContentView.swift
VWMS/LaunchScreen.storyboard
VWMS/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png
EOF
if [ "$MISSING" -ne 0 ]; then
  exit 1
fi
echo "✅ 引用文件都在"

echo "=== 3. AppIcon 检查 ==="
python3 - <<'PYEOF'
import struct
p = 'VWMS/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png'
with open(p, 'rb') as f:
    data = f.read(33)
assert data[:8] == b'\x89PNG\r\n\x1a\n', '不是 PNG'
w, h = struct.unpack('>II', data[16:24])
assert (w, h) == (1024, 1024), (w, h)
print('✅ AppIcon 1024x1024 PNG')
PYEOF

echo "=== 4. 版本一致性检查 ==="
PBX_VERSION=$(grep -m1 'MARKETING_VERSION = ' VWMS.xcodeproj/project.pbxproj | sed 's/.*MARKETING_VERSION = //; s/;.*//')
PBX_BUILD=$(grep -m1 'CURRENT_PROJECT_VERSION = ' VWMS.xcodeproj/project.pbxproj | sed 's/.*CURRENT_PROJECT_VERSION = //; s/;.*//')
echo "pbxproj: version $PBX_VERSION build $PBX_BUILD"
grep -q "版本：$PBX_VERSION build $PBX_BUILD" 说明.txt || { echo "❌ 说明.txt 里的版本和 pbxproj 不一致（应为 $PBX_VERSION build $PBX_BUILD）"; exit 1; }
echo "✅ 版本一致"

echo "✅ 全部检查通过"
