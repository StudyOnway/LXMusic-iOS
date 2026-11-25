# 构建、测试和安装

## 环境

原生应用最低支持 iOS 15。SwiftPM 声明 Swift tools 6.0，macOS 测试最低为 macOS 14。Linux / WSL 测试需系统 zlib 开发文件；Node.js 18+ 用于脚本握手测试，不需要安装 npm 依赖。当前验证版本为 Swift 6.4.1、Node.js 24.22.2。

在 macOS 或 Linux 上按照 [xtool 官方说明](https://github.com/xtool-org/xtool) 配置工具链和 iOS SDK。Windows 请在 WSL 中执行下面的命令。此仓库不分发 Apple SDK、开发者凭据或签名描述文件。

## 主机测试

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

## iOS 构建

在 `ios-native/` 目录执行：

```bash
xtool dev build -c release
```

`xtool.yml` 声明应用 Bundle ID，`InfoPlist.plist` 声明版本、音频后台能力和文件类型。自己签名时，需要按开发者账号配置使用有权签名的 Bundle ID，并保持 `InfoPlist.plist` 中的 URL 名称等标识一致。

完成个人签名配置后，可以生成 IPA：

```bash
xtool dev build -c release --sign --ipa
```

构建输出位于 `ios-native/xtool/`，已被 Git 忽略。通过自己的设备安装工具或 Apple 开发流程安装签名产物。本仓库不附带原维护者的 TestFlight 上传脚本或账号配置。

`Package.swift` 目前通过 xtool 组装应用，直接在 Xcode 中打开 Swift 包不等于已有可运行的 iOS App 工程。

## 真机验收

- 播放、暂停、切歌、自动下一首，以及播放失败后的可读提示。
- 锁屏、后台音频、耳机拔出、蓝牙与 AirPlay 路由变化。
- 音源预览、启用、取消导入、切换和检测。
- 本地音频导入、下载保存、歌单编辑与重新启动后的恢复。
- VoiceOver 的控件名称、阅读顺序、操作和弹窗关闭后的焦点；辅助功能大字体下布局。

以上需要真实设备，编译与主机测试不能代替。

## 再分发

随源码和二进制保留 `LICENSE`、`NOTICE`、`THIRD_PARTY_NOTICES.md`、`LICENSES/` 及上游项目协议。修改衍生文件时标记变更，并提供对应源码和构建说明。不要把第三方音乐内容当作代码许可覆盖的资源发布。
