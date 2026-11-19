# 诊断报告：连接正常、键盘能用，但鼠标完全不动 / Windows 上连光标都不显示

- 日期：2026-09-19
- 报告人（用户原话）：「偶尔出现 显示已经连接到 win 电脑，鼠标跨到 win 后在 win 的屏幕上没有显示，
  但是键盘的操作可以被 win 识别到」
- 结论：**鼠标移动包的发送线程在"断链 → 自动重连"之后就死了，而且永远没人重启它。**
  鼠标移动帧全部压在信箱里被后续帧顶掉，一帧都发不出去 —— 而键盘/点击/滚轮走的是另一条同步发送路径，
  照样通，于是现象看着像"半好半坏"。

---

## 一、现场证据（用户日志 `/tmp/mwb_gui.log`，2026-09-19 上午）

```
09:32:39.398  [GUI] 开始连接 15101 …
09:32:44.386  [握手] 双向认证完成 ✓  对端机器名 = bunkr-2
09:32:49.907  [MWB] ✗ 对端已关闭连接或读超时 → 立即把控制权交回 Mac，并开始自动重连…   ← 就是这一拍
09:32:50.433  [连接] 开始重连 192.168.2.136:15101 …
09:32:56.251  [重连] ✓ 链路已恢复，键鼠可以继续跨屏
09:33:02      [MWB] 控制权已切换到 Windows ⟶ …
09:33:17.566  [MWB] 鼠标包发送率 = 613 包 / 6.2s ≈ 99Hz（上限 200Hz）              ← 看着完全正常
09:34:59      用户报 bug：「鼠标跨到 win 后在 win 的屏幕上没有显示，键盘可以用」
```

时间线严丝合缝：**bug 只在"断过一次线"之后出现**（这次是 09:32:49），这也解释了为什么是"偶尔"。

⚠️ 注意 `鼠标包发送率 = 613 包 ≈ 99Hz` 这一行是**误导项**：它统计的是"造帧数"（在
`sendMouseMovePacket` 里 +1），**不是"发帧数"**。发送线程死了以后，造帧照样 100Hz+，
日志一片祥和 —— 本次排查就是被它瞒住的。现在这条日志已经补上「信箱投递 / 实发 / 积压 / 线程存活」。

---

## 二、根因

### 2.1 两条独立的发送路径（这是"键盘能用"的原因）

`Sources/MWBMacClientCore/Client.swift` 的 `input.onCaptured`：

| 包类型 | 路径 | 断链后 |
|---|---|---|
| `Mouse(123)` 且 `flags == WM_MOUSEMOVE` | **异步**：`MouseMoveMailbox`（只留最新一帧）→ 独立线程 `MWBMouseSend` 写 socket | **死** |
| 键盘 `Keyboard(122)` / 点击 / 滚轮 / 其它鼠标包 | **同步**：直接在事件 tap 回调里 `connection.send()` | 活 |

⇒ **"键盘通"完全不能证明"鼠标移动那条路通"。**

### 2.2 线程为什么死了，以及为什么永远回不来

```swift
// handleLinkDead()（读侧 EOF / 连续写失败时调用）
stopMouseMoveSender()          // ← 代际号 +1，发送线程随即退出

// scheduleReconnect() 的成功分支（重连成功）
self.linkDead = false
self.sendFailStreak = 0
self.announceHello()           // ← 只有这里；Connection.reconnect() 内部也只重启了【接收】循环
self.log("[MWB] [重连] ✓ 链路已恢复…")
```
而 `startMouseMoveSender()` 在整个工程里**只有 `run()` 一处调用** —— 重连不走 `run()`。

⇒ 重连之后：每投递一帧，只是把信箱里的旧帧顶掉；投递方看到"信箱非空"就不再发唤醒信号，
而唯一的消费者（发送线程）已经退出且不会被重建 ⇒ **永久故障，直到重启 App / 手动重新连接**。

第二条同类路径（同样致命，同样静默）：取件循环因一次发送失败 `break` 出来后，
若信箱里还压着更新的一帧，同样陷入"没人信号、消费者睡死"。

---

## 三、对端为什么是"连光标都不显示"，而不是"光标卡住"

来自 PowerToys 原码（`src/modules/MouseWithoutBorders/App/`，本次已逐条核对）：

- `Receiver.cs` 的 `case PackageType.Mouse:` 末尾**每个鼠标包都调**
  `CustomCursor.ShowFakeMouseCursor(Common.LastX, Common.LastY)` ——
  跨屏接管时，Windows 屏幕上看到的指针是 MWB **自己画的假光标**（`MouseCursorForm` 覆盖窗）。
- 交出控制权时对方会发 `HideMouse(50)`；收到方 `HideMouseCursor(true)` →
  `ShowFakeMouseCursor(int.MinValue)` 把假光标**藏起来**（`hiding = 3` 倒计时后 `Hide()`）。
- `ShowFakeMouseCursor` 还要求"真光标当前处于隐藏态"（`CURSORINFO.flags != 1`）才显示。

⇒ **鼠标包一断流，对端屏幕上就是一个光标都没有**（不是"停在原处"），
而 `Keyboard(122)` 是另一个 case，按键注入完全不受影响 —— 用户的描述与此完全一致。

顺带核对：`Event.MOVE_MOUSE_RELATIVE = 100000`，远大于我们发的归一化坐标上限 65535，
所以我们的绝对位置包不会被误判成"相对位移包"（否则会被当成一次巨大的相对移动）。

---

## 四、修复（四条缺一不可）

1. **重连成功时显式重启发送线程**（`scheduleReconnect` 成功分支 → `startMouseMoveSender()`），
   日志文案改为 `[重连] ✓ 链路已恢复（鼠标发送线程已重启）`；
2. **新增 1s 哨兵**（`startMouseSenderSupervisor()`）：判据抽成纯函数
   `MouseSenderSupervisor.shouldRestart(isPending:deliveredAgo:linkDead:handledAgo:)` ——
   `信箱有帧 ∧ 链路活 ∧ >1s 没交付 ∧ 距上次处理 >5s` ⇒ 自动重启并打日志。
   这是覆盖面最广的一道兜底：**任何**原因导致线程停摆，1 秒内自愈；
3. **发送线程改为定时唤醒** `wait(timeout: .now() + 0.2)`（`mouseSenderIdlePoll`），
   不再无限期 `wait()` —— 把"信号量约定被破坏"从**永久故障**降级为**最多 0.2s 滞后**；
   另外发送失败 `break` 时，若信箱仍有积压就补发一次信号；
4. **日志同时报「信箱投递 / 实发 / 积压 / 线程存活」**（`mouseDeliveryProbe`，注入到 5s 发送率日志），
   让"造帧 ≠ 发帧"这件事一眼可见。

顺带修掉一处同源隐患：`handle()` 里学 `peerID` 时**排除 `Handshake(126)` / `Hi(2)`** ——
它们的 `Src` 是随机模板值（本次日志实证：同一台 Windows 三次握手给出
`0xace667cc` / `0xad52e65e` / `0xddcf05a7`，而真 MachineID `0x307e878d` 只在 `HandshakeAck` 里）。
`peerID` 是定向包（`ClipboardDragDropOperation(75)`、`handledControlToRemote()` 的
`MachineSwitched(77)`）的唯一目标，被学错时拖放 / >1MB 剪贴板会静默失效到下一次心跳纠正为止。
修复后实测：只采纳了 `HandshakeAck` 的真 ID。

---

## 五、验证（两条端到端注入，都跑通了）

### 5.1 哨兵自愈（复现"重连后"的状态，无需真断线）

```
MWB_CURSOR_SELFTEST=send MWB_SIMULATE_MOUSE_SENDER_STALL=6 MWB_SELFTEST_EXIT=1 \
  /Applications/MWB.app/Contents/MacOS/MWBMacClientApp

[09:56:37.474] [故障注入] 已停线程（线程存活=false）；接下来每 0.5s 投一帧…
[09:56:38.452] ⚠️ 鼠标发送线程已停摆（信箱里压着位置，1.0s 一帧都没发出去）→ 已自动重启（累计第 1 次）
[09:56:38.501] 鼠标包发送率 = 220 包 / 5.0s ≈ 43Hz ｜ 信箱投递 223 实发 128 积压=无
```
**1 秒内自愈，且帧真的发出去了（实发 128）。**

### 5.2 主修复（走完全真实的重连路径）

```
MWB_SIMULATE_LINK_DEAD=8 /Applications/MWB.app/Contents/MacOS/MWBMacClientApp

[09:58:13.001] ✗ 故障注入：伪造链路死亡 → 立即把控制权交回 Mac，并开始自动重连…
[09:58:13.523] [连接] 开始重连 192.168.2.136:15101 …
[09:58:19.638] [重连] ✓ 链路已恢复（鼠标发送线程已重启），键鼠可以继续跨屏     ← 判据
```

### 5.3 离线纯逻辑自检

```bash
./bin/mwbmac --mouse-sender-supervisor-selftest   # 10/10（含 16 种参数组合穷举，恰 1 种为真）
./bin/mwbmac --mouse-mailbox-selftest             # 20/20
```

---

## 六、下次的排查判据（一条命令）

```bash
/usr/bin/grep -E "信箱投递|鼠标发送线程已停摆|鼠标发送线程已重启" /tmp/mwb_gui.log | tail
```

| 现象 | 含义 |
|---|---|
| `投递 N 实发 0`（N 在涨） | **发送线程停摆** —— 就是本报告这个 bug |
| `实发` 与 `投递` 同步增长 | 这条链路是好的，问题在别处（网络 / 对端） |
| 出现 `鼠标发送线程已停摆 … → 已自动重启` | 哨兵救过一次场，说明当时链路确实断过 |
| 出现 `[重连] ✓ 链路已恢复（鼠标发送线程已重启）` | 走过一次断链自愈（旧版本这里不会重启线程） |

⚠️ **永远不要把"鼠标包发送率"当成"鼠标包发出去了"的证据** —— 它统计的是造帧数。
