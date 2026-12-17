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
/// 2026-12-17 修复：扫描会话会「假活」——`isScanning` 仍为 true，但系统已经不再投递发现事件，
/// 表现为「信号停在旧值、一直未连接，关掉再打开开关才能连」。这里加了看门狗、断开/失败后强制
/// 重启扫描、回到前台重扫，并打开 allowDuplicates 让前台能持续拿到 RSSI。
final class ProximityKeyModel: NSObject, ObservableObject {

    /// 与板子约定的私有服务 UUID（NUS 风格，NimBLE 侧容易实现）
    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    /// 认证特征：连上后写入预共享密钥，板子校验通过才执行动作
    static let authUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")

    private static let restoreID = "dev.sxg.proximitykey.central"
    private static let kEnabled = "enabled"
    private static let kThreshold = "threshold"
    private static let kSecret = "secret"

    private var central: CBCentralManager!
    private var target: CBPeripheral?
    private var authCharacteristic: CBCharacteristic?
    private var lastConnectAttempt = Date.distantPast
    private var lastDiscoverAt = Date.distantPast
    private var watchdog: Timer?
    private var lastRestartAt = Date.distantPast

    @Published private(set) var bluetoothState = "未知"
    @Published private(set) var connected = false
    @Published private(set) var lastRSSI: Int?
    @Published private(set) var lastSeenAt: Date?
    @Published private(set) var lastEvent = "尚未开始"
    @Published private(set) var logs: [LogEntry] = []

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

    override init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.kThreshold) == nil {
            defaults.set(-82, forKey: Self.kThreshold)
        }
        enabled = defaults.bool(forKey: Self.kEnabled)
        threshold = defaults.integer(forKey: Self.kThreshold)
        secret = defaults.string(forKey: Self.kSecret) ?? ""
        super.init()

        // 带 restore identifier 构造，系统才允许在 App 被回收甚至重启后恢复 BLE 会话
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
        restartScan(reason: reason)
        startWatchdog()
    }

    /// 强制重启扫描会话。系统会让 `isScanning` 停留在 true 但不再投递发现事件，
    /// 所以必须真的 stopScan 之后再 scan，才能拿到新一轮的发现回调。
    private func restartScan(reason: String) {
        guard enabled, central.state == .poweredOn else { return }
        if central.isScanning { central.stopScan() }
        central.scanForPeripherals(
            withServices: [Self.serviceUUID],
            // 前台要持续拿 RSSI，否则同一设备只会回调一次，之后信号永远停在旧值
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        lastRestartAt = Date()
        lastEvent = "扫描中"
        log("扫描中（\(reason)）")
    }

    /// 用户手动重扫，替代「关掉开关再打开」。
    /// 重要：已经连着的时候绝不能 cancel——那会让板子判定「人走了」，15 秒后自动锁车。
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
            lastEvent = "已连接并认证"
            log("链路已连接，无需重新扫描")
            return
        }
        if let current = target, current.state == .connecting {
            log("正在连接中，稍候")
            return
        }
        target = nil
        lastConnectAttempt = .distantPast
        restartScan(reason: "手动重新扫描")
    }

    func stopScanAndDisconnect() {
        watchdog?.invalidate()
        watchdog = nil
        if central.isScanning { central.stopScan() }
        if let peripheral = target, peripheral.state != .disconnected {
            central.cancelPeripheralConnection(peripheral)
        }
        target = nil
        authCharacteristic = nil
        connected = false
        lastEvent = "已停用"
        log("已停止扫描并断开")
    }

    /// 回到前台时调用：前台的扫描里程远好于后台，重扫一次能立刻拿到新鲜信号
    func appDidBecomeActive() {
        guard enabled else { return }
        startWatchdog()
        // 先以系统真实状态校准，避免恢复会话后界面一直挂「未连接」
        if let current = target, current.state == .connected {
            connected = true
            lastEvent = "已连接"
            return
        }
        guard !connected else { return }
        restartScan(reason: "回到前台")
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

        // 以系统真实链路状态为准，纠正 UI（恢复会话后最容易出现两者不一致）
        if let current = target {
            if current.state == .connected {
                if !connected {
                    connected = true
                    lastEvent = "已连接"
                    log("状态校准：链路实际已连接")
                }
                return
            }
            if connected {
                connected = false
                log("状态校准：链路实际已断开")
            }
        } else if connected {
            connected = false
        }

        // 卡在 connecting 超过 15 秒：取消掉重来，否则会一直占着 target
        if let current = target, current.state == .connecting,
           now.timeIntervalSince(lastConnectAttempt) > 15 {
            log("连接超时，取消并重新扫描")
            central.cancelPeripheralConnection(current)
            target = nil
            lastConnectAttempt = now
            restartScan(reason: "连接超时后重扫")
            return
        }

        // 扫描标志还是 true，但早就没有发现事件：这就是「假活」，只能硬重启
        if !central.isScanning {
            restartScan(reason: "看门狗·扫描已停")
            return
        }
        if now.timeIntervalSince(lastDiscoverAt) > 45,
           now.timeIntervalSince(lastRestartAt) > 30 {
            restartScan(reason: "看门狗·45 秒无广播")
        }
    }

    // MARK: - 日志

    func log(_ text: String) {
        let entry = LogEntry(at: Date(), text: text)
        logs.append(entry)
        if logs.count > 300 {
            logs.removeFirst(logs.count - 300)
        }
    }
}

struct LogEntry: Identifiable {
    let id = UUID()
    let at: Date
    let text: String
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

        switch first.state {
        case .connected:
            connected = true
            lastEvent = "已恢复连接"
            log("系统恢复会话：链路已连接 \(first.identifier.uuidString)")
            // 不会重发 didConnect，服务发现要自己补上（顺带完成认证写入）
            first.discoverServices([Self.serviceUUID])
        case .connecting:
            lastEvent = "正在重连"
            log("系统恢复会话：连接中 \(first.identifier.uuidString)")
        default:
            lastEvent = "未连接"
            log("系统恢复会话：恢复时未连接，重新扫描")
            if enabled { restartScan(reason: "恢复会话时未连接") }
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard enabled else { return }

        let rssi = RSSI.intValue
        lastDiscoverAt = Date()

        // 广播频率很高，RSSI 抖动 1~2 dB 没必要刷新 UI；时间戳也按 2 秒节流
        if lastRSSI == nil || abs((lastRSSI ?? 0) - rssi) >= 3 {
            lastRSSI = rssi
        }
        if lastSeenAt == nil || Date().timeIntervalSince(lastSeenAt!) >= 2 {
            lastSeenAt = Date()
        }

        // 广播能传几十米，必须靠门限判断真实远近，否则人在小区门口就解锁了
        guard rssi >= threshold else { return }
        // 防抖：刚失败过的设备 3 秒内不重复发起连接
        guard Date().timeIntervalSince(lastConnectAttempt) > 3 else { return }
        if let current = target, current.state != .disconnected { return }

        lastConnectAttempt = Date()
        target = peripheral
        peripheral.delegate = self
        log("收到 \(rssi) dBm，达到阈值 \(threshold)，发起连接")
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connected = true
        lastEvent = "已连接，等待认证"
        log("已连接 \(peripheral.identifier.uuidString)")
        // 连上就停扫，省电，也避免重复发现把自己从连接里拽出来
        if central.isScanning { central.stopScan() }
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log("连接失败：\(error?.localizedDescription ?? "未知原因")")
        target = nil
        lastConnectAttempt = Date()
        if enabled { restartScan(reason: "连接失败后重扫") }
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connected = false
        target = nil
        authCharacteristic = nil
        lastEvent = "连接断开（推定已远离）"
        lastConnectAttempt = Date()
        log("断开：\(error?.localizedDescription ?? "正常断开")")
        // 断开后必须真正重启扫描，否则会一直停在「未连接」等人手动切开关
        if enabled { restartScan(reason: "断开后重扫") }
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
        peripheral.discoverCharacteristics([Self.authUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error = error {
            log("发现特征失败：\(error.localizedDescription)")
            return
        }
        guard let characteristic = service.characteristics?.first(where: { $0.uuid == Self.authUUID }) else {
            lastEvent = "已连接（无认证特征，仅凭连接触发）"
            log("目标服务内没有认证特征，跳过认证")
            return
        }
        authCharacteristic = characteristic

        guard let data = secret.data(using: .utf8), !data.isEmpty else {
            lastEvent = "已连接（未配置密钥，跳过认证）"
            log("未配置预共享密钥，跳过认证")
            return
        }
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
        log("已写入认证密钥（\(data.count) 字节）")
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error = error {
            lastEvent = "认证写入失败"
            log("认证写入失败：\(error.localizedDescription)")
        } else {
            lastEvent = "已连接并认证"
            log("认证写入成功")
        }
    }
}
