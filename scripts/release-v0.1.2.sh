#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
REPO="llc2214926/pi-lan"
REMOTE="https://github.com/$REPO.git"
TAG="v0.1.2"
VERSION="0.1.2"
BUILD="6"
FEATURE_COMMIT="60b4cb70c6a807baf0b08908b4562f0d4732aec8"
RELEASE_SCRIPT_COMMIT="1976ffc59bc68bc460a7a8423fcade06285d4260"
ARTIFACT="dist/PiLAN-$VERSION-build$BUILD-unsigned.ipa"
MODE="${1:-build}"

fail() { printf '发布停止：%s\n' "$1" >&2; exit 1; }
[[ $# -le 1 ]] || fail '用法：scripts/release-v0.1.2.sh [--build-only|--publish]'
case "$MODE" in build|--build-only) PUBLISH=0 ;; --publish) PUBLISH=1 ;; *) fail '用法：scripts/release-v0.1.2.sh [--build-only|--publish]' ;; esac

[[ "$(git branch --show-current)" == master ]] || fail '请在 master 分支执行。'
[[ -z "$(git status --porcelain --untracked-files=all)" ]] || fail '工作区必须干净；先提交或处理现有改动。'
[[ "$(git remote get-url --push origin)" == "$REMOTE" ]] || fail 'origin 不是预期的 GitHub 仓库。'
git merge-base --is-ancestor "$FEATURE_COMMIT" HEAD && git merge-base --is-ancestor "$RELEASE_SCRIPT_COMMIT" HEAD || fail '当前提交不包含预期的功能和发布脚本。'

python3 - "$VERSION" "$BUILD" <<'PY'
import pathlib, re, sys
version, build = sys.argv[1:]
package = pathlib.Path('package.json').read_text()
project = pathlib.Path('ios/PiLAN.xcodeproj/project.pbxproj').read_text()
if not re.search(r'"version"\s*:\s*"' + re.escape(version) + r'"', package):
    raise SystemExit('package.json 版本与发布脚本不一致。')
if project.count(f'MARKETING_VERSION = {version};') != 2 or project.count(f'CURRENT_PROJECT_VERSION = {build};') != 2:
    raise SystemExit('Xcode Debug/Release 版本号或 build number 与发布脚本不一致。')
PY

mkdir -p .local
WORK="$(mktemp -d "$ROOT/.local/release-v0.1.2.XXXXXX")"
PUBLISH_ARTIFACT="$WORK/PiLAN-unsigned.ipa"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/tmp" "$WORK/module-cache-sim" "$WORK/module-cache-device"
export TMPDIR="$WORK/tmp/"
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
TOOLCHAIN="$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin"
SWIFTC="$TOOLCHAIN/swiftc"
LIPO="$TOOLCHAIN/lipo"
SIM_SDK="$DEVELOPER_DIR/Platforms/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator.sdk"
DEVICE_SDK="$DEVELOPER_DIR/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"
[[ -x "$SWIFTC" && -x "$LIPO" && -d "$SIM_SDK" && -d "$DEVICE_SDK" ]] || fail '找不到完整的 Xcode Swift 工具链或 iOS SDK。'

if [[ -x node_modules/.bin/tsc ]]; then
  npm run check
elif command -v tsc >/dev/null 2>&1; then
  tsc --noEmit
else
  printf '提示：没有安装 TypeScript 编译器，跳过 tsc；本次功能验证已在开发环境执行。\n' >&2
fi
SWIFT_FILES=(ios/PiLAN/*.swift)
"$SWIFTC" -module-name PiLAN -parse-as-library -swift-version 5 \
  -target arm64-apple-ios17.0-simulator -sdk "$SIM_SDK" \
  -module-cache-path "$WORK/module-cache-sim" "${SWIFT_FILES[@]}" -o "$WORK/PiLAN-simulator"
"$SWIFTC" -module-name PiLAN -parse-as-library -swift-version 5 -O \
  -target arm64-apple-ios17.0 -sdk "$DEVICE_SDK" \
  -module-cache-path "$WORK/module-cache-device" "${SWIFT_FILES[@]}" -o "$WORK/PiLAN-device"
"$LIPO" -archs "$WORK/PiLAN-device" | grep -qw arm64 || fail '设备构建不是 arm64。'

APP="$WORK/PiLAN.app"
mkdir -p "$APP"
cp "$WORK/PiLAN-device" "$APP/PiLAN"
python3 - "$DEVICE_SDK" "$APP/Info.plist" "$VERSION" "$BUILD" <<'PY'
import pathlib, plistlib, sys
sdk, output, version, build = sys.argv[1:]
sdk_version = plistlib.loads((pathlib.Path(sdk) / 'SDKSettings.plist').read_bytes())['Version']
info = plistlib.loads(pathlib.Path('ios/PiLAN/Info.plist').read_bytes())
info.update({
    'CFBundleIdentifier': 'dev.pilan.companion', 'CFBundleExecutable': 'PiLAN',
    'CFBundleName': 'PiLAN', 'CFBundleShortVersionString': version, 'CFBundleVersion': build,
    'MinimumOSVersion': '17.0', 'UIDeviceFamily': [1], 'CFBundleSupportedPlatforms': ['iPhoneOS'],
    'DTPlatformName': 'iphoneos', 'DTPlatformVersion': sdk_version, 'DTSDKName': 'iphoneos' + sdk_version,
    'CFBundleIcons': {'CFBundlePrimaryIcon': {'CFBundleIconFiles': ['Icon60']}},
})
pathlib.Path(output).write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
PY
ffmpeg -v error -y -i ios/PiLAN/Assets.xcassets/AppIcon.appiconset/Icon.png -vf scale=120:120:flags=lanczos -frames:v 1 "$APP/Icon60@2x.png"
ffmpeg -v error -y -i ios/PiLAN/Assets.xcassets/AppIcon.appiconset/Icon.png -vf scale=180:180:flags=lanczos -frames:v 1 "$APP/Icon60@3x.png"
if codesign -dv "$APP/PiLAN" >/dev/null 2>&1; then fail '设备可执行文件含签名，不生成未签名 IPA。'; fi

mkdir -p dist
BUILD_ARTIFACT="$WORK/PiLAN-unsigned.ipa"
python3 - "$APP" "$BUILD_ARTIFACT" <<'PY'
import pathlib, sys, zipfile
app, output = map(pathlib.Path, sys.argv[1:])
files = ['PiLAN', 'Info.plist', 'Icon60@2x.png', 'Icon60@3x.png']
with zipfile.ZipFile(output, 'x', zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
    for name in files:
        entry = zipfile.ZipInfo('Payload/PiLAN.app/' + name, date_time=(1980, 1, 1, 0, 0, 0))
        entry.compress_type = zipfile.ZIP_DEFLATED
        entry.create_system = 3
        entry.external_attr = 0o100644 << 16
        archive.writestr(entry, (app / name).read_bytes())
with zipfile.ZipFile(output) as archive:
    expected = {'Payload/PiLAN.app/' + name for name in files}
    if set(archive.namelist()) != expected or archive.testzip() is not None:
        raise SystemExit('IPA 文件清单或 ZIP 校验失败。')
    import plistlib
    info = plistlib.loads(archive.read('Payload/PiLAN.app/Info.plist'))
    if info['CFBundleShortVersionString'] != '0.1.2' or info['CFBundleVersion'] != '6':
        raise SystemExit('IPA 内版本号错误。')
PY
unzip -tq "$BUILD_ARTIFACT"
if [[ -e "$ARTIFACT" ]]; then
  cmp "$BUILD_ARTIFACT" "$ARTIFACT" || fail "$ARTIFACT 已存在且与本次构建不同；不会覆盖。"
else
  mv "$BUILD_ARTIFACT" "$ARTIFACT"
fi
SHA="$(shasum -a 256 "$ARTIFACT" | awk '{print $1}')"
printf '\n构建完成：%s\nSHA-256: %s\n' "$ARTIFACT" "$SHA"

if (( ! PUBLISH )); then
  printf '只完成本地构建。确认后再运行：scripts/release-v0.1.2.sh --publish\n'
  exit 0
fi

command -v gh >/dev/null || fail '需要安装 GitHub CLI（gh）。'
gh auth status --hostname github.com >/dev/null || fail '请先用 gh auth login 登录 GitHub。'
LOCAL_TAG="$(git rev-parse -q --verify "refs/tags/$TAG^{commit}" || true)"
REMOTE_TAG="$(git ls-remote origin "refs/tags/$TAG" | awk '{print $1}')"
REMOTE_TAG_COMMIT="$(git ls-remote origin "refs/tags/$TAG^{}" | awk '{print $1}')"
REMOTE_TAG_COMMIT="${REMOTE_TAG_COMMIT:-$REMOTE_TAG}"
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  [[ -n "$REMOTE_TAG_COMMIT" && ( -z "$LOCAL_TAG" || "$LOCAL_TAG" == "$REMOTE_TAG_COMMIT" ) ]] || fail '已有 Release 的本地与远端标签不一致。'
  git merge-base --is-ancestor "$REMOTE_TAG_COMMIT" HEAD || fail '已有 Release 标签不在当前分支历史中。'
  EXISTING_DIGEST="$(gh release view "$TAG" --repo "$REPO" --json assets --jq '.assets[] | select(.name == "PiLAN-unsigned.ipa") | .digest')"
  if [[ "$EXISTING_DIGEST" == "sha256:$SHA" ]]; then
    VERIFY="$WORK/existing-release.ipa"
    gh release download "$TAG" --repo "$REPO" --pattern PiLAN-unsigned.ipa --output "$VERIFY"
    cmp "$ARTIFACT" "$VERIFY" || fail '已有 Release 的附件与本机构建不同。'
    printf '该版本已发布，附件与本机构建一致：https://github.com/%s/releases/tag/%s\n' "$REPO" "$TAG"
    exit 0
  fi
  [[ -z "$EXISTING_DIGEST" ]] || fail '该版本已有 PiLAN-unsigned.ipa 附件且摘要不同；不会覆盖。'
  LEGACY_NAME="$(basename "$ARTIFACT")"
  LEGACY_DIGEST="$(gh release view "$TAG" --repo "$REPO" --json assets --jq ".assets[] | select(.name == \"$LEGACY_NAME\") | .digest")"
  [[ "$LEGACY_DIGEST" == "sha256:$SHA" ]] || fail '已有 Release 附件既缺少预期名称，也与本机构建不符。'
  VERIFY="$WORK/existing-release-versioned.ipa"
  gh release download "$TAG" --repo "$REPO" --pattern "$(basename "$ARTIFACT")" --output "$VERIFY"
  cmp "$ARTIFACT" "$VERIFY" || fail '已有 Release 的版本化附件与本机构建不同。'
  cp "$ARTIFACT" "$PUBLISH_ARTIFACT"
  gh release upload "$TAG" "$PUBLISH_ARTIFACT" --repo "$REPO"
  REMOTE_DIGEST="$(gh release view "$TAG" --repo "$REPO" --json assets --jq '.assets[] | select(.name == "PiLAN-unsigned.ipa") | .digest')"
  [[ "$REMOTE_DIGEST" == "sha256:$SHA" ]] || fail 'Release 稳定名称附件摘要与本机构建不符。'
  VERIFY="$WORK/existing-release-stable.ipa"
  gh release download "$TAG" --repo "$REPO" --pattern PiLAN-unsigned.ipa --output "$VERIFY"
  cmp "$ARTIFACT" "$VERIFY" || fail 'Release 稳定名称附件回下载校验失败。'
  printf '已补充稳定文件名的发布附件：https://github.com/%s/releases/tag/%s\n' "$REPO" "$TAG"
  exit 0
fi
[[ -z "$LOCAL_TAG" || "$LOCAL_TAG" == "$(git rev-parse HEAD)" ]] || fail '本地版本标签已指向其他提交。'
[[ -z "$REMOTE_TAG_COMMIT" || "$REMOTE_TAG_COMMIT" == "$(git rev-parse HEAD)" ]] || fail '远端版本标签已存在且指向其他提交。'
read -r -p "将推送 master 并创建 GitHub Release ${TAG}（不覆盖现有发布）。继续？[y/N] " confirm
[[ "$confirm" == y || "$confirm" == Y ]] || { printf '已取消发布；构建文件保留在 %s。\n' "$ARTIFACT"; exit 0; }

if [[ -z "$LOCAL_TAG" ]]; then git tag -a "$TAG" -m "Pi LAN $VERSION"; fi
git push origin HEAD:refs/heads/master "refs/tags/$TAG"
[[ "$(git ls-remote origin refs/heads/master | awk '{print $1}')" == "$(git rev-parse HEAD)" ]] || fail '未确认远端 master 指向当前提交。'
REMOTE_TAG="$(git ls-remote origin "refs/tags/$TAG" | awk '{print $1}')"
REMOTE_TAG_COMMIT="$(git ls-remote origin "refs/tags/$TAG^{}" | awk '{print $1}')"
REMOTE_TAG_COMMIT="${REMOTE_TAG_COMMIT:-$REMOTE_TAG}"
[[ "$REMOTE_TAG_COMMIT" == "$(git rev-parse HEAD)" ]] || fail '未确认远端版本标签指向当前提交。'

cp "$ARTIFACT" "$PUBLISH_ARTIFACT"
gh release create "$TAG" "$PUBLISH_ARTIFACT" --repo "$REPO" --verify-tag \
  --title "Pi LAN $VERSION" \
  --notes '新增 iPhone 选择问卷同步：支持多题、单选、多选和自定义回答；预览题、来源不兼容与不支持的运行环境仍需在电脑处理。答案通过独立回执通道提交，断线时不会自动重发。需要同时更新电脑扩展和 iOS App。'
REMOTE_DIGEST="$(gh release view "$TAG" --repo "$REPO" --json assets --jq '.assets[] | select(.name == "PiLAN-unsigned.ipa") | .digest')"
[[ "$REMOTE_DIGEST" == "sha256:$SHA" ]] || fail 'Release 附件摘要与本机构建不符。'
VERIFY="$WORK/PiLAN-unsigned.ipa"
gh release download "$TAG" --repo "$REPO" --pattern PiLAN-unsigned.ipa --output "$VERIFY"
cmp "$ARTIFACT" "$VERIFY" || fail 'Release 回下载校验失败。'
printf '\n已发布并回下载核验：%s\nhttps://github.com/%s/releases/tag/%s\nSHA-256: %s\n' "$VERSION (build $BUILD)" "$REPO" "$TAG" "$SHA"
