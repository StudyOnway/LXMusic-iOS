# 上游关系与迁移说明

本项目从 LX Music Mobile 工作区提取原生 iOS 实现，以独立 Git 仓库维护。

| 项目 | 来源 |
| --- | --- |
| 原始上游 | [lyswhut/lx-music-mobile](https://github.com/lyswhut/lx-music-mobile) |
| 工作区原远程 | [mapxn/lx-music-mobile](https://github.com/mapxn/lx-music-mobile)，为上述上游的 fork |
| 上游开发基线 | `v1.9.2` / `0669d1b6d419967822ff52ec06e50b9613bfd136` |
| 本次提取基线 | 原工作区提交 `976c5e4` 加提取时未提交的 iOS 源码与测试修改 |
| 提取日期 | 2026-11-25 |
| iOS 应用版本 | 1.0.0，构建号 7，以 `InfoPlist.plist` 为准 |

新仓库只携带 `ios-native/` 的应用源码、资源、测试、SwiftPM/xtool 配置，以及测试实际依赖的 `tools/smoke-matrix/`。未接入主应用的旧 React Native 桥接协议、占位界面及专属模型与测试已清理；当前原生页面使用的播放状态、无障碍组件，以及 JavaScriptCore 音源脚本兼容能力继续保留。

Android 与 React Native 工程、已经排除在构建之外的旧 headless 验证代码、个人发布脚本、账号配置、构建产物和内部工作记录不进入本仓库。新仓库使用独立初始提交，来源与作者记录由此文件、NOTICE、第三方许可与源码声明保留。

与提取快照相比，本次发布准备的代码变化是：移除 SwiftPM 中已不再随仓库提供的旧验证资源排除项，将歌词 DES 实现换为直接来自 MIT 原始项目的 C 移植，加入对应头文件导出，补充上游修改标记，并将完整真实歌词夹具替换为合成数据。应用现有功能保持不变。

同步上游时先核对协议与适用许可证，再将需要的行为移植到原生实现，并运行相应测试。请不要把本仓库的版本号或发行包描述成上游官方发布。

## 2026-11-26 原生功能更新

本次更新以独立仓库 `4cff91d` 为基线，只移植原生歌曲无障碍操作、资料库、分享、音质匹配和自然过渡相关改动，保留本仓库既有的 MIT DES 实现、合成歌词夹具、许可和来源声明。未导入原工作区的 Android、React Native 工程或 Git 历史。详细变更见 `RELEASE-NOTES-1.0.0-7.md`。
