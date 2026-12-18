import SwiftUI

struct ContentView: View {
    @ObservedObject var model: ProximityKeyModel
    @StateObject private var calibrator = DistanceCalibrator()
    @State private var exportURL: URL?
    @State private var showCalibration = false

    private var thresholdBinding: Binding<Double> {
        Binding(
            get: { Double(model.threshold) },
            set: { model.threshold = Int($0.rounded()) }
        )
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Toggle("启用接近判定", isOn: $model.enabled)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("连接阈值")
                            Spacer()
                            Text("\(model.threshold) dBm")
                                .monospacedDigit()
                                .foregroundColor(.secondary)
                        }
                        Slider(value: thresholdBinding, in: -95 ... -50, step: 1)
                        HStack {
                            Text("−95 更近才触发").font(.caption2).foregroundColor(.secondary)
                            Spacer()
                            Text("−50 更远就触发").font(.caption2).foregroundColor(.secondary)
                        }
                        if let meters = calibrator.meters(forThreshold: model.threshold) {
                            Text(String(format: "≈ %.1f 米解锁（±0.8 米，基于你的三点校准）", meters))
                                .font(.caption)
                                .foregroundColor(.green)
                        }
                    }

                    Button {
                        showCalibration.toggle()
                    } label: {
                        HStack {
                            Text("距离校准")
                            Spacer()
                            Text(calibrator.isUsable ? "已完成" : "未校准")
                                .foregroundColor(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    if showCalibration {
                        Text("校准面板在下方展开")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("识别")
                } footer: {
                    Text("广播能传几十米，所以必须靠门限判断真实远近。实测调法：人站到车门外，看下面「最近信号」，把阈值设在那个读数再放宽 5~8 dB。")
                }

                if showCalibration {
                    CalibrationView(calibrator: calibrator,
                                    threshold: model.threshold,
                                    currentRSSI: model.lastRSSI,
                                    isConnected: model.connected)
                }

                Section("状态") {
                    statusRow("蓝牙", model.bluetoothState)
                    statusRow("连接", model.connected ? "已连接" : "未连接",
                              tone: model.connected ? .green : .secondary)
                    statusRow("认证", model.isAuthorized ? "已认证" : "未认证",
                              tone: model.isAuthorized ? .green : .orange)
                    statusRow("最近信号", model.lastRSSI.map { "\($0) dBm" } ?? "—")
                    statusRow("最近收到", model.lastSeenText)
                    statusRow("事件", model.lastEvent)
                }

                Section {
                    NavigationLink {
                        BoardConfigView(model: model)
                    } label: {
                        HStack {
                            Text("板子设置")
                            Spacer()
                            Text(model.boardStatus["fw"] ?? "参数·状态·钥匙")
                                .foregroundColor(.secondary)
                        }
                    }
                    Button("立即重新扫描") { model.forceRescan() }
                } footer: {
                    Text("板子设置里可以在线改延时、功率、提示音，做临时禁用，还能给你的家人授权第二把钥匙——都不用再刷固件。")
                }

                Section {
                    TextField("预共享密钥（可选）", text: $model.secret)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                } header: {
                    Text("认证")
                } footer: {
                    Text("连接建立后把这段密钥写到板子，板子校验通过才执行动作。主钥匙默认 QCBY-PROX-2E4BC6。")
                }

                Section {
                    Text("这个 App 必须常驻后台才能工作。请勿从多任务界面上滑划掉它——一旦被强杀，系统会丢弃全部蓝牙会话，靠近车时不会解锁，也不会有任何提示。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section {
                    if model.logs.isEmpty {
                        Text("暂无记录").foregroundColor(.secondary)
                    } else {
                        ForEach(Array(model.logs.suffix(60).reversed())) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text(entry.at, style: .time)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .frame(width: 62, alignment: .leading)
                                Text(entry.text)
                                    .font(.caption)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    Button("生成日志文件") { exportURL = model.exportLog() }
                    if let url = exportURL {
                        ShareLink(item: url) { Text("分享日志（含板子事件与信号采样）") }
                    }
                } header: {
                    Text("日志")
                } footer: {
                    Text("日志文件包含 App 记录、板子事件流和连接期间的 RSSI 采样，排查「为什么没解锁」「到底多远断的」直接把它发出来。")
                }
            }
            .navigationTitle("车辆接近钥匙")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
    }

    private func statusRow(_ key: String, _ value: String, tone: Color = .secondary) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(key)
            Spacer()
            Text(value)
                .foregroundColor(tone)
                .multilineTextAlignment(.trailing)
        }
    }
}
