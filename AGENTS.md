# XDial

Apple 三端（macOS / iOS / tvOS）同构的网络场景分流客户端，基于上游 `sing-box`（含 `experimental/libbox`）与系统原生 `NEPacketTunnelProvider` 构建。

## 核心原则

1. **三端同构，零 root 守护进程**：macOS（System Extension）、iOS（App Extension）与 tvOS（App Extension）共用同一份 `PacketTunnelProvider`、`ExtensionPlatformInterface` 与 Swift 状态层；不自建 root `LaunchDaemon`、不拆子进程、不用 `scutil` 改系统 DNS。
2. **单一引擎，零本地补丁**：仅依赖上游正式版 `github.com/sagernet/sing-box`（及 Clash 解析所需的 `gopkg.in/yaml.v3`）。`go.mod` 禁止 `replace`，仓库禁止 `patches/` 与 `third_party/`。
3. **薄编译层**：Go 核心只负责 XDial 领域模型（来源 / 线路 / 线路组 / 规则集 / 场景）校验、确定性编译为标准 `sing-box` 配置、`explain` 规则归因、订阅导入与旧库只读迁移；运行托管、规则集缓存、节点测速、OpenConnect 认证与 Tailscale 状态流全部复用上游 `libbox`。
4. **DNS 防泄漏铁律**：已知目标先按场景确定出口线路，再走该线路对应的 DNS 解析视角；AnyConnect / Tailscale 内网后缀优先，场景规则同源生成 DNS 与路由规则，兜底出口（场景 `final`）非直连时默认 DNS 必须经兜底出口远端解析。
5. **本机开发与自动发 Debug**：日常单测与编译校验在 `build/` 和临时目录内运行，不触碰正式版 `/Applications/XDial.app`；代码改动经测试通过后，自动执行 `make install-debug` 构建并原子更新本机 `/Applications/XDial Debug.app`（后台平滑重启、热替换系统扩展并校验原活跃场景恢复连通）。
6. **真机验收在虚拟机里做，不靠纸面**：涉及 macOS 界面或连通的改动，必须在专用的 Lume 测试虚拟机 `xdial-v3` 里装上真实构建、真连真点并截图核对，才算验证过；读代码推演、抽取逻辑脚本、编译通过都不能代替。tvOS 用同一台虚拟机里的模拟器，iOS 用临时模拟器跑 XCUITest。虚拟机的管理员权限和屏幕（VNC）都可直接使用，全程自己完成，不需要用户动手；访问方式和坑记在全局记忆的资源索引里（`~/.agents/memory/resources.md`），不写进仓库。

## 目录结构

- `core/model`：XDial 配置库模型、引用闭包与不变量校验
- `core/compiler`：场景到 `sing-box` v1.14+ 标准配置的同源编译、`sing-box` 实例级校验与 `explain`
- `core/subscription`：Clash YAML、Surge 配置、URI/Base64 订阅解析与增量刷新合并
- `core/legacy`：`~/.xdial/configuration/profiles.enc`（AES-256-GCM，schema 3）只读无损迁移
- `core/xdialbox`：供 `gomobile bind` 与 `experimental/libbox` 一并导出为 `Libbox.xcframework`（`build/frameworks/<platform>/Libbox.xcframework`）的桥接层
- `cmd/xdial`：面向人与 AI 的命令行入口（全命令支持 `--json` 与 `schema` 自描述）
- `apple/Shared`：三端共享的 Swift 6 模型、存储、钥匙串、隧道控制、状态流与通用视图组件
- `apple/TunnelExtension`：三端共用的 `PacketTunnelProvider` 与 `LibboxPlatformInterface` 实现
- `apple/macos`、`apple/ios`、`apple/tvos`：各端宿主入口、自适应界面与 `xcodegen` 工程定义

## 常用命令

- `make test`：运行全部 Go 单元测试（含 `-race`、配置不变量与 `sing-box` 实例校验）、macOS Swift 测试（`test-macos`）及纯洁性门禁
- `make cli`：编译 `build/xdial` 命令行工具
- `make xcframework-macos` / `make xcframework-ios` / `make xcframework-tvos`：编译各端 `Libbox.xcframework`（`build/frameworks/<platform>/Libbox.xcframework`）
- `make build-macos` / `make build-ios` / `make build-tvos`：生成 Xcode 工程并编译对应平台产物
- `make install-debug`：构建签名版 `XDial Debug.app`，原子替换本机 `/Applications/XDial Debug.app` 并后台平滑重启与校验连通
