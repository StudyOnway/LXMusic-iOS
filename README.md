# LX Music iOS

基于 LX Music Mobile 上游能力开发的原生 iOS 音乐播放器，使用 Swift、SwiftUI、AVFoundation 和 JavaScriptCore，支持 iOS 15 及以上。

这是独立维护的 iOS 衍生项目，**不是 LX Music 官方发布的 iOS 版本**。感谢 [lyswhut/lx-music-mobile](https://github.com/lyswhut/lx-music-mobile) 及其贡献者。本仓库遵循上游 Apache-2.0 许可，并保留其项目协议和第三方声明。

本仓库提供源码。客户端负责目录信息和播放，播放地址解析始终由用户导入的 LX 音源脚本及其后端完成；仓库不提供解析服务、音乐文件或账号凭据。可直接导入自己的本地音频。

## 功能

- 酷我、酷狗、QQ 音乐、网易云音乐、咪咕与 Apple Music 目录的搜索、榜单、公开歌单。
- 单站与聚合共用搜索历史、歌曲／专辑／艺人分类和详情导航；聚合保守去重，保留不同版本及各站分页重试。
- LX 音源及已适配的 CeruMusic v1 单文件取链脚本支持文件或链接导入、预览确认、启停、排序和可用性检测。
- 原生在线播放、队列、播放模式、定时暂停、后台音频、锁屏控制与 AirPlay。
- 本地音频导入后立即播放，按站点、歌曲和音质复用本地下载，支持歌单及专辑管理。
- 主页“更多选项 → 下载管理”统一管理单曲和专辑的下载队列、进度、暂停、取消与重试；支持重新添加缺失文件和升级已下载歌曲的音质。
- 歌词以独立全屏页面浏览，支持复制、翻译、分享及下载原始 LRC；自然过渡提前向脚本请求下一首资源并预缓冲，淡入淡出可独立开启，支持可选首尾静音处理。
- 首页歌单克隆、歌曲分享直链，以及统一的 VoiceOver 歌曲动作。
- 播放音质详情，包括可读取的编码、采样率、位深、文件大小与输出设备信息。
- VoiceOver 操作、大字体布局、焦点恢复与系统分享入口。

各站点接口、音源能力和设备解码支持会影响实际可用功能。音源声明的质量档位不等于实际输出质量。

播放过渡的实现与验证边界见 [播放行为说明](docs/PLAYBACK-TRANSITIONS.md)。Apple Music 目录与默认的订阅播放使用官方 MusicKit，可在「设置 → 音源」切换为已选音源。签名 App ID 需启用对应服务，配置、范围和真机验证边界见 [Apple Music 接入](docs/APPLE-MUSIC.md)。目录接入不代表用户脚本支持 Apple 歌曲直接播放，聆澜与 ikun 的核对结果见 [音源支持调研](docs/SOURCE-COMPATIBILITY.md)。汽水目录仍处于 [数据调研](docs/CATALOG-RESEARCH.md) 阶段。

## 获取与构建

**macOS 可以直接使用本机 Xcode 的 Swift 工具链和 iOS SDK 原生编译本项目。** Ubuntu / Linux 是另一条交叉编译路径；Windows 可通过 WSL 使用这条路径。项目不依赖 Ubuntu。

在 Mac 上先安装并初始化完整 Xcode，再安装 xtool 和供脚本测试使用的 Node.js：

```bash
brew install xtool-org/tap/xtool node
xcrun --sdk iphoneos --show-sdk-path
xcrun swift --version
```

随后获取源码、测试并构建 iOS 应用：

```bash
git clone https://github.com/3502408704/LXMusic-iOS.git
cd LXMusic-iOS/ios-native
swift test
xtool dev build -c release
```

最低运行系统为 iOS 15；**编译完整 iOS 应用需包含 iOS 26 或更新 SDK 的 Xcode / 工具链**，因为源码使用了受系统版本判断保护的 iOS 26 界面 API。`Package.swift` 的 Swift tools 6.0 声明不代表任意 Swift 6.0 / 旧版 Xcode 都能编译当前 UI。

macOS 版本需同时满足所用 Xcode 和包内 macOS 14 测试目标的要求；Node.js 18+ 用于脚本协议测试。Ubuntu / WSL 需另外配置 Swift 工具链、系统 zlib 和用于交叉编译的 iOS SDK。当前实际验证环境为 Ubuntu 24.04 / WSL、Swift 6.4.1、Node.js 24.22.2；macOS 步骤已核对 xtool 官方文档，本次未在 Mac 上实测。

详细的 macOS 与 Ubuntu 步骤、签名和 Xcode 工程说明见 [构建、测试和安装](docs/BUILDING.md)。`swift test` 运行主机测试，`xtool dev build` 使用平台工具链组装 iOS App；签名安装需使用自己的 Apple 开发者配置。

## 目录

| 路径 | 内容 |
| --- | --- |
| `ios-native/Package.swift` | SwiftPM 包与资源声明 |
| `ios-native/Sources/LXMusicIOSNative/` | SwiftUI 界面、目录、播放、资料库与音源管理 |
| `ios-native/Sources/LXUserApiEngine/` | JavaScriptCore 宿主、zlib 桥和歌词解码 |
| `ios-native/Tests/` | 原生回归测试与离线夹具 |
| `tools/smoke-matrix/` | 原生测试调用的 Node.js 音源协议工具 |
| `docs/` | 构建说明、来源与验证记录 |
| `LICENSES/` | 第三方组件许可原文 |

应用入口为 `ios-native/Sources/LXMusicIOSNative/LXMusicIOSNativeMain.swift`。本仓库仅包含独立原生 iOS 应用及其必要工具，不需要 React Native、Android 工程、npm 安装或 CocoaPods。

## 使用说明

1. 安装自己签名的构建，打开应用。
2. 使用系统文件分享导入本地音频，或在音源管理中导入自己信任的 LX 脚本。
3. 对音源确认预览后选择启用，再搜索歌曲并播放。
4. 在资料库管理本地文件和专辑；歌单通过主页的歌单管理入口操作。播放页的「歌词」开关切换封面和滚动歌词。歌曲行的「歌词」操作可在点播前打开独立歌词页。播放页还提供队列和音质参数。
5. 在主页“更多选项 → 下载管理”查看和操作下载任务。当前任务列表保留在本次应用会话中；暂停后继续会重新下载当前曲目，已经入库的歌曲保留。该实现不提供应用退出后的后台传输或字节级断点续传。

音源脚本会执行 JavaScript 并可发起网络请求。只导入信任的脚本；不要在 Issue 中上传带密钥的脚本、完整临时播放链接或个人资料。当前运行时对网络、日志、计时器等设有限额，但无法可靠强制终止脚本内部的无限循环。

## 参与贡献

请在 [本仓库 Issues](https://github.com/3502408704/LXMusic-iOS/issues) 反馈 iOS 问题，说明系统版本、应用版本、复现步骤、预期和实际结果。日志需要脱敏。iOS 衍生版本的问题由本仓库维护者处理。

提交修改前运行 `cd ios-native && swift test`。修改界面或音频行为时，同时验证真实 iPhone 上的 VoiceOver、大字体、后台播放和音频路由。不要提交签名证书、描述文件、IPA、账号密钥、用户脚本或原始诊断日志。贡献沿用本项目许可，第三方代码需保留其原始许可和来源。

## 许可与致谢

- 项目源码以 [Apache License 2.0](LICENSE) 发布；原作者与贡献者的权利和署名予以保留。
- 上游 README 另有补充项目协议，本项目保留并遵循其声明，原文见 [上游项目协议](docs/UPSTREAM-AGREEMENT.md)。不能仅凭 GitHub 的许可证标签忽略这份文件。
- [NOTICE](NOTICE) 与 [第三方许可说明](THIRD_PARTY_NOTICES.md) 记录来源、改动和适用范围。MIT 组件继续保留 MIT 许可。
- 平台名称、商标、封面、歌词及音频属于各自权利人，源码许可不授予这些内容的使用权。请尊重版权、支持正版，并遵守服务条款及适用法律。

更多来源信息见 [上游关系与迁移说明](docs/UPSTREAM.md)，本次验证结果见 [验证记录](docs/VALIDATION.md)。
