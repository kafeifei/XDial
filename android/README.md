# XDial Android 预览版

适用于 Android 9 及更高版本的 ARM64 手机。预览版使用 Android 原生 VpnService、现有 XDial 订阅导入和场景编译接口，以及与 Apple 端相同版本的上游 libbox。

## 使用

点「导入」粘贴 HTTPS 订阅链接、Clash 或 Surge 配置、Base64 订阅或节点 URI。点当前场景切换分流场景、全局线路组或单条线路。点来源可查看线路、警告和刷新订阅。连接中先断开再修改配置。

首次连接时按系统提示授权 VPN。选择「默认直连」会让流量直连，连接状态仅表示隧道已建立。交互式企业认证、Tailscale 登录、完整场景编辑和自动更新尚未接入。

数据仅在本机保存。配置与凭据经 Android Keystore 的 AES-GCM 密钥加密，保存到应用免备份目录。卸载或点「清除本机配置」会丢失配置，请保留原始订阅。应用不内置测试节点。

## 构建

使用 JDK 17、Gradle 8.11.1、Android SDK 36、Build Tools 35.0.0 和 NDK 28.0.13004108。按仓库 go.mod 安装对应版本的 SagerNet gomobile 与 gobind，在仓库根目录运行下列命令。

```sh
go install github.com/sagernet/gomobile/cmd/gomobile@v0.1.13
go install github.com/sagernet/gomobile/cmd/gobind@v0.1.13
./android/build.sh
```

构建输出到 build/android。可用 GRADLE、ANDROID_HOME、ANDROID_NDK_HOME、JAVA_HOME 指定工具路径。默认将本地预览版签名材料存在 ~/.android/xdial-preview，亦可用 XDIAL_ANDROID_KEYS 指定安全目录。妥善备份并保持签名不变，后续构建用更大的 XDIAL_ANDROID_BUILD 值才能覆盖更新，默认使用 Unix 秒数。

## 上游与许可

Android VPN 服务适配自 [SFA 的 Android 服务](https://github.com/SagerNet/sing-box-for-android/tree/4593912bee9cdada47c8e78c45bc743dccf29640/app/src/main/java/io/nekohasekai/sfa/bg)，引擎为 [sing-box](https://github.com/SagerNet/sing-box/tree/v1.14.8)。Android 应用按 GPL-3.0-or-later 提供，版权声明、上游附加命名说明和许可正文随包附于 app/src/main/assets。此预览版由 XDial 独立构建。
