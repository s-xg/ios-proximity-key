import Foundation
import SwiftUI

/// 三点实测校准：把手机分别放在固定距离上记 RSSI，用对数距离模型拟合，
/// 之后就能把「连接阈值」反算成一个大概的米数，而不是让用户自己去猜 dBm。
///
/// 模型：RSSI = A - 10n·log10(d)
/// 三点最小二乘求 A 与 n；n 落在车内外遮挡的常见区间 1.8~4.0 之外时视为不可靠。
struct CalibrationPoint: Codable, Identifiable {
    var id = UUID()
    let meters: Double
    let rssi: Double
    let at: Date
}

final class DistanceCalibrator: ObservableObject {

    private static let key = "calibrationPoints"

    @Published private(set) var points: [CalibrationPoint] = []

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([CalibrationPoint].self, from: data) {
            points = saved
        }
    }

    var isUsable: Bool {
        fit != nil
    }

    /// 拟合结果：(A, n)
    var fit: (a: Double, n: Double)? {
        guard points.count >= 2 else { return nil }
        let xs = points.map { log10($0.meters) }
        let ys = points.map { $0.rssi }
        let count = Double(points.count)
        let sx = xs.reduce(0, +)
        let sy = ys.reduce(0, +)
        let sxx = zip(xs, xs).map { $0 * $1 }.reduce(0, +)
        let sxy = zip(xs, ys).map { $0 * $1 }.reduce(0, +)

        let denom = count * sxx - sx * sx
        guard abs(denom) > 1e-6 else { return nil }

        let m = (count * sxy - sx * sy) / denom          // 斜率 = -10n
        let b = (sy - m * sx) / count                    // 截距 = A
        let n = -m / 10.0
        guard n > 0.8, n < 6.0 else { return nil }
        return (b, n)
    }

    /// 把阈值（dBm）换算成米
    func meters(forThreshold threshold: Int) -> Double? {
        guard let f = fit else { return nil }
        let exponent = (f.a - Double(threshold)) / (10.0 * f.n)
        let d = pow(10.0, exponent)
        guard d.isFinite, d > 0.2, d < 300 else { return nil }
        return d
    }

    func record(meters: Double, rssi: Int) {
        points.removeAll { abs($0.meters - meters) < 0.2 }
        points.append(CalibrationPoint(meters: meters, rssi: Double(rssi), at: Date()))
        points.sort { $0.meters < $1.meters }
        save()
    }

    func clear() {
        points.removeAll()
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(points) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}

/// 发射功率 → 相对距离倍率。功率每降 6 dB 理想环境距离减半，
/// 车内有遮挡时约降到 0.44~0.57 倍，这里统一按理想值报，并在界面标注误差。
func distanceFactor(txDBM: Int, baseline: Int = 0) -> Double {
    let delta = Double(txDBM - baseline)
    return pow(10.0, delta / 20.0)
}

struct CalibrationView: View {
    @ObservedObject var calibrator: DistanceCalibrator
    let threshold: Int
    let currentRSSI: Int?
    let isConnected: Bool

    private let distances: [Double] = [1, 3, 5]

    var body: some View {
        Section {
            ForEach(distances, id: \.self) { meters in
                HStack {
                    Text("\(Int(meters)) 米处")
                    Spacer()
                    if let point = calibrator.points.first(where: { abs($0.meters - meters) < 0.2 }) {
                        Text("\(Int(point.rssi)) dBm")
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    } else {
                        Text("未记录").foregroundColor(.secondary)
                    }
                    Button("记录") {
                        if let rssi = currentRSSI {
                            calibrator.record(meters: meters, rssi: rssi)
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(currentRSSI == nil)
                }
            }

            if let meters = calibrator.meters(forThreshold: threshold) {
                HStack {
                    Text("当前阈值预计解锁距离")
                    Spacer()
                    Text(String(format: "%.1f 米", meters))
                        .monospacedDigit()
                        .foregroundColor(.green)
                }
            } else {
                Text("至少记录两个距离点后，这里会算出阈值对应的米数")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if calibrator.isUsable {
                Button("清除校准数据", role: .destructive) { calibrator.clear() }
            }
        } header: {
            Text("距离校准")
        } footer: {
            Text("做法：把手机放在离车 1 米、3 米、5 米处（沿车头正前方，人别贴墙），每个位置站 5 秒、数值稳定后点「记录」。算出的米数是估算值，口袋、身体遮挡会再差 3~6 dB，别当成精确测距。")
        }
    }
}
