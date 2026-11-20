# 审计：跨屏拖拽断掉 + 本机滚轮不跟手

日期：2026-11-20
对象：`MWBMacClient-RawHID` v1.5.0（鼠标助手）

---

## 一、跨屏拖拽：按住的动作消失

### 根因（已坐实）

本机侧按下的鼠标键**完全没有记账**，跨屏那一刻也只发了位移包：

```
.leftMouseDown  →  if !swallowingInput { return pass }   // 到此为止，没记录按键
handleMouseMoved →  hasCrossedEdge → enterRemote()
enterRemote()   →  sendMouseMovePacket(force: true)      // 只有 MOVE，没有 DOWN
```

于是 Windows 侧从头到尾**没收到过 `WM_LBUTTONDOWN`**——那边根本不存在"按住"这回事。
表现就是：在 Mac 上一路拖得好好的，光标一进 Windows，拖拽就"松手"了。

另外记一笔：`remotePressedButtons` 原来存的是 `WM_*BUTTONDOWN` 标志位，
补发抬起时按标志位反查，侧键一律被映射成 `WM_MBUTTONUP`（抬起的是中键）——
侧键拖拽会在对端永久卡住。

### 修复

1. 新增 `localPressedButtons`（存 macOS 按键号），在本机侧按下/抬起时记账。
2. `enterRemote()` 在**发第一帧位移之前**补发 DOWN。
   顺序不能反：先到的 MOVE 会被当成悬停，之后的移动就没有"按住"语义了。
3. 记账之外再取一次硬件真值：`CGEventSource.buttonState(.combinedSessionState, ...)`。
   覆盖"远端拖拽被强制交回本机、手还按着又推回去"这种记账已失效的场景。
   （该 API 只认左/右/中，侧键仍靠记账。）
4. `remotePressedButtons` 改存 macButton 号，`sendButtonPacket(macButton:down:)` 统一出包，
   顺带修掉侧键抬起映射错误。

### 仍未覆盖（需要在真机上确认）

- **拖拽开始于 Windows 侧、中途断掉**：这条路径没有补发 DOWN，理论上不该断，
  但若中途发生「链路抖动 → `forceReleaseRemote` → `releaseRemoteButtons()`」，
  会补发 UP 把拖拽结束掉。日志里那行 `[MWB] 离开远端：已补发 N 个鼠标抬起包`
  就是现场证据 —— 复现时看一眼有没有它。
- **跨屏后本机那个拖拽的收尾**：给 Windows 补了 DOWN，但 Mac 上原本那个拖拽
  仍处于"按住"状态（我们吞掉了它的 UP）。用户松手后本机 App 可能停在幻影拖拽态。
  正确做法是跨屏时向本机合成一个带标记的 UP，把本地拖拽干净收尾；
  但合成 UP 会在边缘位置"落点"，拖文件时有误投放风险，**没有擅自加**。

---

## 二、本机滚轮不跟手

### 先排除的

- 系统参数正常：`com.apple.mouse.scaling=3`、`com.apple.scrollwheel.scaling=0.3125`、
  `HIDScrollAcceleration=20480`，都是 macOS 默认值。
- MWB 本机侧对滚轮是**纯放行**（`guard swallowingInput` 之后才转发），不改写。
- 滚轮包不受鼠标位移的 8ms 限流影响（它直接 `onCaptured`，不走 `sendMouseMovePacket`）。

### 根因：三套 delta 单位错配

`CGEvent` 的滚轮事件同时带三个字段，**单位不同**：

| 字段 | 单位 | 一个刻度典型值 |
|------|------|----------------|
| `scrollWheelEventFixedPtDeltaAxis1` | 点（16.16 定点） | ≈3.0 |
| `scrollWheelEventPointDeltaAxis1` | 点（整数） | ≈3 |
| `scrollWheelEventDeltaAxis1` | **行** | 1 |

旧实现取"优先 fixedPt"的**单一基准**（单位=点），再把这个值同时写进三个字段：

```swift
event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: point)   // point 是"点"！
```

后果有两层：
1. 行字段被放大到"点数"那么大的值 —— 倍数取决于设备的「点/行」比例，换滚轮手感就变；
2. 慢速档更糟：点值经小数累积后取整常常是 **0**，行字段跟着变 0，
   用户滚了轮子页面完全不动 —— 正是「滚动很少或没有滚动」。

### 修复

三个字段**各按自己的原值 × gain**，行字段单独过整数累积器：

```swift
let fpOut  = fpIn  * gain          // 点，可带小数
let ptOut  = ptIn  * gain          // 点
var lineOut = lineIn * gain        // 行，离散轮用累积器保住小数
```

速度上限 3.0 → 6.0（原来 3.0 在"每格 3 点"的设备上仍然偏小）。

### 诊断工具

```bash
defaults write com.laozhao.mwb.rawhid MWBScrollProbe -bool true   # 重开 App 生效
# 滚几下滚轮，日志里会出现：
# [MWB] 滚轮探针 #1：连续=0 阶段=0 惯性=0 定点Δ=3.00 点Δ=3 行Δ=1
defaults write com.laozhao.mwb.rawhid MWBScrollProbe -bool false
```

只打前 20 条。`连续=0` 是离散滚轮（改写会生效）；`连续=1` 表示被当作触控板，
需要同时打开「也作用于触控板」才会被改写。

---

## 三、其余优化建议（按性价比排序）

| # | 问题 | 影响 | 建议 |
|---|------|------|------|
| 1 | `ButtonEngine` 的 tap 挂在**主 RunLoop**（MWB 的在独立线程） | 面板重绘/日志写盘时，曲线与滚轮改写会被主线程拖住，体感就是"发涩" | 把 tap 迁到独立线程 + 自己的 RunLoop，与 MWB 的 `captureRunLoop` 同构 |
| 2 | `isControllingRemote` 捕获线程写、主线程读，无同步 | arm64 上 Bool 不会撕裂，实测无异常，但属 UB | 用 `OSAllocatedUnfairLock` 包一层快照读取 |
| 3 | 跨屏拖拽后本机残留"按住的拖拽" | 松手后本机 App 可能停在幻影拖拽 | 跨屏时向本机合成带标记的 UP；需在 tap 里按标记过滤，避免被判成远端 UP |
| 4 | Windows → Mac 方向不能"接着拖" | 推回来时直接补发 UP，拖拽在对端结束 | 若要支持，需要在 `leaveRemote` 时给本机补 DOWN（与本轮相反的镜像逻辑） |
| 5 | 滚轮无自适应曲线 | 慢滚与快滚同一倍数，精细定位时容易过冲 | 参照 `pointerCurve.progressive`：慢滚 1:1、快滚放大 |
| 6 | 滚轮包是同步 socket 写 | 对端拥塞时 tap 线程被写阻塞，可能触发 `tapDisabledByTimeout` | 滚轮也走 mailbox，与位移包一样异步投递 |

---

# 第二轮：1 / 2 / 5 / 6 项落地 + 界面审计

用户选定「3、4 不改，其余优化」，同时要求按 UI 规范整体复检。

## 一、四条优化的实际做法

### ① 事件 tap 迁出主线程

原来：`CFRunLoopAddSource(CFRunLoopGetMain(), …)`。
主线程在做面板重绘、滚动日志、写盘，tap 回调就排在它们后面。

现在：独立 `Thread`（`.userInteractive`，栈 512KB）+ 自己的 `CFRunLoop`，
与 MWB 的 `captureRunLoop` 同构。

生命周期上有两处必须小心：

```swift
// stop()：拆 tap 必须在事件线程自己身上做（CFMachPort 只能在其 RunLoop 销毁）
CFRunLoopPerformBlock(rl, .commonModes) { self.destroyTapOnCurrentThread() }
CFRunLoopWakeUp(rl); CFRunLoopStop(rl)
// 并等待 thread.isFinished —— 不等的话「先 stop 再 start」会并存两条 tap，
// 一次移动被改写两遍，症状是"退出登录时指针突然飞快"
```

另加 `threadGeneration` 代号，防止旧线程退出时把新线程的句柄清掉。
诊断串直接打印：`tap=已建立 线程=TrackballAssistTap 监听=滚轮`。

### ② 跨线程状态加锁

`isControllingRemote` 原先在事件线程写、助手 tap 线程每帧读。
arm64 上 Bool 不会撕裂，实测也正常，但编译器有权把循环里的读提到外面 —— 属 UB。

```swift
private let remoteStateLock = NSLock()
private var _isControllingRemote = false
public var isControllingRemote: Bool { 加锁读 }
private func storeControllingRemote(_ v: Bool) { 加锁写 }
```

**顺带排掉一个隐性重载陷阱**：类里原本就有
`public func setControllingRemote(_ v: Bool, reason: String = "")`，
若把内部写入口也叫 `setControllingRemote(_:)`，单参调用会按
"少用默认参数者优先"解析 —— 这条规则对读代码的人不可见，哪天真被解析到
另一个重载，状态机会在**没有任何报错**的情况下少走一步。
改名 `storeControllingRemote`，语义写在调用处。

### ⑤ 滚轮自适应曲线（含一处数学错误）

设计意图：慢滚 1:1 保精度，快滚才到用户设定的倍数。

第一次实现写成了：

```swift
gainScale = 1 + (speed - 1) * n      // 然后在 applyScroll 里再乘 speed
```

等于 `speed²`。实测日志直接暴露：

```
速率125行/秒 曲线2.00  V:1.00/10.00/1→4.00/40.00/4   ← 2.0× 档实际 4×
速率10行/秒  曲线1.01  V:1.00/10.00/1→2.02/20.15/2   ← 慢滚也没到 1:1
```

两个承诺同时做反。改为直接算**总增益** `1 + (speed-1)*n`：

```
速率125行/秒 增益2.00  → 2.00/20.00/2
速率31行/秒  增益1.68  → 1.68/16.75/1
速率10行/秒  增益1.01  → 1.01/10.07/1
```

速率用相邻事件的「行/秒」估算（`dt` 夹在 1~300ms，暂停超过 300ms 自动回落），
8 行/秒以下算慢、45 行/秒以上算快，中间 smoothstep 过渡。

**默认值改为关**：慢滚收敛到 1:1 恰好与"滚得不够多"冲突 ——
普通人一格一格地读，速率只有 5~10 行/秒，打开后第一感受是"怎么还跟以前一样慢"。
它适合"既要微调又要快速扫"，应该由用户明白代价后自己开。

### ⑥ 按键/滚轮异步投递

`connection.send` 最终是 `CFWriteStreamWrite`（阻塞，写超时 2s）。
它原来在 tap 回调里同步执行 —— 链路一抖（本机 WiFi 实测每 500ms 一次
60~85ms 尖峰），tap 就被卡住，系统在等我们返回，**整个输入流一起停顿**。
移动包早前已走信箱，按键/滚轮却还在同步路径上，这就是"一顿一顿"的残留。

新增 `OrderedOutbox`：有界 FIFO（256），tap 回调只做"加锁 + 追加"。

| 包类型 | 合并规则 | 为什么 |
|---|---|---|
| 移动 | 替换队尾 | 位置幂等，只留最新一帧 |
| 同向滚轮 | delta 累加 | 语义等价于连滚几格 |
| **反向滚轮** | **不合并** | +120 与 −120 相加为 0 = 把用户两下滚轮吞掉 |
| 按键 | 永不合并 | 丢一个 DOWN/UP 就让对端键位卡住 |

取用顺序是**先信箱、后 outbox**：移动包只在 outbox 为空时才进信箱，
所以信箱那一帧一定排在 outbox 所有包之前；反过来先取 outbox 会让
"后发生的移动"插到"先发生的按键"前面 —— 拖拽又断。

逆命题也要处理：outbox 忙时移动包必须一起排队（`submitMoveIfBusy`），
否则信箱被优先取走，跨屏瞬间补发的 DOWN 会被后来的 MOVE 顶到后面，
Windows 收到的是"先悬停后按下"，拖拽依旧断。

离线断言 24 条（`mwbmac --outbox-selftest`），覆盖：顺序、合并不跨按键、
反向滚轮不合并、水平/垂直不互并、容量上限丢弃最旧、并发计数自洽。

## 二、界面审计与改造

### 问题清单（按严重度）

| # | 问题 | 表现 |
|---|---|---|
| 1 | 只有指针页有卡片，其余三页是裸分割线 | 切页像切了两个应用 |
| 2 | 开关位置三种：左、中、右（`Toggle(label)` / `.labelsHidden()`） | 右边界参差，扫读时眼睛要来回跳 |
| 3 | 说明文字混用 `.caption`（与控件标签同级）和 `.caption2` | 一页四五段就"糊成一片" |
| 4 | 基础设置里"远端速度 / 隐藏光标 / 两套自检"没有标题 | 说不出这一坨是干什么的 |
| 5 | 指针页预设下拉裸在页面顶部，与下方卡片无视觉联系 | 像"另一个功能" |
| 6 | 「滚轮」与键盘映射页的「滚轮方向反转」同名 | 不知道该改哪个 |
| 7 | 自定义映射的解析结果悬在页面最末尾 | 像一句无主的标签 |
| 8 | 两个捕获按钮文案完全相同 | 分不清捕获哪个方向 |

### 改法

- **Card** 统一分组（标题 + SF Symbol 图标 + 可选右上角短标签），
  底色用 `Color.primary.opacity(0.045)` 而不是写死灰白 —— 深色模式下自动
  变成"淡白高光"，不会出现"深色里一块白板"。
- **ToggleRow**：标题 + Spacer + 开关，右边界一律对齐。
- **SliderRow**：标签 + 滑块 + 等宽数字（`monospacedDigit`）+ 固定宽度右对齐。
- **Hint**：统一 10.5pt + secondary + 行距 1.5。
- 基础设置新增「跨屏指针」卡片，把上述三项收进去。
- 指针页「预设」独立成卡；「滚轮」改名「滚轮（本机）」。
- 解析结果移到编辑框正下方；两个捕获按钮分别叫「捕获本机组合」「捕获远端组合」。

### 复查方式

离屏渲染逐页截图（`MWB_RENDER_PANEL` / `MWB_RENDER_TAB` / `MWB_RENDER_DARK`），
对每页检查：右对齐、截断、重叠、卡片间距、深色模式对比度。

结论：五页统一；深色模式层次正常；`基础设置` 内容高度 838pt → 972pt
（卡片内边距所致，面板本身可滚动，未超 `panelHeight` 上限）。

## 三、仍然没做的

| # | 项 | 原因 |
|---|---|---|
| 3 | 跨屏后本机残留幻影拖拽 | 需向本机合成带标记的 UP，有误投放风险，用户已确认不改 |
| 4 | Windows → Mac 方向"接着拖" | 需镜像逻辑，用户已确认不改 |
| — | 助手 tap 与 MWB tap 合并成一条 | 分属会话层/设备层，合并会破坏"先 MWB 后助手"的既有时序 |
