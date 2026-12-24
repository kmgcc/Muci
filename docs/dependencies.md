# 外部组件与构建依赖

kmgccc_player 的 Swift 代码由 Xcode 构建，歌词搜索、封面候选和系统播放状态读取还依赖若干独立运行组件，由 `scripts/bootstrap.sh` 统一取得、校验和构建。音频解码库由 Xcode 的 Prepare Audio Codecs 阶段调用固定构建脚本，随 App 打包。

```mermaid
flowchart LR
    Sources["固定版本的源码或归档"] --> Bootstrap["scripts/bootstrap.sh"]
    Bootstrap --> Products["可复现的 arm64 产品"]
    Products --> Xcode["Xcode Build Phases"]
    Xcode --> App["App bundle"]
```

## 准备环境

开发环境需要：

- Xcode 26.2 或更新版本（Swift 6）
- ARM64 Python 3.12，须支持 macOS 26。Homebrew 在 macOS 27 上安装的版本只能在 macOS 27 运行，这时用 `uv python install 3.12` 安装可移植的版本，bootstrap 会自动选用
- CMake 3.15 或更新版本
- Git、Git LFS、curl 和 Xcode Command Line Tools

```sh
./scripts/bootstrap.sh
```

普通 clone 即可；请确认 Git LFS 已下载资源。旧 AMLL 子模块不再是构建输入。

首次运行会下载依赖并构建 Apple Silicon 产物，之后根据源码、工具链和架构状态复用缓存。CI 与本地开发使用同一入口，贡献者不需要手工寻找或替换二进制文件。

支持按组件检查或重建：

```sh
./scripts/bootstrap.sh --check
./scripts/bootstrap.sh --check --component lddc
./scripts/bootstrap.sh --force --component lddc
```

组件名为 `lddc`、`qqmusic-helper`、`mediaremote` 和 `sacad`。

本机可选构建输入通过 `Config/LocalOverrides.xcconfig` 配置（可从同目录 `.example` 复制）。该文件缺失时工程照常构建，`verify.sh` 与 `build_app.sh` 会显式禁用本机构建扩展，确保结果可由 clean clone 复现。

## 组件概览

| 组件 | 运行边界 | 用途 | 失败时的降级 |
| --- | --- | --- | --- |
| LDDC Fetch Core | 本机回环 HTTP 服务 | 多来源歌词搜索、获取和格式处理 | LDDC 搜索不可用，本地 AMLL DB 仍可用 |
| QQ Music Helper | stdin/stdout JSON 子进程 | QQ 音乐元数据和封面候选 | QQ 候选不可用，其他来源独立 |
| MediaRemoteAdapter | 原生 framework 与流式 JSON | 系统 Now Playing 状态和控制 | 系统外部播放不可用，本地与 Apple Music 独立 |
| SACAD | 单次命令行进程 | 专辑封面搜索和下载 | SACAD 候选不可用 |

这些组件都通过各自的进程或协议边界隔离。Swift 侧只依赖稳定协议，不直接调用第三方服务内部 API。

## 音频解码库

`scripts/build-audio-codecs.sh` 构建 FFmpeg 8.1.3、WavPack 5.8.1 与固定提交的 DSD Nexus `libsacd_lite`，产物位于 App 的 `Resources/AudioCodecs`。Swift 通过统一解码工厂读取 PCM，运行时从 bundle 加载这些库。

脚本锁定源码版本、归档校验值、补丁和配置摘要。FFmpeg 使用 LGPL 配置，WavPack 使用 BSD-3-Clause，DSD Nexus 使用 LGPL-2.1-or-later。具体源码标识、修改说明与许可证见 `Dependencies/AudioCodecs/NOTICE.txt` 及随库打包的许可证文本。

### 解码与兼容性说明

- **统一入库验证**：导入、拖放和原位扫描使用统一的格式列表，入库前由对应解码器读取 PCM 验证。
- **整轨与镜像**：外置 CUE、FLAC 内嵌 CUE 与 SACD ISO 按曲目入库，每首独立匹配歌曲资料与歌词，同一专辑共享封面；托管模式下只保留一份整轨音频或 ISO 文件。
- **DSD 转换链路**：DSF、DFF（支持 DSD64/128/256 及 DFF 的 DST 压缩）与 SACD ISO 解码时转为 176.4 kHz Float32 PCM，接入现有音量、音效与频谱链路，技术信息中仍保留源采样率。
- **WavPack 混合模式**：`.wvc` 校正文件应与 `.wv` 放在同一目录并保持同名，解码时自动配对以还原无损音频。

## LDDC Fetch Core

[LDDC](https://github.com/chenmozhijin/LDDC) 的无界面 fetch core 被封装为本机 HTTP 服务，由 `LDDCServerManager` 按需启动。服务提供健康检查、搜索和歌词格式处理，Swift 不需要嵌入 Python 解释器 API。

bootstrap 使用 ARM64 Python 与 PyInstaller 生成 onedir 产品。运行时只使用 App bundle 中的服务，不依赖系统 Python 或开发目录。

许可证：GPL-3.0-only。

## QQ Music Helper

QQ Music Helper 将 [QQMusicApi](https://github.com/L-1124/QQMusicApi) 包装为逐行 JSON 子进程。App 每行写入一个请求，helper 每行返回一个 JSON 响应；诊断信息写入 stderr，保证 stdout 始终可由程序解析。

查询结果只是候选，仍须进入共享封面或元数据管线。Swift 不直接调用 QQ Music API，也不让 helper 绕过资料库持久化边界。

许可证：QQMusicApi 为 GPL-3.0-or-later，包装层随主仓库许可证。

## MediaRemoteAdapter

[MediaRemoteAdapter](https://github.com/ungive/mediaremote-adapter) 负责读取 macOS 系统正在播放的外部媒体状态，并提供当前可用的控制能力。`SystemNowPlayingProvider` 消费它的流式 JSON，维护连接状态、稳定曲目和进度基线。

bootstrap 从固定源码构建 Apple Silicon framework 与 client，避免提交或信任来源不明的预编译 framework。

许可证：BSD-3-Clause。

## SACAD

[SACAD](https://github.com/desbma/sacad) 按歌手、专辑和尺寸搜索封面。App 通过 `CoverDownloadService` 调用命令行程序，结果进入共享候选管线，SACAD 不直接修改资料库。

bootstrap 使用固定的 macOS ARM64 预编译产物并校验归档，不在本地重复编译。

许可证：MPL-2.0。

## Swift Package

工程通过 Swift Package Manager 使用以下编译期依赖，由 Xcode 根据已固定的 package resolution 解析；它们不进入 bootstrap 的外部进程构建链：

- [MelismaKit](https://github.com/kmgcc/melismakit/tree/90b32742826e50b6a91c9aaba1b12f39f84d3ef9)：工程与 `Package.resolved` 锁定提交 `90b32742826e50b6a91c9aaba1b12f39f84d3ef9`（1.1.1 之后、1.2.0 之前）。App 及测试目标使用 `MelismaKit`、`MelismaModel`、`MelismaFormats`、`MelismaBackground`、`MelismaControls`，由 Xcode 携带歌词与背景着色器资源。职责划分见[原生歌词与皮肤](native-lyrics.md)。`Resources/Fonts` 仍用于注册 Inter；AMLL DB 为独立歌词数据源。
- [WhatsNewKit](https://github.com/SvenTiigi/WhatsNewKit)：更新说明展示。
- [PLCrashReporter](https://github.com/microsoft/plcrashreporter)：在主 App 进程发生异常退出时生成 crash-safe pending report；App 只在下一次正常启动时导入和处理报告。
- [Sparkle](https://github.com/sparkle-project/Sparkle)：应用自动更新检查与交付框架。

## 可复现构建

bootstrap 把下载、源码、中间工作目录、最终产品和日志分开保存。Xcode 只复制最终产品，不从下载缓存、虚拟环境或构建中间目录取文件。

组件检查会验证固定版本、校验值、工具链状态、产品结构、`arm64` 架构和最低系统版本。`check-app-bundle.sh` 逐个检查 App 内的可执行文件与动态库，都必须能在 macOS 26 运行。App 运行时只从 `Bundle.main.resourceURL` 解析组件，不扫描仓库路径，不退回系统解释器，也不依赖环境变量寻找替代文件。

这条边界保证干净 clone、CI 和日常开发使用相同产品布局，也让单个组件失败时能够沿表中的方式独立降级。

## 常见问题与构建排查

- **Metal 资源缺失**：确认安装与所选 Xcode 配套的 Metal Toolchain，并用 `scripts/check-app-bundle.sh` 检查实际构建的 App。
- **Python 版本、架构或最低系统不符**：运行 `uv python install 3.12`，或用 `KMGCCC_ARM_PYTHON=/path/to/python3.12 ./scripts/bootstrap.sh` 指定解释器路径。
- **找不到 CMake**：安装 CMake 3.15 或更新版本（MediaRemoteAdapter 构建需要）。
- **Xcode 报外部组件产物缺失**：回到仓库根目录运行 `./scripts/bootstrap.sh`。
- **产物被判定为 stale 或单组件构建失败**：使用 `./scripts/bootstrap.sh --force --component <name>` 重建对应组件，并在 `.build/logs/` 查看完整构建日志。
- **Swift Package 解析失败**：确认网络可访问 GitHub 后在 Xcode 中重新解析依赖。

## 许可证

第三方许可证文本随 App 一同提供：

| 组件 | 许可证 |
| --- | --- |
| AMLL | AGPL-3.0-only |
| MelismaKit | AGPL-3.0-only |
| LDDC Fetch Core | GPL-3.0-only |
| QQMusicApi | GPL-3.0-or-later |
| MediaRemoteAdapter | BSD-3-Clause |
| SACAD | MPL-2.0 |
| WhatsNewKit | MIT |
| PLCrashReporter | MIT；内含 protobuf-c Apache-2.0 部分 |
| Sparkle | MIT |
| BoutiqueBitmap7x7_Circle_Dot | 自由软件许可（允许商业与非商业使用、修改与分发，衍生品沿用相同许可，见 `kmgccc_player/Resources/Licenses/BoutiqueBitmap7x7.txt`） |

## 品牌图形与字体衍生资源

| 资源 | 文件位置 | 来源与用途 |
| --- | --- | --- |
| Muci 菜单栏点阵字标（SVG） | `kmgccc_player/Resources/Brand/muci-menubar-wordmark.svg` | 基于 `BoutiqueBitmap7x7_Circle_Dot`（精品点阵体 7×7 圆形版）精简为 17 点（4 行均衡点阵）的 `Mu` 矢量路径，用于 macOS 菜单栏小尺寸单色品牌标识，不依赖运行环境字体 |
| Nymphaea 菜单栏标识（SVG） | `kmgccc_player/Resources/Brand/nymphaea/` | 睡莲叶 + 实心圆点小尺寸矢量源文件（线条/填充 × 单色/双色朱红 `#D65845`），供仓库内构建与贡献者参照；运行时由 `MenuBarNymphaeaMarkView` 以原生 CoreGraphics 矢量绘制 |
