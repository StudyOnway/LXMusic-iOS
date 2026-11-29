# Apple Music 音源支持核对

核对日期：2026-11-27。第一轮为实际 ikun LX 脚本与公开资料调研；第二轮收到 CeruMusic 版本后，核对作者客户端并补齐 Ceru v1 运行桥及 `am` 声明接纳。未新增购买入口、账号登录或内置解析服务。

## 结论

| 对象 | 本次证据 | Apple Music 直接播放支持 |
| --- | --- | --- |
| 用户提供的聆澜 LX 脚本 | 下载后静态检查，名称“聆澜音源(赞助版)[永久]”，版本 v9.0.1；下发 `MUSIC_QUALITY` 只有 `kg/kw/mg/qs/tx/wy` | 该脚本没有 `am` 或 Apple 站点声明，处理器拒绝未声明的 source；未证明其他账号方案或未来版本同样如此 |
| 用户随后提供的 ikun LX 脚本 | 实际下载版本 v27，声明 `git/kg/kw/tx/wy`；原始脚本经现有 preload 取得酷我 URL；同域后端识别 Apple 请求但本次未成功取链 | LX 接口已确认；脚本未声明 `am`，Apple 播放仍未验证，不能由其他客户端支持直接推定 |
| 用户提供的 ikun CeruMusic 脚本 | 实际下载版本 v27，导出 `pluginInfo/sources/musicUrl`，声明 `kg/kw/tx/wy`；新增运行桥后原始脚本取得酷我 URL | 该版本也未声明 `am`；不能由运行桥成功推定 Apple 播放成功 |
| KunYin Desktop | 作者公开 README 与 Apple Provider 源码明确存在 `am` 站点与搜索、专辑、艺人和歌词路径 | 证明该独立客户端有 Apple 实现；未验证具体卡密权益、在线可用性或本项目 LX 脚本兼容性 |

聆澜脚本的站点来自 `Object.keys(MUSIC_QUALITY)`，逐站注册 `actions: ["musicUrl"]`；处理器在网络请求前检查 `MUSIC_QUALITY[source]`。因此，即便描述写“支持所有平台”，也不能据此判为支持 Apple。脚本未声明 `lyric` 动作。`qs` 是额外站点声明，不能把它当作 Apple 或自动加入本项目目录。

第一轮对聆澜只请求脚本下载地址，未执行它，未调用音乐解析或更新检查端点。提供的访问密钥未写入源码、文档或测试；本地检查副本已隐藏密钥，位于 Git 忽略的 `local/` 下。后续 ikun 检查的网络范围见下文。

## 对当前 iOS 项目的影响

官方 MusicKit 接入的是目录资料。现有播放器继续依赖用户脚本返回的媒体地址。目录能搜索到 Apple 歌曲，不代表当前脚本能直接播放它；已有自动换源若成功匹配到其他站点，只能视为其他站点的播放结果。

本项目未添加 KunYin 的独立取链、解密或私有后端协议。`am` 是新增目录的内部标识，不能据此声称存在统一 LX Apple 协议。后续实际脚本核验已完成，结果如下；实际 Apple 播放仍待成功响应与设备验证。

## ikun v27 实际脚本核验

用户第一轮要求先研究这条音源，当轮没有修改应用、预加载器、播放流程或用户脚本。下列“当前”均指第一轮检查时状态；第二轮实现变化见后文。结论只适用于对应下载内容及请求时的服务状态，不推断其他卡密、版本或地区。

### 脚本契约

下载内容为 3,823 字节的明文 JavaScript，元数据名称为 `ikun音源[赞助][周卡]`，作者 `ikunshare`，版本 `v27`。入口使用 LX `globalThis.lx` 的 `on(EVENT_NAMES.request, ...)`、`send(EVENT_NAMES.inited, ...)` 和 `request`，不是另一个客户端插件格式。脚本声明扩展站点及扩展音质；“使用 LX 接口”不意味着任意 LX 宿主接纳所有扩展。

| 站点 | 声明音质 | 当前 iOS preload 接纳 |
| --- | --- | --- |
| `git` | `128k / 320k / flac` | 否 |
| `kg` | `128k / 320k / flac / flac24bit / hires / atmos / master` | 是，全部声明档位 |
| `kw` | `128k / 320k / flac / flac24bit / hires` | 是，全部声明档位 |
| `tx` | `128k / 320k / flac / flac24bit / hires / atmos / atmos_plus / master` | 是，全部声明档位 |
| `wy` | `128k / 320k / flac / flac24bit / hires / atmos / master` | 是，全部声明档位 |
| `am` | 未声明 | 否，preload 的站点表本身也没有 `am` |

所有声明站点仅支持 `musicUrl`。取链向同域 `/music/url` POST JSON `{source, musicId, quality}`，密钥放在 `X-Api-Key` 请求头，歌曲 ID 取 `musicInfo.hash ?? musicInfo.songmid`；`quality` 原样来自 `info.type`。成功条件为业务码 `200`，脚本仅返回 `body.url` 字符串；`403/429/500` 等转为错误。脚本只检查 `action`，没有检查 `source` 是否在自己的声明表内，所以单凭未声明 `am` 不能断言后端不支持 Apple。

脚本启动时另外请求 `/script/lxmusic` 检查更新，有更新时发 `updateAlert`。其 `lyric` 请求会返回 `action not support`，未实现搜索、目录、歌词或音频解码。

### Apple 能力与 `git` 的含义

作者 `ikun-music-desktop` 固定提交 `50724c4a0b5146ecbe4bb9b76f70f29e5332511c` 的 `src/renderer/utils/musicSdk/git/` 从 GitCode 曲库元数据生成 `gitcode_…` 歌曲 ID，取曲库文件地址；其 preload 也将 `git` 单独声明。这里没有 Apple ID 映射依据，不能把 `git` 改名成 `am`。

作者 `kunyin-desktop` 固定提交 `fedb737e666d75b90394908f3394726c3ed3f984` 确实包含独立的 Apple 实现：

- `src/main/providers/am/index.ts`：目录请求使用 `source: am`，包括 `/music/search`、专辑、艺人和歌词接口。
- `src/common/constants.ts` 与 `src/main/providers/getUrl.ts`：播放使用同域 `/app/getUrl`，发送 `platform: apple`、歌曲 ID、音质及 `authst`，和 LX 脚本的 `/music/url` 契约有区别。
- `src/common/types/provider.ts`、`src/main/audio/appleMusic.ts` 与 `appleHls.ts`：保留并消费 `kind: apple-hls`、`adamId`、`keyEndpoint` 等字段，包含专门的加密分片处理流程。这里只核对接口结构，没有运行该流程、请求密钥或下载音频。

这些代码证明作者有 Apple 专用实现；不能证明当前 LX 卡密的全部权限、所有音质可用，或 `/music/url` 成功时一定返回同一种媒体格式。

### 验证记录与证据链

| 证据 | 观察结果 | 对适配的含义 |
| --- | --- | --- |
| 原始脚本静态检查及离线声明检查 | `git/kg/kw/tx/wy`，全部仅 `musicUrl` | 确认 LX 接口及实际声明；未声明 `am` |
| 原始脚本 + 项目真实 preload / console 的 Node 冒烟 | 初始化成功，接受 `kw/kg/tx/wy`；联网酷我 `128k` 探针业务成功，得到酷我域名的音频 URL，未读取音频 | 已验证常规站点的脚本执行与取链；这是 Node 桥检查，不是真机 JavaScriptCore 或出声验收 |
| 离线模拟 `am` 的请求及含附加字段的成功响应 | 处理器能原样转发 `am`、Apple ID、音质，但最终只返回 URL；`kind/adamId/keyEndpoint/codec` 均未传回宿主 | 证明脚本处理器与声明表的区别；附加字段丢失已由断言验证，模拟响应不代表线上返回了这些字段 |
| 同域 `/music/search`，`source=am`，关键词“晴天”，1 项 | HTTP 200、业务 `code=500`，消息为 Apple 上游 429 / Too Many Requests / Request is forbidden | 后端存在识别 Apple 的处理路径；本次目录服务失败，未对该请求重试 |
| 同域 `/music/url`，`source=am`、`quality=320k`、ID `536115195` | HTTP 200、业务 `code=500`，消息“Apple Music 内容不存在” | 未取得 Apple URL；样本 ID 来自 Apple 台湾 iTunes 目录的周杰倫《七里香》，地区或后端内容状态可能影响结果，不能推广成全部 Apple 歌曲不可用 |
| 项目 `user-api-preload.js` 与 `MusicScriptSession.swift` | preload 白名单没有 `am`，会话按初始化能力决定能否发出请求；musicUrl 回包只接 URL 字符串 | 即使脚本后续声明 `am`，客户端也需补齐能力接纳；若媒体依赖附加信息，单改站点表仍不足 |

离线验证还断言了酷狗优先使用 `hash`、歌词动作被拒绝。普通在线探针复用 `tools/smoke-matrix/smoke-matrix.cjs`；声明层与运行层分开记录。离线启动时更新检查因禁网产生拒绝，初始化仍成功；不能将此离线拒绝误判为音源不可导入。

联网范围限于脚本下载、公开作者源码、Apple 公开目录查询、一次酷我取链、一次 Apple 搜索和一次 Apple 取链；原始脚本的在线冒烟启动了其更新检查，未取得更新提示，未确认更新检查完成。未调用 `/app/getUrl` 或密钥接口，未下载播放地址的音频数据。原始凭据及临时材料留在系统临时目录；脱敏脚本、断言和结果摘要留在 Git 忽略的 `local/source-research/`，不提交第三方脚本或密钥。

### 后续适配边界

保留官方 MusicKit 目录及 Apple 原始 ID。接入前需要一个实际成功的 Apple 取链样本来确定返回的是可直接交给 AVPlayer 的 URL，还是依赖额外授权和媒体处理的资源；当前两次失败响应没有提供这个答案。声明层需由脚本提供 `am` 的真实音质集合，客户端再接纳对应 source/action，不能把其他站点的音质集合或 `git` ID 直接套给 Apple。

如果确认返回普通可播放 URL，改动可集中在 preload 的 `am` 支持和现有协议回归；如果依赖 KunYin 的附加媒体字段，需先明确脚本与宿主之间的扩展契约及原生播放方式，不能将其当成“增加一个站点名称”完成。当前研究结论不等于 Apple 播放已适配。

## 第二轮：CeruMusic v1 运行桥与 KunYin 对照

新链接下载的是 4,975 字节、同名 v27 的 CeruMusic **v1** 单文件插件。与 LX 版本相比，它使用 `cerumusic.request` 的 Promise 形式和 `NoticeCenter`，最终通过 `module.exports = { pluginInfo, sources, musicUrl }` 导出；取链仍然调用 `/music/url`，成功只返回 URL 字符串。歌曲 ID 增加 `musicInfo.id` 兜底，并在请求前检查站点和音质。其声明仅有 `kg/kw/tx/wy`，既没有 `git` 也没有 `am`。

对照依据为 CeruMusic 作者仓库 `timeshiftsauce/CeruMusic` 提交 `3d2afe3ff7c303f89a548a7dbdacabc09c2a4085` 的 `docs/guide/CeruMusicPluginHost.md`。该文档明确属于 v1；当前仓库的 v2/v3 插件有不同的打包、权限和激活接口，本次不把它们视为兼容格式。

### 已实现的运行机制

- preload 识别同时出现 `cerumusic` 与 `module.exports =` 标记的 v1 脚本，返回带局部 `module/cerumusic` 参数的执行包装；原始代码仍保留在 `lx.currentScriptInfo.rawScript`。LX 脚本返回原始执行文本。原生 JavaScriptCore、测试 harness 和冒烟工具使用同一返回文本，避免各自维护不同加载流程。
- 完整执行脚本后再验证导出对象及站点音质数组，注册 `musicUrl` 并初始化。导出后继续执行失败时，不提前发送初始化成功。`module` 不暴露为 LX 全局变量，也不提供 Node `require`、文件或进程能力。
- Promise 与回调式 `cerumusic.request` 都复用现有 LX 网络桥；JSON 字符串 body、请求头、状态码、错误、超时和重定向参数沿用原生 HTTP 处理与资源限制。业务失败继续由插件抛出，经过现有播放错误路径呈现。
- `NoticeCenter('update')` 转为已有的更新提示事件，受现有一次性、偏好及 URL 校验约束；错误及普通通知记入已有日志。此版本在错误通知后自行抛错，应用仍显示对应取链失败。没有新增任意插件弹窗或帮助文案。
- LX 和 Ceru 共同的支持表增加 `am`，只接纳脚本明确声明的动作和现有已知音质标签。未声明 `am` 时不添加能力，不从其他站点复制音质，不把 GitCode ID 当 Apple ID。Ceru 桥本轮只注册 `musicUrl`；不宣称完整实现 v1 的 Buffer、工具集、歌词、图片等可选接口。

### 专属客户端为什么不能等同于脚本运行时

进一步核对 `kunyin-desktop` 同一固定提交的 `src/main/auth/manager.ts`、`providers/getUrl.ts`、`audio/protocol.ts`、`appleMusic.ts` 和 `appleHls.ts`：卡密直接作为 `authst` 注入 `/app/getUrl`，Apple 使用 `platform: apple`；返回媒体对象经客户端音频代理处理，`kind: apple-hls` 分支消费额外字段和专用分片流程。这个路径独立于两份用户脚本，没有一个 LX/Ceru 加载开关能自动启用它。

本轮按公开客户端参数对 `/app/getUrl` 发起一次 `platform=apple`、`musicId=536115195`、`quality=320k` 请求。服务返回 HTTP 200、业务 `code=500`、消息“Apple Music 内容不存在”，未取得 URL 或媒体附加字段。这个结果与第一轮 `/music/url` 样本一致；仍不能推定其他歌曲、地区或音质的结果。未请求密钥、未运行媒体解密或下载音乐。

### 验证

- 未改动的用户 Ceru 原始脚本，经新增真实 preload 的 Node 桥初始化成功，接纳 `kw/kg/tx/wy`，在线酷我 `128k` 取链成功，返回酷我域名音频 URL。未读取该 URL 的音频内容。
- 57 项定向测试通过，包括已有 LX 2.0.0 事件快照、扩展音质、HTTP 桥与冒烟工具；新增 Ceru 导出、两种请求形式、通知、鉴权/网络错误、非法结果拒绝、加载失败测试，以及 Apple ID/地区/音质传递测试。合成 Apple 成功响应只验证协议，不代表在线服务成功。
- iOS Release 编译成功，原生加载器与新增 preload 一起打包。完整主机测试结果见 `VALIDATION.md`；未安装设备或执行真机出声验收。

密钥未写入代码、文档或测试。原始脚本留在系统临时目录；脱敏内容和在线结果摘要留在 Git 忽略的 `local/source-research/`。新增测试夹具均为项目原创的合成契约数据。

## 第三轮：KunYin Desktop v1.1.0 出货包 REA 探查（2026-11-28）

用户要求找到 ikun 音源的专属客户端并研究其 Apple Music 实现。探查对象为作者 `ikunshare/kunyin-desktop` 官方 Release v1.1.0（2026-11-21，与源码最后提交同日）的 mac arm64 zip。GitHub 直连与本地代理当时不可用，发布包经 ghfast.top 镜像下载后以官方 `latest-mac.yml` 的 SHA-512 校验一致（zip `d1cb0f53…`，解出 `app.asar` SHA-256 `829e9be4…`）；同 tag 源码经 jsdelivr 逐文件拉取用于对照。全程只做静态分析：未运行该客户端、未请求其后端、未请求密钥、未下载或解密任何音频。

### REA 静态分析证据

`analyze_javascript_application` 对出货 `app.asar` 完成：551 个入选文件、429 个 JS 全部解析、0 解析失败；Evidence 汇总视图 `ev_f5706f45…`（父 Evidence `ev_82f4fd5c…`）。Electron 边界：3 个 BrowserWindow、5 个 contextBridge API、178 个 IPC 操作。语义覆盖为 partial（动态调用、别名选择等按限制显式未知）；下述字面量与文件级观察另以 node/grep 对照出货包标注为普通工具观察。

### 实现机制（出货包字面量 + 同 tag 源码一致）

1. **后端**：主进程常量 `GET_URL_ENDPOINT = 'https://c.wwwweb.top/app/getUrl'`；出货包另含同源 `/app/check`、`/app/get`、`/cdk/query`、`/music/search`、`/sync`。第一轮核对的开源提交（`fedb737`）只出现同域相对路径，出货版钉死了绝对域名。
2. **取链**：POST `{ platform: 'apple'（BACKEND_PLATFORM.am）, musicId, quality, authst }`，成功 `{ code: 200, url, ekey?, kind?: 'apple-hls', adamId?, keyEndpoint?, codec?, audioGroup?, bitrate?, sampleRate?, bitDepth? }`；`authst` 即卡密（渲染层 `useKey(key)` 后存 `authst`，经 AUTH_GET/VALIDATE/CLEAR/QUERY IPC 管理）。
3. **目录**：`AmProvider`（source `am`）POST 同源 `/music/search|album|artist|lyric`，头 `X-Api-Key: <卡密>`；歌词返回 lrc/trans/roma 及原样 TTML（逐字时间轴、和声、对唱、ruby）。
4. **音频管线**：Apple ALAC 是按字节切片的 HLS（`#EXT-X-BYTERANGE`，物理为同一 MP4 内 `[moof][mdat]`）。整首多连接分段下载加密 fMP4；按分片 `keyUri`（`skd://itunes.apple.com/...`，公共段 `P000000000` 用 musicId `0`）向后端返回的 `keyEndpoint` POST `{ source:'am', musicId: adamId, uri }` 换取 **Temari 密钥模板**；**Temari（WorldObservationLog/Temari，MIT）编译为 WASM 编进出货主进程**，渲染层许可证列表明示用途“Apple Music FairPlay 样本解密”；解密后 ffmpeg 重封装为 m4a（下载路径）。播放路径造虚拟文件：合成扁平 moov，`<audio>` 按 Range 请求时回源对应分片、Temari 现解现拼。
5. **档位**：`320k`=AAC 256K、`flac`=ALAC 无损、`hires`=高解析 ALAC；`am` 的 flac/hires 标记主进程软解（`SOFT_DECODERS`），与虚拟文件方案一致。

### 对本项目的边界

这条管线整体存在于**客户端主进程 + 作者后端 + 卡密**三者之间，不在 LX/Ceru 脚本契约里：脚本 `/music/url` 成功时只回 URL 字符串，`kind/adamId/keyEndpoint/codec` 等字段不会传回宿主；两份已核验的 ikun v27 脚本仍未声明 `am`。iOS 侧若要等价复刻，需要 Apple HLS FairPlay 样本解密（Temari 类 WASM）、密钥下发端点与卡密体系，并非“preload 站点表加一个 `am`”能完成；此前“Apple 取链样本需先确认返回形态”的边界结论维持有效，且本次确认其后端返回的是需本地解密的加密 HLS 而非可直接交播放器的 URL。

### 第三轮来源

- Release 下载（经 ghfast.top 镜像，SHA-512 与官方 `latest-mac.yml` 一致）：<https://github.com/ikunshare/kunyin-desktop/releases/tag/v1.1.0>。
- 同 tag 源码（jsdelivr，`@v1.1.0`）：`src/main/providers/getUrl.ts`、`src/main/providers/am/{api,index,item}.ts`、`src/main/audio/{appleMusic,appleHls,fairplayMp4,temari,protocol}.ts`、`src/main/cache/appleCache.ts`、`src/common/constants.ts`。
- REA 6.10.1（`analyze_javascript_application` CLI；Evidence 汇总 `ev_f5706f45…`）。
- Temari 上游：<https://github.com/WorldObservationLog/Temari>（MIT；出货包渲染层许可证列表署名）。

## 第四轮：运行时接纳未声明 am（ikun 脚本解析 Apple Music，2026-11-28）

用户当次指令要求以提供的 ikun 脚本解析 Apple Music 结果；经结构化问卷确认（记录见 `spec-interview/am-script-resolve/`）：播放与下载入口一致接 am（Q1）；两份脚本各按实际能力为准，不修改第三方脚本（Q2）；**当次指令覆盖本页此前的“仅接纳声明站点”边界**——运行时为已导入脚本直接接纳 am（Q3）；am 档位固定 `320k/flac/hires`（Q4）；客户端不解密 DRM 媒体，加密 HLS（`kind=apple-hls`/`ekey`）按既有错误路径如实失败并记录形态（Q5）；失败沿用既有归因与换源，无 am 特判（Q6）；不传店面、不推测后端协议（Q8）。

### 实现与行为

- `user-api-preload.js` `handleInit` 交集后注入：仅当脚本未声明 `am` 时添加 `{type:'music', actions:['musicUrl'], qualitys:['320k','flac','hires']}`；已声明 am 的脚本保持声明交集不变；`git`/`qs` 等其他未声明源仍不接纳。Swift 运行时零改动：协商、降档（`attemptTiers`）、播放/下载共用 `MusicScriptStore.resolve` 均按既有机制工作。
- LX 未声明 am：请求体 `{source:'am', musicId:<songmid=Apple ID>, quality}` 透传 `/music/url`；Ceru 未声明 am：包装层在触网前拒绝（"Unsupported source or quality"），经既有源名归因呈现——两份脚本的实际能力差异如实保留。
- 守门断言：preload 源文本无 `keyEndpoint/ekey/skd/fairplay/temari/adamId` 与 decrypt 处理；`ios-native/Sources` 词边界零命中；全仓唯一 CCCrypt 为加密用途（歌词/脚本引擎既有路径）。

### 边界（与前三轮衔接）

- 不解密任何 DRM/FairPlay 媒体、不请求密钥端点：后端若返回加密 HLS，播放如实失败，响应形态记录进验证档案；密钥不入仓库。
- Apple ID 店面相关性未知：脚本契约只有 `{source, musicId, quality}`，不带店面；2026-11-27 探针 TW 样本得“内容不存在”，本轮不推测协议，失败照常归因。
- 第三轮确认的 KunYin 管线（Temari WASM FairPlay 样本解密）仍不在 LX/Ceru 脚本契约内，本应用不复制该管线。
- 在线形态（2026-11-28，真实脚本 v27＋用户密钥，两次探针）：cn 店面《晴天》`535824738`（320k）与《稻香》`1624001324`（flac）经 `/music/url` 均得 HTTP 200＋业务 500「Apple Music 内容不存在」，响应体仅 `{code, message}`，无 `url/kind/ekey/keyEndpoint` 字段；与 2026-11-27 TW 样本及 KunYin 客户端同期表现一致——后端 Apple 内容解析当前对该卡不可得，属服务端状态。适配层端到端验证通过：真实 preload 握手后接纳 `kw/kg/tx/wy/am`（am 恰为 `musicUrl`×`320k/flac/hires`），请求正确转发（POST c.wwwweb.top），脚本错误「获取URL失败, …」按既有链路归因呈现。密钥未入仓库，探针记录在 Git 忽略目录。
  - 真机验收（2026-11-28，attested）：build 8 装入真机后，am 播放未出声并直接进入既有自动换源流程，与在线冒烟预测一致；用户确认自动换源可接受。后续跨站匹配强化另立工作。

## 此前 URL-only 阶段

首页目录、搜索和 Apple Music 元数据继续由原生目录层提供；导入音源只负责播放地址和歌词。已导入但未声明 `am` 的 LX 音源可以按 `musicUrl` 契约接收 Apple ID、`320k`、`flac` 和 `hires` 请求，播放与下载共用同一解析路径。

此前 iOS 只传递 URL，临时判断仅检查 `.m3u8` 后缀和 URL 内 `kind=apple-hls`，并未完整检查 JSON 的 `ekey/keyEndpoint`。这一阶段没有实现原生媒体准备。

## 第五轮：原生完整媒体准备（2026-11-29）

用户提供音源并要求移植后，新增 IQON/ikun 配置识别、完整媒体对象、同源模板请求、Temari 静态库及 Swift HLS/MP4 准备。播放、预取、下载与检测接入专用路径，普通脚本仍保持 HTTP/HTTPS URL 契约。

实际音源对 US Adele《Hello》`1544494392` 返回成功，ALAC 48 kHz/24 bit 与 AAC 两档均经项目原生流程生成完整 M4A，并通过独立全曲解码。CN 两首既有样本仍返回“内容不存在”，不推断全曲库成功率。构建前置步骤、缓存/网络限制及设备验证边界见 [Apple Music 原生媒体准备](APPLE-MUSIC-PLAYBACK.md)。

## 本次读取的来源

- 聆澜商店：<https://shop.shiqianjiang.cn/>；页面商品实际名称为“聆澜音源”。
- 聆澜脚本：用户提供的 `source.shiqianjiang.cn` 的 `/api/script/lx` 端点；不记录带密钥 URL。
- ikun 商店：<https://shop.ikunshare.com/>；未登录、未购买。
- [KunYin Desktop README](https://github.com/ikunshare/kunyin-desktop/blob/fedb737e666d75b90394908f3394726c3ed3f984/README.md)。
- [KunYin Desktop Apple Provider](https://github.com/ikunshare/kunyin-desktop/blob/fedb737e666d75b90394908f3394726c3ed3f984/src/main/providers/am/index.ts)。
- [ikun LX 修改版 README](https://github.com/ikunshare/ikun-music-desktop/blob/50724c4a0b5146ecbe4bb9b76f70f29e5332511c/README.md)：仅说明增加音质及修改界面，不能据此断言 Apple 支持。

这些结论区分作者公开材料、脚本静态检查、离线契约测试和有限在线取链，不代表音源整体成功率或商业服务推荐。
