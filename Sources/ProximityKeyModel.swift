import Foundation
import CoreBluetooth
import Combine

/// 手机主动扫描板子广播，按 RSSI 判断远近后建立 BLE 连接。
/// 连接建立 = 人已到车边（板子侧据此解锁）；连接断开 = 人已走远（板子侧据此锁车）。
///
/// 关键点：iOS 对 central 角色的后台限制远比 peripheral 宽松，
/// 声明 `bluetooth-central` 后台模式后，锁屏、切后台都能继续扫描并被 BLE 事件唤醒。
/// 唯一会彻底失效的情况是用户从后台把 App 上滑划掉。
///
/// v6 起：板子参数、状态、事件、钥匙授权全部通过 BLE 特征在线读写，不用再刷固件。
final class ProximityKeyModel: NSObject, ObservableObject {

    /// 与板子约定的私有服务 UUID（NUS 风格，NimBLE 侧容易实现）
    static let serviceUUID = CBUUID(string: "6E400011-B5A3-F393-E0A9-E50E24DCCA9E")
    /// 认证特征：连上后写入预共享密钥，板子校验通过才执行动作
    static let authUUID = CBUUID(string: "6E400012-B5A3-F393-E0A9-E50E24DCCA9E")
    /// 参数与命令：读明文参数；写参数/临时禁用/钥匙授权
    static let cfgUUID = CBUUID(string: "6E400013-B5A3-F393-E0A9-E50E24DCCA9E")
    /// 状态与事件：读一次给一条，读到 END
    static let stateUUID = CBUUID(string: "6E400014-B5A3-F393-E0A9-E50E24DCCA9E")

    private static let restoreID = "dev.sxg.proximitykey.central"
    private static let kEnabled = "enabled"
    private static let kThreshold = "threshold"
    private static let kSecret = "secret"
    /// 板子的 peripheral identifier：有了它就不再依赖扫描，直接发持久连接请求
    private static let kIdentifier = "boardIdentifier"

    private var central: CBCentralManager!
    private var target: CBPeripheral?
    private var savedIdentifier: UUID?
    private var authCharacteristic: CBCharacteristic?
    private var cfgCharacteristic: CBCharacteristic?
    private var stateCharacteristic: CBCharacteristic?
    private var lastConnectAttempt = Date.distantPast
    private var lastDiscoverAt = Date.distantPast
    private var watchdog: Timer?
    private var sampler: Timer?
    private var lastRestartAt = Date.distantPast
    private var lastEnsureAt = Date.distantPast
    private var stateReads = 0

    @Published private(set) var bluetoothState = "未知"
    @Published private(set) var connected = false
    @Published private(set) var lastRSSI: Int?
    @Published private(set) var lastSeenAt: Date?
    @Published private(set) var lastEvent = "尚未开始"
    @Published private(set) var logs: [LogEntry] = []

    /// 板子参数（v=2;grace=5000;...）
    @Published private(set) var boardParams: [String: String] = [:]
    /// 板子状态行（ST fw=... lock=ok ...）
    @Published private(set) var boardStatusLine = ""
    @Published private(set) var boardStatus: [String: String] = [:]
    /// 板子事件流（EV 毫秒 内容）
    @Published private(set) var boardEvents: [String] = []
    /// 板子自记的信号轨迹（TR 相对毫秒 rssi flag），500 ms 一格，最多 180 格 ≈ 90 秒
    @Published private(set) var trace: [TracePoint] = []
    /// 连接期间的 RSSI 采样（每秒一条，最多 300 条）
    @Published private(set) var samples: [Sample] = []

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.kEnabled)
            if enabled {
                startScan(reason: "开关打开")
            } else {
                stopScanAndDisconnect()
            }
        }
    }

    @Published var threshold: Int {
        didSet { UserDefaults.standard.set(threshold, forKey: Self.kThreshold) }
    }

    @Published var secret: String {
        didSet { UserDefaults.standard.set(secret, forKey: Self.kSecret) }
    }

    var lastSeenText: String {
        guard let date = lastSeenAt else { return "—" }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    var isAuthorized: Bool { boardStatus["auth"] == "1" }

    func keySlotOccupied(_ slot: Int) -> Bool {
        guard let bits = boardParams["tok"], bits.count >= 4 else { return false }
        let index = bits.index(bits.startIndex, offsetBy: slot)
        return bits[index] == "1"
    }

    override init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.kThreshold) == nil {
            defaults.set(-82, forKey: Self.kThreshold)
        }
        enabled = defaults.bool(forKey: Self.kEnabled)
        threshold = defaults.integer(forKey: Self.kThreshold)
        secret = defaults.string(forKey: Self.kSecret) ?? ""
        if let raw = defaults.string(forKey: Self.kIdentifier) {
            savedIdentifier = UUID(uuidString: raw)
        }
        super.init()

        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID]
        )
        log("初始化完成，等待蓝牙就绪")
    }

    // MARK: - 扫描控制

    func startScan(reason: String) {
        guard enabled, central.state == .poweredOn else { return }
        startWatchdog()
        beginPendingConnect(reason: reason)
    }

    /// 持久连接请求：只要记住过板子的 identifier，就完全不扫描，直接 connect()。
    /// iOS 的 connect 请求在后台会一直挂着，板子一进入范围就自动建链，
    /// 这才是「不掏手机」成立的关键——后台扫描会被系统压制到几十秒一个包，connect 不会。
    private func beginPendingConnect(reason: String) {
        guard enabled, central.state == .poweredOn else { return }

        if let current = target, current.state != .disconnected { return }

        if let id = savedIdentifier,
           let peripheral = central.retrievePeripherals(withIdentifiers: [id]).first {
            target = peripheral
            peripheral.delegate = self
            lastConnectAttempt = Date()
            lastEvent = "等待板子进入范围"
            log("持久连接请求（\(reason)）\(id.uuidString.prefix(8))")
            central.connect(peripheral, options: nil)
            return
        }

        // 还没记住板子（首次配对，或系统缓存被清）才退回扫描
        restartScan(reason: reason)
    }

    private func rememberBoard(_ peripheral: CBPeripheral) {
        let id = peripheral.identifier
        guard savedIdentifier != id else { return }
        savedIdentifier = id
        UserDefaults.standard.set(id.uuidString, forKey: Self.kIdentifier)
        log("已记住板子 identifier \(id.uuidString.prefix(8))，之后不再扫描")
    }

    private func restartScan(reason: String) {
        guard enabled, central.state == .poweredOn else { return }
        if central.isScanning { central.stopScan() }
        central.scanForPeripherals(
            withServices: [Self.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        lastRestartAt = Date()
        lastEvent = "扫描中"
        log("扫描中（\(reason)）")
    }

    func forceRescan() {
        guard enabled else {
            lastEvent = "请先打开「启用接近判定」"
            return
        }
        guard central.state == .poweredOn else {
            lastEvent = "蓝牙未就绪：\(bluetoothState)"
            return
        }
        if let current = target, current.state == .connected {
            connected = true
            lastEvent = "已连接"
            log("链路已连接，无需重新扫描")
            ensureReady(reason: "手动重新扫描")
            return
        }
        if let current = target, current.state == .connecting {
            log("正在连接中，稍候")
            return
        }
        if let current = target {
            central.cancelPeripheralConnection(current)
            target = nil
        }
        lastConnectAttempt = .distantPast
        if savedIdentifier == nil, central.state == .poweredOn {
            // 还没记住板子，只能真扫一次
            restartScan(reason: "手动重新扫描")
        } else {
            beginPendingConnect(reason: "手动重新扫描")
        }
    }

    func stopScanAndDisconnect() {
        watchdog?.invalidate()
        watchdog = nil
        stopSampler()
        if central.isScanning { central.stopScan() }
        if let peripheral = target, peripheral.state != .disconnected {
            central.cancelPeripheralConnection(peripheral)
        }
        target = nil
        authCharacteristic = nil
        cfgCharacteristic = nil
        stateCharacteristic = nil
        connected = false
        lastEvent = "已停用"
        log("已停止扫描并断开")
    }

    func appDidBecomeActive() {
        guard enabled else { return }
        startWatchdog()
        if let current = target, current.state == .connected {
            connected = true
            lastEvent = isAuthorized ? "已连接并认证" : "已连接，等待认证"
            ensureReady(reason: "回到前台")
            return
        }
        guard !connected else { return }
        beginPendingConnect(reason: "回到前台")
    }

    // MARK: - 会话补齐

    /// App 被系统在后台重启后，CoreBluetooth 会「恢复」一条已建立的链路，
    /// 但新进程里没有任何特征引用，也不会再收到 didConnect。
    /// 这里把 发现服务 → 认证 → 读参数 整条链补齐，任何时机都可反复调用（幂等）。
    func ensureReady(reason: String) {
        guard let peripheral = target, peripheral.state == .connected else { return }
        connected = true

        if authCharacteristic == nil || cfgCharacteristic == nil {
            guard Date().timeIntervalSince(lastEnsureAt) > 3 else { return }
            lastEnsureAt = Date()
            log("补齐会话（\(reason)）：重新发现服务")
            peripheral.discoverServices([Self.serviceUUID])
            return
        }

        if !isAuthorized {
            guard Date().timeIntervalSince(lastEnsureAt) > 3 else { return }
            lastEnsureAt = Date()
            writeAuth(peripheral)
            refreshBoard()
        } else {
            refreshBoard()
        }
    }

    /// 把预共享密钥写到认证特征
    private func writeAuth(_ peripheral: CBPeripheral) {
        guard let characteristic = authCharacteristic else {
            log("无认证特征，跳过认证")
            return
        }
        guard let data = secret.data(using: .utf8), !data.isEmpty else {
            log("未配置预共享密钥，跳过认证")
            lastEvent = "已连接（未配置密钥）"
            return
        }
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
        log("已写入认证密钥（\(data.count) 字节）")
    }

    // MARK: - 板子交互

    /// 读一次参数特征
    func refreshBoard() {
        guard let peripheral = target, let characteristic = cfgCharacteristic,
              peripheral.state == .connected else { return }
        peripheral.readValue(for: characteristic)
    }

    /// 从状态特征逐条拉事件，读到 END 为止
    func drainBoardEvents() {
        guard let peripheral = target, let characteristic = stateCharacteristic,
              peripheral.state == .connected else { return }
        boardEvents.removeAll()
        trace.removeAll()
        stateReads = 0
        peripheral.readValue(for: characteristic)
    }

    /// 下发任意 "k=v;k=v" 命令
    func writeConfig(_ command: String) {
        guard let peripheral = target, let characteristic = cfgCharacteristic,
              peripheral.state == .connected else {
            log("下发失败：链路未连接")
            return
        }
        guard let data = command.data(using: .utf8) else { return }
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
        log("下发 → \(command)")
    }

    func setHold(mode: String, minutes: Int) {
        if mode == "0" {
            writeConfig("hold=0")
        } else {
            writeConfig("hold=\(mode):\(minutes * 60)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refreshBoard() }
    }

    func addKey(slot: Int, value: String) {
        writeConfig("tok\(slot)=\(value)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.refreshBoard() }
    }

    func removeKey(slot: Int) {
        writeConfig("tok\(slot)=-")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.refreshBoard() }
    }

    func restoreDefaults() {
        writeConfig("reset=1")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.refreshBoard() }
    }

    // MARK: - 解析

    private func parseParams(_ text: String) -> [String: String] {
        var dict: [String: String] = [:]
        for part in text.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { dict[String(kv[0])] = String(kv[1]) }
        }
        if let hold = dict["hold"] {
            let pieces = hold.split(separator: ":")
            dict["hold"] = pieces.first.map(String.init) ?? "off"
            if pieces.count > 1 { dict["holdLeft"] = String(pieces[1]) }
        }
        return dict
    }

    private func parseStatus(_ line: String) -> [String: String] {
        var dict: [String: String] = [:]
        for part in line.split(separator: " ") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { dict[String(kv[0])] = String(kv[1]) }
        }
        if let hold = dict["hold"] {
            let pieces = hold.split(separator: ":")
            dict["hold"] = pieces.first.map(String.init) ?? "off"
            if pieces.count > 1 { dict["holdLeft"] = String(pieces[1]) }
        }
        return dict
    }

    private func handleStateLine(_ raw: String, peripheral: CBPeripheral) {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line == "END" {
            log("板子事件拉取完成（\(boardEvents.count) 条，轨迹 \(trace.count) 格）")
            return
        }
        if line.hasPrefix("ST") {
            boardStatusLine = line
            boardStatus = parseStatus(line)
        } else if line.hasPrefix("EV") {
            boardEvents.append(line)
            if boardEvents.count > 200 {
                boardEvents.removeFirst(boardEvents.count - 200)
            }
        } else if line.hasPrefix("TR") {
            let parts = line.split(separator: " ")
            if parts.count >= 4,
               let rel = Int(parts[1]), let value = Int(parts[2]), let flag = Int(parts[3]) {
                trace.append(TracePoint(relMs: rel, rssi: value, flag: flag))
            }
        }
        stateReads += 1
        if stateReads < 320, let characteristic = stateCharacteristic {
            peripheral.readValue(for: characteristic)
        }
    }

    // MARK: - RSSI 采样

    private func startSampler() {
        guard sampler == nil else { return }
        sampler = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, self.connected else { return }
            // 连接建立后收不到广播，只能主动读连接态 RSSI，否则数值会一直冻结
            self.target?.readRSSI()
        }
    }

    private func recordSample(_ rssi: Int) {
        samples.append(Sample(at: Date(), rssi: rssi))
        if samples.count > 300 {
            samples.removeFirst(samples.count - 300)
        }
    }

    private func stopSampler() {
        sampler?.invalidate()
        sampler = nil
    }

    // MARK: - 日志与导出

    private lazy var logURL: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("proximity-log.txt")
    }()

    func log(_ text: String) {
        let entry = LogEntry(at: Date(), text: text)
        logs.append(entry)
        if logs.count > 500 {
            logs.removeFirst(logs.count - 500)
        }
        appendToFile(entry)
    }

    private func appendToFile(_ entry: LogEntry) {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        let line = "\(formatter.string(from: entry.at)) \(entry.text)\n"
        guard let data = line.data(using: .utf8) else { return }

        let manager = FileManager.default
        if let attributes = try? manager.attributesOfItem(atPath: logURL.path),
           let size = attributes[.size] as? Int, size > 512 * 1024 {
            try? manager.removeItem(at: logURL)
        }
        if !manager.fileExists(atPath: logURL.path) {
            manager.createFile(atPath: logURL.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    /// 导出一份合并报告，交给系统分享面板
    func exportLog() -> URL? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let name = "接近钥匙日志-\(formatter.string(from: Date())).txt"
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent(name)

        var text = ""
        text += "生成时间 \(Date())\n"
        text += "阈值 \(threshold) dBm / 已连接 \(connected ? "是" : "否") / 板子认证 \(isAuthorized ? "是" : "否")\n"
        text += "板子参数 \(boardParams)\n"
        text += "板子状态 \(boardStatusLine)\n\n"

        text += "==== 板子事件 ====\n"
        for line in boardEvents { text += line + "\n" }

        text += "\n==== RSSI 采样（连接期间，每秒）====\n"
        let stamp = DateFormatter()
        stamp.dateFormat = "HH:mm:ss"
        for sample in samples {
            text += "\(stamp.string(from: sample.at)) \(sample.rssi)\n"
        }

        text += "\n==== App 日志 ====\n"
        let logFormatter = DateFormatter()
        logFormatter.dateFormat = "MM-dd HH:mm:ss"
        for entry in logs {
            text += "\(logFormatter.string(from: entry.at)) \(entry.text)\n"
        }

        text += "\n==== 板子自记信号轨迹（500 ms 一格，不依赖手机亮屏）====\n"
        for point in trace {
            let sec = Double(point.relMs) / 1000.0
            var marks: [String] = []
            if point.reachedUnlock { marks.append("达标") }
            if point.opened { marks.append("已开") }
            if point.triggeredLock { marks.append("锁车") }
            text += String(format: "%6.1fs  %4d dBm  %@\n", sec, point.rssi, marks.joined(separator: "/"))
        }

        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            log("导出失败：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - 看门狗

    private func startWatchdog() {
        guard watchdog == nil else { return }
        watchdog = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            self?.watchdogTick()
        }
    }

    private func watchdogTick() {
        let now = Date()
        guard enabled, central.state == .poweredOn else { return }

        if let current = target {
            if current.state == .connected {
                if !connected {
                    connected = true
                    lastEvent = "已连接"
                    log("状态校准：链路实际已连接")
                }
                // 链路在但会话没补齐（特征丢失 / 未认证），自动自愈
                if authCharacteristic == nil || cfgCharacteristic == nil || !isAuthorized {
                    ensureReady(reason: "看门狗")
                }
                return
            }
            if connected {
                connected = false
                log("状态校准：链路实际已断开")
            }

            if current.state == .connecting {
                // iOS 的持久连接请求本身没有超时，会一直挂着等板子出现，这是我们要的。
                // 只有真的挂死（90 秒毫无进展）才取消重建一次。
                if now.timeIntervalSince(lastConnectAttempt) > 90 {
                    log("连接请求挂起 90 秒，取消后重建一次")
                    central.cancelPeripheralConnection(current)
                    target = nil
                    lastConnectAttempt = now
                    beginPendingConnect(reason: "看门狗·重建连接")
                }
                return
            }

            // 状态是断开但还留着对象：重新挂上持久连接
            target = nil
            beginPendingConnect(reason: "看门狗·重新挂连接")
            return
        }

        if connected { connected = false }

        // 还没记住板子时才维护扫描；记住之后一律走持久连接，不再扫描
        if savedIdentifier == nil, central.isScanning { return }
        beginPendingConnect(reason: "看门狗")
    }
}

struct LogEntry: Identifiable {
    let id = UUID()
    let at: Date
    let text: String
}

struct Sample: Identifiable {
    let id = UUID()
    let at: Date
    let rssi: Int
}

/// 板子记下的一格信号：手机在兜里、屏幕黑着时唯一能拿到的真实数据
struct TracePoint: Identifiable {
    let id = UUID()
    let relMs: Int
    let rssi: Int
    let flag: Int

    /// bit0 达到解锁阈值，bit1 已开锁，bit2 本次触发锁车
    var reachedUnlock: Bool { flag & 0x01 != 0 }
    var opened: Bool { flag & 0x02 != 0 }
    var triggeredLock: Bool { flag & 0x04 != 0 }
}

// MARK: - CBCentralManagerDelegate

extension ProximityKeyModel: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:   bluetoothState = "就绪"
        case .poweredOff:  bluetoothState = "蓝牙关闭"
        case .unauthorized: bluetoothState = "未授权"
        case .unsupported: bluetoothState = "不支持"
        case .resetting:   bluetoothState = "重置中"
        default:           bluetoothState = "未知(\(central.state.rawValue))"
        }
        log("蓝牙状态：\(bluetoothState)")

        if central.state == .poweredOn && enabled {
            startScan(reason: "蓝牙就绪")
        }
    }

    /// 系统在 App 未运行时恢复 BLE 会话时回调，必须在这里把 peripheral 接回来。
    /// 注意：系统恢复一个**已经连上**的 peripheral 时不会再发 didConnect，
    /// 所以必须自己按 peripheral.state 把 UI 状态补齐，否则界面会一直显示「未连接」。
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let services = dict[CBCentralManagerRestoredStateScanServicesKey] as? [CBUUID],
           !services.isEmpty {
            log("系统恢复扫描服务：\(services.map { $0.uuidString }.joined(separator: ","))")
        }
        guard let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let first = peripherals.first else { return }

        target = first
        first.delegate = self
        rememberBoard(first)

        switch first.state {
        case .connected:
            connected = true
            lastEvent = "已恢复连接"
            log("系统恢复会话：链路已连接 \(first.identifier.uuidString)")
            startSampler()
            // 恢复回调里立刻 discoverServices 有时会被丢弃，延后一拍更稳。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.ensureReady(reason: "系统恢复会话")
            }
        case .connecting:
            lastEvent = "正在重连"
            log("系统恢复会话：连接中 \(first.identifier.uuidString)")
        default:
            lastEvent = "未连接"
            log("系统恢复会话：恢复时未连接，重新挂持久连接")
            rememberBoard(first)
            if enabled { beginPendingConnect(reason: "恢复会话时未连接") }
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard enabled else { return }

        let rssi = RSSI.intValue
        lastDiscoverAt = Date()

        // 已经连着就交给 readRSSI 更新连接态信号，不要重复发起连接
        if let current = target, current.state != .disconnected { return }

        lastRSSI = rssi
        if lastSeenAt == nil || Date().timeIntervalSince(lastSeenAt!) >= 2 {
            lastSeenAt = Date()
        }

        // 只要扫到就记下来并连接：远近判定交给板子侧的连接态 RSSI 门控，
        // 手机这边的广播 RSSI 只用于显示和校准。
        rememberBoard(peripheral)

        guard Date().timeIntervalSince(lastConnectAttempt) > 3 else { return }

        lastConnectAttempt = Date()
        target = peripheral
        peripheral.delegate = self
        log("扫到 \(rssi) dBm，发起持久连接")
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connected = true
        lastEvent = "已连接，等待认证"
        log("已连接 \(peripheral.identifier.uuidString.prefix(8))")
        rememberBoard(peripheral)
        // 记住板子之后就不再需要扫描：扫描在后台会被系统压制，还白费电
        if central.isScanning {
            central.stopScan()
            log("停止扫描，改为常驻连接")
        }
        peripheral.discoverServices([Self.serviceUUID])
        startSampler()
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log("连接失败：\(error?.localizedDescription ?? "未知原因")")
        target = nil
        lastConnectAttempt = Date()
        guard enabled else { return }
        // 立刻重发容易打转，隔 3 秒再挂
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.beginPendingConnect(reason: "连接失败后重挂")
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connected = false
        target = nil
        authCharacteristic = nil
        cfgCharacteristic = nil
        stateCharacteristic = nil
        stopSampler()
        lastEvent = "连接断开（推定已远离）"
        lastConnectAttempt = Date()
        log("断开：\(error?.localizedDescription ?? "正常断开")")
        // 关键：断开后不扫描，直接把持久连接请求重新挂上。
        // 人走远板子连不上就等在那儿，回头一进范围系统就自动连上，App 全程不用打开。
        guard enabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.beginPendingConnect(reason: "断开后重挂")
        }
    }
}

// MARK: - CBPeripheralDelegate

extension ProximityKeyModel: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            log("发现服务失败：\(error.localizedDescription)")
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            lastEvent = "已连接（未找到目标服务）"
            log("未发现目标服务，仅凭连接触发")
            return
        }
        peripheral.discoverCharacteristics([Self.authUUID, Self.cfgUUID, Self.stateUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error = error {
            log("发现特征失败：\(error.localizedDescription)")
            return
        }
        let characteristics = service.characteristics ?? []
        authCharacteristic = characteristics.first { $0.uuid == Self.authUUID }
        cfgCharacteristic = characteristics.first { $0.uuid == Self.cfgUUID }
        stateCharacteristic = characteristics.first { $0.uuid == Self.stateUUID }
        log("特征就绪：认证 \(authCharacteristic != nil ? "有" : "无")／参数 \(cfgCharacteristic != nil ? "有" : "无")／状态 \(stateCharacteristic != nil ? "有" : "无")")

        guard authCharacteristic != nil else {
            lastEvent = "已连接（无认证特征）"
            log("目标服务内没有认证特征，跳过认证")
            return
        }
        writeAuth(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil, peripheral.state == .connected else { return }
        let rssi = RSSI.intValue
        guard rssi < 0 else { return }
        lastRSSI = rssi
        lastSeenAt = Date()
        recordSample(rssi)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error = error {
            if characteristic.uuid == Self.authUUID {
                lastEvent = "认证写入失败"
                log("认证写入失败：\(error.localizedDescription)")
            } else {
                log("写入失败：\(error.localizedDescription)")
            }
            return
        }

        if characteristic.uuid == Self.authUUID {
            lastEvent = "已连接并认证"
            log("认证写入成功")
            refreshBoard()
            drainBoardEvents()
        } else if characteristic.uuid == Self.cfgUUID {
            refreshBoard()
            drainBoardEvents()
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard error == nil, let data = characteristic.value,
              let text = String(data: data, encoding: .utf8) else { return }

        if characteristic.uuid == Self.cfgUUID {
            boardParams = parseParams(text)
            log("板子参数：\(text)")
        } else if characteristic.uuid == Self.stateUUID {
            handleStateLine(text, peripheral: peripheral)
        }
    }
}
