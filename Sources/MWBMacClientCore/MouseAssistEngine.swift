import Foundation

/// 轨迹球助手与 MWB 合并后的统一引擎。
///
/// ## 职责边界（为什么这样切）
///
/// | 能力 | 归属 | 机制 |
/// |------|------|------|
/// | 指针灵敏度 / 加速度 | `HIDController` | 写 IOHIDSystem 的 `HIDPointerResolution` / `HIDMouseAcceleration` |
/// | 指针曲线 / 滚轮速度反向 | `ButtonEngine` | 会话层（`.cgSessionEventTap`）事件改写 |
/// | 按键映射 | **不在这里** | 统一交给 MWB 的 `mouseBindings`（支持任意按键 × 本机/远端 × 点按/按住） |
/// | 跨屏位移 | **不在这里** | MWB 的 `RawPointerSource`（HID 原始 counts + 自动标定） |
///
/// 这样切的理由：两个引擎各自处理自己那一层，**没有任何能力被两处同时接管**。
/// 尤其是按键 —— 合并时最容易踩的坑就是「一次按键触发两个动作」，
/// 所以 `ButtonEngine` 连 `otherMouseDown/Up` 都不订阅。
public final class MouseAssistEngine {
    public static let shared = MouseAssistEngine()

    private let hid = HIDController()
    /// 延迟到 `start()` 之后再建：它要求传入设置，而设置要先从磁盘/旧域读出来。
    private lazy var buttons = ButtonEngine(settings: settings)
    private let store = SettingsStore.shared

    private(set) var settings = AppSettings()
    private var started = false

    /// 状态文本出口（接到 MWB 的日志通道）。
    public var onStatus: ((String) -> Void)?

    private init() {}

    // MARK: - 生命周期

    /// - Parameter remoteActive: 返回「此刻是否正在控制远端」。曲线/滚轮据此让路。
    public func start(remoteActive: @escaping () -> Bool) {
        guard !started else { return }
        started = true

        migrateLegacySettingsIfNeeded()
        settings = store.load()

        buttons.isRemoteActive = remoteActive
        buttons.updateSettings(settings)
        buttons.start()

        // 上次若是异常退出（崩溃 / 强制结束 / 断电），系统里可能残留被改过的参数。
        //
        // ★ 必须用 `assumeOriginals` 而不是 `restoreOriginals`。
        //   踩过的坑：本方法执行时 `hid` 还没 capture 过（capture 发生在下面的
        //   apply 里），`restoreOriginals()` 因为 `resolutionExistedAtCapture == nil`
        //   会直接跳过 —— 整个「自愈」实际上是个空操作，只是把脏标记清了，
        //   系统里那组被改过的值原样留着，下次 apply 又把它当成用户设置继续用。
        //   （用户基线就是这样在几次异常退出后被逐步改掉的。）
        if store.pendingRestore {
            hid.assumeOriginals(sensitivity: settings.sensitivity, acceleration: settings.acceleration)
            store.pendingRestore = false
            onStatus?("⚠️ 上次异常退出未还原指针参数：已按当前设置重新建立基线（退出时还原为 \(Int(settings.sensitivity)) CPI / 加速度 \(String(format: "%.4g", settings.acceleration))）")
        }

        guard settings.isEnabled else {
            onStatus?("指针增强=关（仅做跨屏，不改系统指针参数）")
            return
        }
        applyPointerParameters(settings)
    }

    public func stop() {
        guard started else { return }
        started = false
        buttons.stop()
        // 退出必须还原：这是「关掉 App 后系统参数还是原样」的唯一保证。
        if store.pendingRestore {
            _ = hid.restoreOriginals()
            store.pendingRestore = false
        }
    }

    // MARK: - 界面接口
    //
    // `AppSettings` 是模块内部类型（字段多、含按键表），不适合整个暴露给 App 层。
    // 这里只开放界面真正会改的字段。
    //
    // ★ 这里必须是**可写字段的完整集合**。合并时最隐蔽的功能丢失就是：
    //   设置项还躺在磁盘里、引擎也照它工作，但界面没有任何入口 —— 用户以为
    //   功能没了，实际上是「调到某个值就再也调不回来」。线性倍数、渐进曲线
    //   参数、滚轮反向都属于这类，补快照时必须一起补。

    public struct PointerSnapshot: Equatable {
        public var sensitivity: Double
        public var acceleration: Double
        public var curve: String            // "system" / "linear" / "progressive"
        public var linearGain: Double
        public var progressiveMaxGain: Double
        public var progressiveExponent: Double
        public var scrollEnabled: Bool
        public var scrollSpeed: Double
        public var scrollReverseVertical: Bool
        public var scrollReverseHorizontal: Bool
        public var scrollAffectsTrackpad: Bool
        public var scrollAdaptive: Bool
        public var strategyName: String
        public var isEnabled: Bool

        public init(sensitivity: Double, acceleration: Double, curve: String,
                    linearGain: Double, progressiveMaxGain: Double, progressiveExponent: Double,
                    scrollEnabled: Bool, scrollSpeed: Double,
                    scrollReverseVertical: Bool, scrollReverseHorizontal: Bool,
                    scrollAffectsTrackpad: Bool, scrollAdaptive: Bool,
                    strategyName: String, isEnabled: Bool) {
            self.sensitivity = sensitivity
            self.acceleration = acceleration
            self.curve = curve
            self.linearGain = linearGain
            self.progressiveMaxGain = progressiveMaxGain
            self.progressiveExponent = progressiveExponent
            self.scrollEnabled = scrollEnabled
            self.scrollSpeed = scrollSpeed
            self.scrollReverseVertical = scrollReverseVertical
            self.scrollReverseHorizontal = scrollReverseHorizontal
            self.scrollAffectsTrackpad = scrollAffectsTrackpad
            self.scrollAdaptive = scrollAdaptive
            self.strategyName = strategyName
            self.isEnabled = isEnabled
        }
    }

    public var pointerSnapshot: PointerSnapshot {
        PointerSnapshot(sensitivity: settings.sensitivity,
                        acceleration: settings.acceleration,
                        curve: settings.pointerCurve.rawValue,
                        linearGain: settings.linearGain,
                        progressiveMaxGain: settings.progressiveMaxGain,
                        progressiveExponent: settings.progressiveExponent,
                        scrollEnabled: settings.scrollEnabled,
                        scrollSpeed: settings.scrollSpeed,
                        scrollReverseVertical: settings.scrollReverseVertical,
                        scrollReverseHorizontal: settings.scrollReverseHorizontal,
                        scrollAffectsTrackpad: settings.scrollAffectsTrackpad,
                        scrollAdaptive: settings.scrollAdaptive,
                        strategyName: settings.activeStrategyName,
                        isEnabled: settings.isEnabled)
    }

    /// 内置策略预设（供界面下拉直接渲染，避免在 App 层重复抄一份参数）。
    ///
    /// 必须用结构体而不是元组：Swift 不支持元组成员上的 key path，
    /// 而 SwiftUI 的 `ForEach(_, id: \.name)` 与 `map(\.name)` 都依赖它。
    public struct StrategyPreset: Identifiable {
        public var id: String { name }
        public let name: String
        public let summary: String
        public let sensitivity: Double
        public let acceleration: Double
    }

    public static var strategyPresets: [StrategyPreset] {
        PointerStrategy.builtins.map {
            StrategyPreset(name: $0.name, summary: $0.summary,
                           sensitivity: $0.sensitivity, acceleration: $0.acceleration)
        }
    }

    public func updatePointer(_ snap: PointerSnapshot) {
        var s = settings
        s.sensitivity = snap.sensitivity
        s.acceleration = snap.acceleration
        s.pointerCurve = PointerCurve(rawValue: snap.curve) ?? .system
        s.linearGain = snap.linearGain
        s.progressiveMaxGain = snap.progressiveMaxGain
        s.progressiveExponent = snap.progressiveExponent
        s.scrollEnabled = snap.scrollEnabled
        s.scrollSpeed = snap.scrollSpeed
        s.scrollReverseVertical = snap.scrollReverseVertical
        s.scrollReverseHorizontal = snap.scrollReverseHorizontal
        s.scrollAffectsTrackpad = snap.scrollAffectsTrackpad
        s.scrollAdaptive = snap.scrollAdaptive
        s.activeStrategyName = snap.strategyName
        s.isEnabled = snap.isEnabled
        update(s)
    }

    /// 启动后给日志用的一行诊断：事件 tap 挂在哪条线程、监听什么、参数是否写进去了。
    ///
    /// 排查「面板一开鼠标就发涩」「改了曲线没反应」这类问题时，
    /// 先看这一行能直接排掉一半可能（tap 没起来 / 还在主线程 / 掩码不对）。
    public var pointerDiagnostics: String {
        buttons.diagnostics + " | 待还原=\(store.pendingRestore ? "是" : "否")"
    }

    /// 界面改设置后调用：存盘 + 立即生效。
    func update(_ new: AppSettings) {        settings = new
        store.save(new)
        buttons.updateSettings(new)

        guard new.isEnabled else {
            if store.pendingRestore {
                _ = hid.restoreOriginals()
                store.pendingRestore = false
            }
            onStatus?("指针增强=关，系统参数已还原")
            return
        }
        applyPointerParameters(new)
    }

    // MARK: - 内部

    private func applyPointerParameters(_ s: AppSettings) {
        hid.captureOriginals()
        let r = hid.apply(sensitivity: s.sensitivity, acceleration: s.acceleration)
        // 只有真正写成功才置脏标记：写失败还标记「待还原」，
        // 下次启动会去还原一组根本没写进去的值。
        store.pendingRestore = r.ok
        onStatus?("指针参数：\(Int(s.sensitivity)) CPI / 加速度 \(String(format: "%.3f", s.acceleration))"
                  + (r.ok ? "" : "（写入未完全生效，已保留原值）"))
    }

    /// 从轨迹球助手的旧配置域搬迁设置。
    ///
    /// 只在**当前域还没有设置**时搬一次。否则每次启动都用旧值覆盖，
    /// 用户在新版里调过的灵敏度会被悄悄回滚。
    private func migrateLegacySettingsIfNeeded() {
        let d = UserDefaults.standard
        let key = "TrackballAssist.settings.v1"
        guard d.data(forKey: key) == nil,
              let old = UserDefaults(suiteName: "com.trackball.assist"),
              let data = old.data(forKey: key) else { return }
        d.set(data, forKey: key)
        if old.bool(forKey: "TrackballAssist.dirty.v1") {
            d.set(true, forKey: "TrackballAssist.dirty.v1")
        }
        // ★ 日志必须打在「搬迁过来的值」上。
        //   本方法在 `settings = store.load()` **之前**调用，此刻 `self.settings`
        //   还是内存里的初始值（400），拿它打日志会写出一个从未生效过的数字，
        //   排查时极易被带偏（曾据此误判"迁移没生效"）。
        let migrated = (try? JSONDecoder().decode(AppSettings.self, from: data))?.sanitized()
        onStatus?("已从轨迹球助手搬迁指针设置（\(Int(migrated?.sensitivity ?? 0)) CPI / 加速度 \(String(format: "%.4g", migrated?.acceleration ?? 0))）")
    }
}
