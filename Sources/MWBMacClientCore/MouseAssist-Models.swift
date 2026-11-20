import Foundation

// MARK: - 指针曲线策略

/// 指针曲线：决定「移动量 → 指针位移」的映射关系。
///
/// `system` 完全不干预事件，只靠 IOHIDSystem 的分辨率/加速度参数（零风险、零延迟）。
/// 另外两种由本 App 在 CGEventTap 里自己算增益并重写位置，因此需要辅助功能权限。
///
/// 单位说明：`linearGain` / 增益都是「倍数」，1.0 = 原样，2.0 = 位移翻倍。
/// 注意这层增益是**叠加**在系统加速度曲线之上的。
enum PointerCurve: String, Codable, CaseIterable, Identifiable {
    case system
    case linear
    case progressive

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "系统原生"
        case .linear: return "线性 · 恒定增益"
        case .progressive: return "渐进 · 拨快滑更远"
        }
    }

    var detail: String {
        switch self {
        case .system: return "只改系统参数，不拦截事件。最稳、零延迟。"
        case .linear: return "不论拨多快，位移都按同一倍数放大。手感可预测，适合精细操作。"
        case .progressive: return "慢拨 1:1 保精度，越快增益越高，一甩就能跨屏。最贴近轨迹球习惯。"
        }
    }

    var symbol: String {
        switch self {
        case .system: return "gearshape"
        case .linear: return "line.diagonal"
        case .progressive: return "chart.line.uptrend.xyaxis"
        }
    }

    /// 是否需要拦截并改写鼠标移动事件
    var requiresEventRewriting: Bool { self != .system }
}

// MARK: - 策略预设

/// 指针策略：一组灵敏度/加速度参数，可一键切换。
struct PointerStrategy: Codable, Identifiable, Equatable {
    var id: String { name }
    var name: String
    var symbol: String
    var summary: String
    var sensitivity: Double   // HIDPointerResolution（CPI，每英寸计数）：**越大越慢**，本机 150...1200
    var acceleration: Double  // HIDMouseAcceleration（16.16）：0.2...2.5，越大"拨快滑快"越明显

    /// 内置预设。轨迹球特性通过不同加速度曲线体现。
    /// 注意：macOS 默认加速度约 0.6875（raw 45056）。
    /// **加速度严禁取 0**——IOHIDSystem 会把 0 当作异常值，指针失去正常曲线，
    /// 快速拨动时直接冲到屏幕四角（实测事故）。安全区间 0.2 ~ 2.5。
    static let builtins: [PointerStrategy] = [
        PointerStrategy(
            name: "轨迹球 · 疾速",
            symbol: "bolt.fill",
            summary: "明显更快，适合大屏来回扫（280 CPI / 加速度 1.2）",
            sensitivity: 280,
            acceleration: 1.2
        ),
        PointerStrategy(
            name: "轨迹球 · 均衡",
            symbol: "circle.circle",
            summary: "本机标定的平衡档，日常最顺手（400 CPI / 0.6875），推荐先用这档",
            sensitivity: 400,
            acceleration: 0.6875
        ),
        PointerStrategy(
            name: "轨迹球 · 精准",
            symbol: "scope",
            summary: "稍慢更稳，适合 CAD / 绘图 / 精细拾取（550 CPI）",
            sensitivity: 550,
            acceleration: 0.5
        ),
        PointerStrategy(
            name: "轨迹球 · 平缓",
            symbol: "arrow.right",
            summary: "低加速、偏慢，手感最稳重（700 CPI）",
            sensitivity: 700,
            acceleration: 0.35
        ),
    ]
}

extension PointerStrategy {
    /// 默认策略。按名字查找，而不是写 `builtins[1]` ——
    /// 一旦预设增删，下标就会错位到别的档位上。
    static var fallback: PointerStrategy {
        builtins.first { $0.name.contains("均衡") } ?? builtins[0]
    }
}

// MARK: - 按钮动作

enum ButtonAction: String, Codable, CaseIterable, Identifiable {
    case none          = "禁用此键"
    case middleClick   = "中键点击"
    case back          = "后退 (⌘[)"
    case forward       = "前进 (⌘])"
    case copy          = "复制 (⌘C)"
    case paste         = "粘贴 (⌘V)"
    case missionControl = "调度中心"
    case showDesktop   = "显示桌面"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .none: return "slash.circle"
        case .middleClick: return "cursorarrow.click"
        case .back: return "chevron.left"
        case .forward: return "chevron.right"
        case .copy: return "doc.on.doc"
        case .paste: return "doc.on.clipboard"
        case .missionControl: return "rectangle.on.rectangle"
        case .showDesktop: return "desktopcomputer"
        }
    }
}

/// 单个按钮的映射。buttonNumber：2=中键，3/4=侧键，5+=自定义键。
struct ButtonMapping: Codable, Equatable, Identifiable {
    var buttonNumber: Int
    var action: ButtonAction

    var id: Int { buttonNumber }

    var displayName: String {
        switch buttonNumber {
        case 0: return "左键"
        case 1: return "右键"
        case 2: return "中键"
        case 3: return "侧键 1（通常为后退）"
        case 4: return "侧键 2（通常为前进）"
        default: return "自定义键 \(buttonNumber)"
        }
    }
}

// MARK: - 应用设置

struct AppSettings: Codable, Equatable {
    var isEnabled: Bool = true
    var activeStrategyName: String = PointerStrategy.fallback.name
    var customStrategies: [PointerStrategy] = []
    var sensitivity: Double = 400
    var acceleration: Double = 0.6875
    var buttonMappings: [ButtonMapping] = [
        ButtonMapping(buttonNumber: 2, action: .middleClick),
        ButtonMapping(buttonNumber: 3, action: .back),
        ButtonMapping(buttonNumber: 4, action: .forward),
    ]
    /// 中键点击是否由本 App 接管（false 则完全交还系统）
    var interceptMiddleClick: Bool = true

    // MARK: 指针曲线（事件级改写）

    /// 曲线策略。默认 `.system`：不拦事件，行为与旧版本完全一致。
    var pointerCurve: PointerCurve = .system
    /// 线性曲线的恒定增益（1.0 = 原样）
    var linearGain: Double = 1.6
    /// 渐进曲线的「最快时」最大增益
    var progressiveMaxGain: Double = 3.0
    /// 渐进曲线的陡度：越大越「越慢越贴手、越快越爆发」
    var progressiveExponent: Double = 2.0

    // MARK: 滚轮

    var scrollEnabled: Bool = false
    /// 滚轮速度倍数（1.0 = 系统原速）
    var scrollSpeed: Double = 1.0
    /// 垂直方向反转（勾上 = 自然滚动）
    var scrollReverseVertical: Bool = false
    /// 水平方向反转
    var scrollReverseHorizontal: Bool = false
    /// 是否也让触控板滚动手势受本 App 影响（默认否：只处理外接鼠标/轨迹球的滚轮）
    var scrollAffectsTrackpad: Bool = false
    /// 自适应增益：慢滚收敛到 1:1（保精度），快滚才放大到 `scrollSpeed`。
    /// 关掉 = 固定倍数（老行为）。
    /// 自适应增益：慢滚收敛到 1:1（便于精确停行）、快滚才放到 `scrollSpeed`。
    ///
    /// 【为什么默认关】这正是它和"滚得不够多"直接冲突的地方 ——
    /// 平常那种一格一格的阅读式滚动，速率只有 5~10 行/秒，曲线会把它按 1:1 处理，
    /// 于是用户勾上之后的第一感受是「怎么还跟以前一样慢」。它适合的是
    /// 「既要微调又要快速扫」的场景，得由用户自己在明白代价后打开。
    var scrollAdaptive: Bool = false

    // MARK: - 构造 / 解码

    init() {}

    /// 手写解码，而不是让编译器合成 —— 因为设置结构体会不断加新字段，
    /// 而 `UserDefaults` 里存的是旧版本的 JSON，缺字段时合成解码会**整段失败**，
    /// 后果是用户所有设置（策略、按键映射）被悄悄重置成默认值。
    /// 这里逐字段 `decodeIfPresent`，老配置缺什么就取默认，其余原样保留。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? d.isEnabled
        activeStrategyName = try c.decodeIfPresent(String.self, forKey: .activeStrategyName) ?? d.activeStrategyName
        customStrategies = try c.decodeIfPresent([PointerStrategy].self, forKey: .customStrategies) ?? d.customStrategies
        sensitivity = try c.decodeIfPresent(Double.self, forKey: .sensitivity) ?? d.sensitivity
        acceleration = try c.decodeIfPresent(Double.self, forKey: .acceleration) ?? d.acceleration
        buttonMappings = try c.decodeIfPresent([ButtonMapping].self, forKey: .buttonMappings) ?? d.buttonMappings
        interceptMiddleClick = try c.decodeIfPresent(Bool.self, forKey: .interceptMiddleClick) ?? d.interceptMiddleClick

        // 旧版本没有这些字段：整块回落到默认值，等于「曲线不干预、滚轮不接管」
        pointerCurve = (try? c.decodeIfPresent(PointerCurve.self, forKey: .pointerCurve)) ?? d.pointerCurve
        linearGain = try c.decodeIfPresent(Double.self, forKey: .linearGain) ?? d.linearGain
        progressiveMaxGain = try c.decodeIfPresent(Double.self, forKey: .progressiveMaxGain) ?? d.progressiveMaxGain
        progressiveExponent = try c.decodeIfPresent(Double.self, forKey: .progressiveExponent) ?? d.progressiveExponent

        scrollEnabled = try c.decodeIfPresent(Bool.self, forKey: .scrollEnabled) ?? d.scrollEnabled
        scrollSpeed = try c.decodeIfPresent(Double.self, forKey: .scrollSpeed) ?? d.scrollSpeed
        scrollReverseVertical = try c.decodeIfPresent(Bool.self, forKey: .scrollReverseVertical) ?? d.scrollReverseVertical
        scrollReverseHorizontal = try c.decodeIfPresent(Bool.self, forKey: .scrollReverseHorizontal) ?? d.scrollReverseHorizontal
        scrollAffectsTrackpad = try c.decodeIfPresent(Bool.self, forKey: .scrollAffectsTrackpad) ?? d.scrollAffectsTrackpad
        scrollAdaptive = try c.decodeIfPresent(Bool.self, forKey: .scrollAdaptive) ?? d.scrollAdaptive
    }

    // MARK: - 派生

    var allStrategies: [PointerStrategy] {
        PointerStrategy.builtins + customStrategies
    }

    var activeStrategy: PointerStrategy? {
        allStrategies.first { $0.name == activeStrategyName }
    }

    /// 安全区间：分辨率（CPI）150~1200，加速度 0.2~2.5。
    /// 加速度 0 是绝对禁止值（会让指针冲屏幕四角），历史版本可能把它存进偏好，
    /// 因此读取时一律夹紧，避免旧配置再次污染系统。
    func sanitized() -> AppSettings {
        var fixed = self
        fixed.sensitivity = min(max(sensitivity.isFinite ? sensitivity : 400, 150), 1200)
        fixed.acceleration = min(max(acceleration.isFinite ? acceleration : 0.6875, 0.2), 2.5)
        fixed.customStrategies = customStrategies.map { strategy in
            var s = strategy
            s.sensitivity = min(max(strategy.sensitivity.isFinite ? strategy.sensitivity : 400, 150), 1200)
            s.acceleration = min(max(strategy.acceleration.isFinite ? strategy.acceleration : 0.6875, 0.2), 2.5)
            return s
        }
        // 若记录的预设已被移除（例如历史上那个加速度为 0 的危险预设），
        // 必须连参数一起换成「均衡」，不能只换名字、留着旧的坏数值。
        if !fixed.allStrategies.contains(where: { $0.name == fixed.activeStrategyName }) {
            let fallback = PointerStrategy.fallback
            fixed.activeStrategyName = fallback.name
            fixed.sensitivity = fallback.sensitivity
            fixed.acceleration = fallback.acceleration
        }

        // 曲线 / 滚轮参数同样夹紧。增益上限定得保守：单帧放大超过 5 倍时，
        // 轨迹球一个快速拨动就能让光标瞬移半屏，很容易变成"失控"的体感。
        fixed.linearGain = min(max(linearGain.isFinite ? linearGain : 1.6, 0.3), 3.0)
        fixed.progressiveMaxGain = min(max(progressiveMaxGain.isFinite ? progressiveMaxGain : 3.0, 1.0), 5.0)
        fixed.progressiveExponent = min(max(progressiveExponent.isFinite ? progressiveExponent : 2.0, 1.0), 3.0)
        fixed.scrollSpeed = min(max(scrollSpeed.isFinite ? scrollSpeed : 1.0, 0.2), 6.0)
        return fixed
    }
}

// MARK: - 持久化

final class SettingsStore {
    static let shared = SettingsStore()
    private let key = "TrackballAssist.settings.v1"
    private let dirtyKey = "TrackballAssist.dirty.v1"
    private let defaults = UserDefaults.standard

    private init() {}

    func load() -> AppSettings {
        guard let data = defaults.data(forKey: key),
              let settings = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return settings.sanitized()
    }

    func save(_ settings: AppSettings) {
        if let data = try? JSONEncoder().encode(settings.sanitized()) {
            defaults.set(data, forKey: key)
        }
    }

    /// 「脏标记」：应用参数到系统时置位，成功还原后清除。
    /// 若启动时发现该标记仍在，说明上次是异常退出（崩溃 / 强制结束 / 断电），
    /// 系统里可能残留着被改过的指针参数，必须先自动恢复默认。
    var pendingRestore: Bool {
        get { defaults.bool(forKey: dirtyKey) }
        set { defaults.set(newValue, forKey: dirtyKey) }
    }
}
