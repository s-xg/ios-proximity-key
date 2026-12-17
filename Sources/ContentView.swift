import SwiftUI

struct ContentView: View {
    @ObservedObject var model: ProximityKeyModel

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
                    }
                } header: {
                    Text("识别")
                } footer: {
                    Text("广播能传几十米，所以必须靠门限判断真实远近。实测调法：人站到车门外，看下面「最近信号」，把阈值设在那个读数再放宽 5~8 dB。")
                }

                Section("状态") {
                    statusRow("蓝牙", model.bluetoothState)
                    statusRow("连接", model.connected ? "已连接" : "未连接",
                              tone: model.connected ? .green : .secondary)
                    statusRow("最近信号", model.lastRSSI.map { "\($0) dBm" } ?? "—")
                    statusRow("最近收到", model.lastSeenText)
                    statusRow("事件", model.lastEvent)
                }

                Section {
                    Button("立即重新扫描") { model.forceRescan() }
                } footer: {
                    Text("扫描会话有时会假死：信号和日志都停在旧值、一直显示未连接。以前要关掉再打开上面的开关，现在点这里即可。回到前台时 App 也会自动重扫。")
                }

                Section {
                    TextField("预共享密钥（可选）", text: $model.secret)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                } header: {
                    Text("认证")
                } footer: {
                    Text("连接建立后把这段密钥写到板子，板子校验通过才执行动作。留空则仅凭「连接建立」触发，正式使用建议填上。")
                }

                Section {
                    Text("这个 App 必须常驻后台才能工作。请勿从多任务界面上滑划掉它——一旦被强杀，系统会丢弃全部蓝牙会话，靠近车时不会解锁，也不会有任何提示。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section("日志") {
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
