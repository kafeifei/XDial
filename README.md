# XDial

macOS、iOS 与 tvOS 同构的网络场景分流工具。底层仅依赖上游 `sing-box`（含 `experimental/libbox`）与 Apple 原生 `NEPacketTunnelProvider`，零补丁、零 root 守护进程。

## 特性

- **场景驱动分流**：来源（Profile）、线路（Line）、线路组（Group）、规则集（RuleSet）与场景（Scenario）正交解耦；同一套规则语义与编译核心贯穿 macOS 菜单栏、iOS、tvOS 与 CLI。
- **企业与组网原生合一**：直接内置上游 `sing-box` 的 `openconnect`（Cisco AnyConnect，含密码、TOTP 与 SSO 网页登录）与 `tailscale`（登录、Exit Node、子网路由、MagicDNS 短域名）端点。
- **严格防泄漏 DNS**：按“内网端点优先 → 场景规则同源映射 → 默认出口对齐”三层顺序生成 DNS 与路由配置，杜绝物理网卡明文 DNS 泄漏。
- **AI 友好的 CLI**：`xdial` 全命令支持 `--json`、`xdial schema` 自描述、离线配置编译校验与 `xdial explain <域名|URL>` 规则归因。
- **平滑承接旧版**：首次启动支持只读解密导入旧版 `~/.xdial/configuration/profiles.enc` 配置库与凭据，不影响现有安装。

## 快速开始

```bash
# 运行全部 Go 单元测试与编译校验门禁
make test

# 编译命令行工具
make cli
./build/xdial schema --json

# 编译三端框架与应用工程
make build-macos
make build-ios
make build-tvos
```

详细设计与边界见 [ARCHITECTURE.md](ARCHITECTURE.md)。
