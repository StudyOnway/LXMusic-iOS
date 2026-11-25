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

运行时已知限制：JavaScriptCore 不能可靠强制终止脚本内部的无限循环。音源需由用户自行选择信任的脚本。公开源码及本次测试通过不代表所有网络接口、脚本和设备组合均已验收。
