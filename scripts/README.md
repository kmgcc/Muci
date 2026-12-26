# 项目脚本

以下命令均从仓库根目录运行。

常规改动的构建和测试由维护者显式运行。符合仓库重大工程变更标准时，Agent 可在实现全部完成后做一次最终 Debug build-only 编译，并只为修复编译错误再次 build；该例外不包括测试、启动 App、`build_and_run.sh`、`verify.sh` 或 Release 构建。其余编译和测试须用户在当前任务明确要求。

## 常用入口

### `bootstrap.sh`

准备 App 需要的四个外部运行组件，产物写入 `.build/products/`，由 Xcode Build Phase 复制进 App bundle。

```sh
./scripts/bootstrap.sh
./scripts/bootstrap.sh --check
./scripts/bootstrap.sh --check --component mediaremote
./scripts/bootstrap.sh --force --component lddc
```

### `build_and_run.sh`

构建并启动 App，默认使用 Debug：

```sh
./scripts/build_and_run.sh
CONFIGURATION=Release ./scripts/build_and_run.sh
```

标准本机构建会读取可选的 `Config/LocalOverrides.xcconfig`。

以独立身份运行 “Muci Dev”（`kmgccc.player.dev`），偏好、资料库、缓存与系统权限同日常使用的 Muci 分开：

```sh
./scripts/build_and_run.sh --dev      # 沿用上次的开发数据
./scripts/build_and_run.sh --fresh    # 开发数据移入废纸篓，按全新安装启动
./scripts/build_and_run.sh --upgrade-from 26   # 按从 Build 26 升级后的首次启动运行
./scripts/build_and_run.sh --dev --test-mode   # 自动化测试：启用调试钩子，收起主动出现的提示
```

`--upgrade-from` 沿用开发资料库，每次启动都重放升级后的首次启动，并缩短提示的等待时间。

`--test-mode` 等同于设置 `KMGCCC_TEST_MODE=1`，仅用于 Debug 构建。新手引导、更新公告、功能提示、自动更新检查与季节装饰保持收起，提示状态写入独立的临时偏好域；首次启动直接建立默认资料库。从设置中打开引导、`--upgrade-from` 或季节装饰启动参数等明确要求的内容照常显示。

默认资料库位于 `~/Music/Muci Dev/`，构建产物位于 `build/DerivedData-dev/`。启动前仍会结束正在运行的 Muci。

`--identity <名称>` 另建一份独立安装 “Muci Dev <名称>”，偏好、资料库、缓存与系统权限均不与其他版本共用，适合改动数据库结构的分支。它与日常 Muci、Muci Dev 同时运行，启动前只结束自己。`dev-app.sh` 通过 `KMGCCC_DEV_IDENTITY=<名称>` 操作它。

```sh
./scripts/build_and_run.sh --identity sources --test-mode
KMGCCC_DEV_IDENTITY=sources ./scripts/dev-app.sh state
```

### `build_app.sh`

构建 App 并执行 bundle 完整性检查，默认保留 DerivedData 缓存。该入口显式禁用本机构建扩展；需要全新构建时使用 `CLEAN_BUILD=1`，也可通过 `DERIVED_DATA_PATH` 指定独立目录。
构建前后都会检查 MelismaKit 的依赖来源，默认 `MELISMAKIT_EXPECTED_SOURCE=auto`，按 Xcode 工程配置接受本地或远程依赖。

用户协议和隐私政策位于受版本控制的 `kmgccc_player/LegalDocuments/`，属于公开且必需的运行资源；不要用本机忽略目录替代它们。

```sh
./scripts/build_app.sh Debug
./scripts/build_app.sh Release
CLEAN_BUILD=1 ./scripts/build_app.sh Release
```

要生成 Developer ID 发行签名 App，显式提供本机签名身份；脚本会把这些参数传给
`xcodebuild`，避免 Release 配置中的开发签名默认值被误用：

```sh
CODE_SIGNING_ALLOWED=YES \
CODE_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
CODE_SIGN_STYLE=Manual \
DEVELOPMENT_TEAM=TEAMID \
CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
OUTPUT_DIR=/tmp/kmgccc-player-release \
./scripts/build_app.sh Release
```

签名 Release 构建会检查实际输出 App 的 Apple Events 签名能力、用途说明和 Hardened Runtime；这个检查不替代公证、staple、Gatekeeper 或实际安装启动。

可通过 `OUTPUT_DIR` 将最终 App 复制到指定目录。

### `verify.sh`

手动运行的完整门禁包括 bootstrap、动效与 UI 静态检查、ARM64 无签名 Debug 构建、独立回归、资料库套件测试、串行 XCTest 和 App bundle 检查。独立回归覆盖 LRC、CostBoundedCache、封面缓存 generation、设备遥测、外部播放权限与签名检查和资料库规范化。构建与测试阶段显式禁用本机构建扩展。本机完整门禁由维护者显式运行。仅需独立回归时使用 `./scripts/verify.sh --standalone`。
它按 Xcode 工程配置检查 MelismaKit 来源，默认接受本地和远程依赖。

```sh
./scripts/verify.sh
```

失败日志写入临时目录；设置 `KMGCCC_KEEP_VERIFY_OUTPUT=1` 可保留成功产物。

### MelismaKit 集成验证

草稿 PR 仍沿用 `integration/melismakit-1.0.0` 分支名，实际锁定 MelismaKit **1.1.1**。推送时 macOS 工作流检查远程依赖和解析后的 checkout、上游包与独立消费者、第三方皮肤示例、完整 App 的无签名 Debug / Release 构建、测试目标编译和串行 XCTest。公开时间表与 v2 投影的对照测试 `SkinCueParityTests` 直接在宿主内运行。有图形会话时还会启动 Debug App，验证窗口、全屏和第三方皮肤的挂载与切换。它不负责发布或部署，也不替代真机视觉与交互验收。

### `check-app-bundle.sh`

检查 App 可执行文件、Inter 字体、歌词与背景的 SwiftPM 着色器、外部 helper、MediaRemoteAdapter、本地化和许可证，并拒绝常见开发文件进入 bundle。

```sh
./scripts/check-app-bundle.sh /path/to/kmgccc_player.app
```

### check-app-process-state.sh

默认只读检查当前是否已有 kmgccc_player 进程，并输出 PID、父进程、启动时间和实际命令路径。
发现进程时返回失败码。传入 --terminate-existing 后，只处理精确匹配的 kmgccc_player 进程：
先发送 TERM，等待退出，必要时发送 KILL。

    ./scripts/check-app-process-state.sh
    ./scripts/check-app-process-state.sh --terminate-existing

### check-melismakit-dependency.sh

检查 App 的 Swift Package 依赖来源和构建日志。默认跟随 Xcode 工程配置，接受本地或远程 MelismaKit。远程版本由工程的版本约束和 `Package.resolved` 管理，缺少 pin、来源不符或版本与提交不匹配时检查失败。

```sh
./scripts/check-melismakit-dependency.sh
./scripts/check-melismakit-dependency.sh --build-log /path/to/xcodebuild.log
./scripts/check-melismakit-dependency.sh --require-local
./scripts/check-melismakit-dependency.sh --require-remote
```

`build_and_run.sh`、`build_app.sh` 和 `verify.sh` 默认使用 `MELISMAKIT_EXPECTED_SOURCE=auto`。日志缺少组件源码路径时仅提示，适用于复用组件缓存的增量构建。发现来源冲突时阻塞。

当前任务直接修改本地组件时，使用 `MELISMAKIT_EXPECTED_SOURCE=local` 并确认实际编译输入采用这次组件修改。需要限定远程来源时可设置 `MELISMAKIT_EXPECTED_SOURCE=remote`。

### check-ui-consistency.sh

检查本次新增或修改的 SwiftUI/AppKit UI 代码是否引入已知的局部样式漂移。默认只检查变更
行和未跟踪的新文件，不会把历史遗留问题混入当前任务；--all 用于一次性审计指定 UI
目录。涉及新增用户文案时使用 --strict-copy，把明显的反向解释交给门禁处理。

运行方式：

    ./scripts/check-ui-consistency.sh
    ./scripts/check-ui-consistency.sh --strict-copy
    ./scripts/check-ui-consistency.sh --all

## Xcode 构建支持

### `run_build_extension.sh`

Xcode 的 `Run Optional Build Hook` Build Phase 调用此适配器。默认设置位于 `Config/Project.xcconfig`：

- `BUILD_EXTENSION_MODE`：`auto`（默认）、`enabled` 或 `disabled`。
- `BUILD_EXTENSION_HOOK`：可选的本机可执行文件路径。
- `BUILD_EXTENSION_STRICT`：`YES` 时，启用扩展但 hook 缺失或无输出会令构建失败。

本机需要扩展时，将 `Config/LocalOverrides.xcconfig.example` 复制为 `Config/LocalOverrides.xcconfig` 并设置 hook。Xcode 调用 hook 时传入 `--output <临时目录>`；hook 只应在该目录生成顶层输出。适配器成功后再更新 App resources，失败时保留上一轮完整输出；禁用或移除 hook 时会清除上一轮记录的扩展输出。

## 依赖维护

`components/` 包含各组件 bootstrap 子脚本，`lib/common.sh` 提供共享函数；它们由 `bootstrap.sh` 调用，不应作为独立入口。

## 发布与仓库审计

```sh
./scripts/verify_textual_hygiene.sh
FROZEN_SHA="$(git rev-parse HEAD)"
./scripts/audit_release_contents.sh --ref origin/main --ref "$FROZEN_SHA" --reflogs
```

`audit_release_contents.sh` 检查跟踪路径、所选 Git 历史和可选 App bundle。准备推送或发布时，应在只含待发布 refs 的干净克隆中运行上面的命令；它不会把不随 refs 传输的本机不可达对象误算进发布范围。需要对当前本机对象库做取证时，才额外传入 `--unreachable`；`verify_repository_hygiene.sh` 是包含所有本机 refs 和不可达对象的全面取证入口，不是发布线的默认命令。

最终 App 中受控路径下的加密素材容器和编译后 Metal library 属于可分发运行产物；源码、明文素材、脚本，以及这些运行产物出现在公开工作树或 Git 历史中仍会阻断发布。它们不属于 `verify.sh` 的 PR 门禁。

公开发布按以下顺序收口：

1. 用已合并且通过 CI 的精确提交构建、审计并准备 Draft Release；Draft 只包含 DMG、`.symbols.zip` 和 `.sha256`。
2. 复核 Draft 的目标提交、资产 digest、签名说明和安装说明后，先发布 GitHub Release。
3. Release 已公开且 `/releases/latest` 指向新版本后，再通过独立 PR 更新 `pages/version.json`。不要让在线更新元数据提前指向仍处于 Draft 的版本。

### Apple Music 授权验收

使用正式签名的构建，挂载待发布 DMG 后，对其中的最终 App 校验，不要用 DerivedData 里的 Debug 包代替：

```sh
./scripts/audit_release_contents.sh --ref HEAD --app "/Volumes/Muci/Muci.app"
# 非完整发布审核，仅查看 Apple Events 所需签名配置时：
./scripts/check-apple-music-signature.sh "/Volumes/Muci/Muci.app"
```

自动回归（不会启动「音乐」或更改系统权限）：

```sh
./Tests/run_external_playback_access_regression.sh
./Tests/run_apple_music_signature_regression.sh  # macOS，临时签名样本
```

macOS 26、27 分别在干净测试账号或 VM 中验证正式签名包：

1. 首次启动用本地音乐、只打开设置、以及重启恢复上次外部源时，都不应在后台弹 Apple Events 授权。
2. 首次引导和「设置 → 外部播放」分别用新权限状态测试：「音乐」未启动/已启动各一次。点「连接 Apple Music」一次，允许后能跟随、暂停和切歌。测试账号应没有既有 Muci 自动化记录；仅关闭现有开关不等同于首次授权。
3. 测系统弹窗内拒绝，再测已授权后手动撤回。App 显示准确路径，不反复弹窗；重新打开「系统设置 → 隐私与安全 → 自动化 → Muci → 音乐」后，切回 App 状态刷新、跟歌恢复。
4. 使用其他实际播放器播放/停止；分别看组件就绪、读到曲目和断开。点击「重新检测」不跳系统设置；系统音频录制单独从实时可视化开启。

## 约定

- 脚本从仓库根目录运行，并自行解析仓库路径。
- 构建产物放入已忽略的本地目录或临时目录。
- `Config/LocalOverrides.xcconfig` 是本机文件，不能提交。
- `verify.sh` 是由维护者显式运行的合并前门禁；重大工程变更的最终编译许可不包含它，Agent 仅在用户于当前任务明确要求时运行。发布审计保持独立。
