# Muci 的原生歌词与皮肤

Muci 负责播放事实、资料库、设置与布局。Swift Package [MelismaKit](https://github.com/kmgcc/melismakit/tree/v1.1.1) 负责通用模型、排版和绘制。窗口、全屏、封面视频、队列、迷你播放器与 Quick Panel 必须能各自切换，因此不用 `MelismaStage` 统一接管整页。

| 产品 | 接入位置 | 分工 |
| --- | --- | --- |
| `MelismaKit` | `NativeLyricsSurface` | 解析 TTML，以 Core Text 排版；`LyricsView` 在透明 Metal 图层绘制，管理自己的时钟和显示链路。Muci 安装文档、配置角色、同步播放、处理点击。自绘皮肤使用同一包的 `LyricsCueSheet`，无需隐藏的歌词视图。 |
| `MelismaModel` | 歌词读取、全屏及皮肤时间轴 | 共享 `LyricsDocument` 和主伴唱、逐词时间模型。TTML 解码器位于随 Kit 和 Formats 构建的 `MelismaTTML` 模块。 |
| `MelismaFormats` | `LocalLyricsImporter`、`LyricsTTMLConverter` | 文件解码、格式检测、解析、时间修正、内容清理、译文匹配与 TTML 写出。Muci 决定各来源启用哪些清理，并保留资料库的 TTML 校验与编辑。 |
| `MelismaBackground` | `MelismaMeshBackdropView` | AppleStyle 和 v2 网格背景使用 `FluidBackdropView`。保留组件 ID 与偏好键；不加载网页。 |
| `MelismaControls` | `AnimatedMediaControlButtons.swift` | 负责图形形变和按压动效。Muci 传入播放状态、动作、尺寸、颜色、MotionKit 策略和辅助功能设置。 |

## 配置与用户设置

`NativeLyricsConfigurationMapper` 从角色默认值出发，合并适用的用户偏好、语义色、皮肤和全屏配置。设置字段的历史名称不是更换用户数据键的理由。

| `LyricsConfiguration` | Muci 提供的内容 |
| --- | --- |
| `typography` | 英文与中日韩字体、字号、明暗字重；副行有独立的字体、字号和字重。 |
| `layout` | 对齐、焦点锚点及位移、行距和换行。 |
| `appearance` | 由语义色生成调色板，区分窗口与全屏的合成方式，应用皮肤可表达的混合模式。 |
| `motion` | 弹簧开关、时长、回弹和动态时长。 |
| `effects` | 连续或离散高亮、模糊、辉光和边缘效果。 |
| `content` | 翻译、音译、注音、语言和敏感词过滤。 |
| `behavior` | 行切换、偏移、交互、间奏和尾奏策略。时间字段使用秒。 |
| `performance` | 按角色限制渲染比例与缓存预算。 |

右键菜单和设置页写入同一份 `AppSettings`。翻译、音译改变后，从未叠加用户显隐的基础配置重新计算，避免先关闭再打开时丢失皮肤偏好。封面更新使用宿主的基础调色板，不以某一皮肤的覆盖色作为下一次计算起点。

1.1.1 的渲染器不能分别合成非焦点、焦点、已唱三种不同的混合模式，也不能只隐藏活动主行。旧 JSON 键仍可读取；统一混合可由宿主应用，无法表达的选项会输出一次诊断。新皮肤使用 `mixBlendMode` 或独立自绘层，详见[皮肤文档](skin-authoring-native.md)。

## 导入与导出

- 现有 TTML 先校验，不重新导出，避免丢失译文、音译、伴唱、注音与扩展元数据。
- 其他格式只有一个入口 `LyricsTTMLConverter`：本地文件、音频标签、在线搜索和编辑器粘贴都经它调用 `LyricsPipeline` 与 `LyricsExporter`，得到通过校验的 TTML。
- 制作人员行过滤、纯音乐占位符、间奏截断和伴唱、对唱识别只用于 LRC；LRC 与逐字 LRC A2 会合并同时间的译文。
- YRC、QRC、LYS、LYL、LQE 和 A2 自带每个字的时长，因此关闭 `fixOverlaps`，保留延续到下一行的尾音。
- 逐字 LRC 里只有一个词的行会被解析成行同步，写出前补回逐字标记，使它和其他行一样扫词。
- 在线歌词的时间已计入 `[offset:]`，转换时关闭 `applyOffsetTag`；本地文件照常应用。
- 文本不合法时返回导入错误，不能覆盖已有歌词。译文无法读取时只略去译文。

## 背景的生命周期

封面缩略图由共享 actor 在界面线程外解码。每个实例独立取消过时的加载并订阅音频；不可让隐藏的实例暂停其他窗口。柔和、标准、活跃分别请求 0.55、1、1.55 倍流速及 30、30、60 帧上限，并非实测帧率。失焦或暂停时停止采样并让动效收敛；完全遮挡、最小化、隐藏或被全屏视频覆盖时，移出渲染视图并释放绘制资源。重新显示后恢复当前封面。

时钟、皮肤数据与真机复核详见[歌词渲染与验收](lyric-rendering.md)。
