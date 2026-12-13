# Mac 扩展屏 · MacExtend

<img src="Assets/AppIcon.png" alt="Mac 扩展屏图标" width="100">

把另一台 Mac 用作扩展屏，也可以用主机的键鼠操作它自己的桌面。两台电脑打开同一个 App，分别选择「主机」和「接收端」。

另可同时连接一台 [文石 Tab 10C Pro（实验版 USB 扩展屏）](Android/README.md)。在主机的「Mac 扩展屏」菜单中选择「连接文石扩展屏（USB）」。文石需要单独安装 Android 接收端。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/Screenshots/modes-dark.png">
    <img src="Assets/Screenshots/modes-light.png" width="48%" alt="主机选择接收端和连接模式，当前选中扩展屏＋键鼠">
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/Screenshots/connected-dark.png">
    <img src="Assets/Screenshots/connected-light.png" width="48%" alt="雷雳直连成功后，可断开连接或切到接收端桌面">
  </picture>
</p>

[查看全部界面原图](Assets/Screenshots) · 设备名和配对码均为示例。

## 两种模式

| 主机模式 | 连接方式 | 操作 |
| --- | --- | --- |
| 纯扩展屏 | 雷雳、USB-C 直连或局域网 | 把主机窗口拖到扩展屏上。 |
| 扩展屏＋键鼠 | 雷雳、USB-C 直连或已配对的 Wi-Fi | 鼠标移入时仍显示主机的扩展桌面。在这块屏上用主机触控板四指横滑，切到接收端桌面。反向滑动可返回，滑到一半也能退回。 |

在「扩展屏＋键鼠」模式下，接收端可以停留在自己的桌面。鼠标移回主机时暂停控制，再移入时恢复。手势切换使用主机的 macOS 桌面空间，需要启用「显示器具有单独的空间」。也可以点主机上的「切到接收端桌面」或「返回扩展桌面」。

首次使用「扩展屏＋键鼠」时，按提示在接收端的「系统设置 → 隐私与安全性 → 辅助功能」中允许「Mac 扩展屏」。操作接收端时，按主机的 ⌃⌥Esc 可返回。接收端也可以在 App 菜单中选择「结束主机键鼠控制」。

## 当前版本

- 通过雷雳网桥、USB NCM 或同一 IPv4 局域网连接。首次使用 6 位数字配对，已记住的设备插线时在主机点一次即可连接。
- Retina 画面、60 Hz 虚拟显示模式，独立传输主机光标。接收端本机光标静止 2 秒后隐藏，移动时恢复。
- 记住扩展屏排列。扩展画面自动跟随主显示器白点，在受支持的主机上近似复现原彩显示的暖色。
- 显示扩展画面时，接收端会阻止屏幕保护和自动熄屏。USB 设备转发尚未实现。

## 连接

1. 在用作副屏的 Mac 打开 App，选「接收端」和连接方式，再点「开始接收」。
2. 在主机的「接收端」菜单中选择另一台 Mac，点选两种模式中的一行，再点底部显示设备名称的「连接」按钮。首次使用时按提示允许本地网络。使用扩展屏还需要在主机允许屏幕录制，并按提示重新打开 App。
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

第一次用雷雳网桥或 USB-C 直连进行数字配对时，接收端的「允许连接」会记住这台主机。后续主机发现已记住的有线接收端时会弹出连接窗口，点「连接」即可，接收端无需再次操作。在 App 菜单中可选「忘记有线配对」。在主机的显示器设置中调整扩展屏位置后，使用同一组显示器时会恢复该位置。

纯扩展屏模式下，如果自动发现失败，可在接收端点「复制备用直连码」，在主机的「接收端」菜单中选择「使用备用直连码…」，再粘贴完整直连码。「扩展屏＋键鼠」需要从列表选择雷雳、USB-C 或已配对的 Wi-Fi 接收端。

**四指横滑**　在「扩展屏＋键鼠」模式下，优先使用 macOS 原生桌面动画。如果系统没有开始切换，在扩展屏上四指向左滑并松手可进入接收端桌面，向右滑并松手可返回。备用识别依赖 macOS 非公开的 MultitouchSupport 接口，仅在指针位于扩展屏时启用，触点只在主机内存中处理。接口不可用时仍可用主机窗口的切换按钮。

**插线提醒与后台待命**　macOS 13 及以上可在两台 Mac 的应用菜单中分别开启「登录后在后台待命」。首次配对后将接收端设为「自动选择」，保持两端已登录。主机在空闲时检测到唯一一台已配对的有线 Mac 后显示连接窗口，点击连接即可。只发现 Wi-Fi 时不会弹窗。手动断开或关闭主机窗口后，同一根线不会反复触发。拔线后等系统识别断开再重新接线即可再次触发。退出 App 后需重新打开或等下次登录。已连接时继续按连接偏好切换，不再弹窗。

**连接方式**　接收端选「自动选择」，主机按接收端记住偏好。自动模式按雷雳、USB-C、Wi-Fi 的顺序使用可用链路。已配对设备更换链路时会短暂重建扩展桌面。也可在主机上点选固定连接方式，此时不自动降级。接收端若固定为单一接口，主机只能发现该接口。主机主动断开后可手动重新连接。

**USB-C 直连**　使用支持数据的 USB-C 线直连。要求两台 Mac 正常启动后系统建立 Mac 对 Mac 的 USB NCM 网卡且具有同网段 IPv4 地址。充电线、仅供电端口及未建立网卡的设备组合无法使用。无需手动填写 IP。USB 连接按实际网卡绑定，不依赖特定端口编号。

**改用无线**　先通过雷雳或 USB-C 完成一次配对。两台 Mac 连入同一个可互访的 Wi-Fi IPv4 网段。无线使用从现有配对密钥派生的独立密钥，不接受数字或备用直连码。忘记有线配对也会清除对应无线信任。普通「局域网」仍限纯扩展屏。备用直连码仅在接收端固定为雷雳或局域网时提供。

「雷雳直连」使用两台 Mac 的雷雳网桥。把支持雷雳的线缆接到两台 Mac 的雷雳端口，并在「系统设置 → 网络」确认两边的雷雳网桥已有可互通的 IPv4 地址。普通 USB-C 充电线无法建立这个网桥。当前没有可用的雷雳连接时，可选「局域网」，两台 Mac 需要在同一个 IPv4 网段。[Apple 雷雳网桥说明](https://support.apple.com/zh-hans/guide/mac-help/mchld53dd2f5/mac)

## 版本要求

App 包含 Apple 芯片和 Intel 两种架构。主机需要 macOS 12.3 或更新版本，接收端构建目标为 macOS 11 或更新版本。主机已在 M5 Pro 与 macOS 27.3 上验证，接收端已在 Intel MacBook Pro 与 macOS 13.6.8 上验证。Retina 接收屏按原生像素比例配置，长边最高 2880 像素，主机创建 2× Retina 桌面。

主机使用 macOS 的非公开虚拟显示器接口创建独立桌面，通过 ScreenCaptureKit 捕获该桌面，使用 HEVC 或 H.264 和配对后加密的 TCP 连接传输画面。支持独立光标的会话由接收端直接绘制光标。接收端在开始接收时监听选定的网络地址，已有可信有线配对时也可在启动后自动开始接收。6 位数字在本次配对结束时失效。备用直连码在停止接收后失效。

## 从源码构建

使用带 macOS SDK 的完整 Xcode。本版本用 Xcode 27.2 构建了 arm64 和 x86_64 两种架构。其中 `DEVELOPER_DIR` 可以指向本机的 Xcode 安装路径。

```sh
DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer" CONFIGURATION=Release bash build.sh
```

构建结果为 `Build/Mac 扩展屏.app`。构建脚本默认本地签名，也接受环境变量 `MAC_EXTEND_SIGN_IDENTITY` 中指定的 Developer ID Application 签名身份。

此版本使用 macOS 非公开接口创建虚拟显示器并读取主显示器白点。系统升级后需重新核对显示器创建和颜色跟随。

## 许可证

源码和仓库中的原创图标采用 [MIT 许可证](LICENSE)。

### iPad 接收端（开发中）

目标为 iPad Air 2、iPadOS 15 及以上，横屏 2048 × 1536，H.264，目标 30 帧。iPad 使用独立的 Wi-Fi 会话，USB 只需用于安装或供电。主机桌面采用独立的虚拟显示器标识和布局记录。首次真机安装需要自己的开发签名和包含目标 iPad 的描述文件。

1. 在 iPad 目录运行 `xcodegen generate`，打开生成的 MacExtendPad.xcodeproj，选择开发团队和可用的 App ID 后构建到 iPad。
2. iPad 与主机加入可互访的同一 Wi-Fi，允许本地网络访问，点「开始接收」。一次只在目标 iPad 开启接收。
3. 在 Mac 扩展屏的应用菜单选择「连接 iPad 扩展屏（Wi-Fi）」，输入 iPad 上的六位数字。可选择仅允许本次会话轻点这块扩展屏，需要 Mac 已授予辅助功能权限。
4. 在 iPad 点「允许连接」。三指轻点、进入后台或在 Mac 菜单断开均可退出。重新连接需重新配对。当前仅实现单击，未实现拖动和多指滚动。

`bash Tests/pad-delivery.sh` 在 Mac 上用合成画面验证配对、加密、视频编解码、回执及轻点数据。该测试不衡量 iPad 真机帧率或无线延迟。
