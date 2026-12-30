#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
template="Resources/GarageBandTemplate.band"
mode=development
architectures=("$(uname -m)")
case "$#:${1:-}" in
    0:) ;;
    1:--release)
        mode=release
        architectures=(arm64 x86_64)
        if [[ ! -s "$template/Alternatives/000/ProjectData" ||
              ! -s "$template/Alternatives/000/MetaData.plist" ||
              ! -s "$template/projectData" ]]; then
            print -u2 "发布构建缺少完整的 GarageBand 工程模板：$template"
            exit 1
        fi
        ;;
    *)
        print -u2 "用法：$0 [--release]"
        exit 2
        ;;
esac
components="$PWD/.build/distribution"
mkdir -p "$components/tmp"
destination="$PWD/dist/KTake.app"
mkdir -p dist
staging="$(mktemp -d "$PWD/dist/.ktake-build.XXXXXXXX")"
trap 'rm -rf -- "$staging"' EXIT
app="$staging/KTake.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
export TMPDIR="$components/tmp"
slices=()
for architecture in "${architectures[@]}"; do
    KTAKE_TARGET_ARCH="$architecture"
    source scripts/toolchain.sh
    slice="$staging/KTake-$architecture"
    stretch_obj="$staging/KTakeStretchBridge-$architecture.o"
    pro_dsp_obj="$staging/KTakeProDSPBridge-$architecture.o"
    xcrun clang++ -arch "$architecture" -mmacosx-version-min=14.0 -O3 -std=c++17 \
        -DSIGNALSMITH_USE_ACCELERATE \
        -IThirdParty/signalsmith-stretch -IThirdParty/signalsmith-stretch/include \
        -c Sources/KTVPro/KTakeStretchBridge.cpp -o "$stretch_obj"
    xcrun clang++ -arch "$architecture" -mmacosx-version-min=14.0 -O3 -std=c++17 \
        -IThirdParty/ktake-pro-dsp \
        -c ThirdParty/ktake-pro-dsp/KTakeProDSPBridge.cpp -o "$pro_dsp_obj"
    xcrun swiftc "${compiler_flags[@]}" -O -whole-module-optimization -module-name KTake \
        -import-objc-header Sources/KTVPro/KTakeStretchBridge.h \
        Sources/KTVPro/*.swift "$stretch_obj" "$pro_dsp_obj" -lc++ -framework Accelerate -framework ScreenCaptureKit -o "$slice"
    slices+=("$slice")
done
xcrun lipo -create "${slices[@]}" -output "$app/Contents/MacOS/KTake"
cp scripts/Info.plist "$app/Contents/Info.plist"
mkdir -p "$app/Contents/Resources/ThirdParty"
hq_model="$PWD/Resources/HQMusetric.mlmodelc"
if [[ -d "$hq_model" ]]; then
    cp -R "$hq_model" "$app/Contents/Resources/HQMusetric.mlmodelc"
else
    print -u2 "构建缺少内置双轨 CoreML 伴奏模型：$hq_model（请先运行 python3 scripts/convert-musetric-coreml.py）"
    exit 1
fi
fast_ktm="$PWD/Resources/KTakeRoFormerTiny.ktm"
if [[ -f "$fast_ktm" ]]; then
    cp "$fast_ktm" "$app/Contents/Resources/KTakeRoFormerTiny.ktm"
else
    print -u2 "构建缺少加密极速伴奏模型：$fast_ktm（请先运行 node scripts/encrypt-ktake-roformer-tiny.cjs）"
    exit 1
fi
fast_medium_ktm="$PWD/Resources/KTakeRoFormerMedium.ktm"
if [[ -f "$fast_medium_ktm" ]]; then
    cp "$fast_medium_ktm" "$app/Contents/Resources/KTakeRoFormerMedium.ktm"
else
    print -u2 "构建缺少加密极速增强伴奏模型：$fast_medium_ktm（请先运行 node scripts/encrypt-ktake-roformer-tiny.cjs）"
    exit 1
fi
plutil -insert KTakeBundledSeparation -bool YES "$app/Contents/Info.plist"
if [[ -f Resources/AppIcon.icns ]]; then
    cp Resources/AppIcon.icns "$app/Contents/Resources/"
    plutil -insert CFBundleIconFile -string AppIcon.icns "$app/Contents/Info.plist"
fi
if [[ -d "$template" ]]; then
    rsync -a --exclude '.DS_Store' "$template" "$app/Contents/Resources/"
fi
if [[ -x "Resources/bin/ffmpeg" ]]; then
    mkdir -p "$app/Contents/Resources/bin"
    cp "Resources/bin/ffmpeg" "$app/Contents/Resources/bin/ffmpeg"
    chmod +x "$app/Contents/Resources/bin/ffmpeg"
fi
if [[ "$mode" == release ]]; then
    # macOS runs 100% native Swift/C++/CoreML with zero AGPL/Go helper binaries.
    cp scripts/distribution/ThirdPartyNotices.txt "$app/Contents/Resources/ThirdParty/"
elif [[ -f Library/catalog.json ]]; then
    mkdir -p "$app/Contents/Resources/SongLibrary"
    rsync -a --exclude '.DS_Store' Library/ "$app/Contents/Resources/SongLibrary/"
fi
identity="${KTAKE_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    # Prefer a stable local Apple Development identity so macOS TCC permissions
    # (Screen Recording / System Audio / Mic) survive across rebuilds instead of
    # being invalidated by a changing ad-hoc CDHash.
    detected_dev_id="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/ {print $2; exit}' || true)"
    if [[ -n "$detected_dev_id" ]]; then
        identity="$detected_dev_id"
    elif [[ "${KTAKE_ALLOW_ADHOC:-0}" == "1" ]]; then
        identity="-"
    else
        print -u2 "错误：未能从钥匙串检测到 Apple Development 签名证书（常见原因：在受限沙盒中运行了 build-app.sh）。"
        print -u2 "为防止 ad-hoc 签名更换 CDHash 导致 macOS「屏幕与系统音频录制」TCC 权限反复失效，已拒绝静默回退。"
        print -u2 "请在可访问登录钥匙串的环境中构建/签名，或确需无证临时签名时显式设置 KTAKE_ALLOW_ADHOC=1。"
        exit 1
    fi
fi
signing=(--force --sign "$identity")
if [[ "$identity" == Developer\ ID* ]]; then
    signing+=(--options runtime --timestamp)
fi
echo "Signing with: $identity"
codesign "${signing[@]}" --entitlements scripts/Entitlements.plist "$app"
codesign --verify --strict --deep "$app"
previous="$staging/Previous-KTake.app"
if [[ -e "$destination" || -L "$destination" ]]; then
    mv "$destination" "$previous"
fi
if ! mv "$app" "$destination"; then
    if [[ -e "$previous" || -L "$previous" ]]; then
        if ! mv "$previous" "$destination"; then
            trap - EXIT
            print -u2 "上一个应用仍保存在 $previous"
        fi
    fi
    exit 1
fi
echo "Built: $destination"
running_pids="$(ps -axo pid=,comm= 2>/dev/null | awk '/\/KTake\.app\/Contents\/MacOS\/KTake$/ {print $1}' | tr '\n' ' ' | sed 's/[[:space:]]*$//' || true)"
if [[ -n "$running_pids" ]]; then
    print -u2 "⚠️  检测到旧版 KTake 进程仍在运行（PID: $running_pids）。"
    print -u2 "   本次构建已替换磁盘上的 $destination；旧进程内发起录屏/系统音频捕获会因 proc_pidpath 失效被 macOS tccd 拒绝。"
    print -u2 "   请退出旧版 KTake 并重新打开新构建的 $destination（无需重新授予录屏权限）。"
fi
