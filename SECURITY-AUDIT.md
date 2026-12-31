# 底层库安全审查（2026-12-30，纯文本，未运行未构建）

对象（按钉版拉取）：
- DeviceHub `JaviSoto/device-hub-ios` @ `1fcdfb0a6799b62f05625d0cbb359bec57256b94`
  （skydive-ios 的 `dependencies.json` 钉版）
- idevice `jkcoxson/idevice` @ `a64b8867815b3da17b5c927531bdba877e8456ef`
  （DeviceHub 引导脚本钉版）

## 结论

没发现病毒/木马/窃取/可疑联网迹象，可以接桥。前提见风险点。

## 查了什么

- DeviceHub 295 个文件、idevice 452 个文件，全是源码/文档/配置；
  二进制只有 DeviceHub 的测试快照 PNG 和 App 图标，idevice 无二进制；
  无混淆（最长行是许可证文本）、无 base64 载荷（DeviceHub 的
  `.base64` 是几十字节的视频测试夹具）、无反弹/下载执行/ shell 调用。
- DeviceHub 不引用相册/通讯录/定位/健康框架；Info.plist 只声明
  本地网络 + Bonjour 配对服务；entitlements 为空。配对记录存钥匙串，
  标注仅本机、不云同步。
- 联网清单：DeviceHub 运行时硬编码域名只有文档/测试用的 example 和
  构建期 mise 工具链的 api.github.com；诊断上传模块 endpoint 由
  构建配置注入、公开构建不带、且用户明确同意才上传——我们的构建
  不要注入这两个键，最好整段不接诊断模块。idevice 唯一对外联网是
  Apple TSS 签名服务器 `gs.apple.com`（开发者镜像个性化授权，
  发设备芯片/主板标识给 Apple；DeviceHub 补丁已把 http 改 https
  并加 https-only 校验）。其余连接都是连设备本身的开发者服务。
- 引导脚本 `bootstrap_idevice.py`：只从 GitHub 拉钉版 idevice、
  验补丁 sha256、打补丁、验整棵树 sha256，不对就停（fail closed）；
  不执行下载的东西、不连其他地址。skydive-ios 的 `bootstrap.py`
  同理钉版 + 哈希校验，最后才调用这个引导脚本。
- Rust 依赖走 crates.io + Cargo.lock checksum；DeviceHub 只启用
  idevice 的 ring / remote_pairing / tunnel_tcp_stack / display_stream /
  mobile_image_mounter 功能（default-features=false），AFC 文件、
  备份、恢复等大权限服务不在启用名单里。接桥时保持这个名单，
  不要顺手开 afc / mobilebackup2 / installation。

## 风险点（接桥时处理）

1. 静态审查只能证明"没发现"，不能证明"绝对没有"。
2. 构建期供应链：cargo 拉 177 个 crate、CI 装 Rust 工具链，
   靠 Cargo.lock checksum 兜底；自己的 CI 把 Actions 钉 SHA。
3. TSS 会把设备标识发给 Apple，这是开发者镜像的正常流程，
   不是偷数据，但要知道有这一步。
4. 开发者模式 + 配对钥匙本身就是大权限：蓝/红双开关、控制
   allowlist（抖音/X/小红书/Muse/主屏幕）、禁区硬拦是我们的对冲。
   主屏幕点按理论上能点开任意 App 图标（用户明确允许点主屏幕），
   点进禁区后截图和控制都会被拒。

## v6 升级审查（2026-12-31）

改动：WSS 断线自动重连（退避 1-15s，仅任一开关开着时；手动断开/
全部停下/双关立即停重连）+ 15s WebSocket ping 探活；推帧自适应
160/320ms；JPEG 编码移出主线程（CGImage 不可变，ImageBox unchecked
Sendable）；看图帧新鲜度 2s→0.75s；滑动截止时间走步（约60步/秒，
settle 120→80ms）、打字 60→25ms/字；状态盒请求 single-flight 合并
（截后复查 allowCache=false 永不合并截前请求）、专用 keep-alive
session；主屏幕图标指纹 8x8→12x12（旧校准仍可验）、阈值 22→18；
云端旧帧 >15s 不再冒充当前画面（frame_stale，姐姐侧自动改走
受门控截图）；姐姐侧连接复用、重试退避缩短。

安全边界不变：白名单仍抖音/X/小红书/Muse/主屏幕，禁区不变，
双开关默认关、关蓝停推帧、关红拒操作、点错图标切红圈不变；
重连不打开任何开关，每条命令/每帧仍现查开关和前台；无新权限、
无新联网地址、无新依赖。版本号 0.6.0 (6)。

## v7 升级审查（2026-12-31）

改动：ping once-guard + 7s pong 超时（防 iOS 27 双回调崩溃/半开
连接查不出）；帧与截图结果改二进制 WebSocket（4 字节头长+JSON 头+
原始字节，去 base64）；推帧 ack 背压（1 帧未确认、最新帧优先丢
旧帧、指纹 ack 后才记账）；重连 jitter + NWPathMonitor 网络切换
立即重连 + 30s 稳定才重置退避；connected 只在握手真打开后为真
（假连接修复）+ 12s 握手看门狗；自适应画质（ack RTT 慢降 scale/
quality，静止一帧高清 settle）；开蓝/红圈自动连云端+手机会话；
保活中断/路由变化/媒体服务重置后自动恢复；freshFrame 取消立即
唤醒（不再等 3s）；长按/双击手势（主屏幕仍只许校准图标）；局部
放大 crop（原生分辨率区域 JPEG，同截图门控）；分段计时
timingsMs；主机锁死（云端/状态盒只许我们自己的 workers.dev
主机，旧存的异主机地址被替换）；健康页（版本/双圈/会话/点按/
画面年龄/云端/ping/推帧往返/重连/回环/保活/心跳前台与年龄）；
文案改 Clash Mi（sing-box 商店版回环不可用）、心跳自动化须含
Muse。云端：二进制帧存储+ack、/frame 默认原始 JPEG、断开清
状态/帧不冒充、status 加状态年龄/帧字节；姐姐侧截图落 /tmp
0600 并标 delete_after_read、cleanup、batch 常驻复用。状态盒
Muse 心跳名归一化（不伪造心跳，自动化触发名单仍须含 Muse）。

安全边界不变：白名单抖音/X/小红书/Muse/主屏幕，禁区不变，
双开关默认关，关蓝停推帧清帧，关红拒操作，点错图标切红圈，
重连/自动连不打开任何开关，每命令每帧现查开关+前台，截后
复查不合并。无新权限、无新联网主机（反而锁死）、无新依赖
（Network 框架为系统框架）。版本号 0.7.0 (7)。
