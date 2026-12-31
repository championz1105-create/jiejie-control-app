import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                Text("姐姐的手")
                    .font(.largeTitle.bold())
                    .padding(.top, 24)

                HStack(spacing: 36) {
                    gateButton(
                        title: "屏幕共享",
                        on: model.gates.sharingOn,
                        color: .blue,
                        onText: "开着 · 能截图",
                        offText: "关着 · 不截图不上传"
                    ) { model.setSharing(!model.gates.sharingOn) }

                    gateButton(
                        title: "控制屏幕",
                        on: model.gates.controlOn,
                        color: .red,
                        onText: "开着 · 能点按",
                        offText: "关着 · 拒绝一切操作"
                    ) { model.setControl(!model.gates.controlOn) }
                }

                Button(role: .destructive) {
                    model.stopAll()
                } label: {
                    Text("全部停下")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Text("手机连接（配对）")
                        .font(.headline)
                    Text(model.bridge.statusLine)
                        .foregroundStyle(.secondary)
                    if let code = model.bridge.pairingCode {
                        Text("配对码 \(code)")
                            .font(.title2.bold())
                    }
                    HStack {
                        Button("连接手机") { model.bridge.connect() }
                        Button("配对") { model.bridge.pair() }
                        Button("断开") { model.bridge.disconnect() }
                    }
                    ForEach(model.bridge.deviceChoices, id: \.id) { device in
                        Button("连 \(device.name)") { model.bridge.connect(deviceID: device.id) }
                    }
                    Text("先开 Clash Mi 回环（10.7.0.1），开发者模式要开。配对钥匙只存手机钥匙串。sing-box 商店版回环不可用，别装。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("前台识别（状态盒）")
                        .font(.headline)
                    TextField("https://…workers.dev", text: $model.stateBoxURLText)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    HStack {
                        SecureField(model.hasStateBoxKey ? "钥匙已存（重填覆盖）" : "状态盒钥匙",
                                    text: $model.stateBoxKeyText)
                            .textFieldStyle(.roundedBorder)
                        Button("存钥匙") { model.saveStateBoxKey() }
                    }
                    Text("认前台靠心跳状态盒，没填或信号旧就拒绝截图和点按，不猜。心跳自动化要把抖音、X、小红书、Muse 都加进去，不然进 Muse 信号会过期被拒。地址锁死我们自己的状态盒。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }


                VStack(alignment: .leading, spacing: 10) {
                    Text("回环（10.7.0.1）")
                        .font(.headline)
                    HStack {
                        Text(loopbackText)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(model.checkingLoopback ? "查着…" : "自证一下") {
                            model.checkLoopback()
                        }
                        .disabled(model.checkingLoopback)
                    }
                    Text("先开 Clash Mi 并连上 Loopback 配置，再点自证。通了才连得上手机自己的开发者服务。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("我们云端（WSS）")
                        .font(.headline)
                    TextField("wss://…", text: $model.cloudURLText)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    HStack {
                        SecureField(model.hasWssToken ? "token 已存（重填覆盖）" : "云端 token",
                                    text: $model.wssTokenText)
                            .textFieldStyle(.roundedBorder)
                        Button("存 token") { model.saveWssToken() }
                    }
                    Text("token 只存手机钥匙串，连接时带上。地址锁死我们自己的云端，改别的连不上。开蓝圈或红圈会自动连云端和手机。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    HStack {
                        Text(model.wss.statusLine)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if model.wss.connected {
                            Button("断开") { model.wss.disconnect() }
                        } else {
                            Button("连接") { model.connect() }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("健康")
                        .font(.headline)
                    healthRow("版本", Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")
                    healthRow("蓝圈/红圈", "\(model.gates.sharingOn ? "蓝开" : "蓝关") · \(model.gates.controlOn ? "红开" : "红关")")
                    healthRow("手机会话", model.bridge.ready ? "就绪" : model.bridge.statusLine)
                    healthRow("点按就绪", model.bridge.diagnostics.inputReady ? "是" : "否")
                    healthRow("画面年龄", model.bridge.diagnostics.frameAgeSeconds.map { String(format: "%.1f 秒", $0) } ?? "无画面")
                    healthRow("云端", model.wss.connected ? "已连接" : model.wss.statusLine)
                    healthRow("云端 ping", model.wss.lastPingRttMs.map { "\($0) ms" } ?? "还没测")
                    healthRow("推帧往返", model.wss.frameAckRttMs.map { "\($0) ms" } ?? "还没推")
                    healthRow("已推帧/丢旧帧", "\(model.wss.framesPushed) / \(model.wss.framesDroppedStale)")
                    healthRow("重连次数", "\(model.wss.reconnects)")
                    healthRow("回环", loopbackText)
                    healthRow("保活", model.keepAlive.running ? "开着" : "关着")
                    healthRow("心跳前台", model.healthForeground ?? model.healthError ?? "还没查")
                    healthRow("心跳年龄", model.healthVerifyAge.map { String(format: "%.0f 秒", $0) } ?? "—")
                    Button("刷新健康") { model.refreshHealth() }
                }

                Text("权限写死：只能看和控制抖音、X、小红书、Muse 和主屏幕；其他 App 连看都不行，也不能点按滑动打字。禁区硬拦：相册、微信、邮件、钱包、密码类 App 连看都不行。配对钥匙只存钥匙串。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Spacer(minLength: 24)
            }
            .padding(.horizontal, 24)
        }
        .onAppear { model.refreshHealth() }
    }

    private func healthRow(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name).foregroundStyle(.secondary)
            Spacer()
            Text(value)
        }
        .font(.footnote)
    }

    private var loopbackText: String {
        switch model.loopbackOK {
        case .some(true): return "通了"
        case .some(false): return "没通"
        case .none: return "还没查"
        }
    }

    private func gateButton(title: String, on: Bool, color: Color,
                            onText: String, offText: String,
                            action: @escaping () -> Void) -> some View {
        VStack(spacing: 10) {
            Button(action: action) {
                Circle()
                    .fill(on ? color : Color.clear)
                    .overlay(Circle().stroke(color, lineWidth: 4))
                    .frame(width: 110, height: 110)
                    .overlay(
                        Text(on ? "开" : "关")
                            .font(.title.bold())
                            .foregroundStyle(on ? .white : color)
                    )
            }
            .accessibilityLabel("\(title)开关，现在\(on ? "开" : "关")")
            Text(title).font(.headline)
            Text(on ? onText : offText)
                .font(.footnote)
                .foregroundStyle(on ? color : .secondary)
                .multilineTextAlignment(.center)
        }
    }
}
