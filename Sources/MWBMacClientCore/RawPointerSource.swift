import Foundation
import CoreGraphics
import IOKit.hid

/// 直接读取 HID 设备的**原始相对位移**（GenericDesktop X/Y，单位 counts）。
///
/// ## 为什么需要这个类
///
/// macOS 15.2 实测：真实鼠标事件的 `CGEvent.mouseEventDeltaX/Y` **恒为 0**
/// （hid 层最前端只读 tap 采 153 条真实 mouseMoved，int 与 double 字段无一非零；
/// 同期 IOHIDManager 从同一设备收到 306 次原始报告、252 次非零、Σ910 counts）。
/// 合成事件设了 delta 就能在链首与链尾都读到，说明**没有任何 tap 在清零**，
/// 是 WindowServer 合成真实事件时没填这个字段。
///
/// 而 MWB 原来的取数是「delta 优先、location 差分兜底」。锁光标又把事件坐标
/// 改写成锚点，于是 location 差分也恒为 0 —— 两条来源同时归零，远端光标只能
/// 贴在对端屏幕边缘。
///
/// 本类绕开整条 CGEvent 合成链，直接从设备 Input Report 取位移，因此不受
/// 光标钳位、光标解耦、任何 Event Tap 改写的影响。
///
/// ## 为什么必须「按设备分别记账 + 分别标定」（2026-11-23）
///
/// 内建触控板在 HID 层同样以 `GenericDesktop / Mouse` 身份出现
/// （`Apple Internal Keyboard / Trackpad`，transport=SPI，primaryPage=1 usage=2），
/// 所以老实现按「transport == SPI」把它整体排除，导致：
/// **触控板能跨到 Windows，但过去之后只能贴在屏幕最边缘** —— 远端态的三级取数
/// （delta → rawHID → locΔ）对它全部失效：delta 恒 0、rawHID 被排除、
/// 锁光标又让 locΔ 恒 0。
///
/// 而触控板与鼠标的 `counts → 屏幕点` 比例差得很远（触控板 DPI 高、系统加速曲线也不同），
/// 混在一个累加器/一个标定值里，必然是一台设备正常、另一台飞或者爬。
/// 因此这里按设备维护独立的 pending / 标定桶 / 落盘值，取数时只取**最近活跃的那台**。
///
/// ## 线程模型
///
/// 必须 schedule 到**捕获线程自己的 RunLoop**（`InputController.captureRunLoop`）。
/// 这样所有读写都在同一个线程上，不需要任何锁 —— 与 `handleMouseMoved` 的调用线程一致。
final class RawPointerSource {

    // MARK: - 配置

    /// 是否接受内建指针设备（内置触控板）。
    /// 默认 **true**：触控板是本机指针的一部分，跨屏后必须能和鼠标一样驱动远端。
    /// 关掉 = 退回旧行为（只认外接指针），用于对照排查「触控板引起的手感问题」。
    var acceptInternalDevices = true

    /// 日志出口（由 InputController 注入，复用它的 onDiagnostic 通道）。
    var log: ((String) -> Void)?

    // MARK: - 每设备状态

    private struct DeviceState {
        var pendingX: Double = 0
        var pendingY: Double = 0
        /// 按速度分三桶的 (点数 / counts) 样本。加速度曲线不是常量，必须分桶。
        var buckets: [[Double]] = [[], [], []]
        /// 上次运行学到的比例（落盘），冷启动时先用它。
        var savedPPC: Double = 0
        var lastInputAt: CFAbsoluteTime = 0
        var isBuiltin = false
        var name = ""
        var reports = 0
        var calibLogs = 0
    }

    private var states: [String: DeviceState] = [:]
    /// 最近一次收到原始报告的设备 key。取数、换算、标定全部以它为准。
    private var lastActiveKey: String?
    /// 上一次 `takePendingCounts()` 取的设备 key —— `points(fromCounts:)` 必须用
    /// **同一台设备**的比例，否则鼠标的 counts 会被触控板的比例换算（反之亦然）。
    private var takenKey: String?

    // MARK: - 运行状态

    private var manager: IOHIDManager?
    private var isRunning = false
    /// 最近活跃设备的显示名（诊断/日志用）。
    private(set) var deviceName: String = ""
    /// 累计收到的报告条数（诊断用）。
    private(set) var reportCount: Int = 0

    /// 最近一次收到原始报告距今的秒数；从未收到时返回 .infinity。
    var secondsSinceLastInput: Double {
        guard let k = lastActiveKey, let st = states[k], st.lastInputAt > 0 else { return .infinity }
        return CFAbsoluteTimeGetCurrent() - st.lastInputAt
    }

    // MARK: - 标定：counts → 屏幕逻辑点

    /// 最近活跃设备「每 1 count 对应多少屏幕逻辑点」。0 = 尚未标定出来。
    var pointsPerCount: Double {
        guard let k = lastActiveKey, let st = states[k] else { return 0 }
        return ppc(for: st)
    }

    /// 单台设备的比例：中速桶优先 → 全桶 → 落盘值 → （内建设备）保守兜底。
    ///
    /// 兜底只给内建触控板：它 100% 会出现在跨屏路径上，冷启动若返回 0，
    /// 用户第一次用触控板跨屏就会「过去之后一动不动」——那是坏体验。
    /// 外接设备保持原行为（返回 0 → 上层退回 locΔ），避免错误比例把光标甩飞。
    private func ppc(for st: DeviceState) -> Double {
        if st.buckets[1].count >= 8 { return median(st.buckets[1]) }
        let all = st.buckets[0] + st.buckets[1] + st.buckets[2]
        if all.count >= 6 { return median(all) }
        if st.savedPPC > 0 { return st.savedPPC }
        // 0.5 点/count：按触控板中等力度滑动量级估算的安全起步值，
        // 一旦有 6 个真实样本就会被覆盖。
        return st.isBuiltin ? 0.5 : 0
    }

    var calibrationSummary: String {
        guard let k = lastActiveKey, let st = states[k] else { return "标定 —（尚无原始报告）" }
        let slow = st.buckets[0].isEmpty ? 0 : median(st.buckets[0])
        let mid = st.buckets[1].isEmpty ? 0 : median(st.buckets[1])
        let fast = st.buckets[2].isEmpty ? 0 : median(st.buckets[2])
        return String(format: "标定 %.3f（%@：慢%.2f/%d 中%.2f/%d 快%.2f/%d）",
                      ppc(for: st), st.name,
                      slow, st.buckets[0].count, mid, st.buckets[1].count,
                      fast, st.buckets[2].count)
    }

    // MARK: - 生命周期

    /// 必须在**将要运行该 RunLoop 的线程**上调用。
    @discardableResult
    func start(runLoop: CFRunLoop) -> Bool {
        guard !isRunning else { return true }

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // 只匹配「鼠标」主用途（GenericDesktop / Mouse）。实测（2026-11-23）：matching=nil
        // 打开**全部 HID 设备**会在本机返回 `kIOReturnInternalError (0xe00002c7)` ——
        // 而同一时刻独立进程用同样的 nil 匹配能成功，说明是与进程内其它 HID 使用者
        // （指针增强模块枚举设备）撞在一起。限定成 Mouse 后既能打开，也正好覆盖
        // 外接接收器与内建触控板（两者 primary usage 都是 0x01/0x02）。
        let matching: [[String: Any]] = [
            [kIOHIDDeviceUsagePageKey: 0x01, kIOHIDDeviceUsageKey: 0x02]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(mgr, matching as CFArray)
        IOHIDManagerRegisterInputValueCallback(mgr, { context, _, _, value in
            guard let context else { return }
            Unmanaged<RawPointerSource>.fromOpaque(context).takeUnretainedValue().handle(value)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(mgr, runLoop, CFRunLoopMode.defaultMode.rawValue)

        let ret = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        guard ret == kIOReturnSuccess else {
            IOHIDManagerUnscheduleFromRunLoop(mgr, runLoop, CFRunLoopMode.defaultMode.rawValue)
            log?("[MWB] ⚠️ 原始位移源打开失败（IOReturn=\(ret)）"
                 + " —— 通常是缺少「输入监控」授权；已退回旧取数逻辑")
            return false
        }

        manager = mgr
        isRunning = true
        log?("[MWB] 原始位移源已启动（IOHIDManager，旁路 CGEvent delta，按设备独立标定）")
        return true
    }

    /// 在**启动它的那个线程**上调用。
    func stop(runLoop: CFRunLoop?) {
        guard let mgr = manager else { return }
        if let rl = runLoop {
            IOHIDManagerUnscheduleFromRunLoop(mgr, rl, CFRunLoopMode.defaultMode.rawValue)
        }
        IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = nil
        isRunning = false
        states.removeAll()
        lastActiveKey = nil
        takenKey = nil
    }

    // MARK: - 取值

    /// 取走**最近活跃设备**自上次调用以来累积的原始 counts（取走后清零）。
    /// 返回 nil 表示这一帧没有任何原始报告。
    ///
    /// 其它设备的残留一并清零：不同设备的 counts 单位不同，
    /// 合并相加等于把两种货币混在一张账单里（换算出必然错）。
    func takePendingCounts() -> CGPoint? {
        guard let key = lastActiveKey, var st = states[key] else { return nil }
        let x = st.pendingX, y = st.pendingY
        st.pendingX = 0
        st.pendingY = 0
        states[key] = st
        for k in states.keys where k != key {
            states[k]?.pendingX = 0
            states[k]?.pendingY = 0
        }
        takenKey = key
        guard x != 0 || y != 0 else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// 把 counts 换算成屏幕逻辑点。未完成标定时返回 nil（调用方应退回旧逻辑）。
    func points(fromCounts c: CGPoint) -> CGPoint? {
        guard let key = takenKey ?? lastActiveKey, let st = states[key] else { return nil }
        let k = ppc(for: st)
        guard k > 0 else { return nil }
        return CGPoint(x: c.x * k, y: c.y * k)
    }

    /// 丢弃累积值（刚做过 warp 等场景，避免把补偿量当用户输入）。
    func discardPending() {
        for k in states.keys {
            states[k]?.pendingX = 0
            states[k]?.pendingY = 0
        }
    }

    /// 用「本机自由移动」时的（实际屏幕点数, 原始 counts）喂标定。
    ///
    /// 只在**未控制远端**时调用：那时光标没有被钳在边缘、也没有被改写坐标，
    /// location 差分是真实的屏幕位移，才能和 counts 对上。
    /// 标定用「时间窗口累计」，不是逐帧配对。
    ///
    /// 逐帧配对会被**事件合并**破坏：macOS 可能把多个 HID 报告合成一个
    /// `mouseMoved`，此时单帧的 counts 是多个报告之和、而 locΔ 只有一帧的量，
    /// 算出的比例会系统性偏小（远端表现为「越来越慢」）。
    /// 改成 250ms 窗口内 Σ点数 / Σcounts，不管中间怎么合并，总量必然对得上。
    private var accPoints = 0.0
    private var accCounts = 0.0
    private var accStart = CFAbsoluteTimeGetCurrent()

    func noteLocalMotion(points: CGPoint, counts: CGPoint) {
        let p = max(abs(points.x), abs(points.y))
        let c = max(abs(counts.x), abs(counts.y))
        guard p >= 0.5, c >= 0.5 else { return }
        accPoints += p
        accCounts += c

        let now = CFAbsoluteTimeGetCurrent()
        let dt = now - accStart
        guard dt >= 0.25 else { return }
        defer {
            accPoints = 0
            accCounts = 0
            accStart = now
        }
        guard accCounts >= 6, accPoints >= 6 else { return }

        let ratio = accPoints / accCounts
        // 明显不合理的比例（拔插瞬间、设备切换、warp 混入）不进标定
        guard ratio > 0.005, ratio < 50 else { return }

        // ★ 样本必须记到「这批 counts 的来源设备」上（takenKey 由 takePendingCounts 设定）。
        //   记错设备 = 鼠标的样本污染触控板的比例，反之亦然。
        guard let key = takenKey, var st = states[key] else { return }

        let speed = accPoints / dt            // 点/秒
        let bucket = speed < 400 ? 0 : (speed < 1600 ? 1 : 2)
        st.buckets[bucket].append(ratio)
        if st.buckets[bucket].count > 80 { st.buckets[bucket].removeFirst() }

        // 每攒够 10 个中速样本就落盘一次：下次冷启动直接沿用，不必再「先晃 5 秒」。
        if st.buckets[1].count >= 8, st.buckets[1].count % 10 == 0 {
            let v = ppc(for: st)
            if v > 0.005, v < 50 {
                st.savedPPC = v
                UserDefaults.standard.set(v, forKey: Self.calibKey(isBuiltin: st.isBuiltin))
            }
        }

        // 前几次收敛过程写进日志：标定值是远端手感唯一的依据，
        // 出问题时必须能一眼看出它是「还没样本」还是「算出了离谱的比例」。
        if st.calibLogs < 4, st.buckets[1].count >= 10, st.buckets[1].count % 10 == 0 {
            st.calibLogs += 1
            let summary = String(format: "标定 %.3f（%@：慢%.2f/%d 中%.2f/%d 快%.2f/%d）",
                                 ppc(for: st), st.name,
                                 st.buckets[0].isEmpty ? 0 : median(st.buckets[0]), st.buckets[0].count,
                                 st.buckets[1].isEmpty ? 0 : median(st.buckets[1]), st.buckets[1].count,
                                 st.buckets[2].isEmpty ? 0 : median(st.buckets[2]), st.buckets[2].count)
            log?("[MWB] \(summary)")
        }

        states[key] = st
    }

    // MARK: - IOHID 回调

    /// 落盘键：内建触控板与鼠标各一份，互不污染。
    private static func calibKey(isBuiltin: Bool) -> String {
        isBuiltin ? "rawHIDCalib.trackpad" : "rawHIDCalib"
    }

    private func deviceKey(_ device: IOHIDDevice) -> String {
        let loc = (IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? Int) ?? 0
        let vendor = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int) ?? 0
        let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int) ?? 0
        let product = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "?"
        return "\(vendor):\(pid):\(loc):\(product)"
    }

    private func isBuiltin(_ device: IOHIDDevice) -> Bool {
        let transport = (IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String) ?? ""
        let product = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? ""
        let builtInFlag = (IOHIDDeviceGetProperty(device, "Built-In" as CFString) as? Int) ?? 0
        return transport == "SPI" || builtInFlag == 1
            || product.lowercased().contains("internal")
    }

    private func handle(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        guard IOHIDElementGetUsagePage(element) == 0x01 else { return }
        let usage = IOHIDElementGetUsage(element)
        guard usage == 0x30 || usage == 0x31 else { return }   // GenericDesktop X / Y

        let device = IOHIDElementGetDevice(element)
        guard accept(device) else { return }

        let key = deviceKey(device)
        let fresh = (states[key] == nil)
        var st = states[key] ?? DeviceState()
        if fresh {
            st.name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "?"
            st.isBuiltin = isBuiltin(device)
            // 载入该设备上次学到的比例：冷启动即可用。
            if let v = UserDefaults.standard.object(forKey: Self.calibKey(isBuiltin: st.isBuiltin)) as? Double,
               v > 0.005, v < 50 {
                st.savedPPC = v
            }
        }

        let v = Double(IOHIDValueGetIntegerValue(value))
        if usage == 0x30 { st.pendingX += v } else { st.pendingY += v }
        st.lastInputAt = CFAbsoluteTimeGetCurrent()
        st.reports += 1
        reportCount += 1

        // 长时间没人消费（例如整段时间都在本机模式且没人取值）时防止累积爆炸：
        // 超过一整屏的量已无意义，直接丢弃，避免某帧突然把远端光标甩飞。
        if abs(st.pendingX) > 20000 || abs(st.pendingY) > 20000 {
            st.pendingX = 0
            st.pendingY = 0
        }
        states[key] = st

        if lastActiveKey != key {
            lastActiveKey = key
            deviceName = st.name
            let tag = st.isBuiltin ? "内建" : "外接"
            let ppcText = st.savedPPC > 0 ? String(format: "，沿用标定 %.3f", st.savedPPC)
                                          : "，待标定"
            log?("[MWB] 原始位移源活跃设备 → \(st.name)（\(tag)\(ppcText)）")
        }
    }

    private func accept(_ device: IOHIDDevice) -> Bool {
        let usagePage = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int) ?? 0
        let usage = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int) ?? 0
        guard usagePage == 0x01, usage == 0x02 else { return false }   // 只认 Mouse

        guard !acceptInternalDevices else { return true }
        return !isBuiltin(device)
    }

    private func median(_ a: [Double]) -> Double {
        guard !a.isEmpty else { return 0 }
        let s = a.sorted()
        return s[s.count / 2]
    }
}
