# XDial

macOS、iOS 与 tvOS 同构的网络场景分流工具。底层仅依赖上游 `sing-box`（含 `experimental/libbox`）与 Apple 原生 `NEPacketTunnelProvider`，零补丁、零 root 守护进程。

## 特性

- **场景驱动分流**：来源（Source）、线路（Line）、线路组（LineGroup）、规则集（RuleSet）与场景（Scenario）正交解耦；同一套规则语义与编译核心贯穿 macOS 菜单栏、iOS、tvOS 与 CLI。
- **企业与组网原生合一**：直接内置上游 `sing-box` 的 `openconnect`（Cisco AnyConnect，含密码、TOTP 与 SSO 网页登录）与 `tailscale`（登录、Exit Node、子网路由、MagicDNS 短域名）端点。
- **严格防泄漏 DNS**：按“内网端点优先 → 场景规则同源映射 → 默认出口对齐”三层顺序生成 DNS 与路由配置，杜绝物理网卡明文 DNS 泄漏。
- **AI 友好的 CLI**：`xdial` 全命令支持 `--json`、`xdial schema` 自描述、离线配置编译校验与 `xdial explain <域名|URL>` 规则归因。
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

详细设计与边界见 [ARCHITECTURE.md](ARCHITECTURE.md)。
