# XDial Android 预览版

适用于 Android 9 及更高版本的 ARM64 手机。预览版使用 Android 原生 `VpnService`，与 Apple 端共用 XDial 的订阅导入和场景编译接口，以及同一版本的上游 `sing-box` 和 `libbox`。

## 安装、升级与回退

把签名 APK 传到手机，用文件管理器打开。首次安装时点「安装」。如果系统要求授权，允许该文件管理器安装应用，用完可在系统设置中关闭这项权限。

**升级和回退都先断开 VPN，不要卸载 XDial。** 两版共用手机上的加密配置，已导入的线路和密码会保留。

- **升级到第二版**　打开第二版 APK，点「更新」。从回退版再次升级也用这个包。
- **退回第一版**　打开与第二版配套的 `preview.1-rollback` 包。安装界面也会显示「更新」，确认后即可覆盖。

配套回退包用第一版源码重新构建，与第二版使用相同的签名和内部版本号。按 [Android 的覆盖安装规则](https://developer.android.com/google/play/app-updates)，原始第一版 APK 的内部版本号较低，系统会拒绝覆盖。回退只更换应用，不会撤销已保存的配置修改。第一版无法编辑第二版新增的设置，请留好原始配置文件。

## 导入与连接

XDial 不附带节点。在「连接」页点「导入」，可选择以下方式之一。

- **配置文件**　先把 UTF-8 编码的 `.yaml` 或 `.txt` 文件（最大 8 MB）传到手机。可先填「来源名称」，再点「选择文件」打开配置。名称留空时，默认叫「文本导入」，重名会自动加序号。
- **链接或文本**　粘贴 HTTPS 订阅链接、Clash 或 Surge 配置、Base64 订阅或节点链接，点「导入」。使用订阅链接且未填来源名称时，默认用域名命名。

核对连接按钮下方的场景与出口。点「切换」可以选场景、全局线路组或单条线路。「默认直连」不经过代理。点连接按钮，按系统提示授权 VPN。「已连接」表示隧道已建立。需登录企业网络时，在连接页继续完成网关表单。

连接中可在「当前线路组」里测速、切换手动组的成员。切换整个场景或全局出口会先确认，再断开重连，期间可能短暂走系统网络。要修改、导入或删除配置，请先断开。

## 配置与诊断

- 「配置」可管理来源、线路、线路组、规则集与场景。点来源可看警告、手动刷新订阅或用文件更新文本来源。更新后保留已有线路的名称和启用状态，其他线路设置按来源更新。被引用或正被选用的配置需先解除引用或切换出口才能删除。
- 手动新建支持 SOCKS、HTTP、Shadowsocks、Trojan、AnyTLS、VLESS、VMess、Hysteria 2、TUIC、SSH、WireGuard、AnyConnect 和 Tailscale。VLESS、VMess、Trojan 的「更多选项」可配置 WebSocket、gRPC、ALPN、uTLS 和 REALITY。WireGuard 只编辑第一个对端，其余对端原样保留。
- Tailscale 线路可填认证密钥。若需浏览器登录，先保存并启用线路，再从「配置」→「线路」点开该线路，选「登录 Tailscale」。登录期间不建立 VPN，完成后回到连接页手动连接。企业网关的网页登录暂不支持。
- 场景按规则顺序分流，点规则行可调整顺序、反选或停用。没有匹配的流量走兜底出口。「诊断与设置」里的「分流测试」根据当前配置推算出口和 DNS。远程规则集是否命中以运行结果为准。

配置和密码一起加密保存在本机，密钥由 Android Keystore 管理。已有密码留空保留。更改服务器、用户名等认证信息时需重新填写凭据。卸载或「清除本机配置」会清除数据，请单独保留原始配置，含凭据的文件只通过私密渠道传输。

## 构建

使用 JDK 17、Gradle 8.11.1、Android SDK 36、Build Tools 35.0.0 和 NDK 28.0.13004108。按仓库 go.mod 安装对应版本的 SagerNet gomobile 与 gobind，在仓库根目录运行下列命令。

```sh
go install github.com/sagernet/gomobile/cmd/gomobile@v0.1.13
go install github.com/sagernet/gomobile/cmd/gobind@v0.1.13
./android/build.sh
```

构建输出到 `build/android/`。可用 `GRADLE`、`ANDROID_HOME`、`ANDROID_NDK_HOME`、`JAVA_HOME` 指定工具路径。预览版签名材料默认保存在 `~/.android/xdial-preview`，亦可用 `XDIAL_ANDROID_KEYS` 指定安全目录。请妥善备份并保持签名不变。发布后续版本时，使用更大的 `XDIAL_ANDROID_BUILD` 值，默认使用 Unix 秒数。

调试版使用独立的 `.debug` 包名。构建引擎后，在全新 ARM64 测试模拟器上运行 `gradle -p android :app:connectedDebugAndroidTest`，检查系统密钥库、加密配置、订阅合并、分流结果和编辑保护。测试仅使用临时数据，检测到已有配置会中止。

## 上游与许可

Android VPN 服务适配自 [SFA 的 Android 服务](https://github.com/SagerNet/sing-box-for-android/tree/4593912bee9cdada47c8e78c45bc743dccf29640/app/src/main/java/io/nekohasekai/sfa/bg)，引擎为 [sing-box](https://github.com/SagerNet/sing-box/tree/v1.14.8)。Android 应用按 GPL-3.0-or-later 提供，版权声明、上游附加命名说明和许可正文随包附于 app/src/main/assets。此预览版由 XDial 独立构建。
