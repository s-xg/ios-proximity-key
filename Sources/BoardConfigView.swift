import SwiftUI

/// 板子侧参数、状态、钥匙授权与临时禁用。
/// 所有改动通过 BLE 特征下发，板子写进 NVS，掉电保留（临时禁用除外）。
struct BoardConfigView: View {
    @ObservedObject var model: ProximityKeyModel

    private static let txLevels = [-12, -9, -6, -3, 0, 3, 6, 9]

    @State private var graceSec = 5
    @State private var departSec = 15
    @State private var preempt = true
    @State private var lockFollow = true
    @State private var gapMs = 2000
    @State private var txDBM = 0
    @State private var notify = 0
    @State private var newKeySlot = 2
    @State private var newKeyValue = ""
    @State private var confirmReset = false

    private var master: Bool { model.boardStatus["master"] == "1" }
    private var holdMode: String { model.boardStatus["hold"] ?? "off" }

    var body: some View {
        Form {
            Section {
                if model.connected {
                    row("固件", model.boardStatus["fw"] ?? "—")
                    row("权限", master ? "主钥匙（可管理）" : "普通钥匙（只读）",
                        tone: master ? .green : .orange)
                    row("认证", model.boardStatus["auth"] == "1" ? "已认证" : "未认证",
                        tone: model.boardStatus["auth"] == "1" ? .green : .orange)
                } else {
                    Text("未连接板子，连上后这里显示实时状态与参数")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                if !model.boardStatusLine.isEmpty {
                    Text(model.boardStatusLine)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            } header: {
                Text("板子状态")
            } footer: {
                Text("解锁 / 锁车 / 关窗 / 下电的结果来自板子回传，比 App 自己的「已连接」更接近真相。")
            }

            Section {
                row("解锁", model.boardStatus["unlock"] ?? "—")
                row("锁车", model.boardStatus["lock"] ?? "—")
                row("关窗", model.boardStatus["win"] ?? "—")
                row("下电", model.boardStatus["pwr"] ?? "—")
            } header: {
                Text("最近一次执行结果")
            }

            Section {
                stepper("认证宽限", value: $graceSec, range: 1 ... 15, unit: "秒",
                        note: "连上后多久没写对密钥就踢掉")
                stepper("离开后延时锁车", value: $departSec, range: 3 ... 120, unit: "秒",
                        note: "断开后等这么久才动作，期间连回来会取消")
                stepper("联动间隔", value: $gapMs, range: 500 ... 10000, step: 500, unit: "毫秒",
                        note: "锁车 → 关窗 → 下电 每步之间等多久")
                Toggle("未认证连接可被抢占", isOn: $preempt)
                Toggle("锁车后联动关窗+下电", isOn: $lockFollow)
                Picker("锁车提示", selection: $notify) {
                    Text("静默").tag(0)
                    Text("闪双闪").tag(1)
                    Text("双闪+鸣笛").tag(2)
                }
            } header: {
                Text("板子参数")
            } footer: {
                Text("改完点下面的「保存到板子」。只有主钥匙能改这些值。")
            }

            Section {
                Picker("发射功率", selection: $txDBM) {
                    ForEach(Self.txLevels, id: \.self) { level in
                        Text("\(level) dBm").tag(level)
                    }
                }
                HStack {
                    Text("相对 0 dBm 的距离")
                    Spacer()
                    Text(String(format: "×%.2f", distanceFactor(txDBM: txDBM)))
                        .monospacedDigit()
                        .foregroundColor(.blue)
                }
                Text("降 6 dB 约等于识别距离减半，这是理想值；车内有遮挡时实际约 ×0.44~0.57。注意功率同时决定「断链距离」——调太低会人退开两三米就断，接着触发延时锁车。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } header: {
                Text("发射功率")
            }

            Section {
                if model.connected {
                    Button("保存到板子") { save() }
                        .disabled(!master)
                    Button("恢复板子默认值", role: .destructive) { confirmReset = true }
                        .disabled(!master)
                } else {
                    Text("连接板子后才能修改").font(.footnote).foregroundColor(.secondary)
                }
            }

            Section {
                row("当前模式", holdText, tone: holdMode == "off" ? .secondary : .orange)
                Button("只禁锁车（60 分钟）") { model.setHold(mode: "lock", minutes: 60) }
                    .disabled(!model.connected || !model.isAuthorized)
                Button("完全禁用（60 分钟）") { model.setHold(mode: "all", minutes: 60) }
                    .disabled(!model.connected || !model.isAuthorized)
                Button("立即取消禁用") { model.setHold(mode: "0", minutes: 0) }
                    .disabled(!model.connected || !model.isAuthorized)
            } header: {
                Text("临时禁用")
            } footer: {
                Text("「只禁锁车」适合洗车、在车里休息：解锁照常，只是不锁车不关窗不下电。「完全禁用」连解锁也不做，适合修车。计时在板子上，掉电重启即解除。")
            }

            Section {
                ForEach(0 ..< 4, id: \.self) { slot in
                    HStack {
                        Text("钥匙 \(slot + 1)")
                        if slot == 0 { Text("主").font(.caption2).foregroundColor(.blue) }
                        Spacer()
                        Text(model.keySlotOccupied(slot) ? "已授权" : "空")
                            .foregroundColor(model.keySlotOccupied(slot) ? .green : .secondary)
                        if slot > 0 && master && model.keySlotOccupied(slot) {
                            Button("删除", role: .destructive) {
                                model.removeKey(slot: slot + 1)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                if master && model.connected {
                    Picker("写入到", selection: $newKeySlot) {
                        Text("钥匙 2").tag(2)
                        Text("钥匙 3").tag(3)
                        Text("钥匙 4").tag(4)
                    }
                    TextField("新钥匙密钥（4~16 字符）", text: $newKeyValue)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    Button("添加授权") {
                        model.addKey(slot: newKeySlot, value: newKeyValue)
                        newKeyValue = ""
                    }
                    .disabled(newKeyValue.count < 4)
                }
            } header: {
                Text("钥匙授权")
            } footer: {
                Text("只有主钥匙能增删授权，被授权的手机只能解锁、不能管理，也看不到别人的密钥。授权上限 4 把。删除后对方手机下次连接会被拒绝。")
            }

            if !model.boardEvents.isEmpty {
                Section("板子最近事件") {
                    ForEach(Array(model.boardEvents.suffix(40).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .navigationTitle("板子设置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            model.ensureReady(reason: "打开板子设置")
            syncFromBoard()
        }
        .onChange(of: model.boardParams) { _ in syncFromBoard() }
        .alert("恢复板子默认值？", isPresented: $confirmReset) {
            Button("取消", role: .cancel) {}
            Button("恢复", role: .destructive) { model.restoreDefaults() }
        } message: {
            Text("会把延时、联动、功率、提示全部恢复默认，已授权的其他钥匙也会被清空，只留主钥匙。")
        }
    }

    private var holdText: String {
        switch holdMode {
        case "lock": return "只禁锁车（剩 \(model.boardStatus["holdLeft"] ?? "?") 秒）"
        case "all": return "完全禁用（剩 \(model.boardStatus["holdLeft"] ?? "?") 秒）"
        default: return "未禁用"
        }
    }

    private func syncFromBoard() {
        let params = model.boardParams
        guard !params.isEmpty else { return }
        if let value = Int(params["grace"] ?? "") { graceSec = value / 1000 }
        if let value = Int(params["depart"] ?? "") { departSec = value / 1000 }
        if let value = Int(params["fgap"] ?? "") { gapMs = value }
        if let value = Int(params["tx"] ?? "") { txDBM = value }
        if let value = Int(params["notify"] ?? "") { notify = value }
        preempt = params["preempt"] != "0"
        lockFollow = params["lfollow"] != "0"
    }

    private func save() {
        let command = "grace=\(graceSec * 1000);depart=\(departSec * 1000);"
            + "preempt=\(preempt ? 1 : 0);lfollow=\(lockFollow ? 1 : 0);"
            + "fgap=\(gapMs);tx=\(txDBM);notify=\(notify);save=1"
        model.writeConfig(command)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            model.refreshBoard()
        }
    }

    private func row(_ key: String, _ value: String, tone: Color = .secondary) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(key)
            Spacer()
            Text(value)
                .foregroundColor(tone)
                .multilineTextAlignment(.trailing)
        }
    }

    private func stepper(_ title: String, value: Binding<Int>, range: ClosedRange<Int>,
                         step: Int = 1, unit: String, note: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Stepper(value: value, in: range, step: step) {
                HStack {
                    Text(title)
                    Spacer()
                    Text("\(value.wrappedValue) \(unit)")
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                }
            }
            Text(note).font(.caption2).foregroundColor(.secondary)
        }
    }
}
