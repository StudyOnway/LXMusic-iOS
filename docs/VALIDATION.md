# 独立 iOS 仓库验证记录

验证日期：2026-11-25。环境：Windows / Ubuntu 24.04 WSL，Swift 6.4.1，Node.js 24.22.2。验证对象为本独立仓库的原生应用与工具。

| 检查 | 结果 |
| --- | --- |
| 原生测试 `swift test` | 535 项，12 项联网用例跳过，0 失败 |
| iOS release 构建 `xtool dev build -c release` | 成功，生成 arm64 `.app` |
| MIT 解码移植的原夹具兼容测试 | 原始歌词相关测试 28 项，0 失败；随后将公开夹具替换为合成数据 |
| 解码独立对照 | 512 个数据块与原始 MIT C# 实现一致；原地解码与非法输入检查通过 |
| C 编译与运行检查 | `-Wall -Wextra -Werror` 编译通过；AddressSanitizer / UndefinedBehaviorSanitizer 检查通过 |
| Git 差异格式 | `git diff --cached --check` 通过 |

完整原生测试覆盖替换后的 MIT 解码实现、合成歌词夹具、原生脚本握手工具，以及提取时工作区包含的流媒体元数据改动。

公开夹具使用原始 MIT C# 实现生成密文，Swift 回归测试同时检查固定输入向量、错误长度、空指针及原地解码。旧的商业歌词文本、对应完整密文及真实接口访问值不进入初始提交。

本次为源码开源发布。iOS 构建未签名，未上传 App Store Connect / TestFlight；没有执行真机 VoiceOver、AirPlay、后台播放或实际出声验收。Linux 条件编译不会执行仅限 Apple 框架的测试分支。

## 公开仓库凭据复查

2026-11-25 对公开仓库的完整历史进行复查。检查时远程只有 `main` 分支、初始提交 `d601fdfb13638d7c8782ccaab548c5a06e617c4b`，无标签、Release 附件或 Actions 构建附件；GitHub API 返回的提交与本地一致。

| 证据 | 结论与处理 |
| --- | --- |
| 官方 Gitleaks 8.30.1，下载包 SHA-256 与官方校验文件一致；扫描 `--all --full-history`，启用解码与归档检查，输出完全脱敏 | 扫描 1 个提交、约 1.44 MB，0 命中 |
| 全部 191 个受跟踪文件与历史路径 | 未发现签名私钥、证书、描述文件、环境凭据文件、IPA 或个人发布脚本；原工作区历史未导入 |
| `user-api-preload.js` 的 `privateKeyStart` / `privateKeyEnd` | 只有 PEM 格式标记字符串，无私钥数据；保留协议功能 |
| 歌词测试的 `fixture-access-key`，以及歌曲解码固定常量 | 合成测试值或公开格式常量，不是 Apple 构建或发布凭据；保留测试与互操作功能 |

该结论表示在已扫描的公开历史与已核对位置未发现构建或发布凭据，不是对所有未知秘密格式的绝对保证。现有 `.gitignore` 已排除 `.p8`、`.p12`、`.pfx`、`.pem`、`.key`、描述文件、`.env`、IPA 和构建产物；之后的提交仍需维持这些边界。

## macOS 构建说明核对

已根据 xtool 官方 macOS 安装文档及其 `BuildSettings.swift` 核对：macOS 直接通过 `xcrun` 选择本机 Apple Swift 工具链，并使用 Xcode 提供的 iOS SDK，不要求 Ubuntu。构建文档新增 macOS 准备、编译、签名和 Xcode 工程边界说明，Ubuntu / WSL 另列为可选路径。

本次仅修改文档，检查 Markdown 相对链接和 Git 差异格式；未重复执行应用测试或编译，也未把此前的 Ubuntu 编译结果写成 macOS 实测结果。

运行时已知限制：JavaScriptCore 不能可靠强制终止脚本内部的无限循环。音源需由用户自行选择信任的脚本。公开源码及本次测试通过不代表所有网络接口、脚本和设备组合均已验收。

## 2026-11-26 原生功能更新

本次以独立仓库 `4cff91d` 为基线合入歌曲无障碍操作、资料库和分享改进、按音质匹配本地文件、歌词默认显示及自然过渡。保留已有 MIT DES 实现和合成歌词夹具；应用版本为 1.0.0（7）。

| 检查 | 结果 |
| --- | --- |
| 完整原生测试 `swift test` | 558 项，546 项通过、12 项需显式启用的联网用例跳过，0 失败 |
| 本地发布工具回归测试 | 11 项通过；工具和签名配置不进入公开仓库 |
| iOS Release 编译 | `xtool dev build -c release` 成功，生成 arm64 应用 |
| App Store 签名与上传前校验 | 版本、描述文件、分发证书、签名、资源哈希、图标及 SDK 元数据校验通过 |
| 本地工程清理 | 移除 Android、React Native、旧 headless 工程及对应 JavaScript 构建产物；保留原生测试使用的 smoke-matrix 工具 |

Linux 测试不会执行仅限 Apple 框架的分支。本次尚未进行真机 VoiceOver、实际切歌间隙、弱网、AirPlay 或后台播放验收；自然过渡为提前解析和预缓冲后顺接，不保证任意音源与网络条件下都没有等待。

### TestFlight 发布核验

2026-11-26 09:46（UTC+08:00）通过 App Store Connect API 独立回读确认：

| 项目 | 结果 |
| --- | --- |
| 版本 | 1.0.0（7） |
| 应用源码提交 | `900d6c6866c4fd2f35184da1e51902c7dc3ad5bb` |
| Apple 处理状态 | `VALID` |
| 外部测试状态 | `IN_BETA_TESTING`，已加入原有外部测试组 |
| 简体中文测试内容 | 保留上一版内容并追加本次日志，共 1473 字，服务端回读逐字一致 |
| 构建一致性 | IPA 哈希及清单中的全部应用源码文件哈希匹配 |
| 中间构建 6 | 未加入外部测试组；本次最终发布构建为 7 |

发布 IPA 的 SHA-256 为 `151317af914d85602f36672f5aadb51f50ac5eebe12ddcfe987be8d5193aca5b`。更新内容见 [1.0.0（7）更新说明](RELEASE-NOTES-1.0.0-7.md)。签名材料、IPA、API 回执和本地发布工具均不进入公开 Git 历史。
