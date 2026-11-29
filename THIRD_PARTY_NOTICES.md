# 第三方许可说明

本项目的 Apache-2.0 声明不替代下列组件的原始许可。以下源码引用均保留原作者署名；运行时使用的 Apple 系统框架和系统 zlib 由对应系统提供。

## LX Music Mobile

- 作者：lyswhut 及贡献者。
- 来源：[lyswhut/lx-music-mobile](https://github.com/lyswhut/lx-music-mobile)，开发基线 `v1.9.2`，提交 `0669d1b6d419967822ff52ec06e50b9613bfd136`。
- 许可：[Apache-2.0](LICENSE)，并保留 [上游项目协议](docs/UPSTREAM-AGREEMENT.md)。
- 使用范围：LX 音源脚本协议、`user-api-preload.js`、目录接口行为与 QQ 请求签名逻辑等。
- 修改：iOS 原生移植；preload 增加编码、压缩与音质兼容能力和资源限制。相关源码包含原始或修改说明。

## quickjs-wrapper

- 作者：HarlonWang。
- 来源：[HarlonWang/quickjs-wrapper](https://github.com/HarlonWang/quickjs-wrapper)，上游运行时依赖 `wang.harlon.quickjs:wrapper-android:2.4.0` 的 `native/cpp/quickjs_extend_libraries.h`。
- 许可：Apache-2.0，全文见根目录 [LICENSE](LICENSE)。
- 文件：`ios-native/Sources/LXMusicIOSNative/Resources/userapi/console.js`、`date-polyfill.js`。
- 使用方式：提取的 JavaScript 兼容库在 JavaScriptCore 中加载；本项目不打包 QuickJS 引擎或 Android wrapper。

## QQMusicDecoder

- 作者：WXRIW，Copyright (c) 2023 WXRIW。
- 来源：[WXRIW/QQMusicDecoder](https://github.com/WXRIW/QQMusicDecoder)，固定提交 `0e1494194523dd885405812a91ee9b9702bfb30c` 的 `QQMusicDecoder/DESHelper.cs`、`Decrypter.cs`。
- 许可：[MIT 原文](LICENSES/QQMusicDecoder-MIT.txt)。
- 文件：`ios-native/Sources/LXUserApiEngine/LXQQMusicDES.c`、`include/LXQQMusicDES.h`；Swift 调用处为 `KaraokeDecryptor.swift`。
- 修改：直接将 C# 原始实现移植为 C；数组参数、固定宽度无符号运算、输入长度与空指针验证。通过原始 C# 实现生成的独立向量及歌词回归测试核对。
- 开源导出时已移除原工作区中基于 LDDC 的 Swift DES 移植，本仓库不使用该 GPL-3.0-only 实现。MIT 组件保持 MIT 许可，没有改写为 Apache-2.0。

## Temari

- 作者：Temari contributors，Copyright (c) 2025。
- 来源：`lumiliya2009/foo_lxmusic` 提交 `67d9f0c38e0b0aa82e02724c82c6a06ec68d24ae` 的 `bridge/Native/temari/`；其包声明原始项目为 `WorldObservationLog/Temari`。
- 许可：MIT，原文保留在 `ios-native/Native/Temari/LICENSE`；固定文件校验清单为同目录 `UPSTREAM.json`。
- 使用范围：以静态库链接的样本处理实现。原始 Rust 源码未修改；本项目新增构建脚本、带缓冲区边界检查的 C 桥与 Swift 生命周期管理。

## KunYin Apple 媒体处理

- 作者：ikunshare，Copyright (c) 2026。
- 来源：KunYin Desktop v1.1.0 的 `src/main/audio/fairplayMp4.ts`、`appleHls.ts`；`foo_lxmusic` 固定快照作接口与行为对照。
- 许可：MIT，全文见 `LICENSES/KunYin-MIT.txt`。
- 使用范围：`AppleMusicHLS.swift`、`AppleMusicMP4.swift`、`AppleMusicPreparation.swift` 的 HLS/MP4 索引与样本处理约定。
- 修改：Swift 原生实现，增加范围与容量限制、取消、完整 M4A 封装及合成测试。

## 测试资源

`ios-native/Tests/LXMusicIOSNativeTests/Fixtures/` 中的音频为合成测试音，公开的歌词夹具为合成文本及其编码数据；不包含完整商业歌曲或歌词。测试脚本为离线协议夹具，不是实际音源服务。

平台名称、歌曲元数据、接口格式与固定协议常量用于互操作与测试，不表示第三方对本项目的认可或授权。
