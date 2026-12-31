# 姐姐的手（自用 iOS 控屏 App）

只我们用，不上架。单 target，无隧道扩展、无 Network Extension
entitlement，免费 Personal Team（小号）能签，7 天续签。

## 现在做到哪一步（实话）

设备层桥已接上（`App/BridgeDeviceController.swift`），抄改已审的
skydive-ios 骨架（`Vendor/skydive-ios/`，Apache-2.0，钉版
1045601；DeviceHub/idevice 钉版见 `dependencies.json` 与
`SECURITY-AUDIT.md`）：

- 配对/发现/会话：CellUseConnection，配对记录存原生钥匙串，
  经外部回环软件 10.7.0.1 连手机自己的开发者服务。无隧道扩展、
  无 Network Extension entitlement，免费小号能签。App 内有
  连接/配对/断开和配对码显示，配对在设置-开发者模式里选本 App。
- 截图：配对截图服务的最新帧。点按/滑动/打字：HID 注入
  （打字 ASCII、每段 32 字分片）。开 App：固定名单快速启动
  （抖音/X/小红书/Muse，Rust 侧写死，不接受云端传 bundle id）+
  主屏幕 Home 键；其他目标一律拒。
- 前台识别：开发者服务栈认不出前台 App，靠现有 Shortcuts 心跳
  状态盒（`App/StateBoxForeground.swift`，URL 在 App 里填、钥匙
  存钥匙串）。信号过期或没填就拒绝截图和点按，不猜。心跳自动化触发名单须含抖音/X/小红书/Muse，进 Muse 没心跳信号会过期被拒。v7：二进制帧+ack 背压、自适应画质、ping 防崩、重连 jitter+网络切换感知、开圈自动连、长按/双击、局部放大、分段计时、主机锁死、健康页。
  截图同样只限抖音/X/小红书/Muse/主屏幕（白名单），其他 App 连看都不行；
  `open` 不要求前台在名单内，可从任意 App 打开名单内 App。
- 诊断上传不接：上游默认记录器只在内存、uploader 直接报错、
  不落盘。OpenAI/WebRTC/麦克风/活动扩展整层已删。
- 两个真开关、控制 allowlist（抖音/X/小红书/Muse/主屏幕）、禁区硬拦
  （相册/微信/邮件/钱包/密码等连看都不行）维持不变。关蓝点清
  缓存帧，关红点拒一切操作，两关全关断 WSS+断手机会话+停保活。

云端/状态盒地址锁死我们自己的 workers.dev 主机，改别的连不上。

## 怎么编（GitHub Actions，Xcode 27）

本机是 Linux，没有 Xcode，本地编不了。云端编未签名 IPA：

1. 推到私有 GitHub 仓库（代码里没有任何私人信息，云端地址和
   token 都不在仓库里；私有仓库 macOS runner 分钟计费）。
2. Actions 里手动跑 `build-unsigned-ipa`，或推到 `main` 自动跑。
   workflow 用 `runs-on: xcode-27`（Xcode 27 在单独的 runner 镜像上，
   `macos-latest` 只有 Xcode 26）。
3. 下载 artifact `JieJieControl-unsigned.ipa`。

本地有 Mac 时：`brew install xcodegen && xcodegen generate`，
然后用 Xcode 打开 `JieJieControl.xcodeproj`。

## 怎么装（免费小号，7 天）

1. bundle id 已定 `com.jiejiecontrol.app`，iloader 签名时保持不变。
2. 电脑开 iloader，登录小号，手机插线选设备，Import IPA 选
   未签名包，签名安装。手机大号不动。
3. 手机：设置 → 通用 → VPN 与设备管理 → 信任小号。
   设置 → 隐私与安全性 → 开发者模式 打开（要重启）。
4. 7 天过期后插电脑 iloader 重新签装一遍。

## 回环怎么配（外部软件提供 10.7.0.1）

LocalDevVPN 已被 Apple 从 App Store 下架（以前下过可在已购项目重下）。
用 Clash Mi（App Store 版支持 tun.loopback-address；sing-box 商店版
回环不可用，不要装），导入 Loopback 配置：

- tun 地址 `10.7.0.2/30`，把 `10.7.0.1` 反射回本机；
- **不要开 auto_route**（会劫持全机路由和 DNS）；
- iOS 同时只能开一个 VPN，回环开着会顶掉 Tailscale 等；
- 首次连接开发者服务需要 Wi-Fi（纯蜂窝下 iOS 会关开发者服务）。

配好后打开本 App，点「自证一下」，显示「通了」才算回环成立。

## 云端协议

见 `App/Protocol.swift` 顶部注释。云端下发
`screenshot（含 crop 局部放大）/tap/longpress/doubletap/swipe/type/open/calibrate`，
帧与截图结果走二进制 WebSocket（无 base64），App 回 `result`（含前台
bundle id、分段计时 timingsMs 或明确的拒绝原因：`sharing_off` / `control_off` /
`forbidden_app` / `forbidden_target` / `control_not_allowed_app` /
`control_not_allowed_target` / `device_unavailable` 等）。
坐标归一化 [0,1)，左上原点。打字暂时只支持可打印 ASCII
（HID 美式键盘），中文打字是后续项。

## 安全边界

- 画面只发我们自己的 WSS 地址；默认占位地址连不上任何地方。
- 配对钥匙只存手机钥匙串，不进云端、不进仓库。
- 两个开关默认关；关蓝点真停截图真停上传，关红点真拒一切操作，
  全部停下真断开。停止不需要云端同意。
- 前台检查有约 0.25 秒盲区：靠截前查 + 截后查 + 丢帧把泄漏压到
  接近零，但不能承诺数学上的零。截图前建议开勿扰，通知横幅
  可能叠在画面上。
