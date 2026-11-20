// AppDelegate.swift
// 菜单栏应用：状态项 + 弹出面板 + 连接状态管理 + 配置持久化。

import AppKit
import SwiftUI
import Combine
import Darwin
import Network
import SystemConfiguration
import MWBMacClientCore

private let UD = UserDefaults.standard
private enum K {
    static let host = "host", port = "port", key = "securityKey", name = "machineName"
    static let edge = "edge", rw = "remoteW", rh = "remoteH"
    static let filePort = "filePort", fileEnabled = "fileEnabled"
    static let dock = "dropDock", clipFile = "clipboardFile", auto = "autoConnect"
    static let proportional = "proportionalMapping"
    static let slot = "matrixSlot"
    static let lockCursor = "lockCursorWhileRemote"
    /// 远端速度倍率（乘在 HID 原始位移的标定值上）。默认 1.5。
    static let rawHIDGain = "rawHIDGain"
    static let clipImage = "clipboardImage"
    static let cmdKeyMode = "commandKeyMode"
    static let mouseBack = "mouseBackChord"
    static let mouseForward = "mouseForwardChord"
    static let swapSide = "swapSideButtons"
    static let keyMapSpec = "keyMappingSpec"
    /// 可编程鼠标键表（JSON）。老版本的 mouseBack / mouseForward 只在迁移时读一次。
    static let mouseMap = "mouseButtonBindings"
    static let scrollRevTo = "scrollReverseToRemote"
    static let scrollRevFrom = "scrollReverseFromRemote"
    /// 跨屏待机唤醒：屏幕熄灭后是否阻止「系统空闲睡眠」（默认关，别偷偷改耗电习惯）
    static let standbyWake = "standbyWakeEnabled"
    /// 待机唤醒是否只在插电时生效（默认开：电池时照常深度睡眠）
    static let standbyWakeACOnly = "standbyWakeACOnly"
    /// 界面语言："system"（跟随系统，默认）/ "zh" / "en"
    static let lang = "appLanguage"
}

// ⚠️ 老版本这里有个 `MouseChordOption`（把「后退 / 前进」两个侧键映射成 10 个固定组合键）。
// 它已被「可编程鼠标键表」取代 —— 现在按键可以任意增删，每个键还有点按 / 按住滚动 /
// 按住拖动三套手势，且本机与远端分别设置。对应的选项与编解码在 `MouseMappingView.swift`。

final class AppState: ObservableObject {

    // MARK: - 持久化配置

    @Published var host: String            { didSet { UD.set(host, forKey: K.host) } }
    @Published var portText: String        { didSet { UD.set(portText, forKey: K.port) } }
    @Published var securityKey: String     { didSet { UD.set(securityKey, forKey: K.key) } }
    @Published var machineName: String     { didSet { UD.set(machineName, forKey: K.name) } }
    // ★ 改完**必须即时下发**到正在运行的连接，否则会出「面板显示左、鼠标却还往右跨」这种
    //   看起来像代码坏了的现象（旧实现只在 connect() 里读一次）。
    @Published var edge: SwitchEdge {
        didSet {
            UD.set(edge.rawValue, forKey: K.edge)
            applyEdgeToLiveSession()
        }
    }
    @Published var remoteW: String         { didSet { UD.set(remoteW, forKey: K.rw) } }
    @Published var remoteH: String         { didSet { UD.set(remoteH, forKey: K.rh) } }
    @Published var filePortText: String    { didSet { UD.set(filePortText, forKey: K.filePort) } }
    @Published var dropDockEnabled: Bool   { didSet { UD.set(dropDockEnabled, forKey: K.dock) } }
    @Published var clipboardFileEnabled: Bool { didSet { UD.set(clipboardFileEnabled, forKey: K.clipFile) } }
    /// 启动后自动连接
    @Published var autoConnect: Bool { didSet { UD.set(autoConnect, forKey: K.auto) } }
    /// 位移映射：true = 按本机屏幕比例（协议原生做法，不用管对端分辨率）；
    /// false = 按对端像素 1:1（需要填对端真实分辨率）。
    @Published var proportionalMapping: Bool { didSet { UD.set(proportionalMapping, forKey: K.proportional) } }
    /// 本机在 MWB 机器矩阵里的槽位："auto"（自动，由 Windows 下发的布局学习）或 "1".."4"。
    @Published var slotText: String {
        didSet {
            UD.set(slotText, forKey: K.slot)
            applySlotToLiveSession()
        }
    }
    /// 控制 Windows 期间把本机光标钉在屏幕边缘（实测唯一有效的锁定方式）。
    @Published var lockCursorWhileRemote: Bool { didSet { UD.set(lockCursorWhileRemote, forKey: K.lockCursor) } }

    /// 远端速度倍率：乘在「HID 原始位移的自动标定值」上。
    ///
    /// 为什么需要它：标定值来自**本机中速拨动**，而系统加速度会让快拨时的
    /// 点/count 明显大于中速 —— 只用标定值，快拨就会「比本机慢」。
    /// 1.0 = 与本机中速等速；默认 1.5 是实测下来最接近整体手感的值。
    ///
    /// 改动**即时下发**到正在运行的控制器：拖动滑块时跨屏中的指针会立刻变快/变慢，
    /// 不需要重连、也不需要重启。
    @Published var rawHIDGain: Double {
        didSet {
            UD.set(rawHIDGain, forKey: K.rawHIDGain)
            client?.input.rawHIDGain = rawHIDGain
        }
    }

    /// 界面语言。**默认跟随系统**（`Lang.systemResolved`：首选语言是 zh* 就中文，其余英文）。
    /// 改动会即时反映到面板（`@Published` → ContentView 重算 → `L()` 取到新语言）。
    @Published var appLanguage: AppLanguage {
        didSet {
            UD.set(appLanguage.rawValue, forKey: K.lang)
            Lang.current = appLanguage
        }
    }

    /// 跨屏待机唤醒（v1.4.3）：屏幕熄了也不让**系统**进入空闲睡眠 ——
    /// 屏幕照常熄灭省电，但 MWB 进程还活着、心跳还在发、包还收得到，
    /// 于是 Windows 鼠标撞过来时能立刻点亮屏幕并接管。机制见 `StandbyGuard.swift`。
    @Published var standbyWakeEnabled: Bool {
        didSet {
            UD.set(standbyWakeEnabled, forKey: K.standbyWake)
            applyStandbySettings()
        }
    }
    /// 只在插电时生效（电池供电时照常深度睡眠，不偷偷掉续航）。
    @Published var standbyWakeACOnly: Bool {
        didSet {
            UD.set(standbyWakeACOnly, forKey: K.standbyWakeACOnly)
            applyStandbySettings()
        }
    }
    /// 界面上那行状态字（由 2s 健康轮询维护，**值变了才发布**）。
    @Published var standbyStatusText = "已关闭"
    /// 远端唤醒累计次数（同上，值变才发布）。
    @Published var standbyWakeCount = 0

    // MARK: - 剪贴板 / 快捷键映射（高级设置）

    /// 是否同步**图片**剪贴板（文本同步一直开）。
    @Published var clipboardImageEnabled: Bool {
        didSet {
            UD.set(clipboardImageEnabled, forKey: K.clipImage)
            ClipboardSync.shared.imageEnabled = clipboardImageEnabled
        }
    }

    /// Command 键跨屏语义（原生 / Cmd→Ctrl / Cmd→Alt）。
    @Published var commandKeyMode: CommandKeyMode {
        didSet {
            UD.set(commandKeyMode.rawValue, forKey: K.cmdKeyMode)
            InputController.shared.commandKeyMode = commandKeyMode
        }
    }

    /// 自由映射表原文：每行 `本机组合 = 远端组合`（`#` 注释）。
    @Published var keyMappingSpec: String {
        didSet {
            UD.set(keyMappingSpec, forKey: K.keyMapSpec)
            InputController.shared.keyMappingTable.load(keyMappingSpec)
        }
    }

    /// 可编程鼠标键表：每个按键有「点按 / 按住滚动 / 按住拖动」×「本机 / 远端」共 6 项设置。
    @Published var mouseBindings: [MouseButtonBinding] = [] { didSet { applyMouseSettings() } }
    /// 侧键编号互换 3↔4：给「后退键被系统认成前进」的鼠标用（HID 描述符反了的少数型号）。
    @Published var swapSideButtons: Bool { didSet { applyMouseSettings() } }
    /// 滚轮方向反转：发给远端（Mac 滚轮 → Windows）。
    @Published var scrollReverseToRemote: Bool { didSet { applyMouseSettings() } }
    /// 滚轮方向反转：从远端接收（Windows 滚轮 → Mac）。
    @Published var scrollReverseFromRemote: Bool { didSet { applyMouseSettings() } }
    /// 鼠标按键表的回显摘要（界面显示"已配置 N 个按键"）。
    @Published var mouseBindingsSummary = ""
    /// 映射表解析状态回显（界面显示"已生效 N 条"）。
    @Published var keyMappingSummary = ""

    // MARK: - 运行状态

    @Published var connected = false
    @Published var connecting = false
    @Published var statusText = "未连接"
    @Published var axTrusted = AXIsProcessTrusted()
    /// 事件捕获是否真正建立成功 —— 这才是「能否跨屏」的真实判据。
    /// AXIsProcessTrusted() 只覆盖「辅助功能」，而 CGEventTap 还需要「输入监控」，
    /// 两者缺一 tap 都会创建失败，因此以实际 tap 状态为准。
    @Published var captureOK = false
    /// 当前控制权是否交给了远端（Windows）。
    @Published var controllingRemote = false
    /// tap 已实际收到的本地输入事件数 —— 判断「输入监控」是否真生效的唯一硬指标。
    @Published var tapEvents: Int64 = 0
    /// tap 已收到的键盘类事件数。「鼠标事件在涨、这个是 0」= 输入监控未生效。
    @Published var keyEvents: Int64 = 0
    /// 「输入监控」授权是否已生效 —— macOS 上键盘事件走这一项，是键盘能否跨屏的唯一开关。
    @Published var inputMonitoringOK = CGPreflightListenEventAccess()
    /// 机器矩阵快照：最多 4 台机器的槽位与联机状态。
    @Published var matrix: MatrixSnapshot?
    @Published var logLines: [String] = []
    /// UI 侧日志缓冲（见 `scheduleLogFlush`）。
    private var logBuffer: [String] = []
    private var logFlushScheduled = false
    /// 日志窗口是否自动滚到底部（独立日志窗口用）。
    @Published var logAutoScroll = true

    private var client: MWBClient?
    private var pollTimer: Timer?
    /// 连接请求代号：每次 `connect()` 自增，异步回调里比对，迟到的回调不许覆盖新实例。
    /// （2026-09-22：连点「连接」会留下**僵尸客户端** —— 旧的没停、新的又起，两套重连
    ///   循环同时轰对端，把 Windows 端 MWB 打进自我保护 `too many connections` 自杀。）
    private var connectGeneration = 0

    /// 当前这个 Client 是**按哪一组 主机/端口/密钥**建出来的。
    ///
    /// ★ 用途：让 `connect()` 幂等 —— 配置没变时，重复「连接」只当作"立刻重试"，
    ///   不再拆建一遍（拆建是僵尸客户端的源头，详见 `MWBClient.stopped` 的注释）。
    ///   2026-10-08 实测：13 次点击 → 12 条僵尸重连循环 → ~2.3 次 TCP connect/秒轰对端。
    private var builtHost = ""
    private var builtPort: UInt16 = 0
    private var builtKey = ""

    init() {
        // ★★ 第一件事：忽略 SIGPIPE。
        //   【2026-09-23 事故】上一轮把 I/O 从 CFStream 换成裸 fd 后，丢掉了 CFStream 内建的
        //   `SO_NOSIGPIPE` 保护。于是「链路刚断、socket 已被对端 RST，而发送线程还在写」
        //   的窗口里，内核抛出的 SIGPIPE 会**直接终止进程**——不可捕获、写不出任何日志、
        //   不产生崩溃报告，App 就那样毫无征兆地消失了。实测一天被杀 3 次。
        //   放在 init() 里 = 早于任何 socket 建立、早于任何连接逻辑。
        MWBConnection.installSIGPIPEIgnore()

        // 首次运行给一组可直接用的默认值，之后一律读回上次的设置
        func localName() -> String {
            if let ln = SCDynamicStoreCopyLocalHostName(nil) as String?, !ln.isEmpty { return ln }
            var buf = [CChar](repeating: 0, count: 256)
            if gethostname(&buf, buf.count) == 0 {
                var h = String(cString: buf)
                if h.hasSuffix(".local") { h = String(h.dropLast(6)) }
                return h.replacingOccurrences(of: " ", with: "-")
            }
            return "Mac"
        }
        self.host         = UD.string(forKey: K.host) ?? "192.168.2.136"
        self.portText     = UD.string(forKey: K.port) ?? "15101"
        self.securityKey  = UD.string(forKey: K.key) ?? "sX6+rG6?kP6,bM5-"
        self.machineName  = UD.string(forKey: K.name) ?? localName()
        self.edge         = SwitchEdge(rawValue: UD.string(forKey: K.edge) ?? "right") ?? .right
        self.remoteW      = UD.string(forKey: K.rw) ?? "1920"
        self.remoteH      = UD.string(forKey: K.rh) ?? "1080"
        // 留空 = 自动用「主通道端口 - 1」（MWB 原生剪贴板/文件通道，15100）。
        // 旧的 15110 是历史自建协议端口，留着会覆盖自动推导，必须迁移掉。
        if let legacy = UD.string(forKey: K.filePort), legacy == "15110" {
            UD.removeObject(forKey: K.filePort)
        }
        self.filePortText = UD.string(forKey: K.filePort) ?? ""
        self.dropDockEnabled      = UD.object(forKey: K.dock) == nil ? true : UD.bool(forKey: K.dock)
        self.clipboardFileEnabled = UD.object(forKey: K.clipFile) == nil ? true : UD.bool(forKey: K.clipFile)
        self.autoConnect = UD.bool(forKey: K.auto)
        self.proportionalMapping = UD.object(forKey: K.proportional) == nil
            ? true : UD.bool(forKey: K.proportional)
        self.slotText = UD.string(forKey: K.slot) ?? "auto"
        self.lockCursorWhileRemote = UD.object(forKey: K.lockCursor) == nil
            ? true : UD.bool(forKey: K.lockCursor)
        // 远端速度倍率：老配置没有这个键 → 用默认 1.5。
        self.rawHIDGain = UD.object(forKey: K.rawHIDGain) == nil
            ? 1.5 : UD.double(forKey: K.rawHIDGain)
        // 界面语言：默认**跟随系统**。必须在任何界面构建之前写进 `Lang.current`，
        // 否则第一帧会按默认语言渲染（表现为"闪一下中文才变英文"）。
        // 注意：init 里给属性赋值**不会**触发 didSet，所以这里要显式同步一次。
        // ⚠️ 必须经**局部变量**写 `Lang.current`：此处 `self` 还没完全初始化
        //    （后面还有 standbyWakeEnabled 等一批属性没赋值），直接读 `self.appLanguage` 编译不过。
        // 调试钩子 `MWB_LANG=zh|en|system` 可**临时**强制界面语言，且**不写回 UserDefaults**
        // （init 里赋值不触发 didSet），用来离屏渲染中英两张快照做版式对照。
        // 取不到环境变量时才回落到用户设置。
        let envLanguage = ProcessInfo.processInfo.environment["MWB_LANG"]
            .flatMap(AppLanguage.init(rawValue:))
        let initialLanguage = envLanguage
            ?? AppLanguage(rawValue: UD.string(forKey: K.lang) ?? "system") ?? .system
        self.appLanguage = initialLanguage
        Lang.current = initialLanguage
        // 有了语言才能确定文案（属性默认值在 init 体之前就求值了，这里补一次）
        self.statusText = L("未连接")
        // 跨屏待机唤醒：默认**关**（保持历史行为）。开启代价是"插电时系统不再空闲睡眠"，
        // 所以这件事必须由用户自己点头，且默认只在插电时生效。
        self.standbyWakeEnabled = UD.bool(forKey: K.standbyWake)
        self.standbyWakeACOnly = UD.object(forKey: K.standbyWakeACOnly) == nil
            ? true : UD.bool(forKey: K.standbyWakeACOnly)

        // 图片剪贴板默认开（与 MWB 原生一致）
        self.clipboardImageEnabled = UD.object(forKey: K.clipImage) == nil
            ? true : UD.bool(forKey: K.clipImage)
        // Command 键语义默认「原生」—— 不改变 MWB 既有行为，需要的人自己去高级设置里换
        self.commandKeyMode = UD.string(forKey: K.cmdKeyMode)
            .flatMap(CommandKeyMode.init(rawValue:)) ?? .native
        // 可编程鼠标键表：读 JSON；空表时把老版本（≤ v1.4）的「后退 / 前进两个下拉框」
        // 迁移过来，用户不必重配。（只在空表时迁移，不会覆盖已经建好的表）
        var mouseStore = MouseBindingStore(json: UD.string(forKey: K.mouseMap))
        if mouseStore.isEmpty {
            mouseStore.migrateFromLegacy(backChord: UD.string(forKey: K.mouseBack) ?? "",
                                         forwardChord: UD.string(forKey: K.mouseForward) ?? "")
        }
        self.mouseBindings = mouseStore.bindings
        // 侧键编号互换默认关（绝大多数鼠标符合标准：物理「后退」= macOS 号 3）
        self.swapSideButtons = UD.bool(forKey: K.swapSide)
        // 滚轮方向默认不反转（与 MWB 原生一致；要改既有行为得用户自己开）
        self.scrollReverseToRemote = UD.bool(forKey: K.scrollRevTo)
        self.scrollReverseFromRemote = UD.bool(forKey: K.scrollRevFrom)
        self.keyMappingSpec = UD.string(forKey: K.keyMapSpec) ?? ""

        // 把上面这些下发到运行时（属性观察器在 init 里不触发，必须显式来一遍）
        applyRuntimeSettings()
        // 待机唤醒也要在这里先同步一次：它决定状态行文案，而状态行在**未连接**时
        // 同样要说得对 —— 否则会出现"两个开关都勾着、状态却写「已关闭」"的自相矛盾。
        applyStandbySettings()
        // 再取一次文案作为初值：`standbyStatusText` 靠 2s 健康轮询维护，
        // 而离屏渲染 / 刚启动的那一两秒轮询还没跑，界面就会显示硬编码的初值
        // （2026-09-19 离屏渲染截图实测：开关勾着、状态写"已关闭"）。
        standbyStatusText = L(StandbyGuard.shared.statusText)
        standbyWakeCount = StandbyGuard.shared.wakeCount
    }

    /// 把「高级设置」里的剪贴板/快捷键映射下发到 InputController 与 ClipboardSync。
    func applyRuntimeSettings() {
        ClipboardSync.shared.imageEnabled = clipboardImageEnabled
        InputController.shared.commandKeyMode = commandKeyMode
        InputController.shared.keyMappingTable.load(keyMappingSpec)
        keyMappingSummary = InputController.shared.keyMappingTable.isEmpty
            ? "未配置自定义映射"
            : InputController.shared.keyMappingTable.summary
        applyMouseSettings()
    }

    /// 把「跨越边缘」即时下发到**正在运行**的连接。
    ///
    /// 【为什么必须有】旧实现只在 `connect()` 里 `c.preferredEdge = edge`，
    /// 于是改完方向后**当前会话仍然用旧方向** —— 面板显示一个值、鼠标行为是另一个值，
    /// 看起来就像"设置根本没生效/代码有 bug"（2026-10-06 用户反馈）。
    /// 与 `applyMouseSettings()` 一个思路：能即时就即时，别让用户断开重连。
    /// 现在输入还没接管远端时改也立刻生效（`hasCrossedEdge` 每帧读 `switchEdge`）。
    func applyEdgeToLiveSession() {
        guard let c = client else { return }
        c.preferredEdge = edge
        c.input.switchEdge = edge
        appendLog("[MWB] 切换边缘=\(edge.rawValue)（已即时生效，无需重连）")
    }

    /// 把「本机槽位」下发到运行中的连接。
    ///
    /// ⚠️ 槽位是**握手时上报**的（在 `Client.run()` 里参与 MachineID 解析），
    /// 运行中改不了对端的认知 ⇒ 这里只能：① 更新本机矩阵显示，让面板立刻对上；
    /// ② 把新值记进 `preferredSlot`，下次重连由它上报。日志里必须说清楚这一点，
    /// 否则用户会以为"拖了方块却没用"。
    func applySlotToLiveSession() {
        guard let c = client else { return }
        c.preferredSlot = UInt32(slotText)
        c.matrix.setConfiguredSelfSlot(Int(slotText))
        appendLog("[MWB] 本机槽位=\(slotText)"
                  + (slotText == "auto" ? "（由 Windows 下发的布局学习）" : "（面板已更新；对端下次重连才认）"))
    }

    /// 把「可编程鼠标键表 + 滚轮方向 + 侧键编号互换」下发到运行时。
    ///
    /// ★ 编号口径（务必记住，否则必然怀疑"后退/前进接反了"）：
    ///   · macOS `mouseEventButtonNumber` 是 **0 基**：0=左 1=右 2=中 3=第4键 4=第5键；
    ///   · 鼠标包装 / 驱动面板 / Windows 一律按 **1 基**叫「Button 4 / Button 5」。
    ///   所以「macOS 3」= 物理「Button 4」，通常就是**后退**；4 = Button 5 = 前进。
    ///   表里存的是 macOS 号，界面显示与日志都把两个号一起给出，用户不必自己换算。
    ///   若鼠标 HID 把两个附加键反过来报，打开 `swapSideButtons` 让 InputController
    ///   在**换算后**再查表 —— 界面与设置里的编号不用跟着变。
    ///
    /// 【为什么要在 MWB 里做这件事，而不是只靠鼠标驱动软件】
    /// 驱动（罗技 Options+ / Karabiner 等）合成的是**本机**按键；一旦光标跨到 Windows，
    /// 要么合成事件走 `CGEventPostToPid` 这类不经 HID tap 的路径（我们根本看不到），
    /// 要么被送成 Windows 键（Cmd→Win）而变成别的功能。在 MWB 捕获层直接改写按钮语义，
    /// 与鼠标驱动做了什么无关，跨屏行为可预期。
    func applyMouseSettings() {
        var store = MouseBindingStore()
        for b in mouseBindings { store.upsert(b) }

        UD.set(store.json(), forKey: K.mouseMap)
        UD.set(swapSideButtons, forKey: K.swapSide)
        UD.set(scrollReverseToRemote, forKey: K.scrollRevTo)
        UD.set(scrollReverseFromRemote, forKey: K.scrollRevFrom)

        InputController.shared.mouseBindings = store
        InputController.shared.swapSideButtons = swapSideButtons
        InputController.shared.scrollReverseToRemote = scrollReverseToRemote
        InputController.shared.scrollReverseFromRemote = scrollReverseFromRemote

        mouseBindingsSummary = store.summary
    }

    // MARK: - 鼠标按键的自动捕获

    /// 「自动捕获」是否正在进行（界面显示"正在捕获…"）。
    @Published var capturingMouseButton = false
    /// 捕获结果提示（界面上一行字）。
    @Published var mouseCaptureHint = ""

    /// 开始捕获：**下一次鼠标按下**会被 InputController 上报出来，并被吞掉
    /// （不然用户点一下鼠标，本机也真的点了一下）。
    ///
    /// 【为什么要这个功能】用户不该被迫去查"我这个键是几号"——
    /// macOS 内部 0 基、鼠标包装 1 基，差 1 极容易搞反（2026-09-17 用户就为此问过）。
    /// 按一下让程序自己认，是唯一不会出错的方式。
    func beginMouseButtonCapture() {
        guard !capturingMouseButton else { return }
        capturingMouseButton = true
        mouseCaptureHint = "请按一下鼠标上要配置的按键（左键 / 右键除外）…"
        InputController.shared.onMouseButtonCaptured = { [weak self] macButton in
            // 回调来自捕获线程，界面更新必须回主线程
            DispatchQueue.main.async { self?.finishMouseButtonCapture(macButton) }
        }
        InputController.shared.isCapturingMouseButton = true
    }

    /// 捕获结束（拿到按键号）。
    func finishMouseButtonCapture(_ macButton: Int) {
        capturingMouseButton = false
        InputController.shared.onMouseButtonCaptured = nil
        // 左 / 右键不接管：真接管了用户会发现「点了没反应」，而且极难自救
        guard macButton >= 2 else {
            mouseCaptureHint = "捕获到「\(MouseBindingStore.physicalLabel(macButton))」—— "
                + "左键 / 右键不支持映射（会让鼠标无法正常点击）"
            return
        }
        if mouseBindings.contains(where: { $0.macButton == macButton }) {
            mouseCaptureHint = "「\(MouseBindingStore.physicalLabel(macButton))」已经在列表里了"
            return
        }
        // 新建的条目一律默认「不映射」—— 不替用户决定用途，只引导他去选。
        let b = MouseButtonBinding(macButton: macButton)
        mouseBindings.append(b)
        mouseBindings.sort { $0.macButton < $1.macButton }
        mouseCaptureHint = "已添加 \(b.displayName) —— 请在它下面选择要执行的动作"
    }

    func removeMouseBinding(id: UUID) {
        mouseBindings.removeAll { $0.id == id }
        mouseCaptureHint = ""
    }

    /// 取消一个进行中的捕获（面板收起时调用，避免一直挂着一个"下一次点击被吞"的状态）。
    func cancelMouseButtonCapture() {
        guard capturingMouseButton else { return }
        capturingMouseButton = false
        InputController.shared.isCapturingMouseButton = false
        InputController.shared.onMouseButtonCaptured = nil
        mouseCaptureHint = ""
    }

    // MARK: - 日志

    /// 日志同时落一份到 /tmp/mwb_gui.log，方便从终端 tail 排查。
    ///
    /// ★ **离屏渲染（`MWB_RENDER_PANEL`）会用另一个文件**，绝不碰正式那份 ★
    ///
    /// 2026-10-06 踩到：渲染快照时启动的是**完整的第二个 App 实例**，它一启动就走
    /// 「轮转日志」流程 —— 把 `/tmp/mwb_gui.log` 改名成 `/tmp/mwb_gui.prev.log` 再建新文件。
    /// 于是**正在运行的那个实例**的日志被整段冲掉（当时拍了中英两张，冲了两次），
    /// 排查连接问题时打开日志发现"什么都没有"，白绕一大圈。
    /// 渲染只是个诊断工具，没有任何理由去动正式实例的日志。
    private let logFile = URL(fileURLWithPath:
        ProcessInfo.processInfo.environment["MWB_RENDER_PANEL"] != nil
            ? "/tmp/mwb_render.log" : "/tmp/mwb_rawhid.log")
    private let logQueue = DispatchQueue(label: "mwb.log.file")
    private static let logTime: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()

    /// 追加一行日志（落盘 + 界面）。
    ///
    /// ★ UI 侧**合并更新**，不是每行都刷：`logLines` 是 `@Published`，而面板观察整个
    ///   `AppState` —— 每追加一行都会让面板整体重算一次。连接成功那一下会一口气写 40+ 行，
    ///   实测让面板在这一秒里吃掉 40% CPU（面板开着时就是肉眼可见地"卡一下"）。
    ///   现在 UI 最多 4 次/秒更新一次：日志窗口看起来仍是实时的，但一次连接从 40+ 次
    ///   重算降到几次。**落盘（/tmp/mwb_gui.log）一行不少、时序不变**。
    func appendLog(_ s: String) {
        // 带毫秒时间戳：排查「切过去又被立刻踢回」这类时序问题时没有时间戳根本看不出来
        let line = "[\(Self.logTime.string(from: Date()))] \(s)"
        DispatchQueue.main.async {
            self.logBuffer.append(line)
            if self.logBuffer.count > 200 { self.logBuffer.removeFirst(self.logBuffer.count - 200) }
            self.scheduleLogFlush()
        }
        logQueue.async {
            guard let d = (line + "\n").data(using: .utf8) else { return }
            if let fh = try? FileHandle(forWritingTo: self.logFile) {
                fh.seekToEndOfFile(); fh.write(d); try? fh.close()
            } else {
                try? d.write(to: self.logFile)
            }
        }
    }

    /// 清空界面日志（日志窗口的「清空」按钮、重连前都要用同一份缓冲，否则下一次刷新会把
    /// 已清掉的行又刷回来）。
    func clearLog() {
        logBuffer.removeAll()
        logLines.removeAll()
    }

    /// 把缓冲里的日志合并刷新到 UI（最多 4 次/秒）。
    private func scheduleLogFlush() {
        guard !logFlushScheduled else { return }
        logFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.logFlushScheduled = false
            if self.logLines != self.logBuffer { self.logLines = self.logBuffer }
        }
    }

    /// 等待日志队列把已排队的行全部落盘。
    ///
    /// 【为什么必须有】`appendLog` 是**异步**写盘（`logQueue.async`）。退出路径
    /// （SIGTERM 处理器）在记录完最后一波日志后立刻 `exit(0)`，进程会当场消失，
    /// 队列里没跑完的块全部丢失 —— 实测：退出时 `[GUI] 收到退出信号` 能看到，
    /// 紧跟着 `[MWB] 已向对端发送 ByeBye` 却**永远看不到**，让人误以为 ByeBye 没发。
    /// 退出前 `sync` 一次（barrier 语义）即可保证最后一波日志完整。
    func flushLog() { logQueue.sync {} }

    /// 启动时轮转日志：旧的一份挪到同名 `.prev`（只留一代），再开新日志。
    ///
    /// 2026-09-14 加：原先启动时直接清空日志，结果一次重启就把用户刚做完的
    /// 「Win→Mac 拖放失败」实测记录整段抹掉，排查只能重来一遍。
    ///
    /// ⚠️ `prev` 必须**由 `logFile` 推导**，不能写死 `/tmp/mwb_gui.prev.log`：
    ///    否则渲染实例（用 `/tmp/mwb_render.log`）一启动照样把**正式实例的上一份日志**
    ///    删掉又覆盖，等于换了个文件名继续冲掉现场。
    fileprivate func rotateLogOnStart() {
        let fm = FileManager.default
        let prev = logFile.deletingPathExtension()
            .appendingPathExtension("prev.log")
        try? fm.removeItem(at: prev)
        if fm.fileExists(atPath: logFile.path) {
            try? fm.moveItem(at: logFile, to: prev)
        }
        try? Data().write(to: logFile)
    }

    // MARK: - 连接控制

    func connect() {
        guard let port = UInt16(portText), !host.isEmpty, !securityKey.isEmpty else {
            statusText = L("请先填写 Windows 主机 IP 与安全密钥")
            return
        }
        // 已在连接中就别再来一次：`run()` 里是秒级的阻塞 I/O，期间用户连点按钮
        // 会造出多个 MWBClient（各自带一条连接 + 一个重连看门狗 + 一条鼠标发送线程），
        // 一起轰对端 —— 2026-09-22 的事故就是这么触发的。
        guard !connecting else { return }

        // ★★ 幂等：已有客户端在跑（哪怕它正在后台重连）时，别再造一个新的 ★★
        //
        // 【为什么】旧行为是"每点一次「连接」就 stop 旧的、再建一个新的"。而 `stop()` 过去
        //   无法真正停掉旧 Client 已排好的重连（`stop()` 置 `linkDead = true`，恰好是重连块
        //   的**放行**条件 —— 语义撞车），于是每次点击都留下一条僵尸重连循环。
        //   2026-10-08 实测：13 次点击 → 12 条僵尸循环，12:25:17→12:30:57 共 **924** 次
        //   TCP connect 尝试（~2.3 次/秒），计数器一路走到第 85 次。这正是对端
        //   `too many connections` / `invalidkey` 自我保护的来源，也让"面板显示的那个
        //   Client"与"真正持有链路的 Client"可能不是一个。
        //
        //   两道防线配合：① `MWBClient.stop()` 现在是真终态（`stopped` 标志）；
        //   ② 这里配置没变就不重建。想强制重建请先点「断开」。
        if let c = client, host == builtHost, port == builtPort, securityKey == builtKey {
            appendLog("[GUI] 已有客户端在运行（\(host):\(port)，配置未变）→ 本次「连接」视为**立刻重试**"
                      + "（不再拆建，避免留下僵尸重连循环）")
            applyRuntimeSettings()
            c.retryNow(reason: "用户点「连接」")
            return
        }

        axTrusted = AXIsProcessTrusted()
        connecting = true
        statusText = L("连接中…")
        clearLog()

        // ★ 建新实例前先把旧实例收掉。`MWBClient.run()` 一起就是"常驻"的：
        //   连接 + 重连看门狗 + 鼠标发送线程 + 电源断言持有者，只建不停就是**僵尸客户端**，
        //   它会一直按退避去连对端。旧实现只在成功时 `self.client = c`，失败那次连引用都不留。
        connectGeneration += 1
        let generation = connectGeneration
        client?.stop()
        client?.connection.close()
        client = nil
        pollTimer?.invalidate(); pollTimer = nil
        connected = false
        controllingRemote = false

        // 注意：所有配置要在 run() 之前设好 —— run() 内部会据此建立连接
        applyRuntimeSettings()
        appendLog("[GUI] 快捷键映射：Command 键=\(commandKeyMode.displayName)"
                  + "；自定义映射 \(keyMappingSummary)")
        appendLog("[GUI] 鼠标按键：\(mouseBindingsSummary)"
                  + "；滚轮反转 发送=\(scrollReverseToRemote ? "开" : "关")"
                  + " 接收=\(scrollReverseFromRemote ? "开" : "关")"
                  + "；编号互换=\(swapSideButtons ? "开（macOS 号 3↔4）" : "关")")
        appendLog("[GUI] 图片剪贴板同步=\(clipboardImageEnabled ? "开" : "关")")
        let c = MWBClient(host: host, port: port, securityKey: securityKey, machineName: machineName)
        // 记下这个实例是按哪组配置建的 —— `connect()` 靠它判断"到底要不要重建"。
        builtHost = host
        builtPort = port
        builtKey = securityKey
        c.preferredEdge = edge
        // 位移映射方式：默认按本机屏幕比例（协议原生，与对端分辨率无关）
        c.preferredMotionScale = proportionalMapping ? .proportional : .pixelExact
        // 控制远端时把本机光标钉在屏幕边缘
        c.preferredLockCursor = lockCursorWhileRemote
        // 远端速度倍率（乘在 HID 原始位移标定值上）
        c.preferredRawHIDGain = rawHIDGain
        // 跨屏待机唤醒：屏幕熄了也不让系统睡死，等 Windows 的键鼠过来点亮
        c.preferredStandbyWake = standbyWakeEnabled
        c.preferredStandbyWakeACOnly = standbyWakeACOnly
        if let w = Double(remoteW), let h = Double(remoteH), w > 0, h > 0 {
            c.preferredRemoteSize = CGSize(width: w, height: h)
        }
        c.fileHostOverride = host
        // 空字符串 -> nil，交给 Client 自动推导 clipPort = 主通道端口 - 1
        c.filePortOverride = UInt16(filePortText.trimmingCharacters(in: .whitespaces))
        c.dropDockEnabled = dropDockEnabled
        c.clipboardFileEnabled = clipboardFileEnabled
        // 本机矩阵槽位：auto = 由 Windows 下发的布局学习；指定 1..4 则按槽位上报
        c.preferredSlot = UInt32(slotText)
        // 机器矩阵（4 个联机状态）变化 -> 刷新面板
        c.onMatrixChanged = { [weak self] in
            DispatchQueue.main.async { self?.matrix = c.matrix.snapshot() }
        }
        c.onLog = { [weak self] s in
            self?.appendLog(s)
            // 关键状态同步到 UI 顶部
            if s.contains("双向认证完成") { DispatchQueue.main.async { self?.peerName = extractName(s) } }
            if s.contains("[文件]") { DispatchQueue.main.async { self?.fileActivity = s } }
        }

        c.onCaptureStatus = { [weak self] ok, msg in
            DispatchQueue.main.async { self?.captureOK = ok }
        }

        // 链路看门狗：断链时 Client 已自动把控制权交回本机并开始重连，
        // 这里只负责把状态反映到面板上（否则用户会以为"鼠标卡在 Windows 里"）。
        c.onLinkDown = { [weak self] reason in
            DispatchQueue.main.async {
                self?.connected = false
                self?.controllingRemote = false
                self?.statusText = reason
                self?.appendLog("[GUI] 链路断开：\(reason)")
            }
        }
        c.onLinkUp = { [weak self] in
            DispatchQueue.main.async {
                self?.connected = true
                self?.statusText = L("已重新连接")
                self?.appendLog("[GUI] 链路已恢复")
            }
        }

        // 控制权切换 -> 面板顶部状态实时反映「本机 / Windows」
        c.input.onSwitchChanged = { [weak self, weak c] remote in
            DispatchQueue.main.async { self?.controllingRemote = remote }
            // ★ 交给 Windows 的那一刻补发 MachineSwitched(77)：PowerToys 的
            //   `Clipboard.GetRemoteClipboard` 就挂在这个包上 —— Windows 收到它（且 30 秒内
            //   收到过我们的心跳）才会回连 15100 把 >1MB 的图片/文本拉走。真实照片基本都 >1MB。
            //   注：必须弱引用 c，否则 c.input.onSwitchChanged 会把 c 强引用住（循环引用）。
            if remote { c?.handedControlToRemote() }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.appendLog("[GUI] 开始连接 \(port) …")
            let result = c.run()
            DispatchQueue.main.async {
                guard let self else { return }
                // 代际守卫：这次连接已被更新的请求取代 —— 收掉它，绝不留僵尸实例
                //（它自带重连看门狗，会在后台一直轰对端，而界面上什么都看不到）。
                guard self.connectGeneration == generation else {
                    c.stop()
                    c.connection.close()
                    self.appendLog("[GUI] 上一次连接请求已被取代，已收掉（防僵尸实例）")
                    return
                }
                self.connecting = false
                switch result {
                case .success:
                    // ★ 返回 success **不再等于"已连上"**：首连失败时 Client 会转入后台
                    //   自动重连，同样返回 success（语义 = "客户端已启动"）。真判据是
                    //   `linkEstablished` —— 否则面板会显示"已连接"，而其实一条链路都没有。
                    self.client = c
                    self.connected = c.linkEstablished
                    self.startHealthPolling()
                    self.matrix = c.matrix.snapshot()
                    if c.linkEstablished {
                        self.statusText = LF("已连接 %@", self.peerName)
                        self.appendLog("[GUI] 连接成功")
                    } else {
                        self.statusText = L("等待对端上线（自动重连中）")
                        self.appendLog("[GUI] 尚未连上对端 —— 客户端已在后台自动重连、回连监听保持开启；"
                                       + "Windows 开机后会自动接上，无需手动点「连接」")
                    }
                case .failure(let e):
                    // 失败也要显式收：`run()` 已经配过输入端、电源断言持有者等资源。
                    c.stop()
                    c.connection.close()
                    self.client = nil
                    self.connected = false
                    self.statusText = LF("连接失败: %@", "\(e)")
                    self.appendLog("[GUI] 连接失败: \(e)")
                }
            }
        }
    }

    /// 立刻重试一次连接（**事件驱动**入口）。
    ///
    /// 触发源：① 系统从睡眠唤醒；② 网络路径变化（插网线 / 切 WiFi / 从无网恢复）；
    /// ③ 用户点「连接」。（前两者在 `AppDelegate.wireWakeAndNetworkEvents()` 里订阅。）
    ///
    /// 【为什么需要】只要途中撞上过一次 `handshakeFailed`，退避就会爬到 180~600s 那一档；
    /// 而"刚唤醒 / 网络刚恢复"恰恰是对端最可能已经就绪的时刻 —— 此时应当立刻探一次，
    /// 而不是干等那一档走完（那正是「Windows 开了，Mac 老半天不连」的观感来源之一）。
    func retryNow(reason: String) {
        guard let c = client else {
            // 还没建立过客户端（例如没开「自动连接」）—— 那就直接连一次。
            appendLog("[GUI] ⚡ 收到「\(reason)」→ 发起连接")
            connect()
            return
        }
        appendLog("[GUI] ⚡ 收到「\(reason)」→ 让客户端立刻重试")
        c.retryNow(reason: reason)
    }

    func disconnect() {
        pollTimer?.invalidate(); pollTimer = nil
        // 作废在飞的连接请求：否则它跑完 run() 后会把 client 又装回来
        //（用户点了「断开」，界面却自己连上，且多留一个实例）。
        connectGeneration += 1
        // 断开前必须恢复光标联动，否则解耦状态下光标会推不动
        client?.stop()
        client?.connection.close()
        client = nil
        connected = false
        connecting = false
        controllingRemote = false
        tapEvents = 0
        keyEvents = 0
        matrix = nil
        peerName = ""
        statusText = L("已断开")
    }

    /// 退出 App。
    /// 顺序很重要：先断开 + 恢复光标联动，再 terminate ——
    /// 处于「已解耦」状态退出会让用户的光标推不动，只能注销/重启才能恢复。
    func quit() {
        appendLog("[GUI] 退出 MWB")
        disconnect()
        InputController.shared.releaseCursor()
        NSApp.terminate(nil)
    }

    /// 轮询捕获健康度：让面板能显示「到底有没有真的收到本地输入事件」。
    /// 授权界面里勾了不代表生效 —— 事件数为 0 就一定是 permissions 没落到这个二进制上。
    ///
    /// ★ **只在值真的变了才写**（`@Published` 一写就整个面板重算一次）。
    ///   过去这里是无条件赋值：面板开着时每 1.5 秒必刷一次，而面板里「鼠标按键」那 12 个
    ///   下拉菜单每次重算都要重建，实测持续吃 13~20% CPU。现在静止状态下一次都不刷。
    ///   事件计数（鼠标/键盘）本来就会随手一动就变，所以那种情况下仍会刷新 —— 但那是
    ///   真实变化，面板上确实该显示新数字。
    private func startHealthPolling() {
        DispatchQueue.main.async {
            self.pollTimer?.invalidate()
            self.pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                guard let self else { return }
                // ── 待机唤醒状态：与"是否已连接"无关（由开关 + 是否持有断言决定），
                //    所以刻意放在 client 守卫**之前** —— 否则未连接时界面会一直显示初始值。
                //    ★ 依旧遵守「值变才发」：`@Published` 一写整个面板就重算一次，
                //      这条纪律是 2026-09-17 那次 CPU 飙高的直接教训。
                //    （Timer 装在主 RunLoop 上，回调即主线程，可直接写。）
                let st = L(StandbyGuard.shared.statusText)
                if self.standbyStatusText != st { self.standbyStatusText = st }
                let wc = StandbyGuard.shared.wakeCount
                if self.standbyWakeCount != wc { self.standbyWakeCount = wc }

                guard let c = self.client else { return }
                let h = c.input.captureHealth()
                let snap = c.matrix.snapshot()
                let listening = CGPreflightListenEventAccess()
                DispatchQueue.main.async {
                    if self.tapEvents != h.events { self.tapEvents = h.events }
                    if self.keyEvents != h.keyEvents { self.keyEvents = h.keyEvents }
                    if self.matrix != snap { self.matrix = snap }   // 在线/离线是时间相关的
                    if self.inputMonitoringOK != listening { self.inputMonitoringOK = listening }
                }
            }
        }
    }

    /// 待机唤醒开关一变就立刻下达（不必等重连）。
    ///
    /// ⚠️ 共享守护那一步**必须放在 client 守卫之前**：状态行文案由它决定，
    /// 而"未连接"时同样要说得对 —— 否则界面会出现「开关勾着、状态写已关闭」的自相矛盾
    /// （2026-09-19 离屏渲染截图实测到）。
    func applyStandbySettings() {
        StandbyGuard.shared.configure(enabled: standbyWakeEnabled, acOnly: standbyWakeACOnly)
        guard let c = client else { return }
        c.preferredStandbyWake = standbyWakeEnabled
        c.preferredStandbyWakeACOnly = standbyWakeACOnly
    }

    /// 待机唤醒的**交互式自检**（不需要 Windows）：3 秒后熄屏、再过 3 秒点亮。
    /// 用独立实例跑，所以未连接也能验证"这条链路真能把屏幕点回来"。
    func runStandbyWakeSelfTest() {
        appendLog("[GUI] 待机唤醒自检：3 秒后熄屏 → 再 3 秒点亮。**全程请勿触碰键鼠**"
                  + "（你一动，系统就当作真实用户活动，屏幕会提前亮，自检结论就不作数了）")
        let g = StandbyGuard()
        g.log = { [weak self] s in self?.appendLog(s) }
        g.runInteractiveSelfTest()
    }

    /// 用户勾完权限后不必重启 App —— 直接重建事件捕获即可。
    func retryCapture() {
        axTrusted = AXIsProcessTrusted()
        guard let c = client else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            c.retryCapture()
        }
    }

    /// 光标锁定自检（**不需要连接 Windows**）。
    /// 把本机光标钉在当前点 6 秒，期间应用会自己模拟鼠标乱动，最后给出 ✅/❌ 结论。
    /// 兜底接线：让核心层（InputController）的诊断日志一定能落到 GUI 日志里。
    ///
    /// 只在没人接线时生效。正常连接时由 `Client.configureInput()` 接（那条路径也写日志），
    /// 但自检/快照这类"不连接就跑"的场景没有连接过程 —— 不兜底的话诊断日志会全丢。
    /// 2026-09-14 的跨屏自检就踩过这个坑：自检确实跑了、也打了结论，
    /// 但一行都没落盘，看起来像"自检根本没执行"。
    func wireCoreLogging() {
        if InputController.shared.onDiagnostic == nil {
            InputController.shared.onDiagnostic = { [weak self] s in self?.appendLog(s) }
        }
    }

    func runCursorLockSelfTest(anchorOverride: CGPoint? = nil, keepSending: Bool = false) {
        let anchorDesc = anchorOverride.map { " 锚点=预置(\(Int($0.x)),\(Int($0.y)))" } ?? " 锚点=当前光标位置"
        appendLog("[GUI] 光标锁定自检：开始（6 秒，应用会自己投递移动事件模拟鼠标乱动）"
                  + anchorDesc
                  + (keepSending ? " 发包=开（复现真实跨屏负载）" : " 发包=关"))
        wireCoreLogging()
        DispatchQueue.main.async {
            let ok = InputController.shared.startCursorLockSelfTest(seconds: 6,
                                                                   anchorOverride: anchorOverride,
                                                                   keepSending: keepSending)
            if !ok {
                self.appendLog("[GUI] 自检无法开始：事件捕获没建立（缺「辅助功能 / 输入监控」授权）")
                return
            }
            if !keepSending {
                self.controllingRemote = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 6.3) {
                    if !self.connected { self.controllingRemote = false }
                }
            }
        }
    }

    @Published var peerName: String = ""
    @Published var fileActivity: String = ""

    /// 跨屏自检（**不需要连接 Windows**）。
    ///
    /// 用合成事件复现「从边缘滑出去 → 只浅浅深入一段 → 再推回本机」这条路径，
    /// 并检查"交回本机后压住边缘不会被立刻弹回对端"。
    /// 用来当场验证「鼠标过去之后回不来」这类**几何 + 时序**问题。
    func runSwitchSelfTest() {
        appendLog("[GUI] 跨屏自检：开始（约 1.5 秒，期间请**别动鼠标**）")
        wireCoreLogging()
        DispatchQueue.main.async {
            let ok = InputController.shared.startSwitchSelfTest()
            if !ok {
                self.appendLog("[GUI] 跨屏自检无法开始：事件捕获没建立（缺「辅助功能 / 输入监控」授权）")
            }
        }
    }

    func openAccessibilitySettings() {
        // 用系统权限请求 API：会弹出官方授权对话框，用户确认后系统自动把本 app 加进列表
        if !AXIsProcessTrusted() { _ = CGRequestPostEventAccess() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            self.axTrusted = AXIsProcessTrusted()
            NSWorkspace.shared.open(
                URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    func openInputMonitoringSettings() {
        // 输入监控没有「已授权」的独立查询，用 preflight 判断并请求
        if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            self.axTrusted = AXIsProcessTrusted()
            NSWorkspace.shared.open(
                URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
        }
    }
}

private func extractName(_ s: String) -> String {
    // 形如 "[MWB] [握手] 双向认证完成 ✓  对端机器名 = bunkr-2"
    if let r = s.range(of: "=") { return String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces) }
    return ""
}

// MARK: - 菜单栏

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let state = AppState()

    /// 网络路径监视器：用于"网络刚恢复"这种时刻立刻重试连接。
    private var pathMonitor: NWPathMonitor?
    /// 上一次网络是否可用。只在 **不可用 → 可用** 的跃迁上触发重试，
    /// 否则同状态的回调（切 WiFi 时会有好几条）会把重试刷成连点。
    private var lastPathUsable = true
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 离屏版式自检用：`MWB_RENDER_DARK=1` 强制深色外观。
        //
        // 【为什么需要】本项目所有颜色都走语义色（.primary/.secondary/Color.primary.opacity），
        // 一旦哪里写死了 light 系的灰，浅色下看不出来、深色下就是"一块白板"。
        // 但系统外观没法靠环境变量改，只能在这里显式设 NSApp.appearance ——
        // 不设这个变量时**完全不执行**，对正常使用零影响。
        if ProcessInfo.processInfo.environment["MWB_RENDER_DARK"] != nil {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        NSApp.setActivationPolicy(.accessory)   // 纯菜单栏应用，不占 Dock
        installMainMenu()

        // 指针增强（原「轨迹球助手」）：灵敏度 / 加速度 / 曲线 / 滚轮。
        // 跨屏时自动让路 —— 远端位移由 HID 原始数据驱动，本机改写会打架。
        MouseAssistEngine.shared.onStatus = { [weak self] s in self?.state.appendLog("[指针] " + s) }
        MouseAssistEngine.shared.start(remoteActive: { InputController.shared.isControllingRemote })
        // tap 是在独立线程上异步建立的，启动瞬间还看不到结果 —— 延迟一拍把它打成一行日志。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.state.appendLog("[指针] 事件监听：" + MouseAssistEngine.shared.pointerDiagnostics)
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            btn.image = menuIcon()
            btn.image?.isTemplate = true
            btn.toolTip = "鼠标助手"
            btn.action = #selector(togglePopover(_:))
            btn.target = self
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item

        popover.contentViewController = NSHostingController(rootView: ContentView(state: state))
        popover.behavior = .transient
        popover.delegate = self

        // 状态变化时刷新菜单栏图标
        state.$connected.sink { [weak self] on in
            DispatchQueue.main.async { self?.statusItem?.button?.image = self?.menuIcon(on) }
        }.store(in: &cancellables)

        // 界面语言一变就重建主菜单 —— NSMenuItem 的标题是**建好那一刻**取的值，
        // 不重建的话切了语言菜单还是旧语言（面板本身靠 @Published 自动重算）。
        // 顺带把已经打开的日志窗口标题也换掉。
        state.$appLanguage.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.installMainMenu()
                self.logWindow?.title = L("MWB 运行日志")
            }
        }.store(in: &cancellables)

        // 启动日志每次重开。⚠️ 但**不能直接清空** —— 2026-09-14 踩过这个坑：
        // 重启应用把用户上一次实测的日志整段抹掉，而那正是要排查的那一次（拖放失败）。
        // 改成"轮转一代"：旧日志挪到 /tmp/mwb_gui.prev.log，再开新日志。
        state.rotateLogOnStart()
        // 立刻把核心层的诊断出口接上：自检/快照等"不连接就跑"的场景没有连接过程，
        // 不在这里兜底的话，那些诊断日志会一行都落不了盘。
        state.wireCoreLogging()
        // 「系统唤醒 / 网络恢复」→ 立刻重试连接（见 wireWakeAndNetworkEvents 的说明）。
        wireWakeAndNetworkEvents()
        // 未授权时直接调用系统权限请求 API —— 会弹出官方授权对话框，
        // 用户点「打开系统设置」后系统会**自动把本 app 加入列表**，
        // 比让用户在列表里手动找／手动 + 添加可靠得多。
        //   CGRequestPostEventAccess  → 辅助功能（发送键鼠事件）
        //   CGRequestListenEventAccess→ 输入监控（捕获键鼠事件）
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            if !AXIsProcessTrusted() { _ = CGRequestPostEventAccess() }
            if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
            self?.state.axTrusted = AXIsProcessTrusted()
        }

        // 自检/快照模式下不自动连接 —— 避免连接状态干扰自检判定。
        // 例外：MWB_CURSOR_SELFTEST=send 需要**真的连上**才能复现"边发包边控制"的负载，
        // 所以那种情况下要放行 autoConnect。
        let cursorSelftestRaw = ProcessInfo.processInfo.environment["MWB_CURSOR_SELFTEST"]?.lowercased() ?? ""
        let cursorSelftestWantsConnection = cursorSelftestRaw.contains("send")
        let debugMode = (ProcessInfo.processInfo.environment["MWB_CURSOR_SELFTEST"] != nil
                            && !cursorSelftestWantsConnection)
            || ProcessInfo.processInfo.environment["MWB_SWITCH_SELFTEST"] != nil
            || ProcessInfo.processInfo.environment["MWB_RENDER_PANEL"] != nil
        if state.autoConnect && !debugMode {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.state.connect()
            }
        }

        // 协议自测：MWB_AUTOCONNECT=host:port（可配 MWB_KEY=<配对码>）启动即自动连接。
        //
        // 【为什么需要它】链路看门狗 / 自动重连这类逻辑只有在"连上之后对端突然消失"
        // 的场景里才会跑，而真实 Windows 端不一定随时在线（2026-09-14 排障时它就不通）。
        // 配合本仓库 CLI 的 `mwbmac --listen`（纯监听模式），就能在**完全本机**的环境里
        // 跑通「连上 → 断链 → 看门狗交回控制权 → 自动重连 → 恢复」整条链路，
        // 不必依赖对端机器在线。
        if let spec = ProcessInfo.processInfo.environment["MWB_AUTOCONNECT"] {
            let parts = spec.split(separator: ":")
            if let h = parts.first, !h.isEmpty {
                state.host = String(h)
                if parts.count > 1, let p = UInt16(parts[1]) { state.portText = String(p) }
                if let k = ProcessInfo.processInfo.environment["MWB_KEY"] { state.securityKey = k }
                state.appendLog("[GUI] MWB_AUTOCONNECT=\(spec) → 将于 1.5s 后自动连接")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    self?.state.connect()
                }
            }
        }

        // 自检模式：MWB_CURSOR_SELFTEST=<值> 启动时自动跑一次光标锁定自检
        // （给自动化验证和「一句话就能复现」用）。
        //
        // 值可以是这几个关键字的组合（大小写不敏感）：
        //   =1      锚点=当前光标位置，不发包
        //   =edge  先把光标挪到**屏幕左边缘**再取锚点 —— 复现真实跨屏条件（锚点 x≈0）
        //   =send  **保留发包**并自动连接 Windows —— 复现真实跨屏负载
        //          （★ 最重要：默认自检不发包，测不出"tap 被系统禁用"这一类成因）
        //
        // 配合 MWB_SELFTEST_EXIT=1 就能无人值守拿到结论。
        if let raw = ProcessInfo.processInfo.environment["MWB_CURSOR_SELFTEST"] {
            let v = raw.lowercased()
            let keepSending = v.contains("send")
            // 锚点预置（CG 坐标，左上原点）。用来做"锚点位置"的对照实验：
            //   edge    → 屏幕左边缘（x=0，复现真实跨屏）
            //   edgeN   → 左边缘 + 内缩 N px（二分定位是否边界坐标本身的问题）
            //   center  → 屏幕中央（对照组）
            //   x=N[,M] → 直接指定坐标
            let frame = CGDisplayBounds(CGMainDisplayID())
            let cur = CGEvent(source: nil)?.location ?? CGPoint(x: 400, y: 400)
            var anchor: CGPoint? = nil
            if v.contains("center") {
                anchor = CGPoint(x: frame.midX, y: frame.midY)
            } else if let r = v.range(of: "edge") {
                let rest = v[r.upperBound...].drop(while: { $0 == "=" })
                let n = Double(rest.prefix(while: { $0.isNumber || $0 == "." })) ?? 0
                anchor = CGPoint(x: frame.minX + CGFloat(n), y: cur.y)
            } else if let r = v.range(of: "x=") {
                let rest = v[r.upperBound...]
                let parts = rest.split(separator: ",")
                let nx = Double((parts.first ?? "").prefix(while: { $0.isNumber || $0 == "." })) ?? 0
                let ny = parts.count > 1
                    ? (Double(parts[1].prefix(while: { $0.isNumber || $0 == "." })) ?? Double(cur.y))
                    : Double(cur.y)
                anchor = CGPoint(x: CGFloat(nx), y: CGFloat(ny))
            }
            // 发包模式需要真的连上 Windows，所以延后到连接建立之后再跑。
            let delay: Double = keepSending ? 5.0 : 2.0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.state.runCursorLockSelfTest(anchorOverride: anchor, keepSending: keepSending)
            }
            if ProcessInfo.processInfo.environment["MWB_SELFTEST_EXIT"] != nil {
                // 延迟 + 6s 自检 + 余量
                DispatchQueue.main.asyncAfter(deadline: .now() + (keepSending ? 12.5 : 9.5)) { exit(0) }
            }
        }

        // 跨屏切换自检：MWB_SWITCH_SELFTEST=1
        // 用合成事件复现「从边缘滑出去、只浅进一段、再推回来」，
        // 验证"回得来"以及"交回本机后不会被立刻弹回对端"。
        if ProcessInfo.processInfo.environment["MWB_SWITCH_SELFTEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                _ = InputController.shared.startSwitchSelfTest()
            }
            if ProcessInfo.processInfo.environment["MWB_SELFTEST_EXIT"] != nil {
                // 2s 延迟 + 1.5s 自检 + 余量
                DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { exit(0) }
            }
        }

        // 调试：MWB_RENDER_PANEL=/path.png 时把配置面板离屏渲染成 PNG。
        // 菜单栏可能被设成自动隐藏（点不到图标），这个开关用来目视检查版式是否完整。
        //
        // 【为什么不用 ImageRenderer】ImageRenderer + @EnvironmentObject 在本机实测
        // 必崩：`Fatal error: No ObservableObject of type AppState found`（8:39 复现）。
        // 改用 NSHostingView —— 它走的是真实视图层级 + 布局管线，环境对象注入可靠，
        // 再用 cacheDisplay 抓成位图。
        //
        // 会产出两张：
        //   <out>                 面板**全部内容**（高度不限）→ 看内容总高，判断会不会显示不全
        //   <out 同目录>/popover.png  真实 Popover（372×≤560）→ 看用户实际所见
        if let out = ProcessInfo.processInfo.environment["MWB_RENDER_PANEL"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }

                /// 把一个 SwiftUI 视图塞进离屏 NSHostingView，抓成 PNG。
                /// - Parameter intrinsicHeight: true = 高度由内容决定；false = 用 maxHeight 封顶
                @discardableResult
                func snap<V: View>(_ view: V, to path: String, maxHeight: CGFloat) -> CGSize? {
                    let host = NSHostingView(rootView: view)
                    host.frame = NSRect(x: 0, y: 0, width: 372, height: 80)
                    host.layoutSubtreeIfNeeded()
                    let h = min(max(host.fittingSize.height, 80), maxHeight)
                    host.frame = NSRect(x: 0, y: 0, width: 372, height: h)
                    host.layoutSubtreeIfNeeded()

                    // 放进一个不显示的窗口，保证 SwiftUI 真正走上屏管线。
                    let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 372, height: h),
                                       styleMask: [.borderless], backing: .buffered, defer: false)
                    win.contentView = host
                    win.layoutIfNeeded()

                    defer { win.contentView = nil }
                    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                        self.state.appendLog("[GUI] 快照失败：拿不到位图缓存 (\(path))")
                        return nil
                    }
                    host.cacheDisplay(in: host.bounds, to: rep)
                    guard let png = rep.representation(using: .png, properties: [:]) else {
                        self.state.appendLog("[GUI] 快照失败：PNG 编码失败 (\(path))")
                        return nil
                    }
                    do {
                        try png.write(to: URL(fileURLWithPath: path))
                        let size = CGSize(width: host.bounds.width, height: host.bounds.height)
                        self.state.appendLog("[GUI] 快照已写入 \(path) "
                            + "(\(Int(size.width))x\(Int(size.height)))")
                        return size
                    } catch {
                        self.state.appendLog("[GUI] 快照写盘失败 \(path): \(error)")
                        return nil
                    }
                }

                // ① 当前页签的全部内容（高度给足，看真实总高）
                //
                // 注意面板是「固定栏 + 可滚动内容」结构：头部状态条、页签栏、底栏都不参与滚动，
                // 所以判断"会不会显示不全"要拿「页签内容高」跟「面板高 − 固定栏」比，
                // 不能跟面板总高比。固定栏实测约 124pt（头部 53 + 页签栏 33 + 底栏 37 + 分隔线）。
                let cap = ContentView.panelHeight
                let full = snap(PanelSnapshot(state: self.state)
                                    .frame(width: 372)
                                    .background(Color(nsColor: .windowBackgroundColor)),
                                to: out, maxHeight: 20_000)
                if let full {
                    let chrome: CGFloat = 124
                    let usable = cap - chrome
                    let tab = ProcessInfo.processInfo.environment["MWB_RENDER_TAB"] ?? "basics"
                    self.state.appendLog("[GUI] 页签 \(tab) 内容高 = \(Int(full.height))pt"
                        + "（面板 \(Int(cap))pt − 固定栏 \(Int(chrome))pt = 可用 \(Int(usable))pt）"
                        + (full.height > usable ? " ⚠️ 超出，需滚动" : " ✅ 可完整显示"))
                }

                // ② 真实 Popover 外观（与用户实际所见同尺寸）
                let dir = (out as NSString).deletingLastPathComponent
                snap(PopoverSnapshot(state: self.state)
                        .background(Color(nsColor: .windowBackgroundColor)),
                     to: dir + "/popover.png", maxHeight: cap)

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
            }
        }

        // 调试：MWB_SHOW_PANEL=1 时启动后自动弹出配置面板
        // （菜单栏被设成自动隐藏时没法点图标，这个开关方便目视检查版式）
        if ProcessInfo.processInfo.environment["MWB_SHOW_PANEL"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                self?.togglePopover(nil)
            }
        }

        installSignalHandlers()
    }

    /// 命令行退出（`pkill -x MWBMacClientApp` / `kill`）也必须恢复光标联动。
    ///
    /// 默认 SIGTERM 会直接终止进程，**不走 applicationWillTerminate** ——
    /// 如果当时正处于「已解耦」状态，用户的光标会推不动，只能注销/重启恢复。
    /// 用 DispatchSourceSignal 把处理搬回主队列执行（信号处理函数里不能调用 CG API）。
    /// 订阅「系统从睡眠唤醒」与「网络路径变化」，把它们转成一次**立刻重连**。
    ///
    /// 【为什么必须有】退避在"对端在线但没就绪"（= 它刚启动）时会爬到 180~600s 那一档，
    /// 之后哪怕对端已经完全就绪，我们也要干等最多 10 分钟 —— 用户的观感就是
    /// 「Windows 开了，Mac 老半天不连」。而"Mac 刚被唤醒 / 网络刚恢复"正是最该立刻探一次的时刻。
    private func wireWakeAndNetworkEvents() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleSystemWake(_:)),
            name: NSWorkspace.didWakeNotification, object: nil)

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let usable = (path.status == .satisfied)
            let was = self.lastPathUsable
            self.lastPathUsable = usable
            // 只在「不可用 → 可用」的跃迁上触发，避免同状态的多条回调把重试刷成连点。
            guard usable, !was else { return }
            self.state.retryNow(reason: "网络已恢复")
        }
        monitor.start(queue: DispatchQueue(label: "mwb.netpath"))
        pathMonitor = monitor
    }

    @objc private func handleSystemWake(_ note: Notification) {
        state.retryNow(reason: "系统已从睡眠唤醒")
    }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                self?.state.appendLog("[GUI] 收到退出信号，正在恢复光标联动后退出")
                self?.state.disconnect()
                // ★ 必须在这里也还原指针参数。
                //   本分支直接 `exit(0)`，**不会**走 `applicationWillTerminate`，
                //   所以「退出即还原系统指针参数」的承诺在 `pkill` / `kill` /
                //   命令行停止这些最常用的场景下本来是失效的：系统被留在
                //   App 写入的 CPI / 加速度上，脏标记也一直是 1 ——
                //   下一次启动就会误判为「异常退出」，反复把基线搅乱。
                MouseAssistEngine.shared.stop()
                InputController.shared.releaseCursor()
                // ★ 先把日志队列排空再退：否则上面这几行的落盘会被 exit(0) 掐掉
                //   （曾经因此看不到 ByeBye 的确认，白怀疑了一轮）。
                self?.state.flushLog()
                exit(0)
            }
            src.resume()
            signal(sig, SIG_IGN)   // 交给 DispatchSource 处理，避免默认终止
            signalSources.append(src)
        }
    }

    private var signalSources: [DispatchSourceSignal] = []

    private var cancellables = Set<AnyCancellable>()

    /// 退出时务必恢复「鼠标 → 光标」联动。
    /// 否则 App 在解耦状态被杀掉，用户的光标会推不动，只能注销/重启才能恢复。
    func applicationWillTerminate(_ notification: Notification) {
        pathMonitor?.cancel()
        pathMonitor = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        // 先还原指针参数（HIDPointerResolution / HIDMouseAcceleration），
        // 再释放光标关联 —— 顺序无关但两件都必须做：漏一件就会留下
        // 「退出后指针手感变了」或「光标推不动」的尾巴。
        MouseAssistEngine.shared.stop()
        MWBMacClientCore.InputController.shared.releaseCursor()
    }

    private func menuIcon(_ on: Bool = false) -> NSImage? {
        let name = on ? "cursorarrow.rays" : "cursorarrow"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "MWB")
        return img
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let btn = statusItem?.button else { return }
        // 右键直接给快捷菜单（连接/断开 + 退出），不用先开面板再找按钮
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu(from: btn)
            return
        }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            state.axTrusted = AXIsProcessTrusted()
            // ★ 显式给出面板尺寸（而不是让 NSPopover 按内容自适应）：
            //   自适应会把面板压到"刚好装下内容"的高度（实测 478pt），而内容一展开
            //   「高级设置」就超了，用户只能在小窗口里滚。这里按屏幕可用高度撑开。
            popover.contentSize = NSSize(width: 372, height: ContentView.panelHeight)
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    // MARK: - 面板生命周期

    /// 面板收起时清掉「正在等用户按键 / 点鼠标」的两种捕获状态。
    ///
    /// 【为什么必须做】两种捕获都在等"下一次输入"，而它们都有副作用：
    ///   · 键盘捕获挂的是 `NSEvent` 局部监听 —— App 不再是活动状态就收不到键，
    ///     界面会永远停在「正在捕获…」，监听器还一直挂着；
    ///   · 鼠标捕获会**吞掉**下一次鼠标点击 —— 面板已经收起还挂着，用户点别处会莫名没反应。
    /// 收起就清干净，保证"没在配置时"的行为与往常完全一致。
    func popoverDidClose(_ notification: Notification) {
        KeyCaptureEngine.shared.cancel()
        state.cancelMouseButtonCapture()
    }

    // MARK: - 退出 / 菜单

    /// 纯菜单栏（accessory）应用默认没有主菜单，⌘Q 不会生效。
    /// 手工装一个最小主菜单，让 ⌘Q 能正常退出。
    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("关于 MWB"),
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        let quit = NSMenuItem(title: L("退出 MWB"), action: #selector(quitApp(_:)), keyEquivalent: "q")
        quit.target = self
        appMenu.addItem(quit)
        appItem.submenu = appMenu
        // 「查看日志」也挂到主菜单，方便 ⌘L 打开独立日志窗口
        let viewItem = NSMenuItem()
        mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: L("视图"))
        let logsItem = NSMenuItem(title: L("查看日志"), action: #selector(showLogWindow(_:)), keyEquivalent: "l")
        logsItem.target = self
        viewMenu.addItem(logsItem)
        viewItem.submenu = viewMenu
        NSApp.mainMenu = mainMenu
    }

    private func showContextMenu(from btn: NSStatusBarButton) {
        let menu = NSMenu()
        let toggle = NSMenuItem(title: state.connected ? L("断开连接") : L("连接到 Windows"),
                                action: #selector(ctxToggleConnect(_:)), keyEquivalent: "")
        toggle.target = self
        toggle.isEnabled = !state.connecting
        menu.addItem(toggle)
        menu.addItem(.separator())
        let logs = NSMenuItem(title: L("查看日志…"), action: #selector(showLogWindow(_:)), keyEquivalent: "l")
        logs.target = self
        menu.addItem(logs)
        let selfTest = NSMenuItem(title: L("光标锁定自检（6 秒）"),
                                  action: #selector(ctxCursorSelfTest(_:)), keyEquivalent: "")
        selfTest.target = self
        selfTest.isEnabled = !state.connected
        menu.addItem(selfTest)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("退出 MWB"), action: #selector(quitApp(_:)), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: btn.bounds.minY - 4), in: btn)
    }

    @objc private func ctxToggleConnect(_ sender: Any?) {
        state.connected ? state.disconnect() : state.connect()
    }

    @objc private func quitApp(_ sender: Any?) { state.quit() }

    @objc private func ctxCursorSelfTest(_ sender: Any?) { state.runCursorLockSelfTest() }

    // MARK: - 日志窗口
    //
    // 日志不再塞在菜单栏下拉面板里（面板高度有限，日志会把其它设置挤到屏幕外）。
    // 改为独立的可缩放窗口，需要时再打开；面板只留一个入口按钮。

    private var logWindow: NSWindow?

    @objc func showLogWindow(_ sender: Any?) {
        if let w = logWindow {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 440),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = L("MWB 运行日志")
        w.isReleasedWhenClosed = false
        w.contentViewController = NSHostingController(
            rootView: MWBLogView(state: state))
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        logWindow = w
    }
}
