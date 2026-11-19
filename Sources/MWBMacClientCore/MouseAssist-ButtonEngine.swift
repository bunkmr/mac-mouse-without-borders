import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

/// 通过 CGEventTap 识别中键与自定义按键，并执行映射动作。
final class ButtonEngine {

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var settings: AppSettings
    private let settingsLock = NSLock()
    /// 需要吞掉的按下（动作已执行，阻止原始点击传到系统）
    private var suppressedButtons: Set<Int> = []
    private let suppressedLock = NSLock()

    /// 事件回环标记，避免自己发出的合成事件再次触发 tap
    private static let syntheticMarker: Int64 = 0x545241_42414C4C  // "TRABALL"

    private var onButtonDetected: ((Int, ButtonAction) -> Void)?

    // MARK: 事件级改写用到的状态
    //
    // 这些状态全部**只在主线程的 tap 回调里**访问（tap 挂的是主 RunLoop），
    // 所以不需要额外的锁。

    /// 上一次「我们发出去」的光标位置。用于判断这一帧的原始位移——
    /// 注意基线必须是**输出位置**而不是输入位置：事件被改写后，系统光标停在
    /// 我们给的新位置上，下一帧的原始位移是相对它计算的。
    private var curveLastOutput: CGPoint?
    /// 小数累积器：慢速拨动时单帧位移可能不足 1 点，取整会把它抹成 0，
    /// 必须把余数累积到下一帧，否则「慢拨」会完全没反应。
    private var curveAccX: Double = 0
    private var curveAccY: Double = 0
    /// 平滑后的移动速度（点/毫秒），供渐进曲线使用
    private var curveSmoothSpeed: Double = 0
    private var curveLastTimestamp: UInt64 = 0

    /// 滚轮的小数累积器（垂直 / 水平）
    private var scrollAccY: Double = 0
    private var scrollAccX: Double = 0

    /// 当前 tap 是否需要监听移动 / 滚动事件（用于按需重建 tap，避免无谓开销）
    private var wantsMoveEvents = false
    private var wantsScrollEvents = false

    /// 滚轮改写回调（给菜单栏显示状态用，做了节流）
    var onScrollAdjusted: (() -> Void)?

    /// 是否正处于「控制远端」状态。
    ///
    /// 【为什么必须让路】跨屏到 Windows 时，本机光标被钉在锚点、事件位移也被清零：
    ///   · 曲线改写的基线是「上次输出位置」，此时读到的是锚点，算出来的位移毫无意义；
    ///   · 远端位移已由 HID 原始数据 + 标定单独驱动，这里再改写只会和锁定打架。
    /// 返回 true 时本引擎对所有事件直接放行，一个字节都不改。
    var isRemoteActive: (() -> Bool)?

    private var lastScrollNotify: CFAbsoluteTime = 0

    /// 上一次 start() 失败的原因（用来在菜单/设置里如实告诉用户，
    /// 而不是「点了没反应」）。典型就是缺少辅助功能权限。
    private(set) var lastStartError: String?

    init(settings: AppSettings) {
        self.settings = settings
    }

    func updateSettings(_ newSettings: AppSettings) {
        settingsLock.lock()
        settings = newSettings
        let needMove = newSettings.pointerCurve.requiresEventRewriting
        let needScroll = newSettings.scrollEnabled
        let maskChanged = (needMove != wantsMoveEvents) || (needScroll != wantsScrollEvents)
        wantsMoveEvents = needMove
        wantsScrollEvents = needScroll
        settingsLock.unlock()

        // 掩码变了必须重建 tap（CGEventTap 的 eventsOfInterest 不能事后修改）。
        // 用户没开曲线/滚轮时就不监听移动事件，避免每次鼠标移动都白跑一趟回调。
        if maskChanged && isRunning { restart() }
    }

    func setCallback(_ callback: @escaping (Int, ButtonAction) -> Void) {
        onButtonDetected = callback
    }

    var isRunning: Bool { eventTap != nil }

    // MARK: - 生命周期

    func start() {
        guard eventTap == nil else { return }

        // ★ 不订阅 otherMouseDown / otherMouseUp。
        //   按键映射统一由 MWB 那一套负责（它已支持「点按/按住滚动/按住拖动」
        //   × 「本机/远端」六种组合）。两个引擎同时接管同一批按键，会让一次
        //   按键触发两个动作 —— 这是整合里最容易踩、也最难查的坑，所以直接不接管。
        var mask: CGEventMask = 0

        // 指针曲线：需要接管移动与拖拽事件（拖拽不接管会出现「拖动窗口时手感突变」）
        if wantsMoveEvents {
            mask |= (1 << CGEventType.mouseMoved.rawValue)
            mask |= (1 << CGEventType.leftMouseDragged.rawValue)
            mask |= (1 << CGEventType.rightMouseDragged.rawValue)
            mask |= (1 << CGEventType.otherMouseDragged.rawValue)
        }
        // 滚轮速度 / 反向
        if wantsScrollEvents {
            mask |= (1 << CGEventType.scrollWheel.rawValue)
        }

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let engine = Unmanaged<ButtonEngine>.fromOpaque(info).takeUnretainedValue()
                return engine.handle(type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            // 最常见的原因是缺少「辅助功能」授权。把原因留下来，
            // 由上层显示在菜单/设置里，避免用户面对一个静默失效的开关。
            lastStartError = AXIsProcessTrusted()
                ? "事件监听创建失败（系统拒绝）"
                : "缺少辅助功能权限"
            NSLog("[TrackballAssist] CGEventTap 创建失败: \(lastStartError ?? "")")
            return
        }

        lastStartError = nil
        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let source = runLoopSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func stop() {
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        runLoopSource = nil
        eventTap = nil
        suppressedLock.lock(); suppressedButtons.removeAll(); suppressedLock.unlock()
    }

    func restart() {
        stop()
        start()
    }

    // MARK: - 事件处理

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // tap 被系统禁用（超时/用户输入），自动恢复
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        // 合成事件直接放行，避免回环
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticMarker {
            return Unmanaged.passUnretained(event)
        }

        settingsLock.lock()
        let current = settings
        settingsLock.unlock()
        guard current.isEnabled else { return Unmanaged.passUnretained(event) }

        // 控制远端期间全面让路（原因见 isRemoteActive 的注释）。
        if isRemoteActive?() == true { return Unmanaged.passUnretained(event) }

        switch type {
        case .scrollWheel:
            return handleScroll(event: event, settings: current)

        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return handleMove(event: event, settings: current)

        case .otherMouseDown:
            // ⚠️ 当前**不可达**：`start()` 的掩码里没有 otherMouseDown/Up（见那里的注释）。
            // 保留这段只是为了「万一将来要把按键交回本引擎」时有现成实现可接，
            // 但它真正生效的前提是把掩码加回去 —— 而那会立刻与 MWB 的
            // `mouseButtonBindings` 抢同一批按键，一次按下触发两个动作。
            // 若要接手，**必须先关掉 MWB 的按键绑定**，二者只能存在一个。
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            // 中键受 interceptMiddleClick 开关控制
            if button == 2 && !current.interceptMiddleClick {
                return Unmanaged.passUnretained(event)
            }
            guard let mapping = current.buttonMappings.first(where: { $0.buttonNumber == button }) else {
                return Unmanaged.passUnretained(event)
            }
            onButtonDetected?(button, mapping.action)
            return perform(mapping.action, button: button, event: event)

        case .otherMouseUp:
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            suppressedLock.lock()
            let suppressed = suppressedButtons.remove(button) != nil
            suppressedLock.unlock()
            return suppressed ? nil : Unmanaged.passUnretained(event)

        case .leftMouseDown, .leftMouseUp:
            // 左右键不干预，直接放行
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// 执行动作。返回 nil 表示吞掉原始事件；返回 event 表示放行。
    private func perform(_ action: ButtonAction, button: Int, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch action {
        case .none:
            suppressedLock.lock(); suppressedButtons.insert(button); suppressedLock.unlock()
            return nil

        case .middleClick:
            // 保持系统默认中键行为，放行
            return Unmanaged.passUnretained(event)

        case .back, .forward, .copy, .paste:
            postShortcut(action)
            suppressedLock.lock(); suppressedButtons.insert(button); suppressedLock.unlock()
            return nil

        case .missionControl:
            // 系统默认快捷键：⌃↑（Control + 上箭头，keyCode 126）。
            // 之前发的是 F3（131），但 F3 在笔记本/带 Touch Bar 的机器上默认被
            // 当作标准功能键处理，不带 fn 标志时根本触发不了调度中心。
            postKey(code: 126, flags: [.maskControl])
            suppressedLock.lock(); suppressedButtons.insert(button); suppressedLock.unlock()
            return nil

        case .showDesktop:
            // 系统默认快捷键：F11（keyCode 103），且必须带 fn 修饰（.maskSecondaryFn），
            // 否则会被当成普通功能键。之前用 ⌘F3 是错的——那不是"显示桌面"。
            postKey(code: 103, flags: [.maskSecondaryFn])
            suppressedLock.lock(); suppressedButtons.insert(button); suppressedLock.unlock()
            return nil
        }
    }

    // MARK: - 指针曲线（事件级改写）

    /// 线性 / 渐进曲线的实现。
    ///
    /// 做法：读这一帧的原始位移 → 按策略算增益 → 把事件的位置字段改写到
    /// `上次输出位置 + 加权位移`。系统随后就按新位置摆放光标。
    ///
    /// 为什么基线用「上次输出位置」：事件被改写后光标停在我们给的位置上，
    /// 下一帧的硬件位移是相对**那个位置**叠加的。若拿事件原始位置做基线，
    /// 每一帧都会把上一帧的放大再放大一次，几帧内光标就飞出去了。
    private func handleMove(event: CGEvent, settings: AppSettings) -> Unmanaged<CGEvent>? {
        let curve = settings.pointerCurve
        guard curve.requiresEventRewriting else {
            resetCurveState()
            return Unmanaged.passUnretained(event)
        }

        let inLoc = event.location
        guard inLoc.x.isFinite, inLoc.y.isFinite else {
            return Unmanaged.passUnretained(event)
        }

        // 第一帧只做记录，不改写——此时还没有可用的基线
        guard let lastOut = curveLastOutput else {
            curveLastOutput = inLoc
            curveAccX = 0
            curveAccY = 0
            curveSmoothSpeed = 0
            curveLastTimestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            return Unmanaged.passUnretained(event)
        }

        let rawX = inLoc.x - lastOut.x
        let rawY = inLoc.y - lastOut.y

        // 外部干预检测：别的工具 warped 光标、切换空间、撞到屏幕边缘被系统夹紧时，
        // 位置差会和事件自带的 delta 对不上。这时按位置差放大就会算出飞掉的位移，
        // 正确做法是丢掉基线、原样放行这一帧。
        let evX = Double(event.getIntegerValueField(.mouseEventDeltaX))
        let evY = Double(event.getIntegerValueField(.mouseEventDeltaY))
        if abs(rawX - evX) > 3 || abs(rawY - evY) > 3 {
            curveLastOutput = inLoc
            curveAccX = 0
            curveAccY = 0
            curveSmoothSpeed = 0
            curveLastTimestamp = 0
            return Unmanaged.passUnretained(event)
        }

        // 单帧位移异常大（跨屏拖动、睡眠唤醒后的第一帧）→ 放行并重置
        if !rawX.isFinite || !rawY.isFinite || abs(rawX) > 400 || abs(rawY) > 400 {
            curveLastOutput = inLoc
            curveAccX = 0
            curveAccY = 0
            curveSmoothSpeed = 0
            curveLastTimestamp = 0
            return Unmanaged.passUnretained(event)
        }

        let gain = curveGain(rawX: rawX, rawY: rawY, curve: curve, settings: settings)

        // 小数累积：慢拨时单帧不足 1 点，直接取整会被抹成 0，表现为「慢拨没反应」
        curveAccX += rawX * gain
        curveAccY += rawY * gain
        var outX = curveAccX.rounded(.towardZero)
        var outY = curveAccY.rounded(.towardZero)
        curveAccX -= outX
        curveAccY -= outY

        // 硬保护：单帧输出不得超过输入的 6 倍。即使配置被写成极端值，
        // 也不至于出现「一动就跨半屏」的事故体感。
        let limitX = abs(rawX) * 6 + 2
        let limitY = abs(rawY) * 6 + 2
        outX = min(max(outX, -limitX), limitX)
        outY = min(max(outY, -limitY), limitY)

        if outX == 0 && outY == 0 {
            // 位移还压在累积器里，光标原地不动
            event.location = lastOut
            event.setIntegerValueField(.mouseEventDeltaX, value: 0)
            event.setIntegerValueField(.mouseEventDeltaY, value: 0)
            curveLastOutput = lastOut
            return Unmanaged.passUnretained(event)
        }

        let target = CGPoint(x: lastOut.x + outX, y: lastOut.y + outY)
        event.location = target
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(outX))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(outY))
        curveLastOutput = target
        return Unmanaged.passUnretained(event)
    }

    private func curveGain(rawX: Double, rawY: Double, curve: PointerCurve, settings: AppSettings) -> Double {
        switch curve {
        case .system:
            return 1
        case .linear:
            return settings.linearGain
        case .progressive:
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let dtMs: Double
            if curveLastTimestamp == 0 {
                dtMs = 8   // 鼠标普遍 125Hz 上报，首帧先按 8ms 估
            } else {
                dtMs = Double(now &- curveLastTimestamp) / 1_000_000
            }
            curveLastTimestamp = now

            // 夹紧 dt：暂停后第一帧的 dt 可能是几百 ms，会算出"极慢"从而误判为慢拨
            let dt = min(max(dtMs, 1), 80)
            let dist = (rawX * rawX + rawY * rawY).squareRoot()
            let speed = dist / dt   // 点/毫秒

            // 低通滤波，避免单帧抖动让增益忽大忽小
            curveSmoothSpeed = curveSmoothSpeed * 0.6 + speed * 0.4

            // 0.6 点/ms 以下视为慢拨（保持 1:1 保精度），6 点/ms 以上视为满增益。
            // 这两个参考值是按本机 400 CPI 标定的量级，不对外暴露。
            let slowRef = 0.6
            let fastRef = 6.0
            let n = min(max((curveSmoothSpeed - slowRef) / (fastRef - slowRef), 0), 1)
            let shaped = pow(n, settings.progressiveExponent)
            return 1 + (settings.progressiveMaxGain - 1) * shaped
        }
    }

    /// 诊断日志。默认关闭，只有 `defaults write com.trackball.assist TrackballAssist.debugLog -bool true`
    /// 时才会写 /tmp/trackball-assist-debug.log。
    /// 用文件而不是 NSLog：从系统统一日志里捞自定义进程的输出在受限环境下经常拿不到，
    /// 而滚轮改写「有没有真的发生」只能靠这种打点确认。
    private func debugLog(_ message: String) {
        guard UserDefaults.standard.bool(forKey: "TrackballAssist.debugLog") else { return }
        let line = "\(Date()) \(message)\n"
        let url = URL(fileURLWithPath: "/tmp/trackball-assist-debug.log")
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    private func resetCurveState() {        curveLastOutput = nil
        curveAccX = 0
        curveAccY = 0
        curveSmoothSpeed = 0
        curveLastTimestamp = 0
    }

    // MARK: - 滚轮速度 / 反向

    private enum ScrollAxis { case vertical, horizontal }

    private func handleScroll(event: CGEvent, settings: AppSettings) -> Unmanaged<CGEvent>? {
        guard settings.scrollEnabled else { return Unmanaged.passUnretained(event) }

        // 连续型事件来自触控板（或高精度滚轮）。默认不碰，避免把触控板的
        // 惯性滚动一起改掉——那不是用户想要的效果。
        let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        if continuous && !settings.scrollAffectsTrackpad {
            return Unmanaged.passUnretained(event)
        }

        let speed = min(max(settings.scrollSpeed, 0.2), 3.0)
        let dirY = settings.scrollReverseVertical ? -1.0 : 1.0
        let dirX = settings.scrollReverseHorizontal ? -1.0 : 1.0

        var adjusted = false
        var detail = ""

        if let baseY = baseScrollDelta(event, axis: .vertical) {
            let scaled = baseY * speed * dirY
            writeScroll(event, axis: .vertical, scaled: scaled, continuous: continuous)
            adjusted = adjusted || scaled != baseY
            detail += "V:\(String(format: "%.3f", baseY))→\(String(format: "%.3f", scaled)) "
        }
        if let baseX = baseScrollDelta(event, axis: .horizontal) {
            let scaled = baseX * speed * dirX
            writeScroll(event, axis: .horizontal, scaled: scaled, continuous: continuous)
            adjusted = adjusted || scaled != baseX
            detail += "H:\(String(format: "%.3f", baseX))→\(String(format: "%.3f", scaled)) "
        }

        if adjusted, let notify = onScrollAdjusted {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastScrollNotify > 0.5 {
                lastScrollNotify = now
                notify()
                debugLog("滚轮改写 ×\(speed) 反向V=\(settings.scrollReverseVertical) 连续=\(continuous) \(detail)")
            }
        }
        return Unmanaged.passUnretained(event)
    }

    /// 取该轴的原始位移。基准优先 16.16 定点（外接滚轮一定有此字段且精度最高），
    /// 其次 point delta，最后才是行 delta。三者都可能为 0（纯水平滚动时垂直轴为 0）。
    private func baseScrollDelta(_ event: CGEvent, axis: ScrollAxis) -> Double? {
        let fpField: CGEventField = axis == .vertical
            ? .scrollWheelEventFixedPtDeltaAxis1 : .scrollWheelEventFixedPtDeltaAxis2
        let ptField: CGEventField = axis == .vertical
            ? .scrollWheelEventPointDeltaAxis1 : .scrollWheelEventPointDeltaAxis2
        let lineField: CGEventField = axis == .vertical
            ? .scrollWheelEventDeltaAxis1 : .scrollWheelEventDeltaAxis2

        let fp = event.getIntegerValueField(fpField)
        if fp != 0 { return Double(fp) / 65536.0 }
        let pt = event.getIntegerValueField(ptField)
        if pt != 0 { return Double(pt) }
        let line = event.getIntegerValueField(lineField)
        if line != 0 { return Double(line) }
        return nil
    }

    private func writeScroll(_ event: CGEvent, axis: ScrollAxis, scaled: Double, continuous: Bool) {
        // 离散滚轮（外接鼠标）用累积器：0.5 倍速时单次滚轮刻度不足 1 行，
        // 直接取整会得到 0 —— 用户会以为「速度调慢后滚轮失效了」。
        // 定点字段保留小数，所以拖动手感靠它；整数行字段靠累积器补齐。
        let point: Int64
        if continuous {
            point = Int64(scaled.rounded())
        } else {
            var acc = axis == .vertical ? scrollAccY : scrollAccX
            acc += scaled
            let out = acc.rounded(.towardZero)
            acc -= out
            if axis == .vertical { scrollAccY = acc } else { scrollAccX = acc }
            point = Int64(out)
        }
        let fixedPt = Int64((scaled * 65536).rounded())

        switch axis {
        case .vertical:
            event.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1, value: fixedPt)
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: point)
            event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: point)
        case .horizontal:
            event.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis2, value: fixedPt)
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: point)
            event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: point)
        }
    }

    // MARK: - 合成事件

    private func postShortcut(_ action: ButtonAction) {
        switch action {
        case .back:    postKey(code: 33, flags: [.maskCommand])          // ⌘[
        case .forward: postKey(code: 30, flags: [.maskCommand])          // ⌘]
        case .copy:    postKey(code: 8, flags: [.maskCommand])           // ⌘C
        case .paste:   postKey(code: 9, flags: [.maskCommand])           // ⌘V
        default: break
        }
    }

    private func postKey(code: CGKeyCode, flags: CGEventFlags) {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticMarker)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticMarker)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
