# 自审（2026-12-30，接桥后）

## 病毒/可疑联网
- 仓库内无二进制、无混淆、无下载执行；上游 demo/OpenAI/WebRTC/
  麦克风/隧道扩展/活动扩展已整层删除（Vendor 只剩 CellUse +
  Runtime + 构建脚本 + 补丁）。
- App 运行时联网只有三处：我们自己的 WSS 云端（占位可配）、
  状态盒 https（URL/钥匙 App 内填，钥匙存钥匙串）、开发者服务
  本机回环 10.7.0.1。底层 idevice 另连 Apple TSS
  (gs.apple.com) 做开发者镜像授权，发设备芯片/主板标识，正常流程。
- 诊断上传不接：默认记录器内存 128 条、uploader 抛
  invalidConfiguration、persistence no-op；构建不注入诊断 endpoint。
- 构建期：DeviceHub/idevice 钉版 + 补丁哈希校验 fail-closed；
  Actions 钉 full SHA；Rust 工具链钉 1.95.0；cargo 靠 Cargo.lock
  checksum。Swift 依赖 exact 版本（无 Package.resolved，残余风险）。

## 权限越界
- 控制只抖音/X/小红书/Muse/主屏幕（allowlist 写死）；open 目标同名单，
  Rust 快速启动固定 1/2/3/4 四个目标，不接受云端 bundle id。
- 禁区（相册/微信/邮件/钱包/密码/设置/短信/电话）连看都不行；
  前台未知/状态盒信号 >12s 一律拒（fail closed）。
- 蓝红双开关独立默认关；关蓝点清缓存帧+取消在飞截图+通知云端，
  开蓝点也清旧帧（共享关时截的帧永不上传）；两关全关断 WSS、
  断手机会话、停保活。
- 无 entitlement 文件；Info.plist 无麦克风/相册/定位声明，
  只有本地网络+Bonjour 配对+后台音频保活。
- idevice 功能名单维持上游：ring/remote_pairing/tunnel_tcp_stack/
  display_stream/mobile_image_mounter，未开 afc/backup/installation。
  快速启动用 core_device appservice（display_stream 已含
  core_device），只 launch 固定四 App，不 uninstall/发信号。

## Bug 检查（逐项）
- 截图帧新鲜度 ≤2s，超时 3s 报错不挂死；帧等待者断开/关共享时
  全部唤醒报错。
- 点按/滑动/打字前查会话+HID 就绪+帧尺寸一致；打字 32 字分片，
  部分失败不重放（PhoneInputDelivery 释放全部输入）。
- 坐标归一化 [0,1) 校验在 CommandExecutor；滑动时长钳 0.2-1s。
- 状态盒日期解析兼容 ISO8601/秒/毫秒；未来时间 >60s 拒。
- 已知残余：前台信号 12s 窗口内切进禁区，截图仍可能截到
  （心跳 5s，窗口已压到最小；截前+截后双查）。主屏幕点按理论上
  能点开任意图标，点进禁区后截图/控制被拒。后台静音保活可能被
  系统杀。Swift 未在本机编译（Linux 无 Xcode），以 CI 为准。
