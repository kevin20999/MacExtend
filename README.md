# Mac 扩展屏 · MacExtend

<img src="Assets/AppIcon.png" alt="Mac 扩展屏图标" width="100">

把另一台 Mac 用作扩展屏，也可以用主机的键鼠操作它自己的桌面。两台电脑打开同一个 App，分别选择「主机」和「接收端」。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/Screenshots/modes-dark.png">
    <img src="Assets/Screenshots/modes-light.png" width="48%" alt="主机选择接收端和连接模式，当前选中扩展屏＋键鼠">
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/Screenshots/connected-dark.png">
    <img src="Assets/Screenshots/connected-light.png" width="48%" alt="雷雳直连成功后，可断开连接或切到 Intel 桌面">
  </picture>
</p>

[查看全部界面原图](Assets/Screenshots) · 截图来自 `main` 分支，设备名和配对码均为示例。

## 三种模式

| 主机模式 | 连接方式 | 操作 |
| --- | --- | --- |
| 纯扩展屏 | 雷雳网桥或局域网 | 把主机窗口拖到扩展屏上。 |
| 键鼠共用 | 雷雳网桥 | 两台 Mac 各自显示自己的桌面。把鼠标移到主机最左侧屏幕的左边缘，进入接收端。从接收端右边缘移回主机。 |
| 扩展屏＋键鼠 | 雷雳网桥 | 鼠标移入时仍显示主机的扩展桌面。在这块屏上用主机触控板四指横滑，切到接收端桌面。反向滑动可返回，滑到一半也能退回。 |

在「扩展屏＋键鼠」模式下，接收端可以停留在自己的桌面。鼠标移回主机时暂停控制，再移入时恢复。手势切换使用主机的 macOS 桌面空间，需要启用「显示器具有单独的空间」。也可以点主机上的「切到 Intel 桌面」或「返回扩展桌面」。

首次使用键鼠共用时，按提示在接收端的「系统设置 → 隐私与安全性 → 辅助功能」中允许「Mac 扩展屏」。操作接收端时，按主机的 ⌃⌥Esc 可返回。接收端也可以在 App 菜单中选择「结束主机键鼠控制」。

## 当前版本

- 通过雷雳网桥或同一 IPv4 局域网连接。首次使用 6 位数字配对，已记住的雷雳设备可自动重连。
- Retina 画面、60 Hz 虚拟显示模式，独立传输主机光标。接收端本机光标静止 2 秒后隐藏，移动时恢复。
- 记住扩展屏排列。扩展画面自动跟随主显示器白点，在受支持的主机上近似复现原彩显示的暖色。
- 显示扩展画面时，接收端会阻止屏幕保护和自动熄屏。USB 设备转发尚未实现。

## 连接

1. 在用作副屏的 Mac 打开 App，选「接收端」和连接方式，再点「开始接收」。
2. 在主机的「接收端」菜单中选择另一台 Mac，点选三种模式中的一行，再点底部显示设备名称的「连接」按钮。首次使用时按提示允许本地网络。使用扩展屏还需要在主机允许屏幕录制，并按提示重新打开 App。
3. 接收端会显示 6 位数字。在主机上手动输入并点「验证数字」，回到接收端点「允许连接」。
4. 使用扩展屏时，可在主机的「系统设置 → 显示器 → 排列」调整位置。要更换模式，先在主机点「断开连接」，再选择模式并重新连接。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/Screenshots/code-dark.png">
    <img src="Assets/Screenshots/code-light.png" width="48%" alt="主机输入接收端显示的 6 位数字，点击验证数字">
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/Screenshots/approval-dark.png">
    <img src="Assets/Screenshots/approval-light.png" width="48%" alt="接收端核对配对请求，点击允许连接">
  </picture>
</p>

第一次用雷雳网桥进行数字配对时，接收端的「允许连接」会记住这台主机。后续主机打开 App 并发现已记住的雷雳接收端时会直接连接。在 App 菜单中可选「忘记雷雳配对」。在主机的显示器设置中调整扩展屏位置后，使用同一组显示器时会恢复该位置。

纯扩展屏模式下，如果自动发现失败，可在接收端点「复制备用直连码」，在主机的「接收端」菜单中选择「使用备用直连码…」，再粘贴完整直连码。两种键鼠模式都需要从列表选择雷雳接收端。

「雷雳直连」使用两台 Mac 的雷雳网桥。把支持雷雳的线缆接到两台 Mac 的雷雳端口，并在「系统设置 → 网络」确认两边的雷雳网桥已有可互通的 IPv4 地址。普通 USB-C 充电线无法建立这个网桥。当前没有可用的雷雳连接时，可选「局域网」，两台 Mac 需要在同一个 IPv4 网段。[Apple 雷雳网桥说明](https://support.apple.com/zh-hans/guide/mac-help/mchld53dd2f5/mac)

## 版本要求

App 包含 Apple 芯片和 Intel 两种架构。主机需要 macOS 12.3 或更新版本，接收端构建目标为 macOS 11 或更新版本。主机已在 M5 Pro 与 macOS 27.3 上验证，接收端已在 Intel MacBook Pro 与 macOS 13.6.8 上验证。Retina 接收屏按原生像素比例配置，长边最高 2880 像素，主机创建 2× Retina 桌面。

主机使用 macOS 的非公开虚拟显示器接口创建独立桌面，通过 ScreenCaptureKit 捕获该桌面，使用 HEVC 或 H.264 和配对后加密的 TCP 连接传输画面。支持独立光标的会话由接收端直接绘制光标。接收端在开始接收时监听选定的网络地址，已有可信雷雳配对时也可在启动后自动开始接收。6 位数字在本次配对结束时失效。备用直连码在停止接收后失效。

## 从源码构建

使用带 macOS SDK 的完整 Xcode。本版本用 Xcode 27.2 构建了 arm64 和 x86_64 两种架构。其中 `DEVELOPER_DIR` 可以指向本机的 Xcode 安装路径。

```sh
DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer" CONFIGURATION=Release bash build.sh
```

构建结果为 `Build/Mac 扩展屏.app`。构建脚本默认本地签名，也接受环境变量 `MAC_EXTEND_SIGN_IDENTITY` 中指定的 Developer ID Application 签名身份。

此版本使用 macOS 非公开接口创建虚拟显示器并读取主显示器白点。系统升级后需重新核对显示器创建和颜色跟随。

## 许可证

源码和仓库中的原创图标采用 [MIT 许可证](LICENSE)。
