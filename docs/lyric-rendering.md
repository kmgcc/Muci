# 歌词渲染与验收

## 从播放快照到画面

`NowPlayingPresentation` → `LyricsPlaybackPipeline` → `LyricsViewModel` → `LyricsSurfaceManager` → `NativeLyricsSurfaceManager`。切换窗口、全屏和预览时，管理器控制角色的激活、快照重放和资源释放。视图报告可见性，不另造一套播放状态。

先设置角色配置，再用 `TTMLDecoder` 解码并调用 `LyricsView.install(document:mediaDuration:time:playing:hostTime:)`。同一文档通过 `synchronize(time:playing:rate:seek:motion:hostTime:)` 同步播放；暂停、普通采样和 seek 不可混用。收到迟到的有效曲长时，校验曲目 ID 后经 `setMediaDuration(_:)` 修正开放区间。清空歌词才清除文档；切换文档无需先销毁 Metal 资源。

从暂停或音频准备中恢复时，用首个有效播放采样校准歌词时钟，不把小幅校时当作跳转。暂停时伴唱展开；恢复时未演唱的伴唱逐渐收起，非当前行缩回。拖动进度、点击歌词和真正的时间跳变仍按各自的跳转规则处理。

## 显示与跳转不是同一条时间线

以秒为单位。单曲校准限 ±15 秒，全局提前与来源补偿合计限 ±5 秒。

- `trackOffset = 单曲校准 − 合计提前`：仅影响显示。原生行、伴唱和词采用准备后的时间；v2 记录扣回该偏移，和 `clock.lyrics` 在同一个时间域比较。
- `seekOffset = 单曲校准`：点击、`seekToLyric` 与 `lyricTime(index)` 使用排序后对应的**原始主行起点**加校准，结果不小于零。不得用提前后的行起点，也不得叠加皮肤的 `lyricsLead`。
- 例如原始 10 秒、单曲 +0.4 秒、全局提前 0.25 秒，显示偏移为 +0.15 秒；即使该行提前进入焦点，点击也应跳到 10.4 秒。
- v2 用 `LyricsClock` 外推歌词采样；负的文档预滚保留，暂停后保持，seek 强制落点。声明 `lyricsLead` 的自绘皮肤自行决定提前量，关闭默认提前入场；字潮默认 0.2 秒。音频位置与其他皮肤不变。

## 自绘皮肤的时间表

[MelismaKit 1.1.1](https://github.com/kmgcc/melismakit/releases/tag/v1.1.1) 的公开 `LyricsCueSheet` 是 Swift 自绘和 v2 皮肤唯一的时间表。`SkinLyricsCueInput` 以原始 TTML、角色的时序与尾奏配置、有效宿主时长为键，在主线程外构造；改颜色、播放采样和 seek 不需重建。有效的宿主时长优先，否则由 Kit 回退到文档时长。切曲先清除上一首的记录与跳转目标；旁挂歌词到达后校验展示曲目 ID 与当前时间线实例，A→B→A 也不能发布过期任务。字潮按 `lyrics.cueRevision` 刷新同曲同文的逐字时刻、译文和预排的下一行。

- Swift 皮肤读取 `SkinLyricsData.cues` 和 `timedGroups`。`groups` 是显示顺序，原文按同索引查 `sourceGroups`，不要按文档下标或可能重复的 `sourceID` 匹配。跳转只用 `seekTime(forGroup:)`；返回 `nil` 时不执行跳转，不能退成第 0 秒。
- v2 保留自己的歌词时钟和逐词、字形投影。伴唱可使显示起点非单调，当前行是已开始的最后一个显示索引，并非原生视图的实时焦点。间奏使用 `interludes` 并排除仍在唱的时段；单个多字 span 只做字形插值，不虚构逐词边界。
- `outroRange` 只表示符合 Kit 条件的尾奏，不代表正在淡出。Muci 默认关闭原生自动淡出，全屏面板和皮肤的 `lyricsEndAutoHide` 仍使用原文的 `reliableLyricEndTime` 和各自的交互规则。缺失、估算的尾时刻不得当成可靠尾奏。

在仓库根目录检验工程、版本和锁文件；在 macOS 上运行真实 App 宿主的公开接口对照及字潮回归。CI 同时执行上游独立消费者与完整测试，不向包内注入 Muci 源码。

```sh
./scripts/check-melismakit-dependency.sh --require-remote
xcodebuild -project kmgccc_player.xcodeproj -scheme kmgccc_playerTests \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  -onlyUsePackageVersionsFromResolvedFile -only-testing:kmgccc_playerTests/SkinCueParityTests \
  -only-testing:kmgccc_playerTests/SkinLyricsTimelineTests -only-testing:kmgccc_playerTests/SkinSystemTests test
```

## 本机视觉与交互复核

准备一份测试资料库，包含有大封面的 A/B 两首歌、双语逐字带伴唱的 TTML、一首有长间奏和尾奏的歌及一首无歌词曲目。录屏时同时记录当前曲目、播放来源、偏移、皮肤与系统动态效果设置。宿主自动化只验证挂载与会话状态，不能判断以下观感。

| 入口与操作 | 预期及重点风险 |
| --- | --- |
| 窗口歌词 → 内嵌/系统全屏 → 返回；暂停、前后小幅拖动、A→B→A，再切无歌词曲目 | 无旧帧回闪、重复入场和暂停漂移。迟到的曲长或封面不能覆盖下一首。再试外部播放源，确认来源补偿只算一次。 |
| 设置 → 歌词；切深浅色、改主副字体/字重、焦点和质量；用右键反复开关译文和音译 | 字号、字重、可见性与设置一致。切皮肤再切回不能污染全局配色；无重复弹簧或菜单循环。 |
| 全屏字潮与一份关联的 v2 自绘皮肤；用上面的 10 秒样本，切换 `lyricsLead`，比较原生点击、`seekToLyric` 和 `lyricTime` | 三种跳转均到 10.4 秒。只当前皮肤的显示提前；倒拖后重音、伴唱、字形与音频响应复位，重叠人声中不插入假间奏。 |
| AppleStyle 三档流速；快速切封面，同时开另一宿主，切走焦点、完全遮挡、最小化、打开全屏动态封面再恢复 | 看过渡和音频响应，用 Instruments 的 Metal System Trace 比较每个宿主的提交与纹理占用。不可见宿主停止提交；另一可见宿主不被冻结；重复切换后资源不持续上涨。 |
| CoverGradientBlur；观察长间奏、真实尾奏、缺失尾时刻，手动重开歌词并向前 seek | 羽化与景深没有双影或硬边，封面过渡连续；不能把开放行误判成尾奏或在间奏提前收起。 |
| 磁带、唱片和第三方皮肤；打开自定义 Mini Player、Quick Panel、队列，连点上/下一首和播放暂停；再开系统减弱动态效果与 VoiceOver | 动作只触发一次，图形可打断并最终匹配播放状态；控件不跳位、可访问标签正确、面板状态与队列不丢。 |
| 编辑歌曲或批量编辑 → 导入 TTML、A2、YRC、双语 LRC，保存、重开、导出再导入；另试纯音乐占位与坏文件 | 核对时间、译文、音译及伴唱，已校准时间不发生二次偏移；坏输入报错且不破坏原数据。 |
