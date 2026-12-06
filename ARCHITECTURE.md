# XDial 架构说明

## 1. 目标与边界

**XDial 负责表达场景模型与原生交互；上游 `sing-box`（含 `experimental/libbox`）独占隧道、DNS、规则匹配、出口连接与实时状态流；Apple `NetworkExtension` 独占虚拟网卡与系统 DNS 生命周期。**

| 层 | 职责 | 明确不做 |
|---|---|---|
| `core/model` | 定义来源（Source）、线路（Line）、线路组（LineGroup）、规则集（RuleSet）、场景（Scenario）与全局设置；检查引用完整性与无环约束 | 不直接暴露裸 `sing-box` 结构体给界面，不手写 `sing-box` 反射白名单 |
| `core/compiler` | 按活动场景求最小有效依赖闭包，注入凭据后同源生成 `sing-box` v1.14+ 标准 JSON 配置，并提供 `explain` 归因与 `sing-box` 实例级校验 | 不自建运行时状态机、不手写 `.srs` 二进制解析器 |
| `core/subscription` & `core/legacy` | 解析 Clash / Surge / URI 订阅并支持保序保选择刷新；只读解密迁移旧 `~/.xdial/configuration/profiles.enc` | 不回写或删除旧版配置文件与旧钥匙串项 |
| `apple/TunnelExtension` | 三端共用一份 `NEPacketTunnelProvider`，桥接 `NEPacketTunnelNetworkSettings`、`NWPathMonitor` 与 `LibboxCommandServer` | 不使用 `NETransparentProxyProvider`、不调 `scutil`、不拆分子进程 |
| `apple/Shared` & 各端 App | 管理配置库与钥匙串凭据，经 `NETunnelProviderManager` 控制连接，经 `LibboxCommandClient` 订阅实时流量、组选线、测速、Tailscale 与 OpenConnect 认证挑战 | 不在 Swift 侧重复实现路由匹配、配置指纹或自动恢复预算账本 |
| `cmd/xdial` | 离线直接调用 `core/*`（校验、编译、解释、订阅预览、旧库迁移），在线经宿主控制 socket 查询状态、切换场景/节点、触发测速与输出结构化日志 | 不引入独立 root 守护进程 |

---

## 2. 领域模型（Schema v1）

配置文件采用简洁、前向兼容的单一 JSON 文档（凭据值独立存于系统钥匙串，配置内仅存 `credential_ref` 键名）：

- **`sources`**：配置来源（手动分组、远程订阅 URL、文件导入、预置种子），记录更新时间与导入提示。
- **`lines`**：具体出口定义。内置保留 ID 为 `direct`（直连）和 `block`（阻断）。支持：
  - 代理出站：`shadowsocks`、`trojan`、`vmess`、`vless`、`hysteria2`、`tuic`、`anytls`、`socks`、`http`、`ssh`（含完整 TLS / uTLS / Reality 与 `ws` / `grpc` / `http` / `httpupgrade` / `quic` 传输层选项，以及 `extra` 透传扩展）。
  - 隧道端点（Endpoints）：`openconnect`（默认 `flavor: "anyconnect"`，支持密码、TOTP 及 `libbox` 原生表单/SSO 浏览器认证）、`tailscale`（支持登录链接、Auth Key、Exit Node、子网路由与 MagicDNS 搜索域）、`wireguard`。
- **`groups`**：线路组（`selector` 手动选择或 `urltest` 自动测速选优），支持嵌套引用与按来源自动收录节点，禁止循环引用，禁止将 `openconnect` / `tailscale` / `block` 放入测速组。
- **`rule_sets`**：纯匹配条件，不含出口。支持 `inline`（域名、后缀、关键词、正则、IP CIDR、端口）与 `remote`（远程 `.srs` / `.json`，可指定 `download_detour`）。
- **`scenarios`**：用户流量的唯一绑定点。包含有序的 `rules`（`rule_set_id` → `line_id`）与兜底 `final_line_id`。单个场景的有效依赖闭包内最多包含 1 条 `openconnect` 线路和 1 条 `tailscale` 线路；未被引用的线路和规则集不进入编译结果。

---

## 3. 数据面与三层 DNS 铁律

### 3.1 统一虚拟网卡（Packet Tunnel）
- 编译配置生成标准 `tun` 入站（`172.19.0.1/30` 与 `fdfe:dcba:9876::1/126`，`mtu: 9000`，`auto_route: true`，`strict_route: false`，`stack: "mixed"`，内置 DNS 地址 `172.19.0.2` / `fdfe:dcba:9876::2`）。
- macOS 可选开启 `127.0.0.1:<port>` 的 `mixed`（HTTP + SOCKS5）本地入站。
- `PacketTunnelProvider` 根据 `TunOptions` 设置 `NEPacketTunnelNetworkSettings` 与 `NEDNSSettings`（`matchDomains = [""]`），所有系统流量与 DNS 请求原样进入 `sing-box`；扩展停止或异常退出时，系统内核自动回收虚拟网卡、路由与 DNS 设置，零残留。

### 3.2 同源三层 DNS 与路由裁决
路由规则头固定为 `{"action": "sniff"}` 与 `{"protocol": "dns", "action": "hijack-dns"}`。DNS 规则与路由规则从同一场景按以下三层严格生成，彻底杜绝 DNS 泄漏与规则倒置：

1. **第一层（内网权威名字优先）**：
   - 若场景启用了 `tailscale` 端点，生成 `type: "tailscale"` DNS 服务器（开启 `accept_search_domain: true`），将其专属后缀（如 `.ts.net` 及配置的后缀）优先路由至该服务器。
   - 若场景启用了 `openconnect` 端点，生成 `type: "openconnect"` DNS 服务器（开启 `accept_search_domain: true`），将其专属内网后缀优先路由至该服务器。
2. **第二层（场景规则按序同源映射）**：
   - 遍历场景启用的每条绑定规则：
     - 目标为 `block`：DNS 规则与路由规则同步生成 `{"action": "reject"}`，绝不先发起上游解析。
     - 目标为 `direct`：DNS 走 `dns-direct`（`type: "local"`，经平台原生接口走物理网卡 DNS），路由走 `direct`。
     - 目标为代理线路或线路组：若规则包含域名或规则集条件，DNS 走绑定了 `detour: "<line_id>"` 的加密 DoH 服务器（默认 `https://1.1.1.1/dns-query`，总超时 `5s` 快速失败），路由走 `<line_id>`；纯 IP CIDR 规则只生成路由规则，不生成无效 DNS 规则，也不截断后续域名规则。
     - 目标为 `tailscale` / `openconnect`：DNS 走对应端点 DNS 服务器，路由走对应端点 tag。
3. **第三层（默认出口 `final` 严格对齐）**：
   - `route.final` 设为场景的 `final_line_id`。
   - `dns.final` 严格跟随 `final_line_id`：`direct` 对应 `dns-direct`；`block` 对应阻断；代理/组对应走 `final_line_id` 代理隧道的加密 DNS；`openconnect` / `tailscale`（全隧道或 Exit Node）对应开启了 `accept_default_resolvers: true` 的端点 DNS（若端点未推默认 DNS 则走经该端点的加密 DNS）。全隧道或全局代理下绝不向物理网卡泄漏明文 UDP/53。
   - `route.default_domain_resolver` 设为 `dns-direct`，用于代理服务器自身域名的引导解析。

---

## 4. 跨端进程与控制协议

### 4.1 扩展与宿主通信
- **iOS / tvOS（App Extension）**：宿主与扩展共享 App Group 容器（`BasePath`），扩展内 `LibboxCommandServer` 监听容器内 `command.sock`，宿主经 `LibboxCommandClient` 订阅实时流量、组状态、日志、Tailscale 状态与 OpenConnect 认证挑战。
- **macOS（System Extension）**：扩展运行于独立的系统扩展沙盒，启动时在 `127.0.0.1` 绑定随机空闲端口并生成 32 字节一次性随机密钥 `CommandServerSecret`，通过内核鉴权的 `sendProviderMessage` 返回给宿主 App；宿主与 CLI 凭该密钥连接 `LibboxCommandClient`。
- **切换语义**：组内切换节点直接调用 `LibboxCommandClient.selectOutbound`，连接不断流；切换场景直接编译新配置并调用 `StartOrReloadService`（或重发配置重载），简洁可靠。

### 4.2 CLI 与 AI 契约（`cmd/xdial`）
- 所有子命令均支持 `--json`，输出结构包含固定 `schema_version: 1`；失败时输出 `{"schema_version": 1, "ok": false, "error": {"code": "...", "message": "...", "hint": "..."}}` 并返回约定退出码。
- `xdial schema --json` 输出完整命令树、参数说明与返回结构，供 AI 代理零文档自发现。
- 离线命令（`config check`、`config compile`、`explain`、`sub preview`、`import-legacy`）在当前进程直接调用 `core/*`，无需启动应用或网络扩展。
- 在线命令（`status`、`connect`、`disconnect`、`switch`、`select`、`urltest`、`logs`、`doctor`）在 macOS 上通过当前用户专属（权限 `0600` + UID 校验）的 `~/.xdial/v3/<identity>/control.sock` 调用宿主控制服务。

### 4.3 身份隔离与旧库迁移
- 仅保留两个安装身份：**正式版**（`com.kafeifei.xdial.app`，stable 与 beta 共用，靠更新源清单区分，支持撤回版本指定回退目标）与 **Debug**（`com.kafeifei.xdial.debug`）。
- 首次启动若新配置库不存在且检测到 `~/.xdial/configuration/profiles.enc`，从用户钥匙串读取 `com.kafeifei.xdial.configuration`（account `profile-library-key-v1`）以 AES-256-GCM（AAD `"XDial Profile Library v1"`）只读解密并转换为新配置库与凭据项；旧文件与旧钥匙串项保持原样不写回、不删除。
