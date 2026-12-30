#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

app="dist/XPinPerfTest.app"
bash ../XPinCore/check-release.sh "$PWD" --package "$app"
if [ ! -d "$app" ]; then
    echo "先运行 ./scripts/build-app.sh 构建应用" >&2
    exit 1
fi

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist")
if [[ "$(plutil -extract XPinBuildChannel raw "$app/Contents/Info.plist")" != release ]]; then
    echo "开发版不能发布，请先用 ./scripts/build-app.sh 构建正式版" >&2
    exit 1
fi
core_version=$(plutil -extract Version raw "$app/Contents/Resources/XPinCoreVersion.plist")
if [[ "$core_version" != "v$(cat ../XPinCore/VERSION)" ]]; then
    echo "应用使用的核心版本为 ${core_version}，请使用对应正式版本的 XPinCore 重新构建。" >&2
    exit 1
fi
arch=$(uname -m)
codesign --verify --strict "$app"
/usr/bin/lipo "$app/Contents/MacOS/XPinPerfTest" -verify_arch "$arch"
resources="$app/Contents/Resources"
/usr/bin/lipo "$resources/hdc" -verify_arch "$arch"
/usr/bin/lipo "$resources/libusb-1.0.0.dylib" -verify_arch "$arch"
test -s "$resources/HDC-Licenses/NOTICE.txt"
cmp LICENSE "$resources/LICENSE.txt"
env -i PATH=/usr/bin:/bin "$resources/hdc" -v
./scripts/check-ios.sh "$app"
base="XPinPerfTest-${version}-${arch}"
work=$(mktemp -d "$PWD/dist/.xpin-package.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/dist" "$work/image"
zip="$work/dist/${base}.zip"
dmg="$work/dist/${base}.dmg"

openssl_bin="${XPIN_OPENSSL:-}"
if [ -z "$openssl_bin" ]; then
    if [ -x /opt/homebrew/bin/openssl ]; then openssl_bin=/opt/homebrew/bin/openssl; else openssl_bin=$(command -v openssl); fi
fi
key="${XPIN_UPDATE_SIGNING_KEY:-}"
if [ -z "$key" ]; then
    key="$HOME/.config/xpinperftest/update-signing-key.pem"
fi
if [ ! -f "$key" ]; then
    echo "缺少更新签名私钥：$key" >&2
    echo "可用以下命令生成：$openssl_bin genpkey -algorithm ED25519 -out \"$key\"" >&2
    exit 1
fi
signed_archive() {
    /usr/bin/ditto -c -k --keepParent "$1" "$2"
    /usr/bin/shasum -a 256 < "$2" | awk '{print $1}' > "$2.sha256"
    "$openssl_bin" pkeyutl -sign -inkey "$key" -rawin -in "$2" -out "$2.sig"
}
signed_archive "$app" "$zip"

/usr/bin/ditto "$app" "$work/image/XPin PerfTest.app"
install -m 644 LICENSE "$work/image/LICENSE.txt"
cat > "$work/image/使用说明.txt" <<TXT
XPin PerfTest ${version}（${arch}，macOS 13 及以上）

安装与首次打开
本应用使用本地签名，未经 Apple 公证。请确认安装包来自以下项目的发布页：
https://github.com/xbwsh/XPinPerfTest/releases
https://gitee.com/xbwsh/XPinPerfTest/releases

1. 将 XPin PerfTest 拖到本窗口中的 Applications（应用程序）快捷方式，复制完成后在「应用程序」中双击打开。
   如果安装在默认位置，也可以在「终端」复制执行以下命令启动：
   open "/Applications/XPin PerfTest.app"
2. 如果 macOS 提示无法验证开发者，且你已核实来源并信任此版本，请打开「系统设置」→「隐私与安全性」，向下滚动到「安全性」。
   也可以在「终端」执行以下命令打开设置页：
   open "x-apple.systempreferences:com.apple.preference.security"
3. 核对被阻止的应用名称为 XPin PerfTest，点击「仍要打开」，再按系统提示确认「打开」。

如果系统提示应用「已损坏」或「将损坏你的电脑」，请停止安装，从项目发布页重新下载并核实文件。不要关闭系统安全保护。
Apple 说明：https://support.apple.com/zh-cn/102445

开源协议为 GNU GPL 3.0。应用内可从「帮助」查看协议。

Android：
- 应用已内置 adb，目标 Mac 无需另装 Android Platform Tools。
- 如需改用其他版本 adb，可设置环境变量 XPIN_ADB=/path/to/adb。
- 手机开启 USB 调试 / 无线调试后即可连接。

iPhone：
- 已内置原生采集组件。首次使用请通过 USB 连接并解锁 iPhone，信任 Mac，开启开发者模式。首次采集可能需要联网准备开发者磁盘映像。

Harmony
- 已内置 HDC 和 USB 运行库，无需安装 DevEco Studio 或 OpenHarmony SDK。可用 XPIN_HDC 指定其他版本的 hdc。
- 开启 USB 调试并授权后查找设备，或在「手动连接 → Harmony」中填写手机显示的 IP 地址和端口。
- 可按应用名、包名选择应用或读取前台应用。测量放电功耗请在 Wi-Fi 连接成功后拔掉 USB 线。

监控和剪辑
- 点击「查找设备」，手动连接目标手机，再选择应用并开始采集。切换 USB 和 Wi-Fi 前请先停止该手机的采集。
- 在 Android、Harmony 的 USB 设备卡片上点「转无线」，必要时经确认后开启手机的 5555 调试端口。已有无线连接时可点「切换」。
- 点设备卡片的「…」确认断开。手动断开后需手动重新连接，采集中意外掉线会尝试恢复原设备。
- 测试记录自动保存，采集中退出时会提醒。退出时会清理 XPin PerfTest 新建的无线连接，保留共享 ADB 和已有的 HDC 连接。
- 默认采集帧率、1% Low 和整机功耗。请在电池放电时核对功耗。功耗卡片显示有效率，未刷新或缺测的值保留为空。
- iPhone 每秒检查电池。等待正常刷新期间，虚线只连接前后两个实测点，均值和导出仅使用真实读数。
- 在「流畅度 → 采集核验」可短时核对三项指标。核验会增加设备负载。iPhone 停止采集后可导入同机同进程的 Instruments 轨迹，导入时需完整 Xcode。
- 在下方的图表区上下滚动，顶部设备信息和选区信息始终可见。默认实时显示全程统计，框选后显示选区统计与起止时间。
- 在曲线上滚动鼠标滚轮可缩放时间轴。拖动下方滑块可平移，拖动滑块两端可调整时间范围，双击恢复全程。
- 设备只上报单电芯功率时可打开「双电芯」，整段记录的功率乘 2。
- 在图表拖出选区后右键删除，换局大厅等时段会从记录中移除。可逐次撤销删除。

更新
- 把 XPin PerfTest 放到「应用程序」或 ~/Applications 后，可在应用内通过「检查更新」自动下载、校验并重启安装（同版本优先 Gitee，失败回退 GitHub）。
- 从 DMG 直接运行或位于桌面/文稿/下载目录时，macOS 不允许自动替换，请先拖入「应用程序」。
TXT
ln -s /Applications "$work/image/Applications"
/usr/bin/hdiutil create -volname "XPin PerfTest" -srcfolder "$work/image" -ov -format UDZO "$dmg" >/dev/null
checker="$PWD/scripts/publish-gitee.sh"
( cd "$work" && "$checker" "$version" --arch "$arch" --check )

# Do not disturb any existing build until all new artifacts validate.
for path in "$zip.sha256" "$zip.sig" "$dmg" "$zip"; do
    target="${path#"$work/"}"
    mv -f "$path" "$target"
    printf '%s\n' "$target"
done
