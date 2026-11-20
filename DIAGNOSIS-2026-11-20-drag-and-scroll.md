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
