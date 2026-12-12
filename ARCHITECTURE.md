# XDial 架构说明

## 1. 目标与边界

**XDial 负责表达场景模型与原生交互。上游 `sing-box`（含 `experimental/libbox`）负责隧道、DNS、规则匹配、出口连接与实时状态流。虚拟网卡与系统 DNS 生命周期由 Apple `NetworkExtension` 或 Android `VpnService` 管理。**

| 层 | 职责 | 明确不做 |
|---|---|---|
| `core/model` | 定义来源（Source）、线路（Line）、线路组（LineGroup）、规则集（RuleSet）、场景（Scenario）与全局设置；检查引用完整性与无环约束 | 不直接暴露裸 `sing-box` 结构体给界面，不手写 `sing-box` 反射白名单 |
| `core/compiler` | 按活动场景求最小有效依赖闭包，注入凭据后同源生成 `sing-box` v1.14+ 标准 JSON 配置，并提供 `explain` 归因与 `sing-box` 实例级校验 | 不自建运行时状态机、不手写 `.srs` 二进制解析器 |
| `core/subscription` & `core/legacy` | 解析 Clash / Surge / URI 订阅并支持保序保选择刷新（保留用户停用的节点与用户改过的节点名称；线路的其余字段（服务器、端口、凭据、TLS、传输、前置代理、附加参数）以订阅为准，刷新时覆盖本机修改，三端编辑订阅线路时如实提示；新节点增量追加进订阅自带的静态组；重复导入同一来源只补缺、不覆盖用户改过的组与场景，用户删掉的自带场景不重建、其规则集原样保留；已有来源的 ID 原样沿用、绝不截断；从旧库迁移来的订阅线路与组使用与直接导入相同的稳定 ID，早先已迁移的库在刷新时按“名称 + 类型”把旧 ID 对应到稳定 ID 并改写全部引用（名称对不上时再按“类型 + 服务器 + 端口 + 传输/TLS 等身份字段”唯一补配，补配结果作为警告请用户核对），停用状态与用户改过的组成员都保留；订阅里同名节点不止一个时按节点本身配对（先严格比对服务器、端口、身份字段与密钥，再依次只比服务器 + 端口、只比显式身份字段、只比密钥摘要，每轮只认唯一对应，不看排列位置），用户的名字、停用状态与引用跟着节点本身走，配不上的新节点不继承任何旧状态、旧节点按移除处理并警告；选择型线路组原选中的节点被移除或停用时警告改选结果（每组每次刷新只报一条“原选中 → 最终选中”）；线路的前置代理在订阅里消失或目标不可用时取消前置代理并警告（只在这次刷新让它从有到无时报一次；目标只是暂时停用时说明启用目标后下次刷新订阅（没有链接的来源为用同一个来源名称再次导入）会恢复）；其他来源的线路只在目标被这次合并弄得不可用时才取消前置代理，用户事先停用的目标原样保留，除非合并让这条线路变得能被场景用到；SOCKS 节点带 TLS 时按明文 SOCKS 导入、不写 TLS 设置；Clash `tfo` / `mptcp`、Surge `tfo` 导入为 `tcp_fast_open` / `tcp_multi_path`，显式 `udp: false`（及 Surge `udp-relay=false`）导入为只走 TCP；导入时生成的内联规则集命名为“来源名 · 出口名”（如“机场 A · 直连”，同一出口多段时依次加“ 2”“ 3”），刷新或再次导入时把与旧格式“订阅规则 -> X (#n)”一字不差的旧名换成新名，用户改过的名字不动；导入警告用对象名称而非内部 ID，需要用户注意的警告与“已更新 / 已加入新节点”之类的说明分开返回（`warnings` / `notes`）；刷新只清理本来源造成的失效引用）；支持 Hysteria2 端口跳跃（`server_ports` / `hop_interval`），上游不支持的参数（如 WireGuard `dns-server`、TUIC 端口跳跃）点名警告；支持 Clash `dialer-proxy` / Surge `underlying-proxy` 链式代理（映射为 `extra.detour`）与 Mihomo `include-all` / `filter` / `exclude-filter` 分组；导入时用 `sing-box` 引擎实例探测，把引擎不接受的节点停用并给出原因，不让单个坏节点拖垮整个场景，节点全部被停用时给出排在最前的总括警告；只读解密迁移旧 `~/.xdial/configuration/profiles.enc`，迁移时同样先用引擎实例探测停用坏线路，编译不过的线路/规则/场景再逐级降级（实例级校验），全部记入迁移报告 | 不回写或删除旧版配置文件与旧钥匙串项；不导入引擎无法表达的传输方式（跳过并警告） |
| `apple/TunnelExtension` | 三端共用一份 `NEPacketTunnelProvider`，桥接 `NEPacketTunnelNetworkSettings`、`NWPathMonitor` 与 `LibboxCommandServer` | 不使用 `NETransparentProxyProvider`、不调 `scutil`、不拆分子进程 |
| `android/app` | `ProfileStore` 通过 `core/xdialbox` 校验和编译场景，使用 Android Keystore 与 AES-GCM 原子保存配置、凭据和当前选择。`TunnelService` 把系统 VPN 接口交给 libbox，`Underlay` 跟踪物理网络。切换组成员和测速走 libbox 命令通道 | 不另写分流、DNS 或协议实现。Tailscale 预登录不接管设备流量 |
| `apple/Shared` & 各端 App | 管理配置库与钥匙串凭据，经 `NETunnelProviderManager` 控制连接，经 `LibboxCommandClient` 订阅实时流量、组选线、测速、Tailscale 与 OpenConnect 认证挑战；`AppStore` 负责“已保存 / 已应用”对账、订阅自动更新调度与加载失败恢复，`NetworkRecoveryCoordinator` 负责掉线后的有限退避重连、睡眠唤醒与物理 IPv6 变化 | 不在 Swift 侧重复实现路由匹配与配置编译；运行指纹由 Go 编译器产出，Swift 只做比对 |
| `cmd/xdial` | 离线直接调用 `core/*`（校验、编译、解释、订阅预览、旧库迁移），只读写用户指定的明文 JSON 文件；在线经宿主控制 socket 查询状态、切换场景/节点、触发测速、输出结构化日志，并通过 `library export / import` 与宿主的加密配置库互通 | 不引入独立 root 守护进程；不直接读写宿主的 `library.enc` |

---

## 2. 领域模型（Schema v1）

配置文件采用简洁、前向兼容的单一 JSON 文档（凭据值独立存于系统钥匙串，配置内仅存 `credential_ref` 键名）：

- **`sources`**：配置来源（远程订阅 URL、文件或文本导入；`manual` / `seed` 两种类型为预留，当前没有代码产出，手动新建的线路 `source_id` 为空），记录更新时间、自动更新间隔与导入警告。
- **`lines`**：具体出口定义。内置保留 ID 为 `direct`（直连）和 `block`（阻断）。支持：
  - 代理出站：`shadowsocks`、`trojan`、`vmess`、`vless`、`hysteria2`、`tuic`、`anytls`、`socks`、`http`、`ssh`（含完整 TLS / uTLS / Reality——Reality 未指定指纹时按 Xray 的做法默认 `chrome`——与 `ws` / `grpc` / `http` / `httpupgrade` / `quic` 传输层选项，以及 `extra` 透传扩展）。
  - 隧道端点（Endpoints）：`openconnect`（默认 `flavor: "anyconnect"`，支持密码、TOTP 及 `libbox` 原生表单/SSO 浏览器认证）、`tailscale`（支持登录链接、Auth Key、Exit Node、子网路由与 MagicDNS 搜索域）、`wireguard`。
- **`groups`**：线路组（`selector` 手动选择或 `urltest` 自动测速选优），支持嵌套引用与按来源自动收录节点，禁止循环引用；任何线路组都不能包含 `block`，测速组（`urltest`）另外不能包含 `direct`、`openconnect` 与 `tailscale`。成员顺序有语义（`selector` 的首个成员是默认选中项），编辑器保存时保序。测速间隔超过引擎默认空闲超时（30 分钟）时，编译器把该组的 `idle_timeout` 同步提到与间隔相等，避免引擎启动时拒绝。
- **`rule_sets`**：纯匹配条件，不含出口。支持 `inline`（域名、后缀、关键词、正则、IP CIDR、端口）与 `remote`（远程 `.srs` / `.json`，可指定 `download_detour`）。
- **`scenarios`**：用户流量的唯一绑定点。包含有序的 `rules`（`rule_set_id` → `line_id`）与兜底出口 `final_line_id`（界面、报错与 CLI 统一称“兜底出口”，即 `sing-box` 的 `final`）。单个场景的有效依赖闭包内最多包含 1 条 `openconnect` 线路和 1 条 `tailscale` 线路；未被引用的线路和规则集不进入编译结果。

---

## 3. 数据面与三层 DNS 铁律

### 3.1 统一虚拟网卡（Packet Tunnel）
- 编译配置生成标准 `tun` 入站：IPv4 使用 `198.18.0.1/30`（RFC 2544 基准测试网段，避免与企业 OpenConnect 常见的 `172.16.0.0/12` 内网路由冲突）；仅当宿主物理网卡存在全局公网 IPv6（`2000::/3`）且 `ipv6_mode != "ipv4_only"` 时附加 `fd00::1/126`（`ipv6_mode` 实际只有两档：`auto` 与 `ipv4_only`；旧值 `prefer_ipv4` 与 `auto` 编译结果完全相同，界面统一显示为“自动”）；不硬编码 `mtu: 9000`，由 `sing-box` 在 Apple `NetworkExtension` 下自动选择适配 `utun` 的 MTU（`4064`）；启用 `auto_route: true`、`strict_route: false`、`stack: "mixed"`。
- macOS 可选开启 `127.0.0.1:<port>` 的 `mixed`（HTTP + SOCKS5）本地入站。
- `ExtensionPlatformInterface.openTun` 根据 `TunOptions` 设置 `NEPacketTunnelNetworkSettings` 与 `NEDNSSettings`。IPv6 分三种情况：配置带 IPv6 地址且物理网卡有公网 IPv6 时正常下发并接管 `::/0`；配置带 IPv6 地址但物理网卡没有公网 IPv6 时只分配 ULA 地址、不接管默认路由；配置不带 IPv6（即“仅 IPv4”，或冷启动时网络还没有 IPv6）而物理网卡有公网 IPv6 时，扩展自行分配 `fd00::1/126` 并接管 `::/0`，把 IPv6 流量收进隧道而不是放任它从物理网卡绕过（此时引擎未启用 IPv6，这些连接不会成功，应用自行回落到 IPv4）——所以“仅 IPv4”的实际效果是**屏蔽 IPv6**。`NEDNSSettings`（`matchDomains = [""]`，DNS 地址未指定时回落为 `198.18.0.2`），所有系统流量与 DNS 请求原样进入 `sing-box`；扩展停止或异常退出时，系统内核自动回收虚拟网卡、路由与 DNS 设置，零残留。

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
   - 在显式场景规则之后附加端点内网 IP 捕获规则（`preferred_by` 指向 `tsLine` / `ocLine`，非全隧道时限定 Tailnet 与 RFC1918 / CGNAT / ULA 企业私网段），并在兜底出口非直连/非阻断（且非禁局域网的 Tailscale Exit Node）时为 `localhost` / `.local` 与其余未命中端点的私网地址（`ip_is_private`）回落本地直连，既确保用户显式规则与企业内网优先，又防止全局代理误把局域网或本地回环流量发往远端代理。
3. **第三层（兜底出口 `final` 严格对齐）**：
   - `final_line_id` 为 `direct`：`route.final` 设为 `direct`，`dns.final` 设为 `dns-direct`。
   - `final_line_id` 为 `block`：`route.rules` 末尾追加 `tcp/udp/icmp` `reject` 规则，`dns.rules` 末尾追加 `reject` 规则。
   - `final_line_id` 为代理线路、线路组、`openconnect` 或 `tailscale`：`route.final` 设为 `final_line_id`，`dns.final` 统一走经兜底出口隧道转发的加密 DoH（`dns-via-<final_line_id>`）；同时服务端下发的 `SplitDNS`/`SearchDomains` 与显式内网域名后缀仍由第一层的 `preferred_by` / `domain_suffix` 规则优先交由 `dns-oc-<id>` / `dns-ts-<id>` 解析。全隧道或全局代理下绝不向物理网卡泄漏明文 UDP/53。

---

## 4. 跨端进程与控制协议

Android 将同一版上游 libbox 和 `core/xdialbox` 绑定到一个 AAR，界面与 VPN 服务运行在同一应用进程。选择全局出口时，只在编译副本里建立临时场景。编辑、刷新或删除配置时，先检查当前场景的规则和兜底出口，防止所用线路停用后线路组自动改走直连。第一版和第二版沿用相同的密钥别名和加密文件格式。第一版没有记录导入来源与组、场景的归属关系，升级后仅恢复可由来源标识和生成规则验证的归属。

### 4.1 扩展与宿主通信及冷启动信封
- **冷启动加密信封（`TunnelEnvelopeStore`）**：`PacketTunnelProvider` 与宿主 App 共享 `TunnelStartEnvelope`（AES-256-GCM 加密，AAD 为 `"XDial Tunnel Start Envelope v3"`）。iOS / tvOS 宿主在启动隧道前将配置写入 App Group 容器内的 `tunnel-envelope.enc`（密钥存于钥匙串 `com.kafeifei.xdial.v3.tunnel-envelope`）；三端扩展启动或重载成功后均在扩展私有工作目录保存一份本地密封快照 `last_envelope.enc`（密钥 `.tunnel-local.key`），供用户从系统设置里直接开启 VPN、或系统重新拉起扩展时冷启动使用（XDial 不配置 On-Demand 规则）。扩展按“启动参数 → 共享信封与本地快照取较新者（macOS 只有本地快照）”取配置。断开状态下配置库有变化时，iOS / tvOS 宿主会刷新共享信封；若新配置编译不过，则撤回共享信封并在共享容器里留下撤回标记（`tunnel-envelope.enc.withdrawn`），扩展冷启动时发现所有可用快照都早于撤回时间就拒绝启动并报明确原因，不让系统用过期的配置和凭据起隧道（macOS 扩展的本地快照宿主无法撤回，属已知限制）。
- **统一环回控制通道（`LibboxCommandServer`）**：扩展启动时优先通过 `LibboxAvailablePort` 在 `127.0.0.1` 分配临时端口并生成 32 位随机密钥 `LibboxRandomHex(32)`（macOS 强制要求环回端口分配成功；iOS / tvOS 若端口分配不可用则回落监听 App Group `BasePath/command.sock`）。宿主 App 通过内核鉴权的 `sendProviderMessage(.handshake)` 获取端口与密钥后，由 `LibboxCommandClient` 订阅实时流量、组状态、日志、Tailscale 状态与 OpenConnect 认证挑战。
- **切换语义**：
  - **组内选节点 / 改 Tailscale 出口节点（不断流）**：直接调用 `LibboxCommandClient` 热切换，随后宿主把包含这次选择的新配置经 `sendProviderMessage(.updateEnvelope)` 交给扩展，只更新扩展持有的指纹与本地快照、不重载服务，使握手对账与冷启动都和实际运行一致；同步失败则保留“待应用”。Tailscale 出口节点运行时按 StableID 切换，配置库里存的是该节点的 Tailscale IP / 主机名（引擎配置的 `exit_node` 只认这两种）。
  - **切换场景 / 应用已保存的改动（整条隧道重载，现有连接会短暂中断）**：编译新配置并经 `sendProviderMessage(.reloadConfig)` 调用 `StartOrReloadService`。扩展重载失败会用本地快照回滚。宿主只有在扩展握手返回的场景 ID 与运行指纹和本次请求一致时才把它记为“已应用”；重载超时或无应答时重新握手核对，对不上即报“重载未确认”并以握手值为基线，绝不把未确认的状态当成功。
  - **已保存 ≠ 已生效**：已连接时保存配置库只置“待应用”，不动隧道；界面横幅与 `status.has_pending_changes` 如实反映，用户点“应用”或重新连接后才生效。没人点的自动重载（物理 IPv6 变化、唤醒后 OpenConnect 异常）使用上次已应用的配置快照，不会把还没点“应用”的改动带上去。

### 4.2 CLI 与 AI 契约（`cmd/xdial`）
- **子命令全集**：
  - 离线命令：`version`、`schema`、`init`、`config check`、`config compile`、`explain`、`sub preview`、`sub import`、`import-legacy`
  - 在线 / 混合命令：`status`、`connect`、`disconnect`、`switch`、`select`、`urltest`、`logs`、`reload`、`library export`、`library import`、`doctor`（宿主未启动时 `doctor` 亦离线返回环境检查项与提示）
- **两套存储，一条通道**：离线命令只读写用户指定的明文 JSON 文件；宿主 App 用的是加密的 `library.enc` 加钥匙串。两者经控制 socket 的 `library_export`（导出配置库，不含凭据明文，只列出凭据键名）与 `library_import`（必须显式 `replace: true`，整体替换；可同时带入凭据明文）互通；`reload` 让宿主从磁盘与钥匙串重新加载。
- **结构化 JSON 契约**：所有子命令均支持 `--json`，输出包含固定 `schema_version: 1` 与 `"command"` 字段：
  - 成功：`{"schema_version": 1, "ok": true, "command": "<cmd>", "data": ...}`
  - 失败：`{"schema_version": 1, "ok": false, "command": "<cmd>", "error": {"code": "...", "message": "...", "hint": "...", "details": ...}}`（并按错误类型返回约定退出码）。
  - 在线命令的三类失败严格区分：宿主未运行（控制 socket 连不上）为 `ERR_HOST_UNAVAILABLE`，只有它用退出码 4；宿主在运行但没给出可用答复——超时未响应（`ERR_HOST_TIMEOUT`，CLI 统一等待 35 秒，长于宿主单请求 30 秒的处理上限；宿主超时后操作仍在后台进行，可稍后用 `status` 查看）、连接建立后通信中断（`ERR_SOCKET_WRITE` / `ERR_SOCKET_READ`）——退出码 5；宿主返回的业务错误统一为 `ERR_REMOTE_ERROR`（退出码 5），宿主原始错误码在 `error.details.remote_code`。
  - 配置库未加载时宿主如实报告：`status` 的 `library_loaded` 为 `false`、`library_error` 给出原因；除 `status` / `doctor` / `logs` / `reload` / `disconnect` 外的方法返回 `library_not_loaded`；`reload` 此时走完整的启动恢复流程（与界面里的“重试”相同）。
  - `explain` 是离线判定：前面有远程规则集（离线无法判定）时不声称走兜底出口——`is_fallback` 为 `false`、`candidate_remote_rule_sets` 列出可能命中的远程规则集，`selected_line_id` 给兜底出口作为最可能的结果。
  - `status` 区分“选中”与“已生效”：`active_scenario_id` 是用户选中的场景，`applied_scenario_id` 是隧道里正在运行的场景（未连接为 `null`），两者不同时 `has_pending_changes` 为 `true`；`groups` 是运行时线路组（未连接为空），`library_groups` 是配置库里保存的线路组（随时可查，`select` 的参数取自这里）。
- `xdial schema --json` 输出完整命令树、参数说明、返回字段与控制协议文档，供 AI 代理零文档自发现。
- 在线命令通过当前用户专属（权限 `0600` + UID 校验）的 `~/.xdial/v3/run/<release|debug>/control.sock`（支持环境变量 `XDIAL_SOCKET` 与全局参数 `--identity`）调用宿主控制服务。设置了 `XDIAL_SOCKET` 而没给 `--identity` 时，需要区分身份的操作（如 `import-legacy --sync-keychain`）向该 socket 的宿主询问身份，问不到就报 `ERR_IDENTITY_REQUIRED`，不猜。

### 4.3 身份隔离与旧库迁移
- **三端 Bundle ID 身份**：
  - **macOS**：正式版 `com.kafeifei.xdial.app`（隧道扩展 `com.kafeifei.xdial.app.transparent-proxy`）与 Debug `com.kafeifei.xdial.debug`（隧道扩展 `com.kafeifei.xdial.debug.transparent-proxy`），两者运行目录与钥匙串严格隔离；正式版由更新源清单区分 `stable` 与 `beta`。
  - **iOS**：`com.kafeifei.xdial.ios`（隧道扩展 `com.kafeifei.xdial.ios.tunnel`，App Group `group.com.kafeifei.xdial.ios`）。
  - **tvOS**：`com.kafeifei.xdialtv`（隧道扩展 `com.kafeifei.xdialtv.tunnel`，App Group `group.com.kafeifei.xdialtv`）。
- **旧库只读迁移**：首次启动若新配置库不存在且检测到 `~/.xdial/configuration/profiles.enc`，从用户钥匙串读取 `com.kafeifei.xdial.configuration`（account `profile-library-key-v1`）以 AES-256-GCM（AAD `"XDial Profile Library v1"`）只读解密并转换为新配置库与凭据项；旧文件与旧钥匙串项保持原样不写回、不删除。迁移报告（计数与全部警告 / 跳过项，不含密钥）落盘在配置库旁，每次启动都能查看，直到用户确认关闭。
- **macOS 正式版覆盖与退回** 从下载目录启动 v3 覆盖 0.9.12 时，安装器校验签名并暂存新版，调用旧版清理其网络配置和后台服务，再原子替换应用。首次迁移沿用更新通道和已启用且无冲突的本机代理端口，此后两版配置独立保存。「准备退回旧版」暂停扩展自动激活，断开并移除 v3 的 VPN 配置，确认新版扩展不再阻碍退回后才提示退出。用访达换回旧版后，旧版继续读取原库。
- **存储位置**：macOS 在 `~/.xdial/v3/`；iOS 在 App Group 容器根目录；tvOS 真机上容器根目录不可写，统一放在 `<App Group 容器>/Library/Caches`（与上游 `sing-box-for-apple` 一致）。tvOS 的缓存目录可能在存储紧张时被系统清理，因此每次保存后把加密的配置库压缩镜像到钥匙串（上限 1 MiB，写失败不影响保存但会在界面提示），启动时发现库文件不在而镜像在就自动恢复；扩展工作目录（规则集缓存、Tailscale 登录状态）同在缓存目录下，被清理后需要重新下载 / 重新登录，这是平台限制。tvOS 的命令通道只用环回 TCP 端口（缓存目录下的 unix socket 路径超出系统长度上限）。三端配置库各自独立，彼此之间没有同步或导入通道，界面上不会让用户去别的设备修改本机的配置。

### 4.4 宿主生命周期、恢复与后台任务
- **配置库加载失败不是死胡同**：加载失败时宿主进入明确的“未加载”状态（`bootstrapFailure`，区分旧库迁移失败 / 库文件读不了 / 钥匙串读不了 / 其它），此时拒绝连接与一切写入（内存里只是占位的默认库，绝不拿它起隧道），三端界面给出对应出路：重试、跳过旧库迁移并从全新配置开始（旧库不动）、备份损坏的库文件并重置。钥匙串类的瞬时失败在应用回到前台时自动重试。
- **凭据损坏的出路**：钥匙串里的凭据块确定性损坏（解码失败）时“重试”永远不会成功，界面另给一条经二次确认的出路：把损坏的原始数据另存到钥匙串备份项后清空凭据继续加载，线路保留，并列出需要重填密码的线路。
- **编辑器校验只有一套**：三端编辑器保存前统一调用共享的 `XDialEditorValidation`（规则以编译器与上游 `sing-box` 实际要求为准：必然连不上或引擎拒绝启动的才拦，引擎接受的一律放行，订阅导入产物全部能通过），三端不再各自维护必填项与格式规则；Go 校验报错在界面上会把内部路径与对象 ID 换成对象名称。
- **编辑器的合并与重载只有一套**：保存走共享 `XDialEditorMerge` 三方合并（凭据框没动过就保留引用、输入新值才写入、显式“不再使用”才删除；WireGuard Peer 按公钥 / 端点配对后逐个合并，本页与别处各自新增了同一公钥的 Peer 时合成一个）；编辑期间对象在别处被更新时，“已在别处更新 / 载入最新值”的判定与重载由共享 `XDialEditorReload` 完成（载入导致协议、SSH 认证方式、规则集类型或线路组模式变化时，相关内容一律取库里新值并提示；用户自己在本页换过类型则保留用户选择；库里的类型已在别处改变而用户没改类型时，保存被拦下并要求先载入最新值，避免合并出类型与内容不一致的线路、规则集或线路组；SSH 凭据读不到时按“凭据丢失”处理，不当作认证方式变了）；“本机能不能改”由共享 `XDialEditorInputs` 按各端编辑器实际输入框判断，本机改不了时按线路来源和设备给出本机做得到的补救（有订阅地址的刷新订阅；没有链接、但能同名重新导入回原来源的，重新导入同一份内容并把来源名称填为原名；其余删除这条线路或其来源后重新添加或导入），并说明刷新或重新导入时本机对该来源线路的其他修改也会恢复。编辑来自订阅或导入来源的线路时，表单常驻“刷新时除名称和启用状态外都会恢复”的说明，并实时列出本页改过、下次刷新会被还原的字段（共享 `XDialLineRefresh`）。
- **保存的原子性**：配置库与凭据一次保存；钥匙串写失败时回滚库文件，保证磁盘与内存一致。新建对象走独立入口，ID 已被占用即报错，不会静默覆盖已有对象；删除前可预览连带影响，被引用时必须显式强制。
- **掉线自动恢复**：`NetworkRecoveryCoordinator` 对瞬时错误按 1 / 2 / 5 / 10 秒有限重试，遇到终态错误（校验失败、需要交互认证、系统扩展待批准等；系统错误按 domain + code 判断，如 `NEVPNConnectionError` 认证失败、证书无效、配置无效，文案关键词只用于 Go 原文，不受系统语言影响；系统拒绝启动会话与启动后断开两种情况都保留原始错误供判断）或重试用尽即停止，并在界面写明“已停止自动重连”及原因；睡眠期间掉线或被取消的重试在唤醒后补上。用户主动断开会持久化，下次启动不自动连；断开最多等 5 秒，系统仍未落定就按已断开处理，断开期间再点连接会先等断开落定（最多 8 秒）再启动，界面不会卡在“正在断开”；应用没运行时用户在系统设置里关掉 VPN（同一次开机、同一登录会话、同一构建、系统报告为干净停止）同样视为主动断开。15 秒启动超时属于宿主自己发起的停止，不会被误记成用户断开。
- **实时状态通道**：命令流断开后按封顶 30 秒的退避持续重连（隧道在线就一直试），连续失败时界面提示“实时状态暂不可用”。应用进后台时只挂起命令流并保留待处理的 OpenConnect 认证挑战，回前台后继续；用户取消过认证的端点不再自动弹窗，直到用户手动点“去认证”、认证成功或隧道断开。
- **订阅自动更新**：来源的 `auto_update_interval_minutes`（下限 15 分钟）由宿主调度：启动后、回到前台以及定时到期时检查；失败按 5 分钟起翻倍、封顶 6 小时退避，原因记在来源上而不是弹错误。只在应用运行期间检查（macOS 菜单栏常驻；iOS / tvOS 为打开或回到前台时）。已连接时自动更新同样只置“待应用”，不擅自重载隧道。下载订阅时非 2xx 响应直接报 HTTP 状态码，不把错误页送进解析器；订阅与直连规则集预取走专用的无缓存会话（不用 URL 缓存、不收发 Cookie、不存凭据），订阅正文与节点密码不会落进系统 HTTP 缓存，每次刷新都真实发出请求，升级后首次启动清一次旧的共享缓存。导入 / 刷新完成通知只说结果，警告与说明由独立横幅展示；警告按来源分开保存（只在内存），一个来源的刷新或自动更新不会顶掉、清掉另一个来源还没看过的警告。同名（没有链接时）或同一订阅地址的导入会更新已有来源、替换其中的线路，三端在导入前按与 Go 相同的来源 ID 规则判断并说明会更新哪个来源；导入会另建一个与已有来源同名的来源时（如订阅来源与文本来源同名），同样提前说明并建议换名；自动起的来源名（文件名、留空时的默认名）一律避开已有来源，tvOS 名称留空而地址落到已有来源时沿用原名。没有订阅地址的来源在界面上一律称“来源”，不称“订阅”、不提“刷新”。
- **tvOS 的编辑器整页推入，不用弹窗**：tvOS 27 上，弹窗里的返回键会直接关掉整个弹窗（`onExitCommand` 与 `interactiveDismissDisabled` 都拦不住，“放弃修改？”无法弹出），系统 `Picker` 推入的选项页是空白的，弹窗还会按内容缩成窄卡片。因此场景与线路编辑器改为在导航栈里整页推入，返回键逐层后退，未保存的修改先确认；选项页用自绘列表；其余弹窗在 tvOS 26 起固定尺寸。
- **界面不显示内部标识**：三端普通页面只显示名称；对象 ID、钥匙串条目名、配置库备份文件名、构建号、Bundle ID 只出现在诊断页、悬停提示（Mac）或系统日志里，命令行照旧输出 ID。新建线路、线路组、规则集不再填写 ID，按名称自动生成（含字母数字时生成可读的 slug，纯中文名用类型前缀加名称哈希），不与任何已有或保留 ID 冲突。只带“类型名 + 错误码”的系统错误统一显示为“系统错误，错误码 N”，原文写进系统日志；配置库解密失败说成“配置库文件已损坏，或者和本机保存的密钥对不上”。
- **界面约定（三端同构）**：提醒只走共享的 `XDialPromptList`，每页只占一行（Mac、tvOS 在顶部，iOS 在 Tab 栏上方），其余收进“另有 N 条”；“N 条线路需要重新填写密码”由数据触发（有线路缺凭据就出现，关掉后本次运行不再出现，条数变化时重现）；成功提示是约 4 秒自动消失的浮层，同一时刻只有一条。列表行点整行即编辑，其余操作收进“⋯”（Mac 另有右键菜单，tvOS 为操作菜单）；状态用标记不用句子；场景页改了就存，规则一行一条，排序用菜单里的上移 / 下移。用户可见文案由共享层统一给出（删除确认 `DeletionImpact`、恢复页 `LibraryRecoveryCopy`、补救句 `LineRemedy`、系统错误 `SystemErrorText`、场景标记 `ScenarioMark`），各端不自己拼句；普通页面不出现引擎名、钥匙串、出站等实现词。页名三端统一为“连接 / 配置 / 诊断与设置”（Mac 把配置拆成场景、来源与线路、线路组、规则集四页）；表单输入框一律带字段名，“可选”和示例写在占位文字里（tvOS 获得焦点时占位文字带上字段名，作为全屏键盘的标题）。订阅自带的剩余流量、到期时间这类提示项记为导入说明（`notes`），不算警告；导入警告与说明里的对象名一律用「」。
