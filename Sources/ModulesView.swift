import SwiftUI

/// 模块管理：板子上能运行时开关的功能。
/// 车机控制与 WiFi 热点固定开启——前者是设备存在的意义，后者是唯一的 OTA 通道，
/// 关掉就再也连不上，所以不给开关，只展示状态。
struct ModulesView: View {
    @ObservedObject var model: ProximityKeyModel

    private var mask: Int { Int(model.boardParams["mod"] ?? "") ?? 3 }
    private var canEdit: Bool { model.connected && model.isAuthorized }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(model.connected ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(model.connected
                             ? (model.isAuthorized ? "已连接 · 可修改" : "已连接 · 未认证")
                             : "未连接板子")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("运行中 \(runningCount)/2")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("状态")
                }

                Section {
                    toggleRow(
                        title: "接近钥匙",
                        detail: "靠近自动解锁、走远自动锁车",
                        on: (mask & 1) != 0,
                        bit: 1,
                        restart: false
                    )

                    toggleRow(
                        title: "人体雷达 LD2410B",
                        detail: "车内有人时不自动锁车 · 改了要重启板子",
                        on: (mask & 2) != 0,
                        bit: 2,
                        restart: true
                    )
                } header: {
                    Text("可开关")
                } footer: {
                    Text("至少保留一个模块开启。雷达关掉后，锁车判定只看距离——车里有人时人下车走远也会锁车。")
                }

                Section {
                    fixedRow("车机控制 BYD BLE3", detail: "解锁 / 锁车 / 关窗 / 下电的出口")
                    fixedRow("WiFi 管理热点", detail: "管理页与 OTA 的唯一入口")
                } header: {
                    Text("固定开启")
                } footer: {
                    Text("这两项不提供开关是刻意的：关掉任何一个，你就只能拆下来接数据线才能救回来。")
                }

                if !canEdit {
                    Section {
                        Text("连接板子并认证后才能修改模块开关。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("模块")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                model.ensureReady(reason: "打开模块页")
                model.refreshBoard()
            }
        }
        .navigationViewStyle(.stack)
    }

    private var runningCount: Int {
        var count = 0
        if (mask & 1) != 0 { count += 1 }
        if (mask & 2) != 0 { count += 1 }
        return count
    }

    private func toggleRow(title: String, detail: String, on: Bool, bit: Int, restart: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: binding(bit: bit)) {
                Text(title)
            }
            .disabled(!canEdit)

            Text(detail)
                .font(.caption2)
                .foregroundColor(.secondary)

            if restart && on {
                Text("当前已启用。切到关闭后需要断电重启才真正停掉 UART 读取。")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
        }
        .padding(.vertical, 2)
    }

    private func fixedRow(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                Text("固定开启")
                    .font(.caption2)
                    .foregroundColor(.green)
            }
            Text(detail)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func binding(bit: Int) -> Binding<Bool> {
        Binding(
            get: { (mask & bit) != 0 },
            set: { wanted in
                var next = mask
                if wanted {
                    next |= bit
                } else {
                    next &= ~bit
                    if next == 0 {
                        // 固件也会把 0 纠正回全开，这里直接拒绝，避免"关了又弹回来"
                        model.log("至少保留一个模块开启，已忽略该操作")
                        return
                    }
                }
                model.writeConfig("mod=\(next);save=1")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    model.refreshBoard()
                }
            }
        )
    }
}
