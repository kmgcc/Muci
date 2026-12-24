# 参与贡献

Muci 由个人维护，合并节奏和方向会受维护时间影响。改动前把问题范围收窄、把验证结果写清楚，通常比一次改动很多区域更容易审阅。
感谢您的贡献和支持!
## 开始之前

新分支从最新 `main` 建立：

```sh
git switch main
git pull --ff-only origin main
git switch -c your-branch-name
```

不要把与改动无关的本地文件、格式化结果或历史实验带入 PR。

> [!NOTE]
> 本仓库于 2026-12-02 对 Git 历史进行了清理与瘦身（修正提交归属并移除早期历史构建产物）。在此之前克隆或 Fork 仓库的开发者，在提交新 PR 前请先同步到最新 `main`：
> - 无未合并改动时，在 GitHub Fork 页面选择 **Sync fork → Discard commits**，或在本地执行 `git fetch origin && git reset --hard origin/main`。
> - 已有本地开发分支时，请基于最新 `main` 新建分支，再通过 `git cherry-pick` 迁移自己的提交。

## 搭建开发环境

### 环境要求

- macOS 26.0 或更新版本（Apple Silicon Mac）
- Xcode 26.2 或更新版本（Swift 6）
- ARM64 Python 3.12（须支持 macOS 26，见 [外部组件](docs/dependencies.md#准备环境)）
- CMake 3.15 或更新版本
- Git、Git LFS、curl 和 Xcode Command Line Tools

### 克隆与首次构建

```sh
git clone https://github.com/kmgcc/Muci.git
cd Muci
./scripts/bootstrap.sh
./scripts/verify.sh
open kmgccc_player.xcodeproj
```

`bootstrap.sh` 会准备 LDDC Fetch Core、QQ Music Helper、MediaRemoteAdapter 和 SACAD 四个外部运行组件。歌词与网格背景由 Xcode 解析 Swift Package，不需要初始化旧 AMLL 子模块。首次运行需要下载依赖并编译多个 ARM64 产物，耗时较长；之后会比对源码和工具链状态，未变化的组件直接复用缓存。

本机可选构建输入通过 `Config/LocalOverrides.xcconfig` 配置，可从同目录的 `.example` 复制。该文件缺失时工程照常构建，`verify.sh` 与 `build_app.sh` 会显式禁用本机构建扩展，确保结果可由 clean clone 复现。

外部组件说明、构建失败排查与常见问题见 [外部组件与构建依赖](docs/dependencies.md)。

## 选择 Issue

小修复、拼写修正和文档修正可以直接提交 PR。以下改动建议先开 Issue，说明使用场景和可能影响的模块：

- 新功能、交互调整或会改变现有默认行为的改动；
- 新增、替换或升级第三方依赖；
- 修改 MelismaKit 依赖、歌词 timing、播放状态模型、曲库数据或导入流程；
- 跨多个界面或服务重构的改动。

安全问题不要开公开 Issue，处理方式见 `SECURITY.md`。

## 验证改动

`verify.sh` 是提交前的最低验证要求，包含依赖准备、ARM64 无签名 Debug 构建、LRC 回归、XCTest 和 App bundle 检查。如果只改了一个外部组件，可以先单独验证：

```sh
./scripts/bootstrap.sh --check --component mediaremote
./scripts/bootstrap.sh --force --component mediaremote
```

组件名：`lddc`、`qqmusic-helper`、`mediaremote`、`sacad`。

需要实际启动 App 时运行 `./scripts/build_and_run.sh`。需要验证 Release 产物时运行 `./scripts/build_app.sh Release`。

正式版本发生崩溃后，再次启动 App 会显示报告弹窗。点击“保存报告…”即可把经过客户端脱敏的 `.crash-report.json` 保存到本机；保存不会发送报告，也不会关闭弹窗，之后仍可选择取消或发送。弹窗内已经填写的操作说明会一并写入本地副本。

从对应的 [GitHub Release](https://github.com/kmgcc/Muci/releases) 下载 `kmgccc_player_<version>_<build>_<uuid-prefix>.symbols.zip`，确认 version、build、architecture 与 UUID 相符后，就可以在本地符号化。贡献者自己复现问题时也使用这套流程，无需访问项目的诊断后台。报告字段阅读、UUID 校验和 `atos` 命令见 [崩溃报告与分析](docs/crash-reporting.md)。公开 Issue 适合附上定位问题所需的最小报告内容；如果报告中带有操作说明，发布前可以再检查一次。

## 提交 Pull Request

PR 描述至少写清：

- 要解决的问题和改动范围；
- 关键实现选择和没有覆盖的边界；
- 实际运行过的命令和结果；
- 相关 Issue。

UI 改动附修改前后截图。动画、全屏或歌词改动最好附短视频，并说明测试过的窗口状态和播放来源。新功能或新增文案需要检查现有本地化，不要把用户可见字符串直接散落在代码里。

只有推送至 `integration/melismakit-1.0.0` 会触发专用的 macOS 集成检查，其他分支不依赖此工作流；合并前请在本机运行 `./scripts/verify.sh` 并在 PR 中附上结果，或由维护者在合并阶段执行。

## 高风险区域

以下模块改动后需要额外验证：

- **MelismaKit 与歌词 timing**：区分窗口歌词、全屏、cover blur、seek、暂停与恢复、重叠行和 lead-in。
- **播放来源切换**：分别验证本地播放、Apple Music 和系统正在播放。
- **外部 helper**：修改后单独检查对应组件和 App bundle 路径。
- **曲库持久化与迁移**：验证 `MuciLibraryStore` 的命令、表结构与[数据字典](docs/library-storage.md#数据字典)一致，以及旧 JSON 格式资料库的升级。
- **全屏与皮肤**：确认普通 Now Playing、全屏和主窗口内嵌三条路径。
- **封面颜色和频谱**：验证主题切换和可视化状态。

## 代码和仓库卫生

- 只提交属于本仓库的代码、文档、配置和测试。
- 不要提交 `.build/`、DerivedData、PyInstaller 中间目录、下载归档、App bundle、密钥、用户数据或本机绝对路径。
- 不要做与改动无关的大规模格式化、改名或文件搬迁。
- 发现与本次改动无关、但有实际工程影响的问题，在 PR 或 Issue 中说明位置、证据、影响和建议方向，不要顺手改写；是否处理由维护者安排。
- 保留 `Resources/Fonts` 下的 Inter 字体。改动歌词时序前先读[时间域与验收](docs/lyric-rendering.md)，并与锁定包做差分测试。
- QQ Music API 只能经 bundled helper 使用，不要在 Swift 中直接调用第三方 API。
