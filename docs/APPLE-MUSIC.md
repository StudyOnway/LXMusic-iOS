# Apple Music 目录接入

原生适配使用 Apple 官方 MusicKit 的 `MusicDataRequest`，由系统生成开发者令牌。应用通过 `MusicSubscription.current.canPlayCatalogContent` 查询系统账号的完整曲目播放权限，通过 `ApplicationMusicPlayer` 在应用内播放。

## 配置

1. 在 Apple Developer 的 Certificates, Identifiers & Profiles 中找到与应用 Bundle ID 相同的显式 App ID。
2. 在 App Services 中启用 MusicKit 并保存。必须对应**签名后安装包**的 `CFBundleIdentifier`，不能只看源码中的 `xtool.yml`。当前源码为 `com.snowfall.music`，本地设备签名流程使用 `XTL-0812503D.com.snowfall.music`；实际设备包应为后者启用服务。自行构建应使用自己有权配置且实际签名的 ID。
3. `InfoPlist.plist` 已包含 `NSAppleMusicUsageDescription`。在真机通过应用的显式授权操作允许 Apple Music 访问。
4. 使用该 Bundle ID 的合法签名构建，在设备验证目录请求。未启用服务、签名或账户状态异常不能由编译成功替代。

Apple 的自动令牌配置文档将 MusicKit 描述为关联 Bundle ID 的运行时 App Service；本实现不添加推测的 entitlement，不生成或保存 `.p8`，也不要求在 App 内输入开发者令牌。应用不在后台货架或聚合搜索时自动弹授权。授权拒绝时保留错误，用户可在系统设置中重新允许后重试。

## 目录与分页

| 功能 | 官方目录路径 |
|---|---|
| 歌曲、专辑、艺人搜索 | `/v1/catalog/{storefront}/search`，按 `types` 请求 |
| 流派目录 | `/v1/catalog/{storefront}/genres`，按 `limit`/`offset` 分页 |
| 榜单分类与流派过滤 | `/v1/catalog/{storefront}/charts`，`types=songs|albums`、`genre=<流派id>`、`with=dailyGlobalTopCharts` |
| 榜单列表与歌曲 | `/v1/catalog/{storefront}/charts?types=songs` |
| 公开歌单浏览 | `/v1/catalog/{storefront}/charts?types=playlists&chart=most-played` |
| 流派最热歌单 | `/v1/catalog/{storefront}/charts?types=playlists&chart=most-played&genre=<流派id>` |
| 歌单曲目 | `/v1/catalog/{storefront}/playlists/{id}/tracks` |
| 专辑曲目 | `/v1/catalog/{storefront}/albums/{id}/tracks` |
| 艺人热门歌曲 | `/v1/catalog/{storefront}/artists/{id}/view/top-songs` |
| 歌曲、专辑、艺人、歌单详情 | `/v1/catalog/{storefront}/{resource}/{id}` |

歌单入口按店面流派分类（`genres` 端点，Apple 返回顺序，不重排），分类下为该流派最热播放歌单榜；榜单入口（am）为分类屏：热门歌曲、热门专辑、每日全球与流派歌曲榜，点进分类直接得到歌曲或专辑列表。城市榜本期未接入。流派榜与榜单不代表任意国家、城市或所有专题榜的完整集合。搜索单页最多 25 项，其他分页沿用页面请求大小（charts 榜单上限 200）。下一页严格跟随 Apple 返回的 `next` 或 `offset`；不从过滤后的歌曲数量推算偏移。专辑/歌单中的音乐视频跳过而保留下一页。分页链接限定同一 Apple 目录主机与原请求路径，拒绝跳到账号接口或外站。链接缓存淘汰后沿首页返回的链接恢复分页，可取消，避免永久卡在失败页。

搜索和新目录浏览使用 MusicKit 返回的账户 storefront；已经取得的项目保存 storefront，打开其详情或曲目时继续使用该地区，避免切换账户地区后用同一个 ID 查询不同目录。模型保留 ID、标题、艺人、专辑、封面、时长、发行日期、曲序、ISRC、版权等白名单字段。不根据 Apple 内容格式推测第三方脚本音质。

## 播放职责

2026-11-29 起，匹配 IQON/ikun 配置的音源另有原生完整媒体准备路径，已验证真实服务返回的 ALAC/AAC 完整文件；下段的声明与 URL-only 描述保留作为目录最初接入时的边界，当前播放实现见 [原生媒体准备](APPLE-MUSIC-PLAYBACK.md)。选择「已选音源」时使用该路径。

`am` 是本应用新增的目录站点标识。自定义源只有声明并实现对应 source/action 才能直接解析某站点；运行时现已接纳 LX 及已适配 Ceru v1 脚本明确声明的 `am`，不自动给未声明的源添加能力。目录请求成功不表示已导入的脚本能解析 Apple Music ID；既有跨站匹配设置和错误处理继续由应用播放层决定。当前两份 ikun v27 脚本均未声明 `am`，线上 Apple 播放未通过验收，详见 `SOURCE-COMPATIBILITY.md`。Apple 目录的预览链接不作为完整歌曲。

Apple Music 曲目的逐行歌词优先使用已保存或音源返回的原文。需要跨站补词时，依次查询网易云、QQ 音乐和酷我，按录音标识或歌名及歌手匹配，双方时长已知时容差为 3 秒。播放、复制与导出使用同一份歌词。

## 验证边界

`AppleMusicCatalogTests` 使用合成元数据验证三类搜索、榜单、公开歌单、详情、曲目关系、分页游标、地区保留、取消、错误、非法参数和链接边界。夹具不包含开发者令牌、音乐音频或商业歌词。

主机测试不能验证 MusicKit 授权弹窗、自动令牌是否已为实际 Bundle ID 启用，以及实际账户地区的在线结果；这些必须由签名设备运行确认。项目整体测试与 iOS 编译结果由交付验证记录列出。

### 2026-11-27 设备失败诊断

用户报告全部 Apple 目录读取失败后，16:11 的本应用 MusicKit 日志确认：自动令牌服务返回 HTTP 404、`Client not found`，并明确指出 `XTL-0812503D.com.snowfall.music` 未注册为有效客户端。目录请求在取得令牌前失败，不能归为零搜索结果或普通网络暂时错误。用户重试再次复现；此前的夹具通过及安装成功没有证明这项运行前提成立。

客户端现区分 MusicKit 令牌获取失败、开发者配置、未登录、隐私确认、权限拒绝和网络错误；地区读取与目录请求使用相同分类。MusicKit 将这次底层404包装成 `MusicTokenRequestError.unknown`，界面因此显示“无法取得 Apple Music 访问凭据”，不凭未知错误猜测所有用户都缺少服务配置。错误分类本身不能替代后台注册。

当前后台启用尚未完成：桌面自动化连接返回 `CUA_TURN_NOT_ACTIVE`；已核对的公开 App Store Connect CapabilityType 文档没有 MusicKit App Service，未编造能力枚举或修改其他能力。需恢复桌面连接后对实际 App ID 启用服务，再以真机目录成功响应验收。

### 同日解决记录

CapabilityType 枚举经官方 capabilitytype.json 数据端点复核确为 28 项且不含 MusicKit，API 启用路径不存在。管理员经 ASC API 邀请并开通 `provisioningAllowed` 后在门户 UI 为 `XTL-0812503D.com.snowfall.music` 启用 MusicKit；启用后约 15 分钟注册传播完成，18:00:47 设备日志确认令牌获取成功，真机目录数据可读。验证细节见 [VALIDATION.md](VALIDATION.md)。

## 官方依据

- Apple：Using Automatic Developer Token Generation；MusicAuthorization；MusicDataRequest / MusicDataResponse。
- Apple Music API：Search for Catalog Resources、Get Catalog Charts、Get a Catalog Song / Album / Artist / Playlist、Playlist/Album relationships、Artists.Views.ArtistsTopSongsView。
- 2026-11-27 核对 Apple 官方文档 JSON 与本机 iOS SDK 的 MusicKit Swift interface；使用接口签名 `MusicDataRequest(urlRequest:)`、`response()`、`currentCountryCode`、`MusicDataRequest.Error.status`。

官方文档入口：`https://developer.apple.com/documentation/musickit/using-automatic-token-generation-for-apple-music-api`、`https://developer.apple.com/documentation/applemusicapi`。
