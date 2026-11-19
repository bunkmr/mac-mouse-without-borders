# MWB 跨屏问题诊断报告

日期：2026-09-16 20:55
对象：`/Applications/MWB.app`（v1.4 build 5，arm64 release）
对端：Windows `bunkr-2` @ 192.168.2.136

---

## 一、「Win 鼠标只能推到 Mac 屏幕水平 2/3 处」——已定位并修复 ✅

### 根因

`InputController.mainScreenSize()` 用了 **`NSScreen.main`**：

```swift
// ❌ 错
private func mainScreenSize() -> CGSize {
    if let screen = NSScreen.main { return screen.frame.size }
    return CGSize(width: 1920, height: 1080)
}
```

`NSScreen.main` 的语义是「**当前接收键盘事件的窗口所在屏幕**」——
**不是主显示器**。App 处于后台 / 无 key window 时，**实测返回「鼠标光标当前所在的屏幕」**。

**你的环境实测**（`scripts/screen_dump.swift`）：

```
NSScreen.screens[0] = 1536x864   MR2430（主屏，= CGMainDisplayID）
NSScreen.screens[1] = 1024x768   Sidecar Display (AirPlay)   ← iPad 随航副屏
```

**1024 ÷ 1536 = 2/3** —— 与现象**精确吻合**。

失效链条：

1. 光标落进 Sidecar 副屏 → `NSScreen.main` 变成 1024x768
2. 远端注入的归一化坐标被钳在 `x ≤ 1024`（主屏的 2/3）
3. 光标被钳住后**仍落在副屏** → 基准继续是 1024 → **自锁死循环，永远出不来**

### 修复

1. `mainScreenSize()` 改用 **`CGDisplayBounds(CGMainDisplayID())`**（不依赖任何窗口/焦点状态）
2. `startRemoteControl()` 里 `motionRefSize` 原本取 `localScreenFrame(containing:)`
   （同样是"光标所在屏"，副屏时变 1024 → **位移被放大 1.5 倍**）→ 改为 `mainScreenSize()`，
   保证**注入侧与捕获侧同基准**
3. 新增一次性诊断日志

### 验证（已确认生效）

```
20:49:23 [MWB] 坐标基准(主显示器)=1536x864  全部屏幕=[1536x864]  NSScreen.main=1536x864
20:49:23 [MWB] 位移映射=按本机屏幕比例 参考=1536x864
```

参考值从错误的 **1024x768** 变为正确的 **1536x864**。

> 注：20:49 时 `全部屏幕=[1536x864]` 说明 Sidecar 已断开。
> 修复不依赖副屏是否存在，日后接回 iPad 也不会再复现。

---

## 二、双向 0.几秒卡顿 —— MWB 代码内三个环节全部排除

| 检查 | 方法 | 结果 |
|---|---|---|
| **HID 硬件层** | `hidcg`（`IOHIDManager`，绕开 WindowServer 与全部 tap） | **同样有空洞**：20s 内 24 次 >25ms、最大 428ms，**与 CG 层一一对应** |
| MWB 主线程 | `/usr/bin/sample` 4s | **98% 在 `mach_msg` 空闲等待** |
| MWB 捕获线程 | 同上 | 仅 6% 时间处理事件（≈50µs/事件） |
| MWB 接收线程 | 同上 | 正常阻塞在 `CFReadStreamRead` |
| 系统 CPU | `proc_pid_rusage` 全进程扫描 | **合计 1.0%**（空闲） |

**空洞一一对应的含义**：HID 驱动层（在 WindowServer **和所有 tap 之前**）就已经缺事件，
说明**空洞产生于硬件/驱动/USB 层，与外发代码无关**。

### 关键细节

- **HID 层"空洞时坐标位移只有 0~1px"，但仍有 561~627Hz 上报**
  → 鼠标静止时也会持续上报"零位移"报告 ⇒ **空洞 = 连零位移报告都没发，USB 轮询真的中断了**
  → **不是"手停了"**
- 鼠标是 `USB Device`（**无正规描述符**，VendorID `0x09da` A4Tech，12 Mb/s）
- 挂在 **GenesysLogic USB2.1 Hub** 上，**同一 hub 还挂着 iPad（500mA 快充）**

### 网络侧

- `route -n get 192.168.2.136` → **interface: en0 = WiFi**（5GHz Ch36 80MHz / 802.11ax）
- **没有任何有线接口有 IP**（en5/en6/en7 全无）⇒「我用的局域网」实为无线
- 早前实测该 WiFi 有**精确每 500ms 一次、60~143ms 的延迟尖峰**（时间驱动，与流量无关）
- 20:52 实测 en0 承载 ↓9.7 / ↑5.2 Mbps（当时 MWB 未在跨屏 ⇒ 非 MWB 流量）
- 主显示器 MR2430 3072x1728(物理)→1536x864(逻辑)，与内置 XDR 屏**镜像**，**再加 Sidecar 共 3 屏**

### 理论解释

鼠标包约 200Hz，TCP 撞上 60~143ms 尖峰会触发 **head-of-line blocking**；
而 MWB 用 **AES-CBC 链式加密 —— 字节流必须保序、一个包都不能丢**，
所以一个尖峰就积压十几个位置包。**丢包缓解不可行**（链式加密会整条解不开）。

---

## 三、请你按顺序验证（每步都能一锤定音）

| # | 动作 | 验证什么 |
|---|---|---|
| 1 | **鼠标换 USB 口**（直插 MacBook，不经 hub）；或临时拔掉 iPad | USB 轮询中断 / Hub 供电竞争 |
| 2 | **插网线**（第 1 优先网络服务就是 USB 有线，插上自动切换） | WiFi 500ms 周期尖峰 |
| 3 | 临时**关闭 Sidecar** | WindowServer 3 屏负载 + 视频编码 |

做完 1、2 若仍卡，告诉我，我再往下挖。

---

## 附：本次新增的诊断工具

| 工具 | 用途 |
|---|---|
| `~/.workbuddy/skills/macos-input-sharing-troubleshoot/scripts/hidcg.swift` | **同进程双层采集**：`IOHIDManager`（驱动原始报告）+ `CGEventTap`（`.headInsert`，排在 MWB 之前）。两层同为 mach tick，天然同轴可对齐 |
| 同目录 `screen_dump.swift` | 打印 `NSScreen.screens` / `NSScreen.main` / `CGMainDisplayID` / 活动显示器 —— 任何"坐标/边缘"类怪现象的起点 |

**为什么"再挂一个 CGEventTap 做对照"是无效的**：
MWB 的 tap 是 `.defaultTap`（可修改）+ `.cghidEventTap`，系统会**同步等它的回调返回**
才继续分发 —— 它一旦慢，链上所有 tap 会一起看到同一批空洞。
**只有 `IOHIDManager` 能绕开 WindowServer 与全部 tap。**
