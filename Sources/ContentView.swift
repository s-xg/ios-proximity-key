import SwiftUI

// MARK: - 主题

enum Theme {
    static let bg = Color(red: 0.035, green: 0.05, blue: 0.09)
    static let cardTop = Color(red: 0.09, green: 0.13, blue: 0.22)
    static let cardBottom = Color(red: 0.04, green: 0.07, blue: 0.13)
    static let cyan = Color(red: 0.20, green: 0.86, blue: 0.86)
    static let orange = Color(red: 1.00, green: 0.58, blue: 0.22)
}

// MARK: - 根容器：四个 Tab

struct ContentView: View {
    @ObservedObject var model: ProximityKeyModel

    var body: some View {
        TabView {
            StatusView(model: model)
                .tabItem { Label("状态", systemImage: "key.fill") }

            ModulesView(model: model)
                .tabItem { Label("模块", systemImage: "square.stack.3d.up.fill") }

            RecordsView(model: model)
                .tabItem { Label("记录", systemImage: "waveform.path.ecg") }

            SettingsView(model: model)
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
        }
        .onAppear { model.appDidBecomeActive() }
    }
}

// MARK: - 状态页

struct StatusView: View {
    @ObservedObject var model: ProximityKeyModel

    private var unlock: Int { Int(model.boardParams["urssi"] ?? "") ?? -85 }
    private var lock: Int { Int(model.boardParams["lrssi"] ?? "") ?? -98 }
    private var rssi: Int? {
        guard let raw = model.boardStatus["rssi"], let value = Int(raw), value < 0 else { return nil }
        return value
    }
    private var isConnected: Bool { model.connected }
    private var armed: Bool { model.boardStatus["gate"] == "1" }
    private var opened: Bool { model.boardStatus["opened"] == "1" }

    private var title: String {
        if !isConnected { return "未连接" }
        if opened { return "已解锁" }
        if armed { return "待命中" }
        return "已连接"
    }

    private var subtitle: String {
        if !isConnected { return "等待板子进入范围" }
        if opened { return "车门已开 · 上车即可" }
        if armed { return "等你靠近 · 车已上锁" }
        return "正在认证"
    }

    private var accent: Color {
        if !isConnected { return Color.white.opacity(0.45) }
        if opened { return Theme.cyan }
        return Color.green
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 16) {
                    header
                    statusCard
                    distanceBlock
                    masterSwitch
                    moduleSummary
                    Text("本 App 必须常驻后台。请勿从多任务界面上滑划掉，强杀后系统不会再恢复蓝牙。")
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.3))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .padding(.top, 4)
                        .padding(.bottom, 24)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
        }
    }

    private var header: some View {
        HStack {
            Text("车辆接近钥匙")
                .font(.headline)
                .foregroundColor(.white)
            Spacer()
            HStack(spacing: 5) {
                Circle()
                    .fill(isConnected ? Color.green : Color.white.opacity(0.3))
                    .frame(width: 7, height: 7)
                Text(isConnected ? "已连接" : "未连接")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.55))
            }
        }
        .padding(.top, 4)
    }

    private var statusCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "car.fill")
                .font(.system(size: 62, weight: .ultraLight))
                .foregroundColor(.white.opacity(0.92))
                .padding(.top, 22)

            Text(title)
                .font(.system(size: 30, weight: .semibold))
                .foregroundColor(.white)

            Text(subtitle)
                .font(.footnote)
                .foregroundColor(.white.opacity(0.45))
                .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(colors: [Theme.cardTop, Theme.cardBottom],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Color.white.opacity(0.07), lineWidth: 1)
        )
    }

    private var distanceBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("距离")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.5))
                Spacer()
                Text(rssi.map { "\($0) dBm" } ?? "—")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundColor(accent)
            }

            DistanceBar(rssi: rssi, unlock: unlock, lock: lock)

            HStack {
                label("解锁", String(unlock), Theme.cyan)
                Spacer()
                label("锁车", String(lock), Theme.orange)
            }
        }
        .padding(16)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func label(_ name: String, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(name) \(value)")
                .font(.caption2)
                .monospacedDigit()
                .foregroundColor(.white.opacity(0.55))
        }
    }

    private var masterSwitch: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("自动解锁 / 锁车")
                    .foregroundColor(.white)
                Text(model.enabled ? "已启用 · 后台常驻" : "已停用")
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.4))
            }
            Spacer()
            Toggle("", isOn: $model.enabled)
                .labelsHidden()
                .tint(Theme.cyan)
        }
        .padding(16)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var moduleSummary: some View {
        let mask = Int(model.boardParams["mod"] ?? "") ?? 3
        let prox = (mask & 1) != 0
        let radar = (mask & 2) != 0
        return HStack(spacing: 8) {
            chip("接近钥匙", on: prox)
            chip("人体雷达", on: radar)
            Spacer()
        }
    }

    private func chip(_ name: String, on: Bool) -> some View {
        Text(name)
            .font(.caption2)
            .foregroundColor(on ? Theme.cyan : Color.white.opacity(0.28))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.white.opacity(on ? 0.09 : 0.04))
            .clipShape(Capsule())
    }
}

// MARK: - 距离刻度条

struct DistanceBar: View {
    let rssi: Int?
    let unlock: Int
    let lock: Int

    private func pos(_ value: Int) -> CGFloat {
        let clamped = min(max(value, -100), -40)
        return CGFloat(clamped + 100) / 60.0
    }

    var body: some View {
        VStack(spacing: 7) {
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.10))
                        .frame(height: 4)

                    Rectangle()
                        .fill(Theme.cyan.opacity(0.25))
                        .frame(width: max(0, w - pos(unlock) * w), height: 4)
                        .offset(x: pos(unlock) * w)

                    Rectangle()
                        .fill(Theme.orange)
                        .frame(width: 2, height: 13)
                        .offset(x: pos(lock) * w - 1)

                    Rectangle()
                        .fill(Theme.cyan)
                        .frame(width: 2, height: 15)
                        .offset(x: pos(unlock) * w - 1)

                    if let value = rssi {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 9, height: 9)
                            .shadow(color: Theme.cyan.opacity(0.9), radius: 6)
                            .offset(x: pos(value) * w - 4.5)
                    }
                }
                .frame(height: 16)
            }
            .frame(height: 16)

            HStack {
                Text("远")
                Spacer()
                Text("近")
            }
            .font(.system(size: 9))
            .foregroundColor(.white.opacity(0.25))
        }
    }
}
