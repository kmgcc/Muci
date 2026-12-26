# 实现约束与坑（PITFALLS）

只收录**当前仍然生效**的实现约束与已知坑。改对应功能代码前先读本页；条目失效时直接改写或删除，不保留历史版本。

## 歌词渲染（MelismaKit 与原生背景）

- 生产环境歌词只采用原生 `MelismaKit` 引擎（Core Text + Metal）；不要在歌词渲染层中引入 DOM、JavaScript bridge 或歌词 WebView fallback。
- `Resources/Fonts` 仍用于注册 Inter，不能随退役的网页背景一起清理。旧 AMLL 子模块不参与构建。
- `MelismaMeshBackdropView` 承载的是 `FluidBackdropView`。隐藏和完全遮挡时仅设暂停不够，要停止采样、移出宿主并释放渲染资源。
- 歌词转换交给 `MelismaFormats`，入口是 `LyricsTTMLConverter`；升级 Kit 或调整转换选项时，同时检查搜索索引、全屏时序提取和 `TTMLDecoder`。皮肤点击应按源时间跳转，不能直接使用提前后的行起点。
- **场景皮肤的 `mixBlendMode` 必须在 `SkinSceneNodeV2View` 的节点层应用：节点 frame 建立之后、`.position(centre)` 之前**（`SkinLyricsSlot.resolvedBlend(...)`）。不要放回 `SkinLyricsSlot` 内部：SwiftUI 会为 slot 多包一层只有单个子层的 graphics 层，`compositingFilter=plusL` 落在其唯一子层上时，Core Animation 只在「同一个 superlayer 的兄弟层」之间找 backdrop，这里没有兄弟，filter 被静默忽略、退化成 source-over，看起来就是 normal。`layer` 上有 `plusL` 不代表生效：要查 **该 layer 的 superlayer 有多少 sublayers**（工作正常时它是 1040 宽 hosting 层的普通兄弟之一），并做同状态 A/B（清掉 filter 后像素若完全不变就是被忽略）。也不要把 `.blendMode` 放到 `.position` 之后：节点会扩成整窗宽、mask 失配，歌词会直接不可见。`.clipped()` 也会额外生成 clip 层，画面范围交给 `SkinLyricsEdgeFade` 的 mask 即可。

## 全屏

- 系统全屏、窗口模拟全屏、主窗口内嵌是**三条独立路径**：样式、遮挡、过渡各自维护。修好其中一条不代表另外两条没问题；涉及全屏的改动三条都要人工检查。

## 播放来源与展示

- 改跨来源展示字段（本地 / Apple Music / 系统 Now Playing）时，本地与外部两条链路都要查。
- 改播放来源或展示模型时，要过一遍 Now Playing、MiniPlayer、全屏、歌词、Dock、遥测——它们都消费 `NowPlayingPresentation` 统一发布。
- 控制命令一律进 `PlaybackCoordinator`；不要在 UI 层另开控制通道。

## 资料库

- 写入只经 `MuciLibraryStore` 的命令；界面、自动化与后台任务都不直接执行 SQL。一条命令是一个事务，界面靠它发布的变更说明刷新，绕过命令会让列表、队列与搜索索引停在旧值。
- 表结构当前为第 2 版，第 1 版随 Muci 2.6.0 发布。改表时增加 `user_version`，在 `SchemaUpgrade` 中写升级步骤，已经发布的步骤不再改动；升级后的结构须与新建的一致。同时更新[数据字典](library-storage.md#数据字典)，旧 JSON 资料库的读取代码只放在 `Legacy` 与升级相关的文件里。
- 工程启用了 Approachable Concurrency，`nonisolated async` 函数沿用调用者的执行环境，从主线程调用时仍占用主线程。读取大量文件或数据库的工作要放到自己的队列或 actor。

## 主题与频谱

- 主题颜色只经 `ThemeStore` / `SemanticPalette`；绕过它们直接取色会在深浅色切换与 P3 输出上出问题。
- 频谱视图共享 `LEDMeterServiceProvider` / `AudioAnalysisHub` 分析服务；**禁止**为单个视图另装 AVAudioEngine tap。

## 弹窗与按钮

- Liquid Glass 的点击命中由**被包裹内容**的 content shape 决定，不是由 `glassEffect(_:in:)` 的形状决定。交互式玻璃（`.interactive()`）必须裹在已经声明 `contentShape` 的内容上：`PopupButtonAppearance`（PopupKit）与 `AppPanelButtonStyle` 都先在 label 上声明 `Capsule`，再应用 `glassEffect`。只在 `glassEffect` 之后补 `contentShape` 时，胶囊里除文字外的区域会表现为按下有玻璃高亮、动作不触发；2026-10-15 歌曲信息编辑弹窗的取消 / 保存更改点不动就是这个原因。新增玻璃按钮时保持「label → contentShape → glassEffect」的顺序。

## 外部组件

- 外部组件一律从 `Bundle.main.resourceURL` 解析；不要添加系统 Python、venv 或环境变量 fallback。
- Swift 不直接调用 QQMusicApi 或其他第三方 API；QQMusic 只经 bundle 内 `qqmusic-helper`（stdout 只输出 JSON，诊断走 stderr）。

## 工程

- 工程使用 Xcode **文件夹同步组**（PBXFileSystemSynchronizedRootGroup，无 membershipExceptions）：**App target** 的 8 个同步目录（AppKit、Models、Rendering、Services、Skins、Utilities、ViewModels、Views）里新建 `.swift` 文件即自动入 target，不需要也不应该手改 project.pbxproj 登记文件。
- `kmgccc_playerTests/` **不是**同步组：新增测试文件必须显式登记进 test target 的 Sources，否则文件会安静地永不编译、永不运行（先例：两个测试文件自 2026-09-03 起从未执行，2026-10-09 已按删除处理）。提交测试前对一次账：`ls kmgccc_playerTests/*.swift` 的文件必须都能在 project.pbxproj 里找到对应登记项。test target 现在只编译测试文件，类型统一经 `@testable import kmgccc_player` 取自 App 模块；2026-10-09 已清掉此前显式编译的 26 个重复生产源，不要再把生产源码加进 test target。
- 两套测试定位不同：`kmgccc_playerTests/` 是挂在 scheme 上的 XCTest target（宿主测试，经 `TEST_HOST` 链接 App）；`Tests/` 是用 `xcrun swiftc -parse-as-library` 直接编译被测源码的轻量脚本回归（刻意不依赖 App target）。新增测试先想清楚进哪条轨。
- XCTest 宿主就是 App 本体，进程名与真 App 相同（都是 `kmgccc_player`）。门禁运行期间按名字清场会杀掉测试宿主，报错形态是 `The test runner exited with code 0 before finishing running tests`，与提交内容无关，且会让整次门禁结果无法归因。`check-app-process-state.sh --terminate-existing` 现在识别 XCTest 宿主并拒绝终止；`verify.sh` 在开跑前与 XCTest 前各检查一次，发现已有 App 实例或本工作区的并发 `xcodebuild` 时直接拒绝运行。手工运行 App 走 `build_and_run.sh`，它使用独立的 `build/DerivedData-run`，不要与临时测试构建共用产物目录。
- 日志使用现有 `Log` 分类，**不加临时 `print`**——严禁在业务逻辑中引入裸 print，统一走现有 `Log` 分类。

## 提交与验证

- 常规改动不编译。只有跨核心子系统并改动共享接口/owner、资料库迁移或实质改变组件依赖边界等重大工程变更，才可在全部实现完成后做一次最终 Debug build-only 编译；文件数和 diff 大小不算，判断不确定时不编译。失败时只修编译错误并再次 build 确认。该例外不包括测试、启动 App、`build_and_run.sh`、`verify.sh` 或 Release 构建；这些仍需用户本轮明确要求。只有推送至 `integration/melismakit-1.0.0` 会触发专用的 macOS 集成检查，其他分支不依赖此工作流；发布审计与私有资源验证**不进** verify.sh，合并门禁由维护者在本机执行。
- 本仓库常有并行会话同时工作：动 git 分支、删产物、跑大规模清理前，先 `git status` + `git log` 确认没人在干活；squash 合并的分支不是 main 的祖先，删分支前先打 tag。
