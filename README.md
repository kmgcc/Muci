<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/icon-dark.png" />
    <img src="docs/assets/readme/icon-light.png" width="160" alt="Muci Icon" />
  </picture>
</p>

<h1 align="center">Muci</h1>

<p align="center">
  一款面向 macOS 的开源原生音乐播放器，专注于本地音乐与富有艺术感的播放体验。
</p>

<p align="center">
  <a href="https://github.com/kmgcc/Muci/releases/latest">
    <img src="https://img.shields.io/github/v/release/kmgcc/Muci?style=flat-square&label=Release&color=B55852&labelColor=2B2D28" alt="最新版本" />
  </a>
  <a href="#系统要求与安装">
    <img src="https://img.shields.io/badge/macOS-26%2B%20Apple%20Silicon-4E6F88?style=flat-square&labelColor=2B2D28" alt="macOS 26+ Apple Silicon" />
  </a>
  <a href="https://github.com/kmgcc/Muci/releases">
    <img src="https://img.shields.io/github/downloads/kmgcc/Muci/total?style=flat-square&label=Downloads&color=687B57&labelColor=2B2D28" alt="总下载量" />
  </a>
  <a href="https://github.com/kmgcc/Muci/stargazers">
    <img src="https://img.shields.io/github/stars/kmgcc/Muci?style=flat-square&label=Stars&color=9B704D&labelColor=2B2D28" alt="GitHub Stars" />
  </a>
  <a href="LICENSE.txt">
    <img src="https://img.shields.io/badge/License-AGPL--3.0-5C6458?style=flat-square&labelColor=2B2D28" alt="AGPL-3.0 许可证" />
  </a>
</p>

<p align="center">
  <a href="https://github.com/kmgcc/Muci/releases/latest">下载最新版本</a>
  &nbsp;&nbsp;|&nbsp;&nbsp;
  <a href="https://player.kmgccc.cn">官方网站</a>
  &nbsp;&nbsp;|&nbsp;&nbsp;
  <a href="docs/README.md">技术文档</a>
</p>

<p align="center">
  <img src="docs/assets/readme/main-light.webp" width="48.8%" alt="Muci 浅色模式主界面" />
  &nbsp;
  <img src="docs/assets/readme/main-dark.webp" width="48.8%" alt="Muci 深色模式主界面" />
</p>

如果在使用过程中遇到问题，或有什么好的想法，欢迎通过 [GitHub Issues](https://github.com/kmgcc/Muci/issues) 或官网与我交流。

> 作为喜欢音乐，绘画多年的枸，如今踏入 cs 的殿堂（bu 希望能为音乐播放器添一点随性而独特的美感。感谢你的使用与喜欢！

## 皮肤与视觉

你可以根据自己的喜好选择不同的播放界面。Muci 提供画框、光碟、磁带、全景、字潮、Apple 风格和 AM 等皮肤，既有对经典音乐播放设备的还原，也有以歌词和动态画面为主的设计。

界面可以随专辑封面自动调整配色，也可以使用预设的颜色。每款皮肤的歌词字体、字号与字重均可独立调整。

<p align="center">
  <img src="docs/assets/readme/skin-zichao-1.webp" width="48.8%" alt="字潮全屏皮肤：双语动态歌词与电影画幅" />
  &nbsp;
  <img src="docs/assets/readme/skin-zichao-2.webp" width="48.8%" alt="字潮全屏皮肤：中文动态歌词与光晕效果" />
  <br>
  <img src="docs/assets/readme/skin-panorama-light.webp" width="48.8%" alt="全景全屏皮肤：封面渐进模糊与逐字歌词" />
  &nbsp;
  <img src="docs/assets/readme/skin-disc.webp" width="48.8%" alt="光碟全屏皮肤：旋转光碟与实时频谱" />
  <br>
  <img src="docs/assets/readme/skin-frame.webp" width="48.8%" alt="画框全屏皮肤：专辑封面、频谱与歌词" />
  &nbsp;
  <img src="docs/assets/readme/skin-cassette.webp" width="48.8%" alt="磁带皮肤：磁带卡座与插画背景" />
</p>

## 主要功能

### 歌词与视觉效果

- **动态歌词**：支持逐字同步、平滑滚动、翻译、罗马音和注音。你可以在主窗口、全屏或悬浮窗口中查看歌词，点击歌词即可跳转到歌曲中的对应位置。支持自动查找歌词，也可以导入 LRC、YRC、QRC、TTML 等格式的歌词文件。
- **字潮**：一款以动态歌词为主要表现形式的皮肤，结合了文字排版、光影与粒子效果。开启电影模式后，可以体验不同的电影画幅、刻意保留的低帧率顿挫感，以及自然的运动模糊，让原本流畅的歌词动画呈现出类似电影片段的观感。你也可以使用热浪滤镜，模拟热空气造成的画面扭曲。
- **音频可视化**：在本地播放时，可以通过实时频谱、波形和 LED 电平表观察音乐的变化。HDR 电平表可在支持 XDR 的屏幕上呈现更明亮的灯光效果。
- **动态封面**：可以为歌曲或专辑查找 Apple Music 的动态封面，也可以使用自己喜欢的视频作为封面。支持将 MP4、M4V 和 MOV 视频直接导入资料库播放。
- **自定义皮肤（Beta）**：如果你喜欢设计，也可以自己创作播放皮肤，自由安排界面布局、动画、滤镜和交互方式，并在制作过程中实时预览。详见[皮肤制作指南](docs/skin-authoring-native.md)。

### 本地音乐资料库

- **音乐收藏**：支持建立多个独立资料库。你可以直接使用已有的音乐文件夹，保留原有的文件位置，也可以将音乐交由 Muci 统一管理。支持按专辑、艺人、文件夹或歌单浏览。
- **歌曲资料补全**：可以自动或手动查找歌词、高清封面、艺人与专辑介绍，并按发行时的曲序整理专辑。整套资料库的信息可以在后台补全，手动修改过的内容会得到保留。
- **搜索与歌单**：可以通过歌名、艺人、专辑或歌词内容搜索音乐。支持拖动歌曲调整顺序，也可以将歌单与本地文件夹关联，让歌单随文件夹内容更新。
- **随机播放**：除了普通随机播放，还可以选择偏好随机播放，根据平时的收听习惯调整选曲，让喜欢的音乐更容易再次听到。

资料库和搜索均在本地运行。查找歌词、封面及歌曲资料等功能需要联网。你可以选择自动扫描音乐文件夹，也可以手动刷新资料库。

### 音频播放与音效

- **播放体验**：支持无缝播放、播放与暂停时的淡入淡出，以及保留歌曲原有动态的音量均衡。支持蓝牙设备延迟适配，并可在兼容设备上使用 macOS 的空间音频与头部跟踪功能。
- **音效**：内置参数均衡器、低音增强、混响、立体声扩展、交叉馈送、电子管模拟、动态压缩等音效，也支持自行编写音效脚本。你可以自由调整音效的顺序，为不同的耳机和扬声器分别保存设置。

### 外部播放

使用 Apple Music 或其他受支持的播放器听歌时，也可以在 Muci 中查看封面和动态歌词，使用全屏皮肤欣赏音乐，并进行播放控制。Muci 可以自动查找对应的歌词与封面，你也可以为不同的播放来源单独调整歌词的时间偏移。

### AI 与自动化

Muci 提供 MCP、CLI 和 Agent Skill。接入 AI Agent 后，你可以直接用自然语言让它帮你整理音乐资料库、批量补充歌曲信息和封面、创建歌单、调整音效或控制播放。

如果你习惯使用命令行，也可以通过 CLI 完成这些操作。详见 [MCP 接入指南](docs/automation-mcp.md)和 [CLI 使用文档](docs/automation-cli-reference.md)。

## 音频格式

| 类型 | 支持格式 |
| --- | --- |
| 无损与 PCM | FLAC、ALAC、WAV、AIFF、CAF、APE、WavPack（含 `.wvc` 混合校正）、TTA、RF64、Wave64、WMA Lossless |
| 有损 | MP3、AAC、Ogg Vorbis、Opus、无 DRM 的 WMA |
| DSD | DSF、DFF（支持 DSD64 / 128 / 256 及 DFF 的 DST 压缩） |
| 整轨、镜像与视频 | 外置 CUE、FLAC 内嵌 CUE、SACD ISO、MP4 / M4V / MOV（视频导入） |
| 加密转换 | NCM（导入时解密转换） |

CUE 整轨和 SACD ISO 支持按曲目导入，可以分别播放、匹配歌曲资料和歌词。DSD 播放时转换为 176.4 kHz PCM。WavPack 混合模式支持同名 `.wvc` 校正文件。

更多格式及兼容性说明见[音频解码文档](docs/dependencies.md#音频解码库)。

## 系统要求与安装

**macOS 26.0 或更新版本，搭载 Apple 芯片的 Mac（暂不支持 Intel Mac）。**

前往 [GitHub Releases](https://github.com/kmgcc/Muci/releases/latest) 下载最新的 DMG 安装包，打开后将 Muci 拖入「应用程序」即可。已经安装 Muci 的用户可以在应用内直接更新，并继续使用原有的资料库。

## 路线图

以下是 Muci 接下来的主要演进方向，会随实际开发节奏动态调整，欢迎在 [GitHub Issues](https://github.com/kmgcc/Muci/issues) 中交流想法。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/roadmap-dark.svg" />
    <img src="docs/assets/readme/roadmap-light.svg" width="100%" alt="Muci 路线图" />
  </picture>
</p>

## 文档与参与贡献

- [文档总览](docs/README.md)
- [更新日志](CHANGELOG.md)
- [源码构建与参与贡献](CONTRIBUTING.md)
- [自定义皮肤制作](docs/skin-authoring-native.md)
- [MCP 接入指南](docs/automation-mcp.md)

欢迎通过 [GitHub Issues](https://github.com/kmgcc/Muci/issues) 反馈问题或提出建议，也欢迎在 [GitHub Discussions](https://github.com/kmgcc/Muci/discussions) 中分享自定义皮肤与使用交流。安全问题请通过 [SECURITY.md](SECURITY.md) 中的渠道报告。

## 致谢

### 开源组件

本项目在开发过程中使用或集成了以下开源项目：

- **[applemusic-like-lyrics (AMLL)](https://github.com/amll-dev/applemusic-like-lyrics)** — 歌词背景网格动效，通过项目维护的 [integration fork](https://github.com/kmgcc/applemusic-like-lyrics-kmgcccplayer-integration) 集成
- **[MelismaKit](https://github.com/kmgcc/melismakit)** — 原生 Swift 歌词排版与动效渲染引擎
- **[apple-like-waves](https://github.com/kmgcc/apple-like-waves)** — 胶囊音频频谱与物理波形可视化算法
- **[LDDC](https://github.com/chenmozhijin/LDDC)** — 歌词获取与匹配
- **[FFmpeg](https://ffmpeg.org)** — 通用音频解封装、解码与 DSD/DST 转 PCM
- **[WavPack](https://www.wavpack.com)** — WavPack 无损、混合模式与校正文件读取
- **[DSD Nexus](https://github.com/wichers/dsd-nexus)** — SACD ISO 目录与音频帧读取
- **[ncmdump](https://github.com/taurusxin/ncmdump)** — NCM 格式解密
- **[sacad](https://github.com/desbma/sacad)** — 专辑封面搜索与下载
- **[QQMusicApi](https://github.com/L-1124/QQMusicApi)** — QQ 音乐元数据与封面查询
- **[MediaRemote Adapter](https://github.com/ungive/mediaremote-adapter)** — macOS 外部播放状态读取与控制
- **[WhatsNewKit](https://github.com/SvenTiigi/WhatsNewKit)** — 应用更新说明展示
- **[PLCrashReporter](https://github.com/microsoft/plcrashreporter)** — 主 App 进程崩溃报告捕获
- **[Sparkle](https://github.com/sparkle-project/Sparkle)** — 软件自动更新检查与交付框架

### 灵感与设计参考

本项目在界面设计与动态歌词视觉上吸收了以下开源项目的灵感与思路：

- **[Folia](https://github.com/chthollyphile/folia-major)** — 界面设计与沉浸式动态歌词动效灵感

## 美术素材版权声明

除代码及另有说明的第三方内容外，本项目相关的美术素材（包括界面插画、UI 装饰、贴图、角色设计、图形元素及其他视觉素材）均为作者原创作品，著作权及相关权利均由作者保留。未经作者事先书面授权，不得复制、转载、分发、修改、改编、商用、二次创作、提取，或用于机器学习与生成式 AI 相关用途。

保留一切权利。Copyright © kmg. All rights reserved.

## 许可证

代码基于 GNU Affero General Public License v3.0 (AGPL-3.0) 发布。第三方组件遵循各自的开源许可证，详见应用内 About 页面及 `Licenses` 目录。

支持 macOS 26 及以上 Apple Silicon Mac。

## Star History

<a href="https://star-history.com/#kmgcc/Muci&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=kmgcc/Muci&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=kmgcc/Muci&type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=kmgcc/Muci&type=Date" width="100%" />
  </picture>
</a>
