import Foundation
import CoreBluetooth
import Combine

/// 手机主动扫描板子广播，按 RSSI 判断远近后建立 BLE 连接。
/// 连接建立 = 人已到车边（板子侧据此解锁）；连接断开 = 人已走远（板子侧据此锁车）。
///
/// 关键点：iOS 对 central 角色的后台限制远比 peripheral 宽松，
/// 声明 `bluetooth-central` 后台模式后，锁屏、切后台都能继续扫描并被 BLE 事件唤醒。
/// 唯一会彻底失效的情况是用户从后台把 App 上滑划掉。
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

    @Published private(set) var bluetoothState = "未知"
    @Published private(set) var connected = false
    @Published private(set) var lastRSSI: Int?
    @Published private(set) var lastEvent = "尚未开始"
    @Published private(set) var logs: [LogEntry] = []

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.kEnabled)
            if enabled {
                startScan()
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

    override init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.kThreshold) == nil {
            defaults.set(-70, forKey: Self.kThreshold)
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

    func startScan() {
        guard central.state == .poweredOn else { return }
        guard !central.isScanning else { return }
        central.scanForPeripherals(
            withServices: [Self.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        log("开始扫描 \(Self.serviceUUID.uuidString)")
    }

    func stopScanAndDisconnect() {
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
            startScan()
        }
    }

    /// 系统在 App 未运行时恢复 BLE 会话时回调，必须在这里把 peripheral 接回来
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let first = peripherals.first {
            target = first
            first.delegate = self
            log("系统恢复会话：\(first.identifier.uuidString)")
        }
        if let services = dict[CBCentralManagerRestoredStateScanServicesKey] as? [CBUUID],
           !services.isEmpty {
            log("系统恢复扫描服务：\(services.map { $0.uuidString }.joined(separator: ","))")
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard enabled else { return }

        let rssi = RSSI.intValue
        lastRSSI = rssi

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
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log("连接失败：\(error?.localizedDescription ?? "未知原因")")
        target = nil
        lastConnectAttempt = Date()
        if enabled { startScan() }
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connected = false
        target = nil
        authCharacteristic = nil
        lastEvent = "连接断开（推定已远离）"
        log("断开：\(error?.localizedDescription ?? "正常断开")")
        if enabled { startScan() }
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
