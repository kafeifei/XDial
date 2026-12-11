# XDial

macOS、iOS 与 tvOS 同构的网络场景分流工具。底层仅依赖上游 `sing-box`（含 `experimental/libbox`）与 Apple 原生 `NEPacketTunnelProvider`，零补丁、零 root 守护进程。

## 特性

- **场景驱动分流**：来源（Source）、线路（Line）、线路组（LineGroup）、规则集（RuleSet）与场景（Scenario）正交解耦；同一套规则语义与编译核心贯穿 macOS 菜单栏、iOS、tvOS 与 CLI。
- **企业与组网原生合一**：直接内置上游 `sing-box` 的 `openconnect`（Cisco AnyConnect，含密码、TOTP 与 SSO 网页登录）与 `tailscale`（登录、Exit Node、子网路由、MagicDNS 短域名）端点。
- **严格防泄漏 DNS**：按“内网端点优先 → 场景规则同源映射 → 兜底出口对齐”三层顺序生成 DNS 与路由配置，杜绝物理网卡明文 DNS 泄漏。
- **AI 友好的 CLI**：`xdial` 全命令支持 `--json`、`xdial schema` 自描述、离线配置编译校验与 `xdial explain <file> <域名|IP|URL>` 规则归因。
- **平滑承接旧版**：首次启动支持只读解密导入旧版 `~/.xdial/configuration/profiles.enc` 配置库与凭据，不影响现有安装。

## 目录结构

- `core/model`：XDial 配置库领域模型与不变量校验
- `core/compiler`：场景到 `sing-box` v1.14+ 标准配置的同源编译、`explain` 规则归因与实例级校验
- `core/subscription`：Clash YAML、Surge 配置、URI/Base64 订阅解析与增量刷新合并
- `core/legacy`：旧版 `~/.xdial/configuration/profiles.enc` 只读解密迁移
- `core/xdialbox`：桥接 `experimental/libbox` 与 Go 核心导出为 `build/frameworks/<platform>/Libbox.xcframework`
- `cmd/xdial`：CLI 工具（全命令支持 `--json` 与 `schema` 自描述）
- `apple/Shared`：三端共享 Swift 6 模型、存储、钥匙串、隧道控制、状态流与通用 UI 组件
- `apple/TunnelExtension`：三端共用的 `NEPacketTunnelProvider` 与 `LibboxPlatformInterface`
- `apple/macos`、`apple/ios`、`apple/tvos`：各端宿主应用与 `xcodegen` 工程定义

## 快速开始

```bash
# 运行全部 Go 单元测试、纯洁性门禁与 macOS Swift 测试
make test

# 仅运行 Go 单元测试或 macOS Swift 测试
make test-go
make test-macos

# 编译命令行工具
make cli
./build/xdial schema --json

# 单独编译各端 Libbox.xcframework
make xcframework-macos
make xcframework-ios
make xcframework-tvos

# 生成工程并编译三端应用（产物位于 build/）
make build-macos
make build-ios
make build-tvos
```

## 命令行（`xdial`）

所有命令都支持 `--json`；完整的参数、返回字段与错误码见 `xdial schema --json`。

离线命令（不需要 App 在运行，只读写你指定的明文 JSON 文件）：

| 命令 | 作用 |
|---|---|
| `xdial version` / `xdial schema` | 版本信息 / 自描述命令树 |
| `xdial init [--output <file>]` | 生成一份默认配置库 JSON |
| `xdial config check <file> [--credentials <json>]` | 校验配置库并对全部场景试编译 |
| `xdial config compile <file> [--scenario <id>] [--credentials <json>] [--local-port]` | 编译出标准 `sing-box` 配置（`--local-port` 需要库里设置了 `settings.local_mixed_port`） |
| `xdial explain <file> <域名\|IP\|URL> [--scenario <id>]` | 解释目标会命中哪条规则、走哪条线路和哪个 DNS |
| `xdial sub preview <文件或URL>` | 预览订阅内容 |
| `xdial sub import <library-file> <文件或URL> [--credentials-out <file>]` | 把订阅合并进配置库 JSON；凭据**明文**只写进 `--credentials-out` 指定的 0600 文件，不带该参数时凭据不会保存 |
| `xdial import-legacy [--output <file>] [--credentials-out <file>] [--sync-keychain] [--dry-run]` | 只读迁移旧版配置库；不带任何输出参数时只是预览 |

在线命令（经控制 socket 调用正在运行的 App）：

| 命令 | 作用 |
|---|---|
| `xdial status` | 连接状态、场景、流量、线路组 |
| `xdial connect [scenario-id]` / `xdial disconnect` | 连接（或重新应用当前配置）/ 断开 |
| `xdial switch <scenario-id>` | 切换场景：已连接时立即重载整条隧道生效（现有连接会短暂中断），未连接时只改选中 |
| `xdial select <group-id> <outbound-id>` | 切换线路组选中的出口；未连接时只写入配置，下次连接生效 |
| `xdial urltest [group-id]` / `xdial logs [--limit <n>]` | 触发测速 / 查看最近一次连接会话的日志（最多 500 条） |
| `xdial library export [--output <file>]` | 把 App 正在用的配置库导出为明文 JSON（不含凭据明文） |
| `xdial library import <file> [--credentials <json>] --replace` | 用 JSON 文件**整体替换** App 的配置库 |
| `xdial reload` | 让 App 从磁盘和钥匙串重新加载配置与凭据 |
| `xdial doctor` | 宿主与本地环境诊断（App 没运行也能用） |

**离线命令和 App 是两套存储。** 离线命令操作的是独立的 JSON 文件，App 用的是加密的 `library.enc` 加钥匙串，互不影响：

- 想让 App 用上离线命令的产物（`init` / `sub import` / `import-legacy` 写出的文件）：`xdial library import <file> --credentials <creds> --replace`。这是整体替换，建议先 `xdial library export --output backup.json` 备份；已连接时还要 `xdial connect` 才生效。
- 想对 App 当前的配置做检查或归因：先 `xdial library export --output lib.json`，再 `xdial config check lib.json` / `xdial explain lib.json <目标>`。
- `import-legacy --sync-keychain` 只同步凭据，配置库本身仍要 `xdial library import` 才进 App。

**`status` 里有两个场景 ID，含义不同：**

- `active_scenario_id`：你**选中**的场景（下次连接或应用时使用）。
- `applied_scenario_id`：隧道里**已生效、正在运行**的场景，未连接时为 `null`。

选了新场景但还没应用时两者不同，此时 `has_pending_changes` 为 `true`，执行 `xdial connect` 后才会一致。脚本判断“现在跑的是哪个场景”请看 `applied_scenario_id`。同理，`groups` 是运行时线路组（未连接时为空），`library_groups` 是配置库里保存的线路组（随时可查，`select` 的参数取自这里）。

在线命令的错误码：App 没运行是 `ERR_HOST_UNAVAILABLE`（只有它用退出码 4）；App 在运行但超时没响应是 `ERR_HOST_TIMEOUT`、连上后通信中断是 `ERR_SOCKET_WRITE` / `ERR_SOCKET_READ`（退出码 5）；App 的配置库没加载时 `status` 里 `library_loaded` 为 `false`，先 `xdial reload` 或在 App 里恢复；App 返回的业务错误统一是 `ERR_REMOTE_ERROR`（退出码 5），App 的原始错误码在 `error.details.remote_code`。

详细设计与边界见 [ARCHITECTURE.md](ARCHITECTURE.md)。
