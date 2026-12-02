#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="ImageResizer"
APP_BUNDLE="${SCRIPT_DIR}/${APP_NAME}.app"
STAGE_DIR="$(mktemp -d)"
STAGE_APP="${STAGE_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${STAGE_APP}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
ICONSET_DIR="${STAGE_DIR}/AppIcon.iconset"

trap 'rm -rf "${STAGE_DIR}"' EXIT

echo "Building ${APP_NAME}.app..."

mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

# 1. Compile SwiftUI macOS binary
swiftc \
    -O \
    -parse-as-library \
    -target "$(uname -m)-apple-macosx14.0" \
    -framework SwiftUI \
    -framework AppKit \
    -framework UniformTypeIdentifiers \
    "${SCRIPT_DIR}/Sources/ImageResizerApp.swift" \
    -o "${MACOS_DIR}/${APP_NAME}"

# 2. Generate AppIcon.icns from AppIconSource.png
swift "${SCRIPT_DIR}/Scripts/generate_icon.swift" "${SCRIPT_DIR}/Resources/AppIconSource.png" "${ICONSET_DIR}"
iconutil -c icns "${ICONSET_DIR}" -o "${RESOURCES_DIR}/AppIcon.icns"

# 3. Copy Info.plist and bundled Python resize script
cp "${SCRIPT_DIR}/Resources/Info.plist" "${CONTENTS_DIR}/Info.plist"
cp "${SCRIPT_DIR}/Resources/resize_images.py" "${RESOURCES_DIR}/resize_images.py"
chmod +x "${RESOURCES_DIR}/resize_images.py"

# 4. Strip extended attributes and ad-hoc sign in clean staging dir (avoids iCloud Drive xattr issues)
xattr -cr "${STAGE_APP}"
codesign --force --deep --sign - "${STAGE_APP}"

# 5. Copy signed bundle into project directory
rm -rf "${APP_BUNDLE}"
ditto --norsrc "${STAGE_APP}" "${APP_BUNDLE}"

echo "Built successfully: ${APP_BUNDLE}"
