import SwiftUI

/// 设置：板子侧全部可调参数。改动通过 BLE 下发并写 NVS，掉电保留。
/// 只有主钥匙能改；普通钥匙进来只能看。
struct SettingsView: View {
    @ObservedObject var model: ProximityKeyModel

    private static let txLevels = [-12, -9, -6, -3, 0, 3, 6, 9]

    @State private var graceSec = 5
    @State private var departSec = 15
    @State private var preempt = true
    @State private var lockFollow = true
    @State private var gapMs = 2000
    @State private var txDBM = 0
    @State private var notify = 0
    @State private var unlockRSSI = -85
    @State private var lockRSSI = -98
    @State private var unlockSamples = 3
    @State private var lockSamples = 5
    @State private var newKeySlot = 2
    @State private var newKeyValue = ""
    @State private var confirmReset = false
    @State private var showAdvanced = false

    private var master: Bool { model.boardStatus["master"] == "1" }
    private var holdMode: String { model.boardStatus["hold"] ?? "off" }

    var body: some View {
        NavigationView {
            Form {
                statusSection
                distanceSection
                powerSection
                timingSection
                saveSection
                keySection
                holdSection
                advancedSection
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                model.ensureReady(reason: "打开设置页")
                syncFromBoard()
            }
            .onChange(of: model.boardParams) { _ in syncFromBoard() }
            .alert("恢复板子默认值？", isPresented: $confirmReset) {
                Button("取消", role: .cancel) {}
                Button("恢复", role: .destructive) { model.restoreDefaults() }
            } message: {
                Text("会把延时、联动、功率、阈值、模块开关全部恢复默认，已授权的其他钥匙也会被清空，只留主钥匙。")
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: - 连接

    private var statusSection: some View {
        Section {
            row("蓝牙", model.bluetoothState)
            row("连接", model.connected ? "已连接" : "未连接",
                tone: model.connected ? .green : .secondary)
            row("认证", model.isAuthorized ? "已认证" : "未认证",
                tone: model.isAuthorized ? .green : .orange)
            if model.connected {
                row("固件", model.boardStatus["fw"] ?? "—")
                row("权限", master ? "主钥匙 · 可管理" : "普通钥匙 · 只读",
                    tone: master ? .green : .orange)
            }
            row("最近执行", lastAction)
        } header: {
            Text("连接")
        } footer: {
            Text("「最近执行」来自板子回传，比 App 自己的已连接状态更接近真相。")
        }
    }

    private var lastAction: String {
        let parts = [
            model.boardStatus["unlock"].map { "解锁 \($0)" },
            model.boardStatus["lock"].map { "锁车 \($0)" },
            model.boardStatus["win"].map { "关窗 \($0)" },
            model.boardStatus["pwr"].map { "下电 \($0)" }
        ].compactMap { $0 }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    // MARK: - 距离

    private var distanceSection: some View {
        Section {
            HStack {
                Text("当前连接信号")
                Spacer()
                Text(liveRSSIText)
                    .monospacedDigit()
                    .foregroundColor(liveRSSIColor)
            }
            HStack {
                Text("判定")
                Spacer()
                Text(model.boardStatus["opened"] == "1" ? "已自动开锁" : "待命中")
                    .foregroundColor(model.boardStatus["opened"] == "1" ? .green : .secondary)
            }

            stepper("解锁阈值（越接近 0 要求越近）", value: $unlockRSSI,
                    range: -95 ... -40, unit: "dBm",
                    note: "连接信号达到这个值，连续够次数就解锁")
            stepper("锁车阈值（越负越晚锁）", value: $lockRSSI,
                    range: -100 ... -50, unit: "dBm",
                    note: "连接信号低于这个值，连续够次数就锁车")
            stepper("解锁采样次数", value: $unlockSamples, range: 1 ... 10, unit: "次",
                    note: "次数越多越稳，也越慢")
            stepper("锁车采样次数", value: $lockSamples, range: 1 ... 20, unit: "次",
                    note: "锁车一般给 5 次以上")

            Text("两个阈值之间是迟滞区（\(unlockRSSI) ~ \(lockRSSI) dBm），在这一段里来回走不会反复开关门。板子每秒读一次连接信号，实测判定本身约 0.7 秒。")
                .font(.caption2)
                .foregroundColor(.secondary)
        } header: {
            Text("自动解锁 / 锁车距离")
        } footer: {
            Text("实测建议：把开锁那一刻的信号记下来，解锁阈值设成它 +3~5 dBm；锁车阈值比解锁阈值再低 12~18 dBm。")
        }
    }

    private var liveRSSIText: String {
        guard let raw = model.boardStatus["rssi"], let value = Int(raw), value < 0 else { return "—" }
        return "\(value) dBm"
    }

    private var liveRSSIColor: Color {
        guard let raw = model.boardStatus["rssi"], let value = Int(raw), value < 0 else { return .secondary }
        return value >= unlockRSSI ? .green : (value <= lockRSSI ? .orange : .blue)
    }

    // MARK: - 功率

    private var powerSection: some View {
        Section {
            Picker("发射功率", selection: $txDBM) {
                ForEach(Self.txLevels, id: \.self) { level in
                    Text("\(level) dBm").tag(level)
                }
            }
        } header: {
            Text("发射功率")
        } footer: {
            Text("功率决定板子能被多远处连上，也决定断链距离。调太低会人退开两三米就断，接着触发延时锁车。当前选 +9 dBm，是为了让人还在十几米外链路就先建好。")
        }
    }

    // MARK: - 时序

    private var timingSection: some View {
        Section {
            stepper("离开后延时锁车", value: $departSec, range: 3 ... 120, unit: "秒",
                    note: "断开后等这么久才动手，期间连回来会取消")
            Toggle("锁车后联动关窗 + 下电", isOn: $lockFollow)
            stepper("联动间隔", value: $gapMs, range: 500 ... 10000, step: 500, unit: "毫秒",
                    note: "锁车 → 关窗 → 下电 每步之间等多久")
            Picker("锁车提示", selection: $notify) {
                Text("静默").tag(0)
                Text("闪双闪").tag(1)
                Text("双闪 + 鸣笛").tag(2)
            }
        } header: {
            Text("锁车时序")
        } footer: {
            Text("改完点「保存到板子」才写进去。只有主钥匙能改。")
        }
    }

    private var saveSection: some View {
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
    }

    // MARK: - 钥匙

    private var keySection: some View {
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
            Text("只有主钥匙能增删。被授权的手机只能解锁，不能改参数。上限 4 把。")
        }
    }

    // MARK: - 临时禁用

    private var holdSection: some View {
        Section {
            row("当前状态", holdText, tone: holdMode == "off" ? .secondary : .orange)
            Button("只禁锁车（60 分钟）") { model.setHold(mode: "lock", minutes: 60) }
                .disabled(!model.connected || !model.isAuthorized)
            Button("完全禁用（60 分钟）") { model.setHold(mode: "all", minutes: 60) }
                .disabled(!model.connected || !model.isAuthorized)
            Button("立即取消禁用") { model.setHold(mode: "0", minutes: 0) }
                .disabled(!model.connected || !model.isAuthorized)
        } header: {
            Text("临时禁用")
        } footer: {
            Text("洗车、在车里休息用「只禁锁车」。修车用「完全禁用」。计时在板子上走，掉电重启即解除。")
        }
    }

    private var holdText: String {
        switch holdMode {
        case "lock": return "只禁锁车（剩 \(model.boardStatus["holdLeft"] ?? "?") 秒）"
        case "all": return "完全禁用（剩 \(model.boardStatus["holdLeft"] ?? "?") 秒）"
        default: return "未禁用"
        }
    }

    // MARK: - 高级

    private var advancedSection: some View {
        Section {
            Button(showAdvanced ? "收起高级选项" : "展开高级选项") {
                showAdvanced.toggle()
            }

            if showAdvanced {
                stepper("认证宽限", value: $graceSec, range: 1 ... 15, unit: "秒",
                        note: "连上后多久没写对密钥就踢掉")
                Toggle("未认证连接可被抢占", isOn: $preempt)

                VStack(alignment: .leading, spacing: 4) {
                    TextField("预共享密钥", text: $model.secret)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    Text("主钥匙默认 QCBY-PROX-2E4BC6，一般不需要改。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                if !model.boardStatusLine.isEmpty {
                    Text(model.boardStatusLine)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("高级")
        } footer: {
            Text("这些改一次就不用再动的参数放在这里，避免平时看花眼。")
        }
    }

    // MARK: - 同步与保存

    private func syncFromBoard() {
        let params = model.boardParams
        guard !params.isEmpty else { return }
        if let value = Int(params["grace"] ?? "") { graceSec = value / 1000 }
        if let value = Int(params["depart"] ?? "") { departSec = value / 1000 }
        if let value = Int(params["fgap"] ?? "") { gapMs = value }
        if let value = Int(params["tx"] ?? "") { txDBM = value }
        if let value = Int(params["notify"] ?? "") { notify = value }
        if let value = Int(params["urssi"] ?? "") { unlockRSSI = value }
        if let value = Int(params["lrssi"] ?? "") { lockRSSI = value }
        if let value = Int(params["usamp"] ?? "") { unlockSamples = value }
        if let value = Int(params["lsamp"] ?? "") { lockSamples = value }
        preempt = params["preempt"] != "0"
        lockFollow = params["lfollow"] != "0"
    }

    private func save() {
        // 阈值顺序纠正：解锁阈值必须比锁车阈值更接近 0，否则迟滞区消失会抖动
        var u = unlockRSSI
        var l = lockRSSI
        if u <= l { u = min(-40, l + 6) }
        if l >= u { l = max(-100, u - 6) }

        let command = "grace=\(graceSec * 1000);depart=\(departSec * 1000);"
            + "preempt=\(preempt ? 1 : 0);lfollow=\(lockFollow ? 1 : 0);"
            + "fgap=\(gapMs);tx=\(txDBM);notify=\(notify);"
            + "urssi=\(u);lrssi=\(l);usamp=\(unlockSamples);lsamp=\(lockSamples);save=1"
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
