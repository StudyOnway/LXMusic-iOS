# 构建、测试和安装

## 选择构建环境

**macOS 可以在本机原生编译本项目的 iOS 应用。** Ubuntu / Linux 使用交叉编译工具链，Windows 可通过 WSL 使用 Ubuntu。Ubuntu 是当前维护时使用的环境，并非项目依赖。

| 环境 | 编译器与 iOS SDK | 应用构建入口 |
| --- | --- | --- |
| macOS | 本机完整 Xcode 提供的 Apple Swift 工具链和 iOS SDK | `xtool dev build -c release` |
| Ubuntu / Linux | Linux Swift 工具链，加 xtool 配置的 Darwin / iOS SDK | `xtool dev build -c release` |
| Windows + WSL | 在 WSL 的 Ubuntu 中使用上一行的环境 | 在 WSL 内运行相同命令 |

运行和编译的版本要求不同：

- 应用最低运行系统为 iOS 15。
- 编译当前完整 UI 需要 **iOS 26 或更新 SDK**。例如 `MusicChrome.swift` 使用 `glassEffect`；`#available(iOS 26.0, *)` 负责旧设备上的运行回退，编译器仍需认识该 API。
- `Package.swift` 的 Swift tools 6.0 是包清单版本下限；实际工具链还需满足所用 xtool 版本和 iOS SDK 的要求。
- macOS 主机需满足所选 Xcode 的系统要求；包内 macOS 测试目标最低为 macOS 14，这不意味着 macOS 14 能安装任意新版 Xcode。
- Node.js 18+ 用于脚本握手测试，不需要安装 npm 依赖。Linux 还需系统 zlib 开发文件。

本次实测为 Ubuntu 24.04 / WSL、Swift 6.4.1、Node.js 24.22.2；测试与 iOS 编译结果见 [验证记录](VALIDATION.md)。macOS 步骤依据 xtool 官方文档与本项目配置整理，本次未在 Mac 上实测。

## macOS 原生构建

### 准备 Xcode 与工具

安装包含 iOS 26 或更新 SDK 的完整 Xcode，启动一次并完成组件安装与许可确认。仅安装 Command Line Tools 不包含所需的 iOS SDK。

检查当前工具链：

```bash
xcode-select -p
xcrun --sdk iphoneos --show-sdk-path
xcrun swift --version
```

如果选中的目录仍是 Command Line Tools，或者不是要使用的 Xcode，可按实际安装位置切换：

```bash
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
```

使用 Homebrew 安装 xtool 和 Node.js：

```bash
brew install xtool-org/tap/xtool node
xtool --help
node --version
```

未使用 Homebrew 时，按 [xtool 的 macOS 安装说明](https://github.com/xtool-org/xtool/blob/main/Documentation/xtool.docc/Installation-macOS.md) 安装并将命令加入 `PATH`。

### 编译 iOS App

```bash
git clone https://github.com/3502408704/LXMusic-iOS.git
cd LXMusic-iOS/ios-native
swift test
xtool dev build -c release
```

这条路径使用 Mac 本机的 Xcode 工具链和 SDK，无需启动 Ubuntu、WSL 或 Linux 虚拟机。未带 `--sign` 的命令用于编译未签名 `.app`；设备安装的签名步骤见下文。

### 在 Xcode 中使用源码

可以在 Xcode 中打开 `ios-native/Package.swift` 阅读、编辑 Swift 包，并使用适合的主机测试目标。仓库当前提供的是 SwiftPM 包和 `xtool.yml`，没有独立 `.xcodeproj` / `.xcworkspace` App 工程；打开包后不会自动得到可直接按 Run 安装到 iPhone 的 App target。

当前完整 iOS App 的打包入口是 `xtool dev build`，它在 macOS 上调用原生 Apple 工具链。如需改为纯 Xcode 工程管理，还需另行配置 App target、入口、资源、Info.plist 和签名；本仓库未提供这项集成。

## Ubuntu / Linux 交叉编译（可选）

按照 [xtool 的 Linux / Windows 安装说明](https://github.com/xtool-org/xtool/blob/main/Documentation/xtool.docc/Installation-Linux.md) 安装匹配的 Swift 工具链与 xtool，并使用自己从 Apple 获取的 Xcode 包配置 Darwin / iOS SDK。请使用该文档要求的工具链和 SDK 组合；包清单声明的版本下限不能代替交叉编译工具链要求。

Ubuntu 的主机测试需 zlib 开发包：

```bash
sudo apt-get install zlib1g-dev
```

安装 Node.js 18+ 后，根据 xtool 官方说明完成本地配置，并检查工具链：

```bash
swift --version
node --version
xtool setup
swift sdk list
```

`xtool setup` 的账号与 SDK 输入只在自己的本地环境完成。仓库不分发 Apple SDK、账号凭据或签名描述文件。配置完成后，在仓库根目录执行：

```bash
cd ios-native
swift test
xtool dev build -c release
```

Windows 用户在 WSL 内执行这组 Linux 命令；若还需从 WSL 连接真实设备，另外按 xtool 官方说明配置设备访问。

## 主机测试

Apple 媒体准备依赖项目自带的 Temari Rust 源码。首次构建前安装 Rust 1.85.1，在仓库根目录运行 `bash tools/build-temari.sh host`；iOS 设备构建前安装 `aarch64-apple-ios` 标准库并运行 `bash tools/build-temari.sh ios`。完整步骤与架构范围见 [原生库说明](../ios-native/Native/Temari/README.md)。库产物位于忽略目录，缺失时 Swift 链接会失败。

在仓库根目录执行：

```bash
cd ios-native
swift test
```

如果 WSL 挂载盘上的构建较慢，可以将构建缓存放到 Linux 文件系统：

```bash
swift test --scratch-path "$HOME/.cache/lxmusic-ios-tests" --jobs 4
```

检查输出中的 skipped 数量。依赖 Apple 框架的条件分支在 Linux 上不执行；Node.js 不可用时相关用例也会跳过。联网测试默认关闭，如需主动查询平台接口，可单独运行：

```bash
LX_CATALOG_LIVE=1 LX_LIVE_LYRICS=1 swift test
```

这些测试会访问第三方服务，受网络、地区、接口变化和限流影响。默认离线测试通过不代表在线服务始终可用。

## 签名、IPA 与设备安装

`xtool.yml` 声明应用 Bundle ID，`InfoPlist.plist` 声明版本、音频后台能力和文件类型。自己签名时，需要按开发者账号配置使用有权签名的 Bundle ID，并保持 `InfoPlist.plist` 中的 URL 名称等标识一致。

在所选环境通过 `xtool setup` 配置自己的开发者身份。macOS 直接使用本机 Xcode SDK；Linux 还需完成上述 SDK 配置。凭据留在本地，不写入源码、`xtool.yml` 或 Git 提交。

完成个人签名配置后，在 `ios-native/` 目录生成 IPA：

```bash
xtool dev build -c release --sign --ipa
```

构建输出位于 `ios-native/xtool/`，已被 Git 忽略。通过自己的设备安装工具或 Apple 开发流程安装签名产物。本仓库不附带原维护者的 TestFlight 上传脚本或账号配置。

## 真机验收

- 播放、暂停、切歌、自动下一首，以及播放失败后的可读提示。
- 锁屏、后台音频、耳机拔出、蓝牙与 AirPlay 路由变化。
- 音源预览、启用、取消导入、切换和检测。
- 本地音频导入、下载保存、歌单编辑与重新启动后的恢复。
- VoiceOver 的控件名称、阅读顺序、操作和弹窗关闭后的焦点；辅助功能大字体下布局。

以上需要真实设备，编译与主机测试不能代替。

## 再分发

随源码和二进制保留 `LICENSE`、`NOTICE`、`THIRD_PARTY_NOTICES.md`、`LICENSES/` 及上游项目协议。修改衍生文件时标记变更，并提供对应源码和构建说明。不要把第三方音乐内容当作代码许可覆盖的资源发布。
