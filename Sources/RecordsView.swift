import SwiftUI

/// 记录：板子自记的信号轨迹（人走一趟的真实数据）+ App 日志导出。
/// 轨迹不依赖手机亮屏，是排查「为什么没开 / 到底多远断的」最可靠的东西。
struct RecordsView: View {
    @ObservedObject var model: ProximityKeyModel
    @State private var exportURL: URL?
    @State private var showAllTrace = false

    private var unlock: Int { Int(model.boardParams["urssi"] ?? "") ?? -85 }

    private var spanSeconds: Int {
        guard let last = model.trace.last else { return 0 }
        return last.relMs / 1000
    }

    private var maxRSSI: Int { model.trace.map(\.rssi).max() ?? 0 }
    private var minRSSI: Int { model.trace.map(\.rssi).min() ?? 0 }
    private var reachedCount: Int { model.trace.filter { $0.reachedUnlock }.count }

    private var visibleTrace: [TracePoint] {
        let limit = showAllTrace ? 180 : 40
        return Array(model.trace.suffix(limit))
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    if model.trace.isEmpty {
                        Text("还没有轨迹。板子只在有人靠近并通过认证之后才开始记，人一走远就停。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        row("格数", "\(model.trace.count) 格 / \(spanSeconds) 秒")
                        row("最强 / 最弱", "\(maxRSSI) / \(minRSSI) dBm")
                        row("达标格数", "\(reachedCount) 格")
                    }
                    Button("向板子重新拉取") { model.drainBoardEvents() }
                        .disabled(!model.connected)
                } header: {
                    Text("信号轨迹")
                } footer: {
                    Text("板子每 500 毫秒记一格，最多 180 格（约 90 秒）。空档表示那段时间没连上，不是没记录。")
                }

                if !model.trace.isEmpty {
                    Section {
                        ForEach(visibleTrace) { point in
                            HStack {
                                Text(String(format: "%5.1fs", Double(point.relMs) / 1000.0))
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text("\(point.rssi) dBm")
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundColor(point.rssi >= unlock ? .green : .primary)
                                Text(mark(point))
                                    .font(.caption2)
                                    .foregroundColor(point.triggeredLock ? .orange : Theme.cyan)
                                    .frame(width: 46, alignment: .trailing)
                            }
                        }
                        if model.trace.count > visibleTrace.count {
                            Button(showAllTrace ? "只看最近 40 格" : "显示全部 \(model.trace.count) 格") {
                                showAllTrace.toggle()
                            }
                        }
                    } header: {
                        Text("逐格明细")
                    }
                }

                Section {
                    if model.logs.isEmpty {
                        Text("暂无记录").foregroundColor(.secondary)
                    } else {
                        ForEach(Array(model.logs.suffix(40).reversed())) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text(entry.at, style: .time)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .frame(width: 60, alignment: .leading)
                                Text(entry.text)
                                    .font(.caption)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                } header: {
                    Text("App 日志")
                } footer: {
                    Text("只显示最近 40 条，完整的在导出的文件里。")
                }

                Section {
                    Button("生成日志文件") { exportURL = model.exportLog() }
                    if let url = exportURL {
                        ShareLink(item: url) { Text("分享日志（含板子事件与信号轨迹）") }
                    }
                } footer: {
                    Text("排查「没解锁」「多远断的」直接把这一个文件发出来就够。")
                }

                if !model.boardEvents.isEmpty {
                    Section {
                        ForEach(Array(model.boardEvents.suffix(30).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    } header: {
                        Text("板子事件")
                    }
                }
            }
            .navigationTitle("记录")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                model.ensureReady(reason: "打开记录页")
            }
        }
        .navigationViewStyle(.stack)
    }

    private func mark(_ point: TracePoint) -> String {
        if point.triggeredLock { return "锁车" }
        if point.opened { return "已开" }
        if point.reachedUnlock { return "够近" }
        return ""
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
            Spacer()
            Text(value)
                .monospacedDigit()
                .foregroundColor(.secondary)
        }
    }
}
