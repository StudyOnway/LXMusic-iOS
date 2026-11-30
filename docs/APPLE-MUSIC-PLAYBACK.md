# Apple Music 原生媒体准备

官方 MusicKit 继续提供目录。匹配 IQON/ikun 配置的已导入音源通过独立媒体接口准备 Apple 音频；其他音源仍沿用脚本 URL 协议。运行时没有内置服务凭据。

## 数据流与集成

`MusicScriptStore` 对 `am/musicUrl` 检查音源名称/作者及脚本中的字面量 `API_URL`、`API_KEY`。匹配后由 `AppleMusicBackend` 保留完整媒体对象，没有配置的源继续调用脚本。

HLS 分支读取完整清单、初始化段及字节范围分片。`AppleMusicMP4` 验证音轨、样本与子样本边界，`TemariTemplate` 使用宿主取得的模板处理样本。整文件准备器先写样本临时文件，再建立带 `mdat` 头和正确偏移的普通 M4A，成功后才交付；该路径现用于下载入库。播放走流式准备，首个分片落盘即可起播，见下节。

`320k` 对应 AAC，`flac`/`hires` 对应 ALAC；档位名称沿用音源协议。实际编码、采样率与位深从初始化段读取；档位或编码不符即失败，由既有降档和换源逻辑处理。`hires` 要求 ALAC 且采样率超过 48 kHz 或位深超过 16 bit。

- 播放与下一首预取复用同一解析入口。同源、同脚本正文、同歌曲、同档位请求共享准备；一个等待者取消不影响其他等待者。下载不经该入口，独立执行整文件准备。
- 停用、删除、替换来源和清缓存会作废对应准备或映射；播放层取得结果前再次核对来源、脚本正文和会话身份。
- 普通脚本仍只能返回 HTTP/HTTPS 地址。下载仅允许登记过的完成文件进入本地复制路径，复用资料库校验和原子索引更新；任意 `file://` 仍被拒绝。
- 完成文件在本进程内保留，避免清缓存破坏播放、预取或入库。下次启动清理前次会话目录。会话上限 2 GiB，准备按单曲 512 MiB 预留；空间不足明确失败。精确运行中淘汰需要资源引用生命周期。
- 分享不准备整曲；专用 HLS 返回简短不可分享错误，缓存路径不进入剪贴板。
- 音源检测使用专用准备链路，Apple 业务失败按不确定结果处理。

## 流式播放架构

播放不等待整曲下载。`AppleMusicStreamingPreparation.prepare` 以分片滑动窗口并发下载（默认 3 路，参数 `concurrency`），`TemariTemplate.makeStream` 将分片按播放顺序送入 Temari 0.3.1 流式解密器（C 桥 `lx_temari_stream_*`），解密输出以 fMP4 增量落盘：`ftyp` 与保留 `mvex/trex` 的干净 `moov` 在前，随后逐分片追加 `moof+mdat`。输出路径自始即最终文件名，无 `.partial` 改名；取消或失败删除残留文件。解密算法与密钥获取方式和整文件路径一致，Temari 固定 0.3.1 不变。

解密产物经 `StreamingMediaChannel`/`StreamingMediaResourceLoader`（AVAssetResourceLoaderDelegate，自定义协议 `lx-stream://<不透明标识>/media`）供给 AVPlayer。进程内注册表白名单仅限当次会话缓存目录，代理 URL 不含真实路径。选 ResourceLoader 而非本地 HTTP 服务：HTTP 206 需要确定的总长，流式文件完成前总长未知；按块应答无此限制，也免去 ATS 与端口管理。`contentLength` 上报标称 4 GiB（`nominalContentLength`），真实时长由 `moov`/`moof` 链给出。播放器对通道条目设 45 秒前向缓冲水位（该属性仅对流式/渐进类条目生效）；直连本地文件与远程条目维持 0 秒/10 秒不变。

播放语义：解析在首个分片完整落盘时即返回代理 URL 起播，整曲由流式引擎后台续流；整曲流完后以真实文件 URL 登记会话缓存，2 GiB 会话上限、单曲 512 MiB 预留与重启清理不变，缓存命中重播秒开且仍经通道播放。跳歌经 `cancelStreaming(except:)` 取消在途流、删除文件、不登记缓存；并发解析沿用等待者去重。代理 URL 不进入分享与下载登记，`contains(file://)` 判定仍以真实文件 URL 为准。

中途失败恢复沿用既有恢复预算机：在播条目失败先 reload 一次，再跨站换源一次，穷尽后明确报错。恢复落点从头播放并清空断点；穷尽时保留断点，手动重试可续播。解析阶段失败的换源语义与既有跨站换源一致。重试不设人工定时器，重解析的网络往返即天然时延。

边界：非 am 音源与脚本取链路径零行为改动；后端 `/music/url`、`/music/key` 契约与 `X-Api-Key` 用法不变。`StreamingAudioMetadata.headerInspectionApplies(to:)` 仅对 `lx-stream` 代理 URL 跳过文件头启发式，其余 URL 的元数据诊断行为不变。同一首歌边播边下载时，流式播放缓存与下载成品并存至会话末，双倍占用会话预算属有意取舍。上述播放行为的设备实测（起播、seek、到末尾、弱网、缓存秒开、失败换源实感、预取衔接、离线播放）待真机验收，记录归口 [VALIDATION.md](VALIDATION.md)。

## 网络与资源边界

服务与媒体限定 HTTPS。API key 仅发送到配置来源；模板端点必须同主机、协议和端口。专用链路不跟随重定向，CDN 请求不携带 API key。错误不回显签名 URL、凭据或模板。

清单上限 1 MiB、初始化段 2 MiB、单片 31 MiB、单曲样本区 512 MiB。支持单媒体文件的字节范围 HLS 和 AAC/ALAC；拒绝多个媒体文件、多个音轨、不支持的加密模式与畸形范围。模板仅在内存使用，失败/取消清理临时音频。

## 构建与验证

原生库固定为 Temari 0.3.1，构建使用 Rust 1.85.1。安装方式见 `ios-native/Native/Temari/README.md`，仓库根目录执行：

```sh
bash tools/build-temari.sh host
bash tools/build-temari.sh ios
cd ios-native
swift test
xtool dev build -c release
```

库产物位于忽略目录 `.build/temari`，不提交。当前构建脚本支持主机与 iOS arm64 设备，未配置模拟器架构。

离线测试覆盖配置匹配、完整媒体契约、模板字段过滤、跨域端点、范围响应、错误脱敏、容器/样本边界、临时文件清理、并发取消、下载入库与任意本地文件拒绝。

`AppleMusicPlaybackLiveTests` 默认跳过。显式设置 `LX_APPLE_SCRIPT_PATH` 和 `LX_APPLE_OUTPUT_PATH` 后才出网；可用 `LX_APPLE_SONG_ID`、`LX_APPLE_QUALITY` 选择样本。脚本放在仓库外的私人临时目录，输出放 Git 忽略目录，结束后删除含凭据脚本。日志仅记录状态、档位和大小。

2026-11-29 提供音源对两首 CN 样本返回业务 500“Apple Music 内容不存在”，US Adele《Hello》ID `1544494392` 的 `flac` 和 `320k` 请求成功，模板请求成功。项目实际 Swift/Rust 流程生成：

| 档位 | 编码 | 参数 | 时长 | 大小 |
|---|---|---|---|---|
| flac | ALAC | 48 kHz / 24 bit / 双声道 | 295.502188 秒 | 59,541,001 字节 |
| 320k | AAC | 48 kHz / 双声道 | 295.546188 秒 | 9,595,777 字节 |

两文件均通过 FFprobe 读取和 FFmpeg `-xerror` 全曲解码。该结果证明真实服务与本机原生处理闭环，不替代 iPhone 的出声、拖动、后台及离线播放验收，也不代表所有地区和曲目可用。

## 来源

容器与 HLS 实现参考 MIT 许可的 KunYin Desktop v1.1.0 `fairplayMp4.ts`、`appleHls.ts`。Temari 源码固定于 `foo_lxmusic` 提交 `67d9f0c38e0b0aa82e02724c82c6a06ec68d24ae` 的独立 MIT 组件，原始文件校验与许可保留在 `ios-native/Native/Temari/`。详见根目录 `THIRD_PARTY_NOTICES.md`。

2026-11-29 设备补充：签名包安装到 iPhone 后，用户确认“能出声，拖动和后台正常”。下载后离线播放与 VoiceOver 未另行实测。
