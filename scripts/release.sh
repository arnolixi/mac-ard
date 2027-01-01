#!/usr/bin/env bash
set -euo pipefail

# 本地发版门禁脚本：
# 严格遵循「发布新版本前在本地运行完整测试；CI 流水线仅负责极速构建发版」策略。
# 用法: ./scripts/release.sh <version>  (例如: ./scripts/release.sh 0.0.2)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

RAW_VER="${1:-}"
RELEASE_MSG="${2:-}"
if [[ -z "${RAW_VER}" ]]; then
    echo "用法: ./scripts/release.sh <version> [commit_message]" >&2
    exit 1
fi

CLEAN_VER="${RAW_VER#v}"
if ! [[ "${CLEAN_VER}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
    echo "错误: 非法语义化版本号 '${CLEAN_VER}' (示例: 0.0.1 或 0.1.0)" >&2
    exit 1
fi

TAG_NAME="v${CLEAN_VER}"

if git rev-parse "${TAG_NAME}" >/dev/null 2>&1; then
    echo "错误: 标签 ${TAG_NAME} 已存在，请指定新的语义化版本号。" >&2
    exit 1
fi

DIRTY_OUTSIDE_VERSION="$(git status --porcelain | grep -vE '^.. (VERSION|Sources/ARDCore/ARDVersion\.swift)$' || true)"
if [[ -n "${DIRTY_OUTSIDE_VERSION}" ]]; then
    echo "错误: 当前 Git 工作区存在未提交的修改，请先提交或清理后再执行发版脚本：" >&2
    echo "${DIRTY_OUTSIDE_VERSION}" >&2
    exit 1
fi

echo "==> [1/4] 写入目标版本号 ${CLEAN_VER}..."
printf "%s\n" "${CLEAN_VER}" > "${ROOT_DIR}/VERSION"
sed -i '' -E "s/public static let fallback = \"[^\"]+\"/public static let fallback = \"${CLEAN_VER}\"/" \
    "${ROOT_DIR}/Sources/ARDCore/ARDVersion.swift"

echo "==> [2/4] 发布前在本地运行完整测试套件 (swift test)..."
swift test

echo "==> [3/4] 本地预检 Release 构建打包..."
./scripts/build-app.sh

echo "==> [4/4] 提交版本标签 ${TAG_NAME} 并推送到远端触发 GitHub Actions 发版流水线..."
COMMIT_TITLE="${RELEASE_MSG:-chore(release): ${TAG_NAME}}"
if [[ -n "$(git status --porcelain VERSION Sources/ARDCore/ARDVersion.swift)" ]]; then
    git add VERSION Sources/ARDCore/ARDVersion.swift
    git commit -m "${COMMIT_TITLE}"
fi

git tag -a "${TAG_NAME}" -m "Release ${TAG_NAME}"
git push origin main
git push origin "${TAG_NAME}"

echo "✅ ${TAG_NAME} 已通过本地完整测试并推送，GitHub Actions 正在极速构建发布安装包。"
