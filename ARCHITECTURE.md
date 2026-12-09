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
- 编译配置生成标准 `tun` 入站：IPv4 使用 `198.18.0.1/30`（RFC 2544 基准测试网段，避免与企业 OpenConnect 常见的 `172.16.0.0/12` 内网路由冲突）；仅当宿主物理网卡存在全局公网 IPv6（`2000::/3`）且 `ipv6_mode != "ipv4_only"` 时附加 `fd00::1/126`；不硬编码 `mtu: 9000`，由 `sing-box` 在 Apple `NetworkExtension` 下自动选择适配 `utun` 的 MTU（`4064`）；启用 `auto_route: true`、`strict_route: false`、`stack: "mixed"`。
- macOS 可选开启 `127.0.0.1:<port>` 的 `mixed`（HTTP + SOCKS5）本地入站。
- `ExtensionPlatformInterface.openTun` 根据 `TunOptions` 设置 `NEPacketTunnelNetworkSettings`（若物理网卡无公网 IPv6 则跳过下发 `ipv6Settings`）与 `NEDNSSettings`（`matchDomains = [""]`，DNS 地址未指定时回落为 `198.18.0.2`），所有系统流量与 DNS 请求原样进入 `sing-box`；扩展停止或异常退出时，系统内核自动回收虚拟网卡、路由与 DNS 设置，零残留。

### 3.2 同源三层 DNS 与路由裁决
路由规则头固定为 `{"action": "sniff"}` 与 `{"protocol": "dns", "action": "hijack-dns"}`（开启本地 `mixed` 端口时紧接自环阻断规则）；`dns.servers` 固定包含 `dns-direct`（`type: "local"`）与 `dns-bootstrap`（`1.1.1.1:443/dns-query` DoH，供域名形态的远端 DoH 服务器引导解析），`route.default_domain_resolver` 设为 `dns-direct` 以确保出口节点与企业网关自身域名在任意网络下优先经物理网卡本地解析。DNS 规则与路由规则从同一场景按以下三层严格生成，彻底杜绝 DNS 泄漏与规则倒置：

1. **第一层（内网权威名字优先）**：
   - 若场景启用了 `tailscale` 端点，生成 `dns-ts-<id>`（`type: "tailscale"`，开启 `accept_search_domain: true`；当 `final_line_id` 指向该端点且配置了 `exit_node` 时开启 `accept_default_resolvers: true`）。DNS 规则通过 `domain_suffix`（`.ts.net` 及显式 `tailscale.domains`）和 `preferred_by: ["dns-ts-<id>"]` 路由至 `dns-ts-<id>`；显式后缀同时在第一层路由规则中直指该 `tailscale` 端点。
   - 若场景启用了 `openconnect` 端点，生成 `dns-oc-<id>`（`type: "openconnect"`，开启 `accept_search_domain: true` 与 `accept_default_resolvers: true`）。服务端下发的 `SplitDNS` / `SearchDomains` 通过 `preferred_by: ["dns-oc-<id>"]` 路由至 `dns-oc-<id>`，显式 `openconnect.domains` 通过 `domain_suffix` 同步路由至 `dns-oc-<id>` 与该 `openconnect` 端点。
2. **第二层（场景规则按序同源映射）**：
   - 遍历场景启用的每条绑定规则：
     - 目标为 `block`：DNS 规则与路由规则同步生成 `{"action": "reject"}`，绝不先发起上游解析。
     - 目标为 `direct`：DNS 走 `dns-direct`（`type: "local"`，经平台原生接口走物理网卡 DNS），路由走 `direct`。
     - 目标为代理线路、线路组或端点（`openconnect` / `tailscale`）：若规则包含域名或规则集条件，DNS 走绑定了 `detour: "<line_id>"` 的加密 DoH 服务器 `dns-via-<line_id>`（默认 `https://1.1.1.1/dns-query`，总超时 `5s` 快速失败；若远端 DoH 服务器填为域名，则其 `domain_resolver` 使用 `dns-bootstrap`），路由走 `<line_id>`；纯 IP CIDR 规则只生成路由规则，不生成无效 DNS 规则，也不截断后续域名规则。
   - 在显式场景规则之后附加端点内网 IP 捕获规则（`preferred_by` 指向 `tsLine` / `ocLine`，非全隧道时限定 Tailnet 与 RFC1918 / CGNAT / ULA 企业私网段），并在默认出口非直连/非阻断（且非禁局域网的 Tailscale Exit Node）时为 `localhost` / `.local` 与其余未命中端点的私网地址（`ip_is_private`）回落本地直连，既确保用户显式规则与企业内网优先，又防止全局代理误把局域网或本地回环流量发往远端代理。
3. **第三层（默认出口 `final` 严格对齐）**：
   - `final_line_id` 为 `direct`：`route.final` 设为 `direct`，`dns.final` 设为 `dns-direct`。
   - `final_line_id` 为 `block`：`route.rules` 末尾追加 `tcp/udp/icmp` `reject` 规则，`dns.rules` 末尾追加 `reject` 规则。
   - `final_line_id` 为代理线路、线路组、`openconnect` 或 `tailscale`：`route.final` 设为 `final_line_id`，`dns.final` 统一走经默认出口隧道转发的加密 DoH（`dns-via-<final_line_id>`）；同时服务端下发的 `SplitDNS`/`SearchDomains` 与显式内网域名后缀仍由第一层的 `preferred_by` / `domain_suffix` 规则优先交由 `dns-oc-<id>` / `dns-ts-<id>` 解析。全隧道或全局代理下绝不向物理网卡泄漏明文 UDP/53。

---

## 4. 跨端进程与控制协议

### 4.1 扩展与宿主通信及冷启动信封
- **冷启动加密信封（`TunnelEnvelopeStore`）**：`PacketTunnelProvider` 与宿主 App 共享 `TunnelStartEnvelope`（AES-256-GCM 加密，AAD 为 `"XDial Tunnel Start Envelope v3"`）。iOS / tvOS 宿主在启动隧道前将配置写入 App Group 容器内的 `tunnel-envelope.enc`（密钥存于钥匙串 `com.kafeifei.xdial.v3.tunnel-envelope`）；三端扩展启动或重载成功后均在扩展私有工作目录保存一份本地密封快照 `last_envelope.enc`（密钥 `.tunnel-local.key`），从而支持按需拉起或系统触发 `serviceReload` 时的安全冷启动。
- **统一环回控制通道（`LibboxCommandServer`）**：扩展启动时优先通过 `LibboxAvailablePort` 在 `127.0.0.1` 分配临时端口并生成 32 位随机密钥 `LibboxRandomHex(32)`（macOS 强制要求环回端口分配成功；iOS / tvOS 若端口分配不可用则回落监听 App Group `BasePath/command.sock`）。宿主 App 通过内核鉴权的 `sendProviderMessage(.handshake)` 获取端口与密钥后，由 `LibboxCommandClient` 订阅实时流量、组状态、日志、Tailscale 状态与 OpenConnect 认证挑战。
- **切换语义**：组内切换节点直接调用 `LibboxCommandClient.selectOutbound`，连接不断流；切换场景直接编译新配置并经 `sendProviderMessage(.reloadConfig)` 调用 `StartOrReloadService` 重载，简洁可靠。

### 4.2 CLI 与 AI 契约（`cmd/xdial`）
- **子命令全集**：
  - 离线命令：`version`、`schema`、`init`、`config check`、`config compile`、`explain`、`sub preview`、`sub import`、`import-legacy`
  - 在线 / 混合命令：`status`、`connect`、`disconnect`、`switch`、`select`、`urltest`、`logs`、`doctor`（宿主未启动时 `doctor` 亦离线返回环境检查项与提示）
- **结构化 JSON 契约**：所有子命令均支持 `--json`，输出包含固定 `schema_version: 1` 与 `"command"` 字段：
  - 成功：`{"schema_version": 1, "ok": true, "command": "<cmd>", "data": ...}`
  - 失败：`{"schema_version": 1, "ok": false, "command": "<cmd>", "error": {"code": "...", "message": "...", "hint": "...", "details": ...}}`（并按错误类型返回约定退出码）。
- `xdial schema --json` 输出完整命令树、参数说明、返回字段与控制协议文档，供 AI 代理零文档自发现。
- 在线命令通过当前用户专属（权限 `0600` + UID 校验）的 `~/.xdial/v3/run/<release|debug>/control.sock`（支持环境变量 `XDIAL_SOCKET` 与全局参数 `--identity`）调用宿主控制服务。

### 4.3 身份隔离与旧库迁移
- **三端 Bundle ID 身份**：
  - **macOS**：正式版 `com.kafeifei.xdial.app`（隧道扩展 `com.kafeifei.xdial.app.transparent-proxy`）与 Debug `com.kafeifei.xdial.debug`（隧道扩展 `com.kafeifei.xdial.debug.transparent-proxy`），两者运行目录与钥匙串严格隔离；正式版由更新源清单区分 `stable` 与 `beta`。
  - **iOS**：`com.kafeifei.xdial.ios`（隧道扩展 `com.kafeifei.xdial.ios.tunnel`，App Group `group.com.kafeifei.xdial.ios`）。
  - **tvOS**：`com.kafeifei.xdialtv`（隧道扩展 `com.kafeifei.xdialtv.tunnel`，App Group `group.com.kafeifei.xdialtv`）。
- **旧库只读迁移**：首次启动若新配置库不存在且检测到 `~/.xdial/configuration/profiles.enc`，从用户钥匙串读取 `com.kafeifei.xdial.configuration`（account `profile-library-key-v1`）以 AES-256-GCM（AAD `"XDial Profile Library v1"`）只读解密并转换为新配置库与凭据项；旧文件与旧钥匙串项保持原样不写回、不删除。
