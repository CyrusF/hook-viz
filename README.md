# Hook Viz

原生 macOS 14+ Hook 管理工具。SwiftUI 界面、独立 LaunchAgent、XPC、本地 SQLite。关闭主窗口会退出界面，后台继续运行；没有菜单栏常驻图标。

## 构建与运行

需要 Xcode 15+ / Swift 5.9+。首次构建下载固定版本的 TOMLKit 0.6.0；应用运行不需要网络、Python 或 Node。

```sh
bash scripts/build-app.sh
open 'dist/Hook Viz.app'
```

默认生成本机架构的 Release `.app`，使用本地 ad-hoc 签名。正式分发给其他 Mac 时，用 `SIGNING_IDENTITY='Developer ID Application: …' bash scripts/build-app.sh` 签名并按 Apple 流程公证。此仓库不包含签名证书或自动发布流程。

发布包可一次构建 Apple Silicon、Intel 和 Universal 三个版本：

```sh
bash scripts/package-releases.sh
```

本地 ad-hoc 构建更新后，macOS 可能把通知发送方视为新版本。若测试通知没有出现，请在 App 设置中重新点击“请求通知权限”；正式 Developer ID 签名不会随每次构建改变身份。

1. 将 App 放到稳定位置（建议 `/Applications`）。首次打开会注册后台服务，并依次请求 Hook Viz 与 Hook Viz Agent 的通知权限；若系统要求，仍需在“登录项与扩展”中允许后台运行。
2. 应用自动读取**当前登录用户**的主目录；没有固定的 `/Users/demo` 路径。新状态默认开启新发现且无需管理员授权的可写来源的文件级锁。
3. 在设置中请求系统通知权限、添加项目目录或自定义配置文件。
4. 每个配置来源可选择“关闭”“仅hook锁”或“文件级锁”。首次开启仅hook锁需要检查当前基线。
5. 新增 Hook：导入 → 预览 → 加入待审核 → 查看并批准。导入不会执行命令，也不会在批准前写入生效配置。

`open 'dist/Hook Viz.app' --args --demo` 是仅供 UI 验证的只读示例模式；正常启动不使用示例数据。不要同时运行预览与正式窗口。

更新本地构建前，先退出 Hook Viz 界面，再执行 `'dist/Hook Viz.app/Contents/MacOS/hookctl' service-unregister` 注销旧后台，完成构建后重新打开并启用后台。此操作保留现有文件锁；更新期间审核监测暂停。macOS 可能短暂保留旧 ad-hoc 签名的后台记录，界面会如实显示连接失败，重新启用后台会重新注册。

## 覆盖范围

| 产品 | 全局来源 | 指定项目来源 |
| --- | --- | --- |
| Trae 国内 IDE / SOLO | `~/.trae-cn/hooks.json` | `.trae/hooks.json` |
| Trae 国际 IDE / SOLO | `~/.trae/hooks.json` | `.trae/hooks.json` |
| Codex | `~/.codex/hooks.json`、`~/.codex/config.toml`、`/etc/codex/requirements.toml` | `.codex/hooks.json`、`.codex/config.toml` |
| Claude Code | `~/.claude/settings.json` | `.claude/settings.json`、`.claude/settings.local.json` |

安装版本和 `dataFolderName` 通过应用包读取；共享配置按解析后的路径去重。手动点击重新扫描会重新发现已安装客户端。Trae 页面默认只显示自有来源与数量；Claude 配置通过“显示 Claude 兼容来源”单独查看，明确标记是否启用导入尚未确认。是否实际读取取决于 Trae 的导入设置。自定义配置目录通过选择实际配置文件接入。

Codex 的 `hooks.state` 信任元数据与 `hooks.managed_dir` 不作为事件解析，写回时保留。普通 Hook 禁用通过移出条目完成；独立保存原始定义，不向配置塞入伪造的 `enabled` 字段。JSON 未知字段、整数精度和 TOML 非 Hook 值保持语义；TOML 序列化会规范化格式并移除注释，原始字节可在备份中查看。

插件缓存中的 `hooks.json` 和其他只读组织策略仅作只读展示，不确认插件是否启用；`/etc/codex/requirements.toml` 作为 Codex 系统全局来源，支持通过 macOS 管理员授权开启/关闭文件级锁与编辑 Hook。非标准插件清单内联定义、MDM 偏好与内存会话 hooks 不在本版管理范围。配置解析支持不等于客户端版本运行验证，界面不宣称“客户端已生效”。

## 保护行为

- **文件级锁**：锁定整份配置，只解除本工具添加的锁。除下述系统文件外，文件被修改、删除或解锁后不会自动恢复或重新加锁。
- **文件级锁 && 自动恢复**：仅适用于 `/etc/codex/requirements.toml`。文件被修改、删除或锁失效后，后台先备份仍存在的内容，再重置为仅含 `[features]` 下 `hooks = true` 的默认配置，最后重新加锁。
- **仅hook锁**：检测新增、定义变化和明确关联的本地脚本变化，将相关条目移出生效配置，并推送通知用户审核。仅开启仅hook锁属于发现后处理，存在检测窗口。
- 后台监测父目录，对启用自动恢复的系统配置同时监听文件本身，配合每 5 秒核对；启动和唤醒时重新扫描。没有变化时跳过重复配置解析。
- 新候选、已禁用定义持续保存。未开启文件级锁时，外部删除只记录，不自动重新启用。移除项目停止监测并解除本工具的锁，保留待审核和禁用定义，重新添加原项目可继续管理。
- 审批检查脚本最新哈希；审核期间再次变化，需要重新检查。复杂 shell 命令、动态路径、远程内容不自动推断；可手动关联本地文件。
- 备份恢复需查看当前/备份内容并确认；非 Hook 设置恢复，现有 Hook 禁用，备份里的 Hook 进入待审核。
- `uchg` 拒绝的写入不会提供新增内容，本工具不承诺通知每一次失败写入。无法阻止已在运行的 Hook、清除客户端内存配置，或管理未列出的来源。

### 系统文件的自动恢复

在 Codex 的系统全局配置上选择“文件级锁 && 自动恢复”，一次管理员授权即可加锁并安装按需启动的 root LaunchDaemon。旧版已锁定此文件时，点击同一选项即可补授权，无需先解锁。其他路径的同名文件只支持普通文件锁。

`HookAgent` 在用户登录期间负责监测、备份和审计。系统修复服务只执行授权时保存的恢复操作，后台检查不会弹出密码框。系统级 `/etc/codex/requirements.toml` 及其父目录使用 `uchg` 和 `schg`。如果系统拒绝恢复，会在来源上显示错误，后续扫描继续重试。

- 服务描述文件位于 `/Library/LaunchDaemons/dev.hookviz.repair.plist`，程序位于 `/Library/PrivilegedHelperTools/dev.hookviz.repair`。
- 只有 root 可访问 `/private/var/db/dev.hookviz.repair/` 下的恢复记录。关闭该文件的保护会撤销授权并卸载服务。停止保护和离线恢复也会清理。
- 查看服务注册信息可运行 `launchctl print system/dev.hookviz.repair`。在 Console.app 按 `dev.hookviz` 和 `operation_id` 关联后台与修复日志。

## 持久化与故障恢复

数据目录：`~/Library/Application Support/HookViz/`。

SQLite 使用 WAL 和 `synchronous=FULL`，保存来源、批准基线、脚本哈希、禁用/待审核定义、事件、备份、写入事务。写前检查原内容，备份并记录事务；解锁、原子替换、写后校验、恢复标志；状态与事务完成在同一 SQLite 事务中提交。重启会恢复未完成写入。普通写入遇到外部修改冲突时停止恢复。文件级锁自动恢复中断时保留锁定基线，下次扫描重新核对文件。

日志与备份保留 30 天（启动时和每日清理）；界面显示最近 500 条操作记录。每次操作贯穿 `operation_id`。系统日志可用 Console.app 查询 subsystem `dev.hookviz`。

```sh
'dist/Hook Viz.app/Contents/MacOS/hookctl' status
'dist/Hook Viz.app/Contents/MacOS/hookctl' scan
'dist/Hook Viz.app/Contents/MacOS/hookctl' unlock-all
```

卸载前使用 App 设置页的“停止保护并关闭后台服务”。如果后台无法启动，先在系统设置中关闭后台项，再运行：

```sh
'dist/Hook Viz.app/Contents/MacOS/hookctl' recover-unlock
```

离线恢复获取独占写入锁，只解除本工具拥有的文件锁，关闭审核保护，保持配置文件内容；中断事务归档到数据目录的 `Recovery/` 供比较。不会删除禁用/待审核定义，也不会写回这些条目。

## 代码结构与接口

- `HookCore`：配置解析、发现、脚本监测、SQLite、写入/恢复状态机、请求与快照模型。
- `HookAgent`：打包为带稳定 Bundle ID 的后台 Login Item App；单串行队列处理所有变更、目录监测、唤醒核对、系统通知和 XPC 服务。
- `HookViz`：SwiftUI 中文界面；仅通过 XPC 请求后台写入。前台读取备份比较所需的当前文件。
- `hookctl`：状态、扫描、解除保护、离线恢复。`request JSON` 提供调试用本地结构化请求。

Hook Viz 不执行客户端 Hook，因此执行统计只记录客户端或 Hook 主动上报的事实。可在 Hook 命令中调用：

```sh
'dist/Hook Viz.app/Contents/MacOS/hookctl' report-execution Codex PreToolUse 'command-or-hook-name'
```

XPC 方法为 `perform(Data, withReply:)`，载荷是 Codable `Request` / `Snapshot`。支持 snapshot、scan、addProject、removeProject、addSource、configLock、authorizeRepair、resetRequirements、reviewLock、import、approve、enable、disable、reject、associateScript、restore、reportExecution、stopProtection。失败返回明确错误及最新状态，不展示虚假的成功。

## 本机兼容检查

2026-09-20 已核对：

| 客户端 | 版本 | 数据目录 | 验证范围 |
| --- | --- | --- | --- |
| Claude Code CLI | 2.1.278 | `~/.claude` | 原生安装更新；真实 SessionStart 启停实测 |
| Codex CLI | 0.155.1 | `~/.codex` | npm 更新；读取真实 JSON/TOML 配置 |
| Trae CN IDE | 3.3.50 | `~/.trae-cn` | 本机应用包与路径 |
| TRAE SOLO CN | 0.1.30 | `~/.trae-cn` | 本机应用包与共享路径 |
| Trae 国际 IDE（官网 TraeCode） | 3.5.91 | `~/.trae` | 官方包安装、签名、版本与路径 |
| TRAE SOLO 国际（官网 TraeWork） | 0.1.66 | `~/.trae` | 官方包安装、签名、版本与共享路径 |

TRAE 下载中心的产品显示名与 `.app` 文件名不同；以应用包元数据为准。国际版两个安装包来自 [TRAE 官方下载中心](https://www.trae.ai/download)，没有覆盖国内版。没有登录国际版或向客户端发起模型请求。

## 验证

```sh
swift test
python3 scripts/integration-test.py
python3 scripts/integration-test.py --claude
```

集成测试注册临时命名的 launchd 服务，使用隔离目录，完成后卸载并清理。不会修改真实用户 hooks。

- 核心测试覆盖 JSON / TOML、Codex 信任元数据、重复条目、配置并发变化、脚本变化、文件锁及原有标志、事务中断、恢复冲突、项目移除、备份和待审核持久化。
- launchd/XPC 集成覆盖自动发现外部变更、移出配置、批准后重新锁定、重启后待审核保留、解除保护。
- 已在 Claude Code **2.1.278** 使用 `--init-only` 实测：批准的 `SessionStart` 生成隔离目录内标记文件；禁用后不再生成。未启动模型对话。
- 已实际打开 macOS 界面检查总览和审核详情；真实用户模式已通过 `SMAppService` 注册并读取本机配置。
- **仍需目标版本实测**：Codex、Trae 各版本执行行为，通知点击在各系统权限状态下的完整流程，以及睡眠/登录恢复。国际版已安装并核对应用包与路径；尚未登录、执行客户端 Hook，不能标记运行行为已实测。

官方参考：[Codex hooks](https://learn.chatgpt.com/docs/hooks)、[Claude hooks](https://code.claude.com/docs/en/hooks)、[Trae hooks](https://docs.trae.cn/ide_hook-configuration-reference)、[SMAppService](https://developer.apple.com/documentation/servicemanagement/smappservice)。

## 模拟外部新增 Codex Hook

```sh
python3 scripts/inject-test-hook.py
```

此命令备份并向当前用户 `~/.codex/hooks.json` 追加一个带唯一 `hookviz-test-` 标识的 `SessionStart` Hook，原有条目保留。脚本不运行 Hook；未来客户端实际执行时只向 stderr 打印测试标识。文件级锁开启时，原子替换被系统拒绝（退出码 2）；仅hook锁开启时，新增项应在几秒内被移出配置并进入待审核，通知需已获系统授权。测试后在 App 中拒绝待审核项或禁用测试条目。可用 `--path /隔离目录/hooks.json` 验证脚本本身。
