import Foundation
import IOKit
import IOKit.hid
import ApplicationServices

/// 封装 IOKit：读写 macOS 指针的核心参数。
///
/// 本机 macOS 15 实测的关键结论（踩过的坑，勿再犯）：
///  1. **加速度必须写在「IOHIDSystem 参数连接」上**，key = `HIDMouseAcceleration`，16.16 定点数。
///     写到「鼠标 HID 服务的 HIDPointerAcceleration」上**不会生效**——系统实际读取的是
///     IOHIDSystem 参数层。之前的实现写错了层，导致：
///       · 设备层显示 0.6875（看起来"已恢复"），系统层却仍是 3.0
///       · 用户侧表现为"轻拨一下指针直接飞到屏幕四角"，看起来像光标消失
///  2. **灵敏度**同样走 IOHIDSystem 参数连接，key = `HIDPointerResolution`，普通 Double
///     （数值越小指针越快），系统默认 600。
///  3. 系统默认加速度 = 45056 raw = 0.6875。安全范围约 0.2 ~ 2.5，超过 4 就会"一拨就飞"。
final class HIDController {

    struct MouseDevice {
        let name: String
        let vendorID: Int
        let productID: Int
    }

    struct ApplyResult {
        let resolutionOK: Bool
        let accelerationOK: Bool
        var ok: Bool { resolutionOK && accelerationOK }
    }

    private static let fixedDivisor = 65_536.0

    /// 加速度候选 key：优先 macOS 实际生效的鼠标加速参数，回退到通用指针加速度。
    private static let accelerationKeys = ["HIDMouseAcceleration", "HIDPointerAcceleration"]

    private let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)

    /// IOHIDSystem 参数连接句柄（分辨率与加速度都通过它读写，全局生效）
    private var systemHandle: NXEventHandle = 0

    private var originalResolution: Double?
    private var originalAcceleration: Double?

    /// 启动时这两个参数在 IOHIDSystem 层是否**真的存在**。
    ///
    /// 这一点很关键：在从未被任何工具改过的机器上，`HIDPointerResolution`
    /// 可能根本不存在（`IOHIDCopyCFTypeParameter` 返回失败，系统用它内部的
    /// 默认值）。如果不管三七二十一在退出时"写回一个默认值"，那就等于给系统
    /// 永久塞进一个我们自己编的数——这不是「还原原始设置」，而是「留下残留」。
    /// 正确做法：原本没有的，退出时清掉它。
    ///
    /// ★ 必须是 Optional：`nil` 表示「本进程从未记录过原始状态」。
    ///   这种情况下**绝不能做任何清理动作**。
    ///   踩过的坑：用 Bool 初值 false 表示"原本不存在"，结果「设置里是停用状态」
    ///   启动时直接调 `restoreOriginals()`、从未 capture 过，于是把分辨率与
    ///   加速度统统写成了 CFNull（kCFNull），系统参数层变成非数值类型，
    ///   指针行为彻底异常。
    private var resolutionExistedAtCapture: Bool?
    private var accelerationExistedAtCapture: Bool?

    // MARK: - 设备发现

    /// 枚举「外接」鼠标/轨迹球，排除内建触控板与 Magic Mouse。
    func discoverMice() -> [MouseDevice] {
        let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] ?? []
        var result: [MouseDevice] = []
        for service in services {
            let isMouse = IOHIDServiceClientConformsTo(
                service, UInt32(kHIDPage_GenericDesktop), UInt32(kHIDUsage_GD_Mouse)) == 1
            guard isMouse else { continue }

            let transport = stringProp(kIOHIDTransportKey as String, from: service) ?? ""
            let builtin = intProp(kIOHIDBuiltInKey as String, from: service) ?? 0
            let accelType = stringProp(kIOHIDPointerAccelerationTypeKey as String, from: service) ?? ""

            // 排除内建触控板（SPI / builtin）与其加速度类型
            if builtin == 1 || transport == "SPI" { continue }
            if accelType.contains("Trackpad") { continue }

            result.append(MouseDevice(
                name: stringProp(kIOHIDProductKey as String, from: service) ?? "未命名设备",
                vendorID: intProp(kIOHIDVendorIDKey as String, from: service) ?? 0,
                productID: intProp(kIOHIDProductIDKey as String, from: service) ?? 0))
        }
        return result
    }

    // MARK: - 备份 / 恢复

    /// 记录启动前的系统值，供退出时还原。
    /// 若读到的值本身不健康（例如加速度 0），则不采纳，直接以出厂默认作为还原目标。
    func captureOriginals() {
        ensureHandle()
        if originalResolution == nil {
            let current = readResolution()
            // 用显式的存在性判断，而不是"读不到就当不存在"——
            // 读失败也可能是句柄问题，那种情况下清理参数会造成事故。
            resolutionExistedAtCapture = paramExists("HIDPointerResolution")
            originalResolution = (current.flatMap { isSaneResolution($0) ? $0 : nil }) ?? Self.defaultResolution
        }
        if originalAcceleration == nil {
            let current = readAcceleration()
            accelerationExistedAtCapture = paramExists("HIDMouseAcceleration")
            originalAcceleration = (current.flatMap { isSaneAcceleration($0) ? $0 : nil }) ?? Self.defaultAcceleration
        }
    }

    /// 退出 / 停用时把系统设置还原到启动前的值。
    ///
    /// 重要：备份值本身可能是「上一轮污染留下的坏值」（例如上一次异常退出后系统里
    /// 还留着加速度 0）。因此还原前必须做健康检查，坏值一律回落到出厂默认，
    /// 绝不能原样写回去。
    @discardableResult
    func restoreOriginals() -> Bool {
        var ok = true

        // 只有「本进程真正记录过原始状态」时才动作。
        // 从未 capture 过（例如 App 一启动就是停用状态）时，系统里现在是什么就
        // 保持什么——我们没有能力"还原"一个从没读过的值，更不能凭空清参数。
        if let existed = resolutionExistedAtCapture {
            if existed, let res = originalResolution, isSaneResolution(res) {
                ok = writeResolution(res) && ok
            } else {
                // 原本不存在、或原值不健康：写回一个安全的默认值。
                // ★ 绝不能用 kCFNull 去「删除」这个键 —— 实测
                //   IOHIDSetCFTypeParameter(handle, key, kCFNull) 并不会删除键，
                //   而是把值变成一个非数值类型（CFTypeID=0x10）。系统参数层出现
                //   这种非数值时，指针行为会彻底异常，比"留下一个自定义值"糟糕得多。
                ok = writeResolution(Self.defaultResolution) && ok
            }
        }

        if let existed = accelerationExistedAtCapture {
            if existed, let acc = originalAcceleration, isSaneAcceleration(acc) {
                ok = writeAcceleration(acc) && ok
            } else {
                ok = writeAcceleration(Self.defaultAcceleration) && ok
            }
        }
        syncDeviceLayerAcceleration()

        originalResolution = nil
        originalAcceleration = nil
        resolutionExistedAtCapture = nil
        accelerationExistedAtCapture = nil
        closeHandle()
        return ok
    }

    /// 直接把给定值登记为「原始值」，不再去读系统当前值。
    ///
    /// 用途只有一个：**异常退出后的自愈**。此时系统里留的是上一次运行写进去的值，
    /// 而我们已经无从知道「App 从没跑过之前是什么」—— 把它读回来当原始值，
    /// 等于把脏值永久合法化（这正是用户基线被悄悄改掉的根因）。
    ///
    /// 登记什么值最合适？登记**用户当前配置**。理由：
    ///   · 若登记出厂值（600），恢复流程结束后用户一退出 App，指针就突然变慢 ——
    ///     一次崩溃换来一次手感突变，这比残留更难解释；
    ///   · 登记用户配置，则「运行中 = 退出后 = 用户习惯的速度」，
    ///     唯一的不完美只是那次崩溃前系统里也许不是这个值。
    func assumeOriginals(sensitivity: Double, acceleration: Double) {
        ensureHandle()
        resolutionExistedAtCapture = true
        accelerationExistedAtCapture = true
        originalResolution = clampedResolution(sensitivity)
        originalAcceleration = clampedAcceleration(acceleration)
    }

    // MARK: - 应用策略

    /// sensitivity    -> HIDPointerResolution（越小越快）
    /// acceleration   -> HIDMouseAcceleration（16.16 定点，越大"拨快滑快"越明显）
    @discardableResult
    func apply(sensitivity: Double, acceleration: Double) -> ApplyResult {
        captureOriginals()
        let resolutionOK = writeResolution(clampedResolution(sensitivity))
        let accelerationOK = writeAcceleration(clampedAcceleration(acceleration))
        return ApplyResult(resolutionOK: resolutionOK, accelerationOK: accelerationOK)
    }

    /// 读取当前实际生效的分辨率（CPI，用于 UI 回显）。
    /// 注意不要在这里硬编码某个数字——之前写死 600，与 defaultResolution(400) 不一致，
    /// 导致 UI 显示与真实值对不上。
    func currentResolution() -> Double? { readResolution() }

    /// 读取当前实际生效的加速度（用于 UI 回显）
    func currentAcceleration() -> Double? { readAcceleration() }

    // MARK: - 参数读写（IOHIDSystem 参数连接）

    private func ensureHandle() {
        if systemHandle == 0 { systemHandle = NXOpenEventStatus() }
    }

    private func closeHandle() {
        if systemHandle != 0 {
            NXCloseEventStatus(systemHandle)
            systemHandle = 0
        }
    }

    private func readParam(_ key: String) -> Double? {
        ensureHandle()
        var value: Unmanaged<CFTypeRef>?
        let kr = IOHIDCopyCFTypeParameter(systemHandle, key as CFString, &value)
        guard kr == kIOReturnSuccess, let v = value?.takeRetainedValue() else { return nil }
        return (v as? NSNumber)?.doubleValue
    }

    private func writeParam(_ key: String, _ raw: Int32) -> Bool {
        ensureHandle()
        let kr = IOHIDSetCFTypeParameter(
            systemHandle, key as CFString, NSNumber(value: raw) as CFTypeRef)
        guard kr == kIOReturnSuccess else { return false }
        guard let readBack = readParam(key) else { return false }
        // 定点数按精确值比较：之前用 <1000 的容差，对 16.16 的 45056 尚可，
        // 但容差过松会掩盖"写进去了却没生效"的情况。
        return abs(readBack - Double(raw)) < 1
    }

    /// 判断某个参数在 IOHIDSystem 层是否真的存在。
    /// 返回 nil = 无法确定（不是"不存在"）—— 这种情况绝不能当成"不存在"去清理。
    private func paramExists(_ key: String) -> Bool? {
        ensureHandle()
        var value: Unmanaged<CFTypeRef>?
        let kr = IOHIDCopyCFTypeParameter(systemHandle, key as CFString, &value)
        if kr == kIOReturnSuccess { return true }
        if kr == kIOReturnNotFound { return false }
        return nil
    }

    // MARK: - 分辨率

    /// ★ 单位陷阱（务必保留这条注释）
    ///
    /// `HIDPointerResolution` 是 **16.16 定点数**，与同层的 `HIDMouseAcceleration`
    /// （45056 = 0.6875）同一单位。写普通整数 600 会被解析成 600/65536 = 0.009 CPI，
    /// 相当于 1 个计数扫过上百英寸 —— 光标任何微动都会瞬间顶到屏幕边界，
    /// 用户看到的就是「一动就飞到屏幕四角 / 一滑跨越整个屏幕」。
    /// 正确写法：CPI × 65536。读回时除以 65536 还原成 CPI。
    private func readResolution() -> Double? {
        readParam("HIDPointerResolution").map { $0 / Self.fixedDivisor }
    }

    private func writeResolution(_ cpi: Double) -> Bool {
        ensureHandle()
        let raw = Int((cpi * Self.fixedDivisor).rounded())
        let kr = IOHIDSetCFTypeParameter(
            systemHandle, "HIDPointerResolution" as CFString,
            NSNumber(value: raw) as CFTypeRef)
        guard kr == kIOReturnSuccess else { return false }
        guard let readBack = readResolution() else { return false }
        return abs(readBack - cpi) <= 1
    }

    // MARK: - 加速度（IOHIDSystem，16.16 定点）

    private func readAcceleration() -> Double? {
        for key in Self.accelerationKeys {
            if let v = readParam(key) { return v / Self.fixedDivisor }
        }
        return nil
    }

    private func writeAcceleration(_ value: Double) -> Bool {
        let raw = Int32((value * Self.fixedDivisor).rounded())
        // 两个 key 都写，避免只同步了一层、另一层留着旧值导致"看起来改了但没生效"。
        var any = false
        for key in Self.accelerationKeys {
            any = writeParam(key, raw) || any
        }
        return any
    }

    // MARK: - 属性辅助

    private func stringProp(_ key: String, from service: IOHIDServiceClient) -> String? {
        IOHIDServiceClientCopyProperty(service, key as NSString) as? String
    }

    private func intProp(_ key: String, from service: IOHIDServiceClient) -> Int? {
        (IOHIDServiceClientCopyProperty(service, key as NSString) as? NSNumber)?.intValue
    }

    // MARK: - 范围约束

    /// macOS **出厂**指针分辨率，单位 CPI（每英寸计数，数值越大越慢）。
    ///
    /// 600 是系统在从未被任何工具改过时的内部默认值（读 `HIDPointerResolution`
    /// 拿到 600 × 65536）。这里必须是出厂值而不是「某个用起来舒服的值」：
    /// 本常量只在两种场合使用 —— ① 参数原本不存在、② 备份值不健康 —— 两者都
    /// 意味着「我们无法知道用户原来是什么」，此时唯一正确的目标是回到系统出厂。
    /// 曾经写成 400（作者自己标定的舒适值），结果是：一旦走到回落分支，就相当于
    /// 把别人的偏好强行塞进用户系统，且用户无从察觉。
    static let defaultResolution: Double = 600
    static let defaultAcceleration: Double = 0.6875   // raw 45056，系统出厂值

    /// HIDPointerResolution：范围按 CPI 约束。200 很快，1200 很慢。
    private func clampedResolution(_ value: Double) -> Double {
        min(max(value.isFinite ? value : Self.defaultResolution, 150), 1200)
    }

    /// 加速度必须落在 [0.2, 2.5]。
    ///
    /// **下限 0.2 是硬性安全边界**：macOS 的 IOHIDSystem 对 `HIDMouseAcceleration`
    /// 取值 0 的解释并非"1:1 无加速"，而是异常值——实测写入 0 后指针会失去正常曲线，
    /// 快速拨动时直接冲到屏幕四角，用户看到的就是"指针只在角落闪现、根本没法用"。
    /// 上限 2.5：再高则轻拨即飞。
    private func clampedAcceleration(_ value: Double) -> Double {
        guard value.isFinite else { return Self.defaultAcceleration }
        return min(max(value, 0.2), 2.5)
    }

    /// 判断一个读回来的值是否「健康」。用于防止把上一轮污染过的值当作"原始值"再写回去。
    /// 下限与 `clampedResolution` 保持一致（150），避免"能写进去的值被判成坏值"。
    private func isSaneResolution(_ value: Double) -> Bool {
        value.isFinite && value >= 150 && value <= 1200
    }

    private func isSaneAcceleration(_ value: Double) -> Bool {
        value.isFinite && value >= 0.2 && value <= 2.5
    }

    /// 强制把系统指针参数恢复为出厂默认，不依赖任何"原始值"备份。
    /// 用于异常退出后自愈，以及菜单里的「恢复系统默认」。
    @discardableResult
    func restoreSystemDefaults() -> Bool {
        var ok = true
        ok = writeResolution(Self.defaultResolution) && ok
        ok = writeAcceleration(Self.defaultAcceleration) && ok
        // 设备层同步一份，避免两层不一致
        syncDeviceLayerAcceleration()
        // 既然刚刚显式写入了默认值，就把它当成新的「原始值」。
        // 否则退出时又会按"原本不存在"去清空，与这里的恢复动作自相矛盾。
        originalResolution = Self.defaultResolution
        originalAcceleration = Self.defaultAcceleration
        resolutionExistedAtCapture = true
        accelerationExistedAtCapture = true
        closeHandle()
        return ok
    }

    /// 应急恢复：不依赖任何实例状态，直接写系统默认值。
    /// 专供信号处理器调用（此时对象可能已不可用，且必须尽快返回）。
    static func emergencyRestoreDefaults() {
        let handle = NXOpenEventStatus()
        guard handle != 0 else { return }
        let raw = Int32((defaultAcceleration * fixedDivisor).rounded())
        let rawResolution = Int(defaultResolution * fixedDivisor)   // ★ 必须 16.16
        _ = IOHIDSetCFTypeParameter(
            handle, "HIDPointerResolution" as CFString,
            NSNumber(value: rawResolution) as CFTypeRef)
        _ = IOHIDSetCFTypeParameter(
            handle, "HIDMouseAcceleration" as CFString, NSNumber(value: raw) as CFTypeRef)
        _ = IOHIDSetCFTypeParameter(
            handle, "HIDPointerAcceleration" as CFString, NSNumber(value: raw) as CFTypeRef)
        NXCloseEventStatus(handle)
        UserDefaults.standard.set(false, forKey: "TrackballAssist.dirty.v1")
    }

    /// 把外接鼠标设备服务上的加速度属性也写回默认，保证两层一致。
    private func syncDeviceLayerAcceleration() {
        let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] ?? []
        let raw = Int32((Self.defaultAcceleration * Self.fixedDivisor).rounded())
        for service in services {
            guard IOHIDServiceClientConformsTo(
                service, UInt32(kHIDPage_GenericDesktop), UInt32(kHIDUsage_GD_Mouse)) == 1 else { continue }
            let transport = stringProp(kIOHIDTransportKey as String, from: service) ?? ""
            let builtin = intProp(kIOHIDBuiltInKey as String, from: service) ?? 0
            if builtin == 1 || transport == "SPI" { continue }
            for key in Self.accelerationKeys {
                IOHIDServiceClientSetProperty(service, key as NSString, NSNumber(value: raw))
            }
        }
    }
}
