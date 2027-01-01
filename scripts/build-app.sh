#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="MacARD"
BUNDLE_ID="com.macard.unified"
VERSION_FILE="${ROOT_DIR}/VERSION"
APP_VERSION="$(tr -d '[:space:]' < "${VERSION_FILE}" 2>/dev/null || echo "0.0.1")"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
ZIP_NAME="${APP_NAME}-macos-arm64.zip"
ZIP_PATH="${DIST_DIR}/${ZIP_NAME}"

BUILD_ZIP=false
for arg in "$@"; do
    case "$arg" in
        --zip) BUILD_ZIP=true ;;
    esac
done

echo "==> [1/4] 编译 Release 优化版 ${APP_NAME} v${APP_VERSION} (arm64)..."
cd "${ROOT_DIR}"
swift build -c release --arch arm64 --product "${APP_NAME}"

BIN_PATH="$(swift build -c release --arch arm64 --show-bin-path)/${APP_NAME}"
if [[ ! -f "${BIN_PATH}" ]]; then
    echo "错误: 未找到编译产物 ${BIN_PATH}" >&2
    exit 1
fi

echo "==> [2/4] 组装应用包 ${APP_BUNDLE} (v${APP_VERSION})..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

if [[ -f "${ROOT_DIR}/Resources/AppIcon.icns" ]]; then
    cp "${ROOT_DIR}/Resources/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"
fi

cat > "${CONTENTS_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>MacARD 需要访问本地网络，以便通过 Bonjour 自动发现并连接局域网内的 Mac 设备。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_macard._tcp</string>
    </array>
    <key>NSScreenCaptureUsageDescription</key>
    <string>MacARD 作为被控端时需要屏幕录制权限以硬件加速传输桌面画面。</string>
</dict>
</plist>
EOF

plutil -lint "${CONTENTS_DIR}/Info.plist" >/dev/null

echo "==> [3/4] 执行代码签名..."
TMP_SIGN_DIR=""
TMP_KEYCHAIN=""
ORIG_KEYCHAINS=()
KEYCHAIN_LIST_MODIFIED=false
cleanup_signing_keychain() {
    if [[ "${KEYCHAIN_LIST_MODIFIED}" == "true" && ${#ORIG_KEYCHAINS[@]} -gt 0 ]]; then
        security list-keychains -d user -s "${ORIG_KEYCHAINS[@]}" >/dev/null 2>&1 || true
    fi
    if [[ -n "${TMP_KEYCHAIN}" ]]; then
        security delete-keychain "${TMP_KEYCHAIN}" >/dev/null 2>&1 || true
    fi
    if [[ -n "${TMP_SIGN_DIR}" && -d "${TMP_SIGN_DIR}" ]]; then
        rm -rf "${TMP_SIGN_DIR}" || true
    fi
}
trap cleanup_signing_keychain EXIT

P12_INPUT=""
P12_PASS=""
LOCAL_P12="${HOME}/.config/macard/release-signing.p12"
LOCAL_PASS_FILE="${HOME}/.config/macard/release-signing.pass"

if [[ -n "${MACOS_CERT_P12_BASE64:-}" && -n "${MACOS_CERT_PASSWORD:-}" ]]; then
    TMP_SIGN_DIR="$(mktemp -d)"
    P12_INPUT="${TMP_SIGN_DIR}/release-cert.p12"
    if printf "%s" "${MACOS_CERT_P12_BASE64}" | base64 --decode > "${P12_INPUT}" 2>/dev/null; then
        :
    else
        printf "%s" "${MACOS_CERT_P12_BASE64}" | base64 -D > "${P12_INPUT}"
    fi
    P12_PASS="${MACOS_CERT_PASSWORD}"
elif [[ -f "${LOCAL_P12}" && -f "${LOCAL_PASS_FILE}" ]]; then
    TMP_SIGN_DIR="$(mktemp -d)"
    P12_INPUT="${LOCAL_P12}"
    P12_PASS="$(tr -d '\r\n' < "${LOCAL_PASS_FILE}")"
fi

SIGNED_OK=false
if [[ -n "${P12_INPUT}" && -n "${P12_PASS}" ]]; then
    TMP_KEYCHAIN="${TMP_SIGN_DIR}/macard-signing.keychain-db"
    KC_PASS="$(openssl rand -hex 16)"
    security create-keychain -p "${KC_PASS}" "${TMP_KEYCHAIN}"
    security set-keychain-settings -lut 21600 "${TMP_KEYCHAIN}"
    security unlock-keychain -p "${KC_PASS}" "${TMP_KEYCHAIN}"
    security import "${P12_INPUT}" -k "${TMP_KEYCHAIN}" -P "${P12_PASS}" -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "${KC_PASS}" "${TMP_KEYCHAIN}" >/dev/null
    if [[ "${CI:-}" == "true" ]]; then
        while IFS= read -r kc_line; do
            kc_clean="$(echo "${kc_line}" | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')"
            [[ -n "${kc_clean}" ]] && ORIG_KEYCHAINS+=("${kc_clean}")
        done < <(security list-keychains -d user)
        security list-keychains -d user -s "${TMP_KEYCHAIN}" "${ORIG_KEYCHAINS[@]}"
        KEYCHAIN_LIST_MODIFIED=true
    fi
    # 自签名固定发行证书无需写入系统根信任库，因此不加 -v 过滤，直接按指纹与 --keychain 签名
    CERT_HASH="$(security find-identity -p codesigning "${TMP_KEYCHAIN}" 2>/dev/null | awk '/"/ {print $2; exit}')"
    CERT_LABEL="$(security find-identity -p codesigning "${TMP_KEYCHAIN}" 2>/dev/null | awk -F'"' '/"/ {print $2; exit}')"
    if [[ -n "${CERT_HASH}" ]]; then
        echo "    使用固定发行证书签名: \"${CERT_LABEL}\" (${CERT_HASH})"
        if codesign --force --deep --keychain "${TMP_KEYCHAIN}" --sign "${CERT_HASH}" --identifier "${BUNDLE_ID}" "${APP_BUNDLE}"; then
            SIGNED_OK=true
        fi
    fi
fi

if [[ "$SIGNED_OK" != "true" && "$BUILD_ZIP" == "true" ]]; then
    echo "发布包必须使用 MacARD 发行证书，本次未签名或签名失败"
    exit 1
fi

if [[ "$SIGNED_OK" != "true" ]]; then
    SIGN_IDENTITY="-"
    DETECTED_CERT="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/MacARD Release Signing/ {print $2; exit}')"
    if [[ -z "${DETECTED_CERT}" ]]; then
        DETECTED_CERT="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')"
    fi
    if [[ -z "${DETECTED_CERT}" ]]; then
        DETECTED_CERT="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/"/ {print $2; exit}')"
    fi

    if [[ -n "${DETECTED_CERT}" ]]; then
        SIGN_IDENTITY="${DETECTED_CERT}"
        echo "    使用钥匙串证书签名: \"${SIGN_IDENTITY}\""
    else
        echo "    使用 Ad-hoc 签名 (-)"
    fi

    if ! codesign --force --deep --sign "${SIGN_IDENTITY}" --identifier "${BUNDLE_ID}" "${APP_BUNDLE}" 2>/dev/null; then
        codesign --force --deep --sign - --identifier "${BUNDLE_ID}" "${APP_BUNDLE}"
    fi
fi

echo "==> [4/4] 校验签名与归档..."
touch "${APP_BUNDLE}"
codesign --verify --deep --strict "${APP_BUNDLE}"
codesign -d -r- "${APP_BUNDLE}" 2>&1 | grep "designated =>" || true
APP_SIZE="$(du -sh "${APP_BUNDLE}" | awk '{print $1}')"
echo "✅ 构建完成: ${APP_BUNDLE} (v${APP_VERSION}, 大小: ${APP_SIZE})"

if [[ "$BUILD_ZIP" == "true" ]]; then
    codesign --verify --deep --strict -R='identifier "com.macard.unified" and certificate leaf = H"28b16e279c1f97f716fdf749ac2971009feae001"' "$APP_BUNDLE"
    rm -f "${ZIP_PATH}" "${ZIP_PATH}.sha256"
    ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"
    (cd "${DIST_DIR}" && shasum -a 256 "${ZIP_NAME}" > "${ZIP_NAME}.sha256")
    ZIP_SIZE="$(du -sh "${ZIP_PATH}" | awk '{print $1}')"
    echo "✅ 发行归档已生成: ${ZIP_PATH} (${ZIP_SIZE})"
    cat "${ZIP_PATH}.sha256"
fi
