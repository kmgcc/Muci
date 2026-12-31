# 应用架构

kmgccc_player 使用 SwiftUI 构建场景和大部分内容视图，主窗口、歌词宿主和部分桌面行为由 AppKit 补足。进程级播放展示与资料库级存储由独立 owner 管理：`AppSessionHost` 组合长期服务，`LibraryManager` 串行地打开、切换和关闭资料库，打开的资料库由一个 `StoreLibrarySession` 持有。

核心设计原则：控制命令进入 `PlaybackCoordinator`，当前播放内容由 `NowPlayingPresentation` 统一向外发布。歌词、皮肤、主题和频谱消费这个稳定表示，不各自猜测当前播放来源。

```mermaid
flowchart TD
    App["KmgcccPlayerApp"] --> Host["AppSessionHost"]
    Host --> Manager["LibraryManager"]
    Manager --> Session["StoreLibrarySession"]
    Session --> Library["LibraryStore（SQLite）/ Search / Sync / Jobs"]
    Session --> Stack["StorePlaybackStack"]
    Stack --> Playback["PlaybackCoordinator"]
    Playback --> Presentation["NowPlayingPresentation"]
    Presentation --> UI["界面与皮肤"]
    Presentation --> Lyrics["歌词管线"]
    Presentation --> Theme["主题与颜色"]
    Lyrics --> NativeLyrics["MelismaKit (Core Text / Metal)"]
    UI --> MeshBackground["MelismaBackground"]
    UI --> Controls["MelismaControls"]
    Formats["MelismaFormats + Muci 导入策略"] --> Lyrics
```

## 模块

App 由主程序和 `Dependencies/` 下的本地 Swift Package 组成。依赖只有一个方向，包不引用主程序。

| 模块 | 职责 |
| --- | --- |
| `MuciLibraryPages` | 主页、播放历史与资料库各页面，歌曲列表、菜单、信息编辑与拖放 |
| `MuciMenuBar` | 菜单栏图标、按钮与滚动歌词的绘制 |
| `MuciSkins` | 皮肤引擎、内置皮肤、动态背景、频谱与 LED 显示 |
| `MuciPlayer` | 资料库 session、导入、封面、播放队列与编排、外部播放、正在播放的展示 |
| `MuciLyrics` | 歌词的整理、歌词配置与窗口、全屏的歌词画面 |
| `MuciInterface` | 各页面共用的控件、弹窗、玻璃材质、动画与图像处理 |
| `MuciModels` | 歌曲、歌词与音质等数据类型，用户设置 |
| `MuciAudio` | 解码、渲染管线、效果处理、响度测量、频谱分析、外部音频捕获 |
| `MuciTheme` | 当前主题、调色板的发布、封面取色结果的缓存 |
| `MuciColor` | 从封面推导界面颜色，色彩空间与 HDR 渲染换算 |
| `MuciMetadata` | 歌词与歌曲信息的在线来源、本地歌词索引、名称比对 |
| `MuciBackgroundWork` | 空闲时后台工作的排队与让路 |
| `MuciChristmas` | 圣诞场景的绘制与模拟 |
| `MuciFoundation` | 日志、当前构建的身份、机型判断、文件标识与指纹 |
| `MuciLibraryStore` | 资料库的结构、命令、查询与升级 |
| 主程序 | 窗口与页面、设置界面、自动化、崩溃记录与遥测、更新、各模块的接线 |

上层的依赖顺序是 `MuciLibraryPages`、`MuciMenuBar` → `MuciSkins` → `MuciPlayer` → `MuciLyrics` → `MuciInterface` → `MuciModels`。资料库与播放放在同一个模块：队列、播放快照和曲库页面互相引用，分开只会增加转接。

`MuciAudio` 不认识播放来源、队列和资料库。需要的信息由主程序传入，例如响度测量的暂停检查 `checkpoint`、外部捕获目标 `ExternalAudioTarget`、主程序正忙的提示 `AudioHostActivity`。新增接口时只公开主程序用到的部分。逐样本运算留在同一模块内，避免跨模块调用影响实时性能。音频包的 Debug 构建同样使用 `-O`，否则效果处理跟不上实时播放。

模块需要主程序时，由主程序在 `KmgcccPlayerApp.init` 最开始传入：

- `AppSettings.surroundings` 与 `ThemeStore.surroundings` 提供皮肤默认值、系统外观等信息，并在值写入后立即通知歌词、主题等使用方。顺序影响画面是否同帧更新，新增通知时保持同步调用。
- `PlayerSurroundings` 提供当前皮肤是否显示电平、是否占用整个播放页，并接收崩溃记录和内存回收的请求。
- `SkinSurroundings` 登记依赖窗口、菜单与控件的皮肤组件。这些组件留在主程序，皮肤引擎只按名称使用它们。

## 应用启动

`KmgcccPlayerApp` 是进程入口，`AppSessionHost.setupIfNeeded()` 是应用级组合根。它启动系统状态监视、后台调度等进程期服务，再由 `LibraryManager` 按资料库列表打开上次使用的资料库；没有可用资料库时进入创建或重连界面，旧 JSON 格式的资料库则进入升级流程。

打开的资料库由 `StoreLibrarySession` 持有：

- `LibraryStore`：`MuciLibraryStore` 包的入口，包含数据库、命令、查询与变更通知；
- 浏览状态与各页面的模型、缩略图和 `LibrarySearch`；
- `StoreImportService`、`StoreSyncService` 与 `StoreBackgroundWork`，分别负责导入、跟随来源文件和空闲时的后台工作；
- `StorePlaybackStack`：缓存服务、`AVAudioPlaybackService`、`PlayerViewModel`、`PlaybackCoordinator`、`LyricsViewModel` 和 `LEDMeterServiceProvider`。

session 就绪后，`AppSessionHost` 把播放、歌词、主题与窗口接到它上面；`SkinManager`、`FullscreenWindowManager`、遥测和生命周期回调属于进程期。

视图不应自行创建第二套播放、歌词或主题服务——否则窗口和全屏会各自持有一份状态，导致切换时出现不一致。

### 资料库 session

一个资料库由不可变的 `LibraryContext` 定位，模式在创建时写入数据库，之后固定。全局的资料库列表只保存位置和最近使用的记录。切换时先打开新资料库并取得写入租约，打不开则当前资料库保持原样；随后停止旧资料库的播放、查询和后台任务，释放来源权限并关闭数据库，再装入新资料库。每个 session 带有代际标识，旧 session 的迟到结果会被丢弃。

界面与播放只通过两条路径接触数据库。读取经 `session.read` 在主线程之外执行查询，页面先取得有序的 ID，再按需读取可见的行；写入经 `LibraryStore` 的命令执行，一个命令对应一个事务，提交后发布变更说明，页面、播放队列与搜索索引只更新受影响的部分。磁盘结构与数据字典见[资料库存储实现](library-storage.md)。

托管资料库的音频复制到 `Media/`；原位资料库只记录来源、相对路径和文件身份，并通过来源的安全作用域书签取得读取权限。FSEvents 只指出哪里有变化，`StoreSyncService` 读取变化过的文件夹，与数据库比较后用命令提交。涉及文件的操作先记入 `pending_file_operation`，中途退出后在下次打开时补完或撤销。

## 播放

### 本地播放

本地播放的命令入口是 `PlaybackCoordinator`。界面调用它的 play、pause、seek、next、previous 等方法，当来源不是本地时，播放某个曲目会先切回 `.local`。协调器把具体操作交给 `PlayerViewModel`，后者持有当前曲目、队列、播放顺序、进度、音量和播放态，并调用 `AVAudioPlaybackService`。服务通过唯一的 `RendererPlaybackPipeline` 驱动 `AVSampleBufferAudioRenderer` 和 `AVSampleBufferRenderSynchronizer`；解码、segment、PTS、输出设备切换与恢复在管线串行队列执行。播放使用的 `Track` 由播放快照按 ID 生成，只为队列中的歌曲存在；托管音频从资料库目录解析，原位音频通过来源书签和成对的权限租约解析。

`AudioDecoderFactory` 统一播放、导入探测、波形和响度读取。系统音频经 Core Audio，新编码经随 App 打包的 FFmpeg、WavPack 和 SACD 薄接口，输出统一 `RendererPCMProvider`。DSD 使用 176.4 kHz Float32 PCM，技术属性分别保存源采样率与解码采样率。

`AudioMediaSelection` 以整数时间基保存 CUE 范围或 SACD 区域内曲目。逻辑曲目的 provider 从零计时，连续分轨复用物理 decoder 的游标和滤波状态。seek 重建 DSD 转换状态并预解码到目标位置。每轨的元数据与歌词查询使用该轨标题、署名和时长，来源专辑共享资料与封面。

Renderer 保持源采样率与声道数，并向系统声明可用的空间化格式。输出设备 UID 绑定设备时钟；HAL 延迟只用于诊断。可视化延迟开关通过时间线保留零或固定 180 ms lead。无缝播放追加下一 segment，正常边界不重建输出对象。Renderer 连续故障只尝试一次重建；无法恢复或源读取失败时停止该请求，保留曲目与位置供用户重试。DSP 效果链由可编程节点接入渲染管线，脚本语言见 [DSP 脚本语言](audio-dsp-script-language.md)，当前输出统一阶段不包含效果处理。

未来远程 catalog 不复用本地 bookmark/locator 伪装网络流。它应使用独立媒体表示、backend 与 playback adapter；当前的 session 和统一展示模型是预留边界，不包含未实现的远程 API 或行为承诺。

`PlaybackCoordinator` 不复制播放状态。它在 `refreshPresentation()` 中读取快照，生成新的 `NowPlayingPresentation`，在内容确实变化时通知下游。删除曲目、恢复队列和切换播放顺序也要经过现有 owner——直接从视图修改队列或音频引擎，容易让 Now Playing、歌词和频谱仍停在旧状态。

### 外部播放

外部播放统一服从 `ExternalPlaybackProvider` 协议，有两条实现：

- `AppleMusicPlaybackAdapter` 用 `AppleMusicBridge` 读取和控制 Music.app，结合 `ExternalPlaybackMetadataStore` 处理稳定元数据和匹配结果；
- `SystemNowPlayingProvider` 使用 App bundle 中的 MediaRemoteAdapter，接收其他播放器的系统 Now Playing JSON，并维护连接可靠性、稳定曲目、进度基线和控制能力。

`PlaybackCoordinator.activeSource` 在 `.local`、`.appleMusic` 和 `.systemNowPlaying` 间选择当前 provider。外部 provider 各自维护 presentation，协调器只取当前来源的快照，补入统一的 refetch 状态后发布给 UI。控制按钮是否可用、能否 seek、能否调音量也来自 presentation 的 capability 字段，界面不按来源名称硬编码。

### NowPlayingPresentation

`NowPlayingPresentation` 是本地与外部播放共用的只读展示模型。它携带当前来源、展示标题/歌手/专辑、封面数据与 identity、时长、进度、播放态、音量、歌词文本与 identity、外部连接状态和各类控制 capability。

`PlaybackCoordinator.presentation` 是发布点。MiniPlayer、Now Playing 皮肤、全屏、歌词管线、Dock 和遥测都读取它。需要新增跨来源字段时，先让两个来源都能给出明确语义，再放进 presentation。

### 修改来源切换时需要注意

修改 `PlaybackCoordinator` 的来源切换逻辑或 `NowPlayingPresentation` 的字段时，以下界面都要检查：

- 普通窗口的 Now Playing 皮肤
- MiniPlayer
- 全屏播放器
- 歌词管线（timing、offset、refetch）
- Dock 播放状态

## 歌词

歌词搜索入口是 `LyricsSearchHelper.performFullSearch()`。它并行查询两类来源：本地 AMLL DB 索引（由 `AMLLDBService` 管理）和 bundle 中 LDDC Fetch Core 的本地 HTTP 服务。结果经过统一打分、合并和排序，自动匹配时还会检查顶部候选阈值，避免低置信度结果直接应用到当前曲目。

歌词进入播放器后的数据流：

```
TTML 歌词文本
  → NowPlayingPresentation
  → LyricsPlaybackPipeline（监听 presentation 变化，区分本地/外部来源）
  → LyricsViewModel（持有当前曲目、歌词配置和 offset 计算）
  → LyricsSurfaceManager（管理 main/fullscreen 等 surface 的活动关系）
      → NativeLyricsSurfaceManager（配置、文档与播放快照）
          ├─► NativeLyricsSurface → LyricsView（Core Text 排版、Metal 绘制）
          └─► MelismaKit.LyricsCueSheet → Swift 皮肤读取器 / v2 皮肤时间线
```

各层职责：

- `LyricsPlaybackPipeline` 监听 presentation 变化，同步歌词内容、硬件时钟时间基准和播放态；
- `LyricsViewModel` 持有当前曲目和 offset 计算，决定何时需要重新 apply；
- `LyricsSurfaceManager` 协调各 surface 的活动关系和可回放 snapshot，并派发到原生渲染 surface；
- `NativeLyricsSurfaceManager` 为原生歌词和自绘皮肤提供同一曲目的配置、文档及有效时长；皮肤不创建隐藏的歌词渲染视图。
- AppleStyle 由 `MelismaMeshBackdropView` 适配 `MelismaBackground`，播放按钮独立使用 `MelismaControls`。不以 `MelismaStage` 取代 Muci 的窗口、全屏和面板布局。

窗口或全屏视图只报告可见性，不应成为歌词内容的状态源。手动隐藏再显示会保留持久渲染宿主和已有行，切歌或新 surface 才投递新歌词。

`LyricsSurfaceManager` 协调多个 surface 的切换，是歌词系统的核心调度点。修改歌词相关逻辑时，需要同时验证窗口歌词、全屏 surface、cover blur surface、seek、暂停与恢复、重叠行渲染和 lead-in 精度。详细架构见 [原生 Swift 歌词系统](native-lyrics.md)。

## 界面与皮肤

`SkinCatalog` 是唯一的皮肤登记集合；`SkinRegistry` 保留路由入口并委托给同一 catalog，`SkinManager` 在 App 组合入口接收它。每个 `NowPlayingSkin` 的 `SkinDescriptor` 声明支持的宿主、元数据、呈现策略、可视化能力和外观默认。当前默认值与历史兼容键分开保存，新增身份不需要扩充全局名单。

普通窗口由 `NowPlayingHostView` 读取稳定 presentation、原子封面快照、语义颜色和窗口尺寸，组装 `SkinContext` 后交给具体皮肤。公共上下文只保留当前消费者需要的数据，磁带色板等专用输入在皮肤内部适配。实时频谱帧由皮肤内的 consumer 订阅，播放时钟由原有实时叶节点消费。

全屏设置由 `FullscreenPresentationCoordinator` 持有，包括皮肤、可视化模式和 MiniPlayer 频谱选择。`FullscreenWindowManager` 负责依赖注入、窗口建立和歌词 surface 切换；`FullscreenPlayerView` 同时支持系统 fullscreen space 与主窗口内嵌模式。两种宿主共享内容实现，但窗口生命周期和歌词 surface 要分别处理。

每个宿主持有自己的 `SkinSession`，管理切换 identity 与局部异步任务；它不创建另一套播放、主题、歌词或分析服务。封面异步准备在提交前确认会话 generation，切换时重建皮肤子树，原生歌词保留 manager-owned 渲染器身份。皮肤通过 `releaseCachedResources()` 释放专属派生缓存，`AppCaches` 分发清理并继续管理共享缓存，`CacheManager` 只负责磁盘缓存的预算与清理。

有 `scene` 的皮肤由 `SkinSceneHost` 使用实际视口呈现，作者可以使用任意 SwiftUI 场景或 JSON 原生组合树。`SkinComponentCatalog` 登记可选封面、背景、文字、歌词、播放控制与共享可视化；新增组件不扩充宿主的皮肤 ID 分支。`SkinNativeLyricsMount` 以普通布局容器借用唯一歌词 view，激活和配置仍归原有 manager；作者覆盖叠在 App 配置之后，离开后恢复最新基础设置。

五个内置模块与用户安装项共用 `PackagedSkin` 和同一 catalog。`registerBundled` 同时登记完整模块及封面、背景、装饰部件；原生布局工厂保留为既有外观的兼容适配。`SkinPackageStore` 在服务层管理普通 ZIP、安装资源、身份冲突与导出，设置面板呈现导入、导出、重载、删除和少量声明参数。同 ID 更新通过 catalog revision 使宿主会话失效；失败重载保留原登记。删除后相关选择恢复默认内置皮肤，播放继续。Web、开发目录监听与市场在后续阶段推进，作者入口见[原生皮肤开发](skin-authoring-native.md)。

修改皮肤时先确认它支持普通 Now Playing、全屏或两者；修改全屏窗口行为时，不要把系统全屏、窗口模拟全屏和普通窗口三条路径合为一个布尔判断。

## 封面、颜色和频谱

本地曲目的封面来自曲库与缓存，外部播放由相应 provider 解析。在线封面候选可来自 QQ Music Helper、网易云音乐 API 和 SACAD，候选进入共享 cover pipeline 后才由上层决定是否采用；候选来源不直接写曲库。

`NowPlayingPresentation` 发布当前封面数据和 identity，`NowPlayingHostView` 等待完整图片解码后保持封面图片、checksum 和 track identity 原子切换。`ThemeStore` 是颜色状态 owner：按封面 identity/checksum 去重，复用 `ArtworkAssetStore` 或执行颜色分析，生成 `SemanticPalette`。普通皮肤、全屏前景和原生歌词消费这套语义颜色。AppleStyle 的流体背景以解码后的封面纹理为输入。新封面尚未完成分析时暂时保留上一张封面的主题，避免切歌时闪回默认色。

静态背景的区域明暗判断由 `BackdropReadabilityQuery` 统一评分。渲染器发布低分辨率亮度图，宿主提供背景坐标映射，前景从语义调色板取得深浅两组候选色。`SkinSceneHost` 将同一份背景信息提供给自适应节点和原生浮层。独立控件按各自区域选色，常驻胶囊合并自身展开前后的区域。异步查询在串行工作队列中复用对比度缓冲区，更新由背景、布局和候选色变化触发。

本地音频分析使用 `RendererPlaybackPipeline` 解码得到的 canonical PCM，按 synchronizer 时间与应用的分析 lead 投递至共享 `AudioAnalysisHub`，不在提前解码时立即发布。开启音频延迟补偿时，频谱所用的 PCM 比可听时刻早约 60 ms 投递，抵消显示弹簧的滞后；LED 与效果电平仍按可听时刻投递。hub 持有共享 FFT 结果，再由 `LEDMeterService` 与 `AudioVisualizationService` 消费；`LEDMeterServiceProvider` 根据播放态和消费者数量管理这些服务的启停与分发，创建消费者无需创建输出对象。外部播放由协调器切换到 `ExternalPlaybackSpectrumSimulator`，provider 只在播放且有消费者时轮询。频谱视图订阅共享 provider。开发用 `SpectrumRecorder` 同样使用 renderer 和定时 PCM 输入。

## 外部运行组件

App 依赖四个外部运行组件，都由 `bootstrap.sh` 构建，产物通过 Xcode Build Phase 复制进 App bundle。运行时一律从 `Bundle.main.resourceURL` 解析 helper 路径。

| 组件 | 进程边界 | Swift 入口 | 失败影响 |
| --- | --- | --- | --- |
| LDDC Fetch Core | `127.0.0.1` 随机端口 HTTP | `LDDCServerManager` | 在线歌词搜索失败，AMLL DB 仍可用 |
| QQ Music Helper | stdin/stdout JSON 子进程 | `QQMusicHelperProcess` | QQ 封面候选不可用，其他来源独立 |
| MediaRemoteAdapter | Perl launcher + framework | `SystemNowPlayingProvider` | 系统外部播放不可用，本地和 Apple Music 独立 |
| SACAD | 单次命令行进程 | `CoverDownloadService` | SACAD 封面候选失败，其他来源独立 |

详细的组件说明和许可证见 [外部组件与构建依赖](dependencies.md)。

## 修改代码时需要注意的边界

- **播放来源切换**：会影响普通窗口、MiniPlayer、全屏、歌词管线和 Dock。修改 `PlaybackCoordinator` 或 `NowPlayingPresentation` 后，需要验证本地、Apple Music 和系统 Now Playing 三条路径。
- **歌词系统**：涉及 `LyricsPlaybackPipeline`、`LyricsViewModel`、`LyricsSurfaceManager` 和多个 surface。改动后需要验证窗口歌词、全屏、cover blur、seek、暂停、重叠行和 lead-in。
- **网格背景**：保留 `background.melismaMesh` 等公开 ID 与设置键。调整音频响应时验证多窗口切换、遮挡时的 GPU 提交和采样释放。
- **Fullscreen**：系统全屏、窗口模拟全屏和主窗口内嵌是三条独立路径，不要合并为一个布尔判断。
- **外部 helper**：所有 helper 路径从 bundle 解析。QQ Music API 只能经 bundled helper 调用，不要在 Swift 中直接调用第三方 API。
- **主题颜色**：`ThemeStore` 是唯一的状态 owner。界面消费 `SemanticPalette`，不要各自执行颜色分析。
- **频谱**：所有可视化视图共享 `LEDMeterServiceProvider` 和 `AudioAnalysisHub` 的 PCM 分析结果，不各自创建音频输出或分析管线。
- **曲库持久化**：所有修改都经 `MuciLibraryStore` 的命令写入，不在 App 中拼接 SQL 或另开连接。新增写入时说明值的出处（`ValueSource`），用户的选择不被自动流程替换；改动表结构时增加新的迁移步骤。
- **资料库 session**：查询和命令都经当前 `StoreLibrarySession`。新增长期任务时登记到 session，关闭时取消，并验证旧代际不会写入新库。
- **原位来源**：扫描只比较差异；删除、忽略、NCM 转换记录和来源移除通过现有命令处理，不从视图或 FSEvents 回调直接修改歌曲。

## 相关文档

- [歌词渲染系统](lyric-rendering.md)
- [色彩系统](color-system.md)
- [资料库存储](library-storage.md)
- [曲库搜索](search.md)
- [偏好随机播放与偏好排行](smart-shuffle.md)
