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
/// ## 线程模型
///
/// 必须 schedule 到**捕获线程自己的 RunLoop**（`InputController.captureRunLoop`）。
/// 这样所有读写都在同一个线程上，不需要任何锁 —— 与 `handleMouseMoved` 的调用线程一致。
final class RawPointerSource {

    // MARK: - 配置

    /// 是否接受内建指针设备（内置触控板等）。
    /// 默认 false：只采纳外接指针，避免手掌误触驱动远端光标。
    var acceptInternalDevices = false

    /// 日志出口（由 InputController 注入，复用它的 onDiagnostic 通道）。
    var log: ((String) -> Void)?

    // MARK: - 运行状态

    private var manager: IOHIDManager?
    private var isRunning = false
    private(set) var deviceName: String = ""

    /// 累积的原始位移（counts）。只在捕获线程读写。
    private var pendingX: Double = 0
    private var pendingY: Double = 0
    private var lastInputAt: CFAbsoluteTime = 0
    /// 累计收到的报告条数（诊断用）。
    private(set) var reportCount: Int = 0

    /// 最近一次收到原始报告距今的秒数；从未收到时返回 .infinity。
    var secondsSinceLastInput: Double {
        guard lastInputAt > 0 else { return .infinity }
        return CFAbsoluteTimeGetCurrent() - lastInputAt
    }

    // MARK: - 标定：counts → 屏幕逻辑点

    /// counts 与屏幕逻辑点不是固定比例：系统加速度会让同一 counts 在不同速度下
    /// 产生不同的点数。所以按速度分三桶分别统计，远端取「中速桶」的中位数 ——
    /// 那是最接近日常拨动速度的区间。
    private var buckets: [[Double]] = [[], [], []]
    private let bucketLimit = 80
    private var calibLogs = 0
    /// 上次运行学到的比例。冷启动时先用它，等新样本够了再被覆盖 ——
    /// 否则每次重启 App 都要先在本机晃 5 秒才敢跨屏（期间 pointsPerCount==0 会退回 locΔ）。
    private var savedPointsPerCount = 0.0
    private let calibKey = "rawHIDCalib"

    /// 每 1 count 对应多少屏幕逻辑点。0 = 尚未标定出来。
    var pointsPerCount: Double {
        if buckets[1].count >= 8 { return median(buckets[1]) }
        let all = buckets[0] + buckets[1] + buckets[2]
        if all.count >= 6 { return median(all) }
        // 冷启动兜底：用上次落盘的值，避免「刚打开就必须先晃鼠标」。
        return savedPointsPerCount
    }

    var calibrationSummary: String {
        let p = pointsPerCount
        let slow = buckets[0].isEmpty ? 0 : median(buckets[0])
        let mid = buckets[1].isEmpty ? 0 : median(buckets[1])
        let fast = buckets[2].isEmpty ? 0 : median(buckets[2])
        // 三档分别打出来：快档明显大于慢档 = 系统加速度强。
        // 远端如果只用中速值，快拨时就会「比本机慢」—— 这正是「偏慢」的来源。
        return String(format: "标定 %.3f（慢%.2f/%d 中%.2f/%d 快%.2f/%d）",
                      p, slow, buckets[0].count, mid, buckets[1].count, fast, buckets[2].count)
    }

    // MARK: - 生命周期

    /// 必须在**将要运行该 RunLoop 的线程**上调用。
    @discardableResult
    func start(runLoop: CFRunLoop) -> Bool {
        guard !isRunning else { return true }

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // nil = 匹配全部 HID 设备，在回调里按 usagePage/usage 精确过滤。
        // 不用 matching 限定 GenericDesktop：部分接收器把鼠标声明在复合设备下，
        // 限定过窄会漏掉。回调里过滤的成本只有几十纳秒。
        IOHIDManagerSetDeviceMatching(mgr, nil)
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
        // 载入上次学到的比例：冷启动即可用，不必先在本机晃鼠标。
        if let v = UserDefaults.standard.object(forKey: calibKey) as? Double, v > 0.005, v < 50 {
            savedPointsPerCount = v
        }
        log?("[MWB] 原始位移源已启动（IOHIDManager，旁路 CGEvent delta）"
             + (savedPointsPerCount > 0
                ? String(format: "，沿用上次标定 %.3f", savedPointsPerCount) : ""))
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
        pendingX = 0
        pendingY = 0
    }

    // MARK: - 取值

    /// 取走自上次调用以来累积的原始 counts（取走后清零）。
    /// 返回 nil 表示这一帧没有任何原始报告。
    func takePendingCounts() -> CGPoint? {
        let x = pendingX, y = pendingY
        pendingX = 0
        pendingY = 0
        guard x != 0 || y != 0 else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// 把 counts 换算成屏幕逻辑点。未完成标定时返回 nil（调用方应退回旧逻辑）。
    func points(fromCounts c: CGPoint) -> CGPoint? {
        let k = pointsPerCount
        guard k > 0 else { return nil }
        return CGPoint(x: c.x * k, y: c.y * k)
    }

    /// 丢弃累积值（刚做过 warp 等场景，避免把补偿量当用户输入）。
    func discardPending() {
        pendingX = 0
        pendingY = 0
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

        let speed = accPoints / dt            // 点/秒
        let bucket = speed < 400 ? 0 : (speed < 1600 ? 1 : 2)
        buckets[bucket].append(ratio)
        if buckets[bucket].count > bucketLimit { buckets[bucket].removeFirst() }

        // 每攒够 10 个中速样本就落盘一次：下次冷启动直接沿用，不必再「先晃 5 秒」。
        if buckets[1].count >= 8, buckets[1].count % 10 == 0 {
            let v = pointsPerCount
            if v > 0.005, v < 50 {
                savedPointsPerCount = v
                UserDefaults.standard.set(v, forKey: calibKey)
            }
        }

        // 前几次收敛过程写进日志：标定值是远端手感唯一的依据，
        // 出问题时必须能一眼看出它是「还没样本」还是「算出了离谱的比例」。
        if calibLogs < 4, buckets[1].count >= 10, buckets[1].count % 10 == 0 {
            calibLogs += 1
            log?("[MWB] \(calibrationSummary)")
        }
    }

    // MARK: - IOHID 回调

    private func handle(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        guard IOHIDElementGetUsagePage(element) == 0x01 else { return }
        let usage = IOHIDElementGetUsage(element)
        guard usage == 0x30 || usage == 0x31 else { return }   // GenericDesktop X / Y

        let device = IOHIDElementGetDevice(element)
        guard accept(device) else { return }

        if deviceName.isEmpty {
            deviceName = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "?"
            log?("[MWB] 原始位移源绑定设备：\(deviceName)")
        }

        let v = Double(IOHIDValueGetIntegerValue(value))
        if usage == 0x30 { pendingX += v } else { pendingY += v }
        lastInputAt = CFAbsoluteTimeGetCurrent()
        reportCount += 1

        // 长时间没人消费（例如整段时间都在本机模式且没人取值）时防止累积爆炸：
        // 超过一整屏的量已无意义，直接丢弃，避免某帧突然把远端光标甩飞。
        if abs(pendingX) > 20000 || abs(pendingY) > 20000 {
            pendingX = 0
            pendingY = 0
        }
    }

    private func accept(_ device: IOHIDDevice) -> Bool {
        let usagePage = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int) ?? 0
        let usage = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int) ?? 0
        guard usagePage == 0x01, usage == 0x02 else { return false }   // 只认 Mouse

        guard !acceptInternalDevices else { return true }
        let product = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? ""
        let transport = (IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String) ?? ""
        let isInternal = transport == "SPI" || product.lowercased().contains("internal")
        return !isInternal
    }

    private func median(_ a: [Double]) -> Double {
        guard !a.isEmpty else { return 0 }
        let s = a.sorted()
        return s[s.count / 2]
    }
}
