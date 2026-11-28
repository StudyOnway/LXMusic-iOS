# Apple Music 与汽水目录数据调研

核对日期：2026-11-27。范围：搜索、排行、歌单、歌词、专辑及歌曲信息。本文是开发调研，不新增产品站点入口。

后续 Apple 官方目录实现及配置见 [APPLE-MUSIC.md](APPLE-MUSIC.md)；本页保留接入前的调研证据。聆澜与 ikun 音源的专项核对见 [SOURCE-COMPATIBILITY.md](SOURCE-COMPATIBILITY.md)。

本项目始终把歌曲信息和音质请求交给用户导入的 JS 脚本；播放地址解析由脚本及其后端负责。目录数据可以直接来自站点接口，不要求改造脚本协议，也不要求本项目建立解析服务。下面涉及 MusicKit 时仅讨论目录请求和认证，不替换现有播放器或脚本播放链路。

## 可据此做什么

| 证据 | 结论 | 后续接入路径 |
| --- | --- | --- |
| Apple 官方文档提供搜索、榜单、歌单、专辑、歌曲接口 [A1–A7] | Apple Music 的主要目录能力有正式契约；请求需要开发者认证 | 在原生目录层验证官方目录请求；播放仍调用 JS 脚本 |
| 本次 iTunes Search / Lookup 与 Apple Marketing Tools RSS 均返回有效 JSON | 无凭据可以验证歌曲搜索、专辑曲目和有限榜单 | 可做受限目录原型，不能宣称覆盖完整 Apple Music 曲库、任意歌单或歌词 |
| KunYin 的 Apple Provider 调用其自建目录后端 [K1–K3] | 可参考请求/响应归一化；客户端公开不代表其服务是公共 API | 核实服务提供方是否提供目录访问契约；不复制卡密、解析与解密链路 |
| 汽水公开 SDK 包含搜索、榜单、歌单、专辑、歌曲实体契约 [Q1–Q5] | 比 KunYin 更直接的汽水目录研究线索已经找到 | 独立验证所需目录接口、字段和分页，再实现原生适配 |
| 本次汽水无 Cookie、未注册设备的搜索请求为 HTTP 200 空响应；发现页只返回电台块 | 本次条件下尚未验证搜索和榜单可用；不能照搬上游“匿名可用”的结论 | 明确所需客户端/设备条件后做小范围验证，不把空响应解释成“搜索无结果” |

证据等级：**文档**表示官方公开契约；**源码**表示在固定提交中找到调用或类型；**上游自述**表示作者声称做过验证，本项目未复测；**本次实测**表示本次发出的只读请求及实际结果。源码存在和作者自测均不等于本项目已接通。

## 本项目与 LX 脚本的边界

官方 LX 自定义源文档规定：`musicUrl` 请求携带 `source`、`info.type` 和 `info.musicInfo`，由脚本返回 URL；歌词有独立 `lyric` 动作 [L1]。本项目对应实现见：

- [NativeCatalogModels.swift](../ios-native/Sources/LXMusicIOSNative/NativeCatalogModels.swift)：`CatalogItem`，当前目录站点为 `kw/kg/tx/wy/mg`。
- [NativeCatalog.swift](../ios-native/Sources/LXMusicIOSNative/NativeCatalog.swift)：搜索、榜单、歌单、分类与曲目分发。
- [MusicScript.swift](../ios-native/Sources/LXMusicIOSNative/MusicScript.swift)：`MusicScriptWire.musicInfo` 组织旧版 LX 歌曲字段。
- [MusicScriptSession.swift](../ios-native/Sources/LXMusicIOSNative/MusicScriptSession.swift) 与 [user-api-preload.js](../ios-native/Sources/LXMusicIOSNative/Resources/userapi/user-api-preload.js)：站点/动作声明过滤及播放、歌词请求。

将来增加目录站点之前，必须先取得目标脚本的真实声明和脱敏调用样例。脚本可能显式接受新的站点 ID，也可能接受现有站点歌曲信息并由其后端跨平台匹配；这两种行为不能仅凭“支持 Apple Music/汽水”的名称判断。KunYin 的内部 `am` 与后端 `apple` 不自动成为 LX 协议约定。

需要核对的数据映射如下；此表是适配要求，不是本轮新增协议：

| 本项目/LX 字段 | Apple 候选数据 | 汽水候选数据 | 校验要求 |
| --- | --- | --- | --- |
| `site/source` | 待脚本确认的标识 | 待脚本确认的标识 | 不根据显示名猜值；继续保留旧站点原值 |
| `key/songmid` | Catalog Song ID；iTunes 则为 `trackId` | `track.id` | 全程按字符串保存；汽水大整数不得经过 JS `Number`/浮点往返 |
| `name` | `attributes.name` / `trackName` | `track.name` | 空名称不能成为有效歌曲 |
| `singer` | `artistName`，必要时结合 artists relationship | `artists[].name` | 多歌手顺序与展示分隔符统一 |
| `albumId/albumName` | albums relationship / `collectionId`、`albumName` | `album.id/name` | 专辑 ID 不可代替歌曲 ID |
| `interval` | `durationInMillis` / `trackTimeMillis` 转换 | SDK 记录的 `duration` 为毫秒 | 按接口字段单位转换，不用“数值大于 1000 就是毫秒”猜测 |
| `img` | artwork 模板 / `artworkUrl100` | `url_cover` 的结构或 URI 模板 | 验证 URL、尺寸与缺失封面；不把模板当最终地址 |
| `types/_types`、请求 `type` | 目录 `audioVariants` 只表明版本信息 | 目录的音质/权益字段 | 可请求档位须与脚本声明取交集；目录标识不能证明实际返回编码 |
| 辅助匹配字段 | storefront、ISRC、版本、碟号、曲序 | 版本、时长、专辑及艺人标识 | 同名不等于同录音；跨平台匹配仍由脚本决定 |

Apple Catalog ID 与用户资料库 ID 是不同标识；官方要求目录请求携带 storefront。缓存键、分享导入和匹配上下文应保留 storefront，不能把不同地区目录结果混用 [A6]。

## Apple Music：正式目录与有限公开替代

### 官方目录 API

以下端点由 Apple 官方文档确认；本次只读取文档，未使用开发者凭据实际调用。主机为 `api.music.apple.com`，`{storefront}` 是地区代码，如 `us` 或 `cn`。

| 能力 | 文档确认的请求形状 | 数据/分页与限制 |
| --- | --- | --- |
| 搜索 | `GET /v1/catalog/{storefront}/search?term=...&types=songs,albums,artists,playlists` | 各类型在 `results` 中分别返回；搜索 `limit` 当前文档上限 25，不能直接沿用本项目默认 30；支持 `offset`，优先跟随返回的 `next` [A1,A6] |
| 排行 | `GET /v1/catalog/{storefront}/charts?types=songs&chart=most-played` | 可按 genre、limit、offset 请求；榜单种类以响应为准，不能硬编一套中国平台榜名 [A2] |
| 歌单 | `GET /v1/catalog/{storefront}/playlists/{id}`；同资源的 `/tracks` relationship | 搜索可返回公开目录歌单；详情内嵌曲目可能分页，必须继续读取 relationship 的 `next`；不等于用户“我的歌单” [A1,A3,A6] |
| 歌词 | Songs 属性有 `hasLyrics` | 已核对的公开 Songs 文档未提供歌词正文或 TTML 获取端点；`hasLyrics=true` 不能当作歌词已取得。保留脚本歌词通道或后续验证合法可用的独立歌词数据源 [A7] |
| 专辑 | `GET /v1/catalog/{storefront}/albums/{id}`；同资源的 `/tracks` relationship | 包含专辑属性与曲目关系；按关系分页，不把首屏当整张专辑 [A4,A6] |
| 歌曲信息 | `GET /v1/catalog/{storefront}/songs/{id}` | 歌名、艺人、专辑名、时长、ISRC、封面、发行日期等；`playParams` 和 `previews` 不作为本项目播放解析结果 [A5,A7] |

认证需要区分两件事 [A8,A9]：

1. Apple Music API 请求需要开发者 token。手动签发时私钥不应放入客户端或仓库。
2. Apple 平台可以评估 MusicKit 的自动开发者 token：官方要求在对应 App ID 上启用 MusicKit App Service。这里可以只使用目录数据请求，不必接入 `ApplicationMusicPlayer`。真机上的授权行为、App ID 配置和本项目签名方式仍需单独验证。

目录开发者认证不等于把所有用户都纳入 Apple Music 订阅播放。访问 `/me` 私人资料库、个人推荐等涉及另一类用户授权；本次只研究公开目录，不增加账号功能。官方目录是否可用于本项目具体产品形态，仍应按对应服务使用约定核对；本次没有把接口可达性当成内容使用授权。

### iTunes Search / Lookup 和 Apple 榜单 Feed

Apple 的归档 Search API 文档覆盖 iTunes Store 内容，提供 `search` 和 ID-based `lookup` [A10]。它是可验证的轻量数据源，但不是完整 Apple Music 目录的同义词。

| 数据 | 本次实际请求 | 本次结果 |
| --- | --- | --- |
| 歌曲搜索 | `GET https://itunes.apple.com/search?term=jack+johnson&entity=song&country=us&limit=2` | HTTP 200，`resultCount=2`；有 `trackId/collectionId/trackName/artistName/trackTimeMillis/artworkUrl100` |
| 专辑曲目 | `GET https://itunes.apple.com/lookup?id=1469577723&entity=song&country=us` | HTTP 200，共 15 项：1 个专辑对象和 14 首歌曲；必须过滤 `wrapperType/kind` |
| 有限热门榜 | `GET https://rss.marketingtools.apple.com/api/v2/us/music/most-played/10/songs.json` | HTTP 200，`feed.results` 有 10 项，包含 ID、名称、艺人及封面 |

请求未带 token 或 Cookie，未访问预览音频或下载任何歌曲。以上只证明这些样例在本次环境可返回，不证明中国区和所有录音版本都存在。

Search 文档的 `limit` 为 1–200；该文档没有给出与本项目 page/pageSize 相同的完整分页契约，不应自行增加未文档化的 offset 后就宣称支持无限翻页。iTunes 的 `previewUrl` 是预览资源，不能替代脚本返回的完整播放地址。RSS 是固定 Feed，不解决任意歌单详情、歌词或完整多分类榜单。适合用来验证目录模型，不应将这一组合宣传为完整 Apple Music 接入。

### KunYin 的可复用信息

固定核对提交：`ikunshare/kunyin-desktop@fedb737e666d75b90394908f3394726c3ed3f984`，提交时间 2026-11-21。

| 能力 | 已读源码中的契约 | 证据状态 |
| --- | --- | --- |
| 搜索歌曲/专辑/歌手 | `POST /music/search`，`source:"am"`、`type:"song"/"album"/"artist"`、`keyword`、`page`、`limit` | 源码确认；内部页号从 0 开始，发送时加 1 |
| 专辑与曲目 | `POST /music/album`，`source`、`musicId`、`page`、`limit` | 源码确认；响应使用 `info/data/hasNext/total/discs` |
| 歌手歌曲/专辑 | `POST /music/artist`，附带 `view:"songs"/"albums"` | 源码确认 |
| 歌词 | `POST /music/lyric`，`source`、`musicId`；映射 lyric/trans/roma/chase/chroma/ttml | 源码确认；本次未请求或保存真实歌词 |
| 排行、歌单 | Apple Provider 未实现对应功能 | 不能由通用 BaseProvider 的空方法推断已支持 |
| 汽水 | 已核对注册表和 source 类型没有汽水 | 该固定版本不能解决汽水目录缺口 |

这些调用使用 `GET_URL_ENDPOINT` 的同源自建服务，`amPost` 加上 `X-Api-Key: currentAuthst()` [K1,K2]。本次没有调用该私有契约、尝试卡密或取播放地址，也未找到该仓库内的目录后端实现。

不应直接复用其所有容错行为：当前 Apple Provider 多处 `catch(() => null)` 把失败转换成空列表，专辑循环发生部分失败时还能返回已取得的歌曲并标成 `hasNext:false`。本项目应区分“没有内容”和“服务失败/仅取得部分内容”，避免搜索空白和不完整歌单被误当成功。

## 汽水：已找到端点契约，仍需建立本项目的可用条件

### 来源与边界

主要研究线索为 `Yinxe/qishui-api@f57cdf67d1cd93d3a8d18518cef57ddc7cb79687`（2026-10-19），其说明称 IDL 来自 PC 客户端 3.7.0 分发的 sourcemap。本次读到了固定版本的端点表、请求字段转换、传输层和分页探针，但没有运行其账号、设备注册、播放或写入测试 [Q1–Q5]。

对照来源为 `guowenye/qishui-api@e409c10fe7441a10d370da7da61d62bbc1e5126c`（2026-07-26）。两份源码均出现搜索、歌单详情和 H5 SEO 曲目相关调用，但路径变体、参数和请求方法并不完全相同 [Q6]，因此不能拼成一份“已验证通用 API”。

Yinxe 的源码和文档是其客户端实现的一手资料，不是汽水发布的开发者接口承诺。该固定 tree 未发现 LICENSE/COPYING/NOTICE 文件；本次只研究契约，没有复制它的实现。后续如需复用代码，要先核实授权。公开源码和匿名可读也不能自动证明平台授权长期稳定调用。

### 六类能力与候选契约

下表基于上述源码，主机来自其 `params.ts` 的 `https://api.qishui.com`。路径中的花括号表示该源码的路径参数；“候选”意味着尚未在本项目条件下完成验证。

| 能力 | 源码中的候选请求 | 字段与接入注意事项 |
| --- | --- | --- |
| 搜索 | `GET /luna/search/{search_type}`，另有 `/luna/pc/search/{search_type}` | `q/cursor/search_id/search_method`；响应 `result_groups[].items[].entity.<kind>`。按类型读取对应组的 `has_more/next_cursor`。上游记录 pc 变体空体，非 pc 可用；本次非 pc 仍空体，因此不能照抄其可用性结论 |
| 排行 | `POST /luna/pc/discover` 发现块；`GET /luna/pc/charts/{chart_id}` 或非 pc 变体 | 上游记录 `discover_top_song_list` 块、`inner_block_id` 和 `chart.track_ranks`；榜 ID 应来自发现响应，不能猜 `hot_song_chart` 等常量。本次发现响应没有该榜单块 |
| 歌单 | `GET /luna/pc/playlist/detail` 或非 pc 变体；歌单广场候选 `POST /luna/feed/playlist-square` | 详情字段 `playlist_id/cursor/count/session_id/reverse` 等；响应 `playlist`、`tracks` 或 `media_resources`、`has_more/next_cursor/session_id`。按实际返回继续分页，不能按过滤后的歌曲数量递增游标 |
| 歌词 | `GetSeoTracks` 契约 `GET /luna/h5/seo_track?track_id=...` 含 `lyric`；公开分享页也有歌词数据线索 | 上游歌词工具支持结构化逐行/逐字信息；本次未实测歌词内容或格式。SEO 响应还可能含播放字段，若以后采用，必须只消费元数据/歌词白名单，不接入播放地址解析 |
| 专辑 | `GET /luna/pc/albums/{album_id}?ignore_tracks=false` 或非 pc 变体 | `album_info/tracks`；此契约只有 `ignore_tracks`，没有分页字段。大专辑须核对 `count_tracks` 和实际数量，不能根据单个小专辑断言全量 |
| 歌曲信息 | `MGetMedia` 的 `/luna/media`，源码列出 GET/POST 变体 | 请求 `scene` 与 `media:[{id,type:"track"}]`；上游记录 `media[].entity.track_wrapper.track`。适合按 ID 补元数据，不需要获取媒体播放地址 |

具体需要验证的输入/输出规则：

- 源码 `createClient()` 未提供 device 时会注册设备，公共参数包含 `device_id/iid/fp`、应用和平台版本；可选 Cookie 由单独容器提供。因此其“匿名”表示没有登录用户，不等于完全没有设备身份。本次没有注册设备或读取本地账号资料 [Q3]。
- 本次未证明这些设备字段都是每条目录请求的硬性要求；它们是造成测试条件差异的候选因素，不应凭空归因为某种签名缺失。
- 上游将单类型搜索游标记录为偏移量字符串，而 `all` 的预览组可能没有可继续的游标；客户端应跟随响应的游标，不把 page+1 直接传入 `cursor` [Q5]。
- 歌单曲目可能被过滤，返回数量可小于请求 count。必须保留上游游标、顺序和歌曲 ID，处理重复游标与重复页；不能据 `items.count < pageSize` 提前判定结束 [Q4,Q5]。
- 同一 track 在搜索结果可能是 `entity.track`，歌单/批量详情可能是 `entity.track_wrapper.track`，应分别校验后归一化，不用一个宽松递归遍历猜歌曲 [Q2,Q4]。
- 全程保留字符串 ID。公开样例中汽水 ID 已超过 JavaScript 安全整数范围；现有 Swift `CatalogItem.key` 的字符串形式适合保留精度，交给脚本也保持字符串。
- 登录、验证码、HTTP 200 空体、无效 JSON 和业务错误要保留不同失败状态；不要把它们折叠为空结果，也不要后台反复重试。

### 本次实际验证结果

所有请求均为有限公开网页/目录读取，没有 Cookie、用户 token、设备注册或账号写入。

| 请求 | 本次结果 | 能证明什么 |
| --- | --- | --- |
| `GET https://music.douyin.com/qishui/search` | HTTP 200，返回官方站点 HTML 与静态资源入口 | 证明官网可达；没有据此证明网页搜索可用或取得搜索数据 |
| `GET https://api.qishui.com/luna/search/track?q=piano&cursor=0&search_id=&search_method=track` | HTTP 200，响应体 0 字节 | 最小无设备身份条件下未取得搜索 JSON；不是“搜索到零首歌” |
| 同一搜索，补 `aid=386088/app_name=luna_pc/version_name=3.7.0/version_code=3.7.0/device_platform=windows` 及源码 UA | HTTP 200，响应体仍为 0 字节 | 仅补应用参数未解决该请求；没有进一步注册设备或尝试用户会话 |
| `POST https://api.qishui.com/luna/pc/discover`，JSON body `{}` | HTTP 200，有 `status_info/blocks/background_color/style`；1 个 block、12 个 `discover_radio` inner block | 证明该条件下有发现目录数据；没有 `discover_top_song_list`，因此本次未取得榜单 ID 或整榜 |

发现页重复小样本的字节数略有变化，文档只记录稳定结构，不把一次响应体长度作为协议。未保存原始响应、诊断 log ID、商业歌词、音频、临时播放链接或任何凭据。

## 接入前的最小验证闭环

1. **先确定脚本契约。** 用目标脚本的脱敏 init 声明和一条调用样例确认 source、歌曲 ID、额外字段和音质键；同时确认是否只是后端跨平台匹配，不因目录出现新品牌就强改已有站点协议。
2. **Apple 先选定目录入口。** 完整目录验证官方 API 的开发者认证与 storefront；受限无凭据原型明确只有 iTunes 搜索/lookup 与有限 RSS。两者不得混称，歌词单独处理。
3. **汽水先验证一条搜索及第二页。** 记录必要公共参数/设备条件、响应字段、业务错误和游标；一页成功后继续验证分页和中文查询。没有可重复的搜索结果前，不开放产品入口。
4. **再验证公开歌单、整张专辑、榜单和歌词。** 对大歌单/多曲专辑核对总量、缺失项和重复页；有歌词布尔标志不算歌词正文成功；分享短链只作为定位 ID 的输入。
5. **最后接入原生目录分发。** 复用 `CatalogItem/CatalogPage` 与现有页面，必要时为游标型接口保留原始 next，而非重写整个脚本运行时。采用最小纯数据夹具和可关闭的只读 live test；播放继续调用 JS 脚本。

目录鉴权、元数据读取、脚本取播放地址和播放器解码是四个不同步骤。只要目录调用返回了媒体字段，就把它直接接到播放器，会越过用户明确限定的项目职责；此类字段不进入目录适配输出。

## 来源

以下为本次实际读取的官方文档或固定源码，不以搜索摘要替代源码证据。

- [L1] LX Music：[桌面自定义源](https://lxmusic.toside.cn/desktop/custom-source)、[移动自定义源](https://lxmusic.toside.cn/mobile/custom-source)。
- [A1] Apple：[Search for Catalog Resources](https://developer.apple.com/documentation/applemusicapi/search-for-catalog-resources-(by-type))。
- [A2] Apple：[Get Catalog Charts](https://developer.apple.com/documentation/applemusicapi/charts)。
- [A3] Apple：[Get a Catalog Playlist](https://developer.apple.com/documentation/applemusicapi/get-a-catalog-playlist)、[Playlist relationship](https://developer.apple.com/documentation/applemusicapi/fetch-a-relationship-on-this-resource-by-name-707nb)。
- [A4] Apple：[Get a Catalog Album](https://developer.apple.com/documentation/applemusicapi/get-a-catalog-album)、[Album relationship](https://developer.apple.com/documentation/applemusicapi/fetch-a-relationship-on-this-resource-by-name-4hthr)。
- [A5] Apple：[Get a Catalog Song](https://developer.apple.com/documentation/applemusicapi/get-a-catalog-song)。
- [A6] Apple：[Handling Requests and Responses](https://developer.apple.com/documentation/applemusicapi/handling-requests-and-responses)。
- [A7] Apple：[Songs.Attributes](https://developer.apple.com/documentation/applemusicapi/songs/attributes-data.dictionary)。
- [A8] Apple：[Generating Developer Tokens](https://developer.apple.com/documentation/applemusicapi/generating-developer-tokens)。
- [A9] Apple：[Using Automatic Developer Token Generation](https://developer.apple.com/documentation/musickit/using-automatic-token-generation-for-apple-music-api)。
- [A10] Apple：[iTunes Search API（归档）](https://developer.apple.com/library/archive/documentation/AudioVideo/Conceptual/iTuneSearchAPI/Searching.html)、[Marketing Tools RSS](https://rss.marketingtools.apple.com/)。
- [K1] KunYin：[Apple Provider](https://github.com/ikunshare/kunyin-desktop/blob/fedb737e666d75b90394908f3394726c3ed3f984/src/main/providers/am/index.ts)、[请求鉴权](https://github.com/ikunshare/kunyin-desktop/blob/fedb737e666d75b90394908f3394726c3ed3f984/src/main/providers/am/api.ts)。
- [K2] KunYin：[数据归一化](https://github.com/ikunshare/kunyin-desktop/blob/fedb737e666d75b90394908f3394726c3ed3f984/src/main/providers/am/item.ts)、[常量](https://github.com/ikunshare/kunyin-desktop/blob/fedb737e666d75b90394908f3394726c3ed3f984/src/common/constants.ts)。
- [K3] KunYin：[Provider 注册表](https://github.com/ikunshare/kunyin-desktop/blob/fedb737e666d75b90394908f3394726c3ed3f984/src/main/providers/index.ts)、[BaseProvider](https://github.com/ikunshare/kunyin-desktop/blob/fedb737e666d75b90394908f3394726c3ed3f984/src/main/providers/base.ts)。
- [Q1] Yinxe：[协议包说明](https://github.com/Yinxe/qishui-api/blob/f57cdf67d1cd93d3a8d18518cef57ddc7cb79687/packages/qishui-api/README.md)、[固定版本 tree](https://github.com/Yinxe/qishui-api/tree/f57cdf67d1cd93d3a8d18518cef57ddc7cb79687)。
- [Q2] Yinxe：[端点表](https://github.com/Yinxe/qishui-api/blob/f57cdf67d1cd93d3a8d18518cef57ddc7cb79687/packages/qishui-api/src/endpoints.ts)、[请求/响应 contract 目录](https://github.com/Yinxe/qishui-api/tree/f57cdf67d1cd93d3a8d18518cef57ddc7cb79687/packages/qishui-api/src/idl/goapi/contract)。
- [Q3] Yinxe：[公共参数](https://github.com/Yinxe/qishui-api/blob/f57cdf67d1cd93d3a8d18518cef57ddc7cb79687/packages/qishui-api/src/params.ts)、[客户端](https://github.com/Yinxe/qishui-api/blob/f57cdf67d1cd93d3a8d18518cef57ddc7cb79687/packages/qishui-api/src/client.ts)、[传输层](https://github.com/Yinxe/qishui-api/blob/f57cdf67d1cd93d3a8d18518cef57ddc7cb79687/packages/qishui-api/src/transport.ts)。
- [Q4] Yinxe：[作者的能力验证记录](https://github.com/Yinxe/qishui-api/blob/f57cdf67d1cd93d3a8d18518cef57ddc7cb79687/packages/qishui-api/docs/APP_ENDPOINTS.md)，均按上游自述使用。
- [Q5] Yinxe：[搜索游标探针](https://github.com/Yinxe/qishui-api/blob/f57cdf67d1cd93d3a8d18518cef57ddc7cb79687/packages/qishui-api/test/probe-search-cursor.ts)、[歌单分页探针](https://github.com/Yinxe/qishui-api/blob/f57cdf67d1cd93d3a8d18518cef57ddc7cb79687/packages/qishui-api/test/probe-playlist-paging.ts)、[专辑完整性探针](https://github.com/Yinxe/qishui-api/blob/f57cdf67d1cd93d3a8d18518cef57ddc7cb79687/packages/qishui-api/test/probe-album-tracks.ts)，本次只读未执行。
- [Q6] guowenye：[固定客户端源码](https://github.com/guowenye/qishui-api/blob/e409c10fe7441a10d370da7da61d62bbc1e5126c/src/qishuiClient.js)。

本次未验证 Apple 开发者认证、任意公开歌单的完整读取、汽水设备身份条件及歌词正文；未触碰账号或播放解析。私有目录接口可能变化，上游自述可用性不作为交付承诺。
