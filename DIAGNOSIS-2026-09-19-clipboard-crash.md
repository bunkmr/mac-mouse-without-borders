# 诊断：Windows 截图后 Mac 端 App「自动退出」

> 日期：2026-09-19
> 现象：在 Windows 上截图（Win+Shift+S / PrintScreen）后，Mac 端的 MWB 进程消失。
> 结论：**老 bug，非新功能回归**。剪贴板接收路径的**数据竞争导致堆破坏** → `abort()`。
> 修复：`ClipboardSync` 按连接隔离缓冲 + 加锁 + 地址复用防护。已装机验证。

---

## 1. 取证

### 1.1 现场

| 证据 | 内容 |
|---|---|
| 进程 | `pgrep` 无 MWB 进程 —— 已死 |
| 日志 | `/tmp/mwb_gui.log` 在 **18:56:27 戛然而止**：既无正常退出行，也无 SIGTERM 处理行 |
| 崩溃报告 | `~/Library/Logs/DiagnosticReports/MWBMacClientApp-2026-09-19-185632.ips`（与日志中断同刻） |
| 另一起 | `...-2026-09-19-092741.ips`（当天早上，**v1.4**，之前未察觉） |

> 判据提醒：日志"没有正常退出行"**排除了外部信号杀**（SIGTERM 处理器会打 `[GUI] 收到退出信号`）。
> 无退出行 + 有崩溃报告 = 自行崩死。

### 1.2 崩溃栈（18:56:32）

```
libsystem_malloc.dylib   free_medium_botch → malloc_zone_error → abort
libswiftCore.dylib       Array._createNewBuffer → _consumeAndCreateNew → swift_release_dealloc
MWBMacClientCore         ClipboardSync.appendRemoteChunk(_:isImage:)      ← ClipboardSync.swift:228
MWBMacClientCore         MWBClient.handle(_:)                            ← Client.swift:1632
MWBMacClientCore         MWBConnection.receiveLoop
```

栈顶是 `free_medium_botch` —— `malloc` 在释放一块**指针已非法**的内存时主动 `abort`。
`appendRemoteChunk:228` 正是 `pending.append(contentsOf: bytes)`：**给累积数组扩容、释放旧 buffer 时踩空**。

### 1.3 决定性证据：崩溃瞬间有几个接收线程？

解析 `.ips` 的全部线程后：

- **[7]** 崩掉的 `MWBReceive`（正在 `appendRemoteChunk`）
- **[10]** 另一个 `MWBReceive`（正在 `CCCrypt` 解密）
- **3 个 `MWBMouseSend`**

⇒ 崩溃时**同时有两条接收线程**在跑。这与"平时不崩、一截图就崩"完全吻合。

### 1.4 两条连接从哪来

```
Client.start()                 → 我们自己连出去的主通道（15101）
Client.startReturnListener()   → 监听 15101，接受 Windows 顺势回连
        └─ conn.onPacket = { self?.handle($0, from: conn) }   ← 两条都汇到同一个 handle()
```

而 `ClipboardSync` 是**进程级单例**（`public static let shared = ClipboardSync()`），
每个 `MWBClient` 在 `Client.swift:20` 都拿到同一个实例。

⇒ **两条连接的独立 `MWBReceive` 线程，并发往同一个 `pending: [UInt8]` 里 append。**

### 1.5 为什么是"截图"触发

`Array` 的 COW：并发 append 时两个线程可能**同时看到 buffer 引用计数为 1**，
于是都走"我是唯一持有者，可以原地扩容"的分支 —— 一个扩容并释放旧 buffer，
另一个还在往旧 buffer 里写 ⇒ 堆破坏。

- 平时剪贴板文本只有几十字节（1~2 片）⇒ 竞争窗口极小，几乎撞不上；
- **Windows 截图是几百 KB ÷ 48 字节/片 = 几千片连发** ⇒ 窗口被放大几千倍。

### 1.6 早上的崩溃 = 同一现场

`09:27:41` 那次是 **v1.4**（远早于本次改动的待机唤醒代码），栈**逐帧一致**：
同一行 `ClipboardSync.swift:228`、同样 `free_medium_botch`、同样是 `MWBReceive` 线程。

⇒ **老 bug，不是 1.4.3 引入的回归。**

---

## 2. 修复

### 2.1 按连接隔离 + 加锁（`Sources/MWBMacClientCore/ClipboardSync.swift`）

```swift
/// 远端分片缓冲 —— 每条连接各一份，键是连接对象的身份
private var batches: [ObjectIdentifier: PendingBatch] = [:]
private let lock = NSLock()
```

- `appendRemoteChunk(_:isImage:source:)` / `finishRemote(source:)` / `dropPending(source:)`
  全部改为**接收连接对象**，在锁内操作自己的那一份。
- `finishRemote` 的**解码 / 写板放到锁外**（要跑 DEFLATE、写 NSPasteboard、回调 `onLog`，
  持锁做这些既慢又容易与别的路径互相等待）。
- 为什么"只加锁"不够：**两条连接的分片混进同一份缓冲会交错成乱码**，
  即便不崩也是坏数据 ⇒ 必须按连接隔离。

### 2.2 地址复用防护（相邻隐患，一并修）

键是 `ObjectIdentifier`（对象内存地址）。连接对象销毁后地址**很可能被下一条连接复用**
（同为 `MWBConnection` 这一 size class，malloc 倾向原地再分配）。若上一任留下半截批次
（**恰好在"传输中途断链"时发生**，而截图走 WiFi 正容易断），新连接的第一片会被 append 到
残字节后面 ⇒ **粘贴出来是乱码**（不崩，但更难查）。

对策：`PendingBatch` 增加 `weak var owner: AnyObject?`；
`appendRemoteChunk` 里先验归属，`b.owner !== source`（含已析构 ⇒ nil）就丢弃重来。

### 2.3 顺带修：`build_app.sh` 的误伤风险

```diff
- pkill -x MWBMacClientApp                     # 按进程名全杀
+ pkill -f "/Applications/$APPNAME.app/Contents/MacOS/"   # 只收即将被替换的那个实例
```

按名全杀会连"用户从别的路径起的正式实例"一起收掉（本日已误伤过一次）。

---

## 3. 验证

### 3.1 回归自检 `--clip-race-selftest`

```
剪贴板分片并发自检（回归「Windows 截图后 App 退出」）
  ✓ 并发：8 条连接 × 3000 片（每条 140KB）同时写入 —— 无崩溃、无串味、字节数精确
  ✓ 地址复用：残批次 4 字节被丢弃，新连接从 2 字节干净起头
结果: 通过
```

**用例 ② 的有效性由构造保证**：残批次的 `from` 是新鲜的（不触发 5 秒超时）、
`isImage` 也相同（不触发换类型丢弃）⇒ **唯一的丢弃来源就是 owner 校验**，
去掉它必然报"6 字节"。

### 3.2 阳性对照 —— 证明旧实现真会崩

`/tmp/race_control.swift`：复现"无锁共享数组并发 append"这一旧写法。

```
第 1 次 退出码=134      # 128+6 = SIGABRT
第 2 次 退出码=139      # 128+11 = SIGSEGV
第 3 次 退出码=134
第 4 次 退出码=133
第 5 次 退出码=134
```

**5/5 全崩** ⇒ 自检确实能抓到该 bug，不是"写了个永远通过的自检"。

### 3.3 产物核验

| 项 | 结果 |
|---|---|
| 全量自检 | 36 + 54 + 22 + 22 + 14 + 10 + 1 = **159 项全绿** |
| 指纹 | `__TEXT` 983040 / 符号 7564 ⇒ release（非 debug） |
| 签名 | `codesign --verify --deep --strict` 通过 |
| 新代码在包里 | GUI 二进制含 `PendingBatch` / `pendingSnapshot` / `raceSelfTest` 符号 |
| 装机 | `/Applications/MWB.app` 双连接握手成功（主通道 + 回连），断言恰 1 条 |

---

## 4. 已知遗留（不影响本次结论）

- `Client.lastBigClipboardPullAt`（大剪贴板回拉的节流时间戳）由两条接收线程裸写。
  `Date?` 是 8 字节值类型，实践上不会撕裂，最坏结果是"多拉一次"（**非堆破坏**）。
  改动面大于收益，本次不动，仅记录。
- 真睡眠 / 合盖仍无法被网络包唤醒（见 `DIAGNOSIS-2026-09-19-standby-wake.md`），
  与本 bug 无关。

---

## 5. 复现与验证命令

```bash
# 回归自检（含地址复用用例）
./.build/release/mwbmac --clip-race-selftest

# 阳性对照：旧写法（无锁共享数组）必崩
swiftc -O /tmp/race_control.swift -o /tmp/race_control && /tmp/race_control; echo $?   # 期望 134/139

# 真实场景验收：在 Windows 上截个图，然后
pgrep -fl "MWB.app/Contents/MacOS"          # 进程应仍在
tail -20 /tmp/mwb_gui.log | grep 剪贴板      # 期望「已从 Windows 接收图片」
ls ~/Library/Logs/DiagnosticReports/ | grep MWB   # 不应有新报告
```

> ⚠️ 别拿 GUI 二进制跑 CLI 自检：未知参数会被忽略后**转正常 GUI 启动**，
> 事件循环永不退出、脚本静默卡死。自检一律用 `bin/mwbmac` / `.build/release/mwbmac`。

---

## 6. 同源第二例（本次一并修）：`InputController` 的 `Set` 竞争

排查本 bug 时顺手扫了 `DiagnosticReports/` 里的历史报告，发现 **2026-09-14 20:49 那次是同一类根因**：

```
termination : SIGNAL / code 11 = Segmentation fault: 11
栈          : Set._Variant.insert → Set.insert
              InputController.injectMouseButton(flags:nx:ny:)
              MWBClient.handle(_:)
              closure #4 in MWBClient.run()      ← 接收循环
线程         : MWBReceive × 2（triggered = True 的那条正是崩的）★ 与本次一模一样
```

**根因**：`InputController` 里两个**远端注入**用的共享状态是裸的：

| 变量 | 类型 | 谁改 | 后果 |
|---|---|---|---|
| `injectedButtonDown` | `Set<UInt32>` | `injectMouseButton`（写）/ `injectMouseMove`（读） | 并发 `insert` 踩坏内部存储 → **SIGSEGV** |
| `currentModifierFlags` | `CGEventFlags`（OptionSet(UInt64)） | `injectKeyboard` | 不崩，但**丢更新** ⇒ Shift 粘住 / 大写丢失 |

而这两个方法的调用者 `MWBClient.handle()` 正是被**两条连接的两条接收线程**同时进入的
（与剪贴板那次完全同一个架构问题）。

**修复**（`Sources/MWBMacClientCore/InputController.swift`）：
- 新增 `private let remoteInjectLock = NSLock()`，并把共享状态的访问收成**三个唯一入口**：
  `noteInjectedButton(_:isDown:)`、`draggedEventType()`、`noteModifierAndSnapshot(_:keyDown:)`；
  三个公共注入方法一律走它们。**CGEvent 的构造与投递留在锁外**（系统调用别占着锁做）。
- 收成"唯一入口"的额外好处：并发自检可以直接压这三个函数，
  **不必真的 `post` CGEvent**（那会去动用户真实的鼠标/键盘，没法在自检里跑）。
- 热路径代价：`draggedEventType()` 每次只做 1 次 `NSLock` 进出（无竞争约 20ns），
  **刻意不把整个 `Set` 拷出来判**——那会在 200Hz 上每次都做一次堆分配。

**验证**：`--input-inject-race-selftest`（8 线程 × 20000 轮 = 16 万次按下/抬起 + 修饰键切换）
→ 无崩溃、终态归零，且并发读到的四种拖动事件类型都被覆盖。

**阳性对照**（`/tmp/set_race_control.swift`，裸 `Set` + 8 线程）：
连跑 5 次退出码 **139 / 139 / 139 / 139 / 139（SIGSEGV）** —— 与 09-14 报告的签名**完全一致**。

> 结论：这不是两个孤立的 bug，而是**同一类根因**——"一个 Client 持有两条连接 ⇒
> `handle()` 被两条接收线程并发进入 ⇒ 所有裸的共享可变状态都是雷"。
> 修完这两处后，同一模式下**尚未排查**的裸共享状态还有：
> `Client.peerIsDropping`（Bool，撕裂风险低）、`Client.dropMouseProbe`（诊断计数器）、
> `Client.lastBigClipboardPullAt`（`Date?`）。三者都不会造成堆破坏，
> 但若后续再出同类崩溃，优先怀疑它们。
