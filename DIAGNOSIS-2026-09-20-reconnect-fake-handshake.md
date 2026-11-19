# 诊断：Windows 睡眠唤醒后「Mac 显示已连接，鼠标推过去却不出现指针」

- **日期**：2026-09-20
- **现象**：连接状态下 Windows 睡眠 → 唤醒后，Mac 侧显示"已连接上 win"，但把鼠标推过去
  **Windows 屏幕上连光标都不出现**（Mac 自己的光标已被隐藏 ⇒ 用户完全看不到指针）。
- **定性**：Mac 侧重连路径的**会话状态残留**导致「假握手」——**老 bug**，
  只在"对端此刻并未真正就绪"时暴露（Windows 刚从睡眠唤醒正是最典型的场景）。

---

## 1. 取证

### 1.1 第一现场（日志戛然而止之外的另一种形态）

```
[09:53:48.669] ✗ 对端已关闭连接或读超时 → 立即把控制权交回 Mac，并开始自动重连…
[09:53:49.174] [连接] 开始重连 192.168.2.136:15101 …
[09:53:51.439] [握手] magic 自校准成功 = 0x3555 (来自对端)
[09:53:51.440] [握手] 本机ID=0x2，发送 10 个 Handshake 挑战…
[09:53:51.441] [握手] 收到对端 Handshake (src=0x52c8a457)，回送 Ack     ← 只 1 个
[09:53:51.441] [连接] 已与 192.168.2.136:15101 完成双向认证并注册          ← 同毫秒"完成"
[09:53:51.442] [重连] ✓ 链路已恢复（鼠标发送线程已重启），键鼠可以继续跨屏
```

之后用户操作：`控制权已切换到 Windows ⟶` → 1.1s 后 `控制权已回到本机 ⟵`。
Mac 侧一切"正常"：位移采样在造帧、`MachineSwitched(77)` 在补发、键盘链路健康。

### 1.2 决定性对比（同一天早上，两条重连路径的差异）

| 时间 | 路径 | 握手日志 |
|---|---|---|
| 09:52:28 | **Win 主动回连** Mac（`MWBListener`，每次**新建**对象） | `收到对端 Handshake` × **10** → **`双向认证完成 ✓ 对端机器名 = bunkr-2 对端 MachineID = 0x307e878d`** |
| 09:52:33 | **Mac 出站重连**（`reconnect()`，**复用同一对象**） | `收到对端 Handshake` × **1** → **没有「双向认证完成」**，却照样报"完成双向认证并注册" |
| 09:53:51 | 同上（出站重连） | 同 09:52:33 —— 同样**没有**那一行 |

⇒ **凡走 `reconnect()` 的出站重连，握手日志都缺「双向认证完成」。**

### 1.3 被排除的假设

- **peerID 学错**（§7.19：定向包要求 `Des == 对端真 ID`）——
  10:00 重启后完整握手打出 `对端 MachineID = 0x307e878d`，与此前一致，**对端 ID 没变**；
  且鼠标移动包在 `Client.onCaptured` 里被**强制 `packet.des = 0xFF` 广播**，本就不依赖 peerID。**排除。**
- **心跳缺失** —— `startHeartbeat()` 每 4s 广播 `HeartbeatEx`，独立于连接存活。**排除。**
- **某个连接"半开黑洞"** —— 出站/回连两条连接在 `lsof` 里都是 `ESTABLISHED`，无异常。**排除。**
- **崩溃** —— `DiagnosticReports/` 无新报告（最新仍是 09-19 18:56 那次剪贴板堆破坏）。**排除。**

### 1.4 日志为什么一直"正常"（两个掩盖因素）

1. **GUI 日志对重复内容去重**：09:52:28 已经打过一次"双向认证完成"，
   之后内容完全相同的行被丢弃 —— 于是出站重连的**缺失**变得不显眼。
2. **接收循环是无限阻塞读**：`doHandshake()` 结束时会 `setRecvTimeout(seconds: 0)`，
   之后 `readRaw` 永不超时。**对端一个字节都不发，Mac 也永远判不出这条连接是死的。**
   ⇒ 假连接可以**无限期**挂着，UI 一直显示"已连接"。

---

## 2. 根因

`MWBConnection.reconnect()` 复用**同一个对象**，而它只做了「关旧 socket + 重开接收线程」：

```swift
public func reconnect() -> Result<Void, MWBConnectionError> {
    log("[连接] 开始重连 \(host):\(port) …")
    close()                        // ← close() 只置 isClosed，不碰任何会话标记
    let r = connect()
    if case .success = r { startReceiveLoop() }
    return r
}
```

**`handshakeDone` 全程只有 `= true` 的赋值点（`handleHandshakePacket` 的 Ack 匹配分支），
没有任何地方把它置回 `false`。**

于是 `doHandshake()` 的 3d 步：

```swift
// 3d) 先把刚才那个包处理掉，再进入循环
if let p = DataPacket.parse(buf) {
    if case .failure(let e) = handleHandshakePacket(p, our: (expect1, …)) { … }
    else if handshakeDone { return .success(()) }   // ★★ 残留 true ⇒ 立刻成功
}
```

**处理完第一个包就直接 `return .success(())` —— 根本不等对端的 `HandshakeAck`。**

这解释了两个观测：

- 为什么出站重连里只有 **1** 个 `收到对端 Handshake`：那是被 3d 处理的"第一个包"，
  之后我们**提前退出**了握手循环，剩下的包留给接收线程（不再打握手日志）。
- 为什么**没有**「双向认证完成」却仍然报"完成双向认证并注册"：3d 已经返回成功，
  `establishSession()` 直接往下走第 4 步（发注册心跳 + 打那行日志）。

### 为什么最终表现为"鼠标推过去没指针"

平时对端健康时，这套"跳过验证"还能凑合 —— 双方各自都收到了对方的 Ack。
但 **Windows 刚从睡眠唤醒、尚未真正就绪**时：

1. Mac 出站重连 → **假握手成功** → 立刻宣布「链路已恢复」；
2. 这条连接在 Windows 侧**并没有被正常接管/处理**（日志佐证：此后 Mac **再没收到过
   Windows 的任何包** —— 没有回连、没有 Hello、没有学到 MachineID）；
3. Mac 把鼠标移动包写进这条连接：TCP 层面 `write()` **成功**（对端没关连接，数据进了内核缓冲），
   日志"实发"照常增长 —— **但对端不收**；
4. Mac 侧光标已被隐藏（控制权在"Windows"），Windows 又画不出指针
   ⇒ **用户完全看不到鼠标指针**。

### 一处相邻隐患（一并修掉）

`close()` 只置 `isClosed`，旧接收线程从 `read` 返回 0 后走到 `receiveLoop` 尾部：

```swift
guard receiveGeneration == gen, !isClosed else { return }
isClosed = true
onDisconnected?("对端已关闭连接或读超时")
```

若旧线程被调度延迟，等它执行到这里时 `connect()` **已经把 `isClosed` 复位成 false**，
且 `receiveGeneration` 还没变（`startReceiveLoop()` 尚未调用）⇒ 条件成立，
**旧线程会替"新"连接打上「对端已关闭或读超时」，新连接刚建好就被判死。**

---

## 3. 修复（`Sources/MWBMacClientCore/Connection.swift`）

```swift
public func reconnect() -> Result<Void, MWBConnectionError> {
    log("[连接] 开始重连 \(host):\(port) …")

    // ① 先作废旧接收线程的代际号，再 close —— 关掉上面那个竞态窗口
    receiveGeneration += 1
    close()

    // ② 会话级状态清零（close() 不碰这些标记，而本方法复用同一对象）
    handshakeDone = false
    magicLearned = false
    magic = 0
    log("[连接] 会话状态已重置（handshakeDone / magicLearned）—— 本次将**真正等待**对端 Ack")

    // nextPacketID 故意不重置：对端按 Id 去重（50 条环形），
    // 重连后从小数字重来可能撞上对端环里残留的旧 Id 而被丢弃。

    let r = connect()
    if case .success = r { startReceiveLoop() }
    return r
}
```

诊断增强（`Client.handedControlToRemote()`）：`MachineSwitched(77)` 的 `des` 目标一并打出来
（`des=0xFF(广播)` 还是 `des=0x307e878d`），下次排查"交给控制权后对端没反应"可以一眼定位。

---

## 4. 验证

### 4.1 回归自检

新增 `mwbmac --conn-reconnect-reset-selftest`：

- **前置断言**：先把 `handshakeDone/magicLearned/magic` 显式伪造成"已握手过"，
  并**验证伪造成功**（否则"reconnect 后变 false"可能是压根没设进去的假通过）；
- 调 `reconnect()`（连 `127.0.0.1:1`，必然立刻失败，但重置发生在 `connect()` **之前**）；
- 断言三个标记都已清零。

**有效性由构造保证**：去掉那三行重置，唯一的清除来源就没了，自检必然失败。

```
重连会话状态重置自检（回归「Win 睡眠唤醒后鼠标推过去无光标」）
  ✓ handshakeDone 已重置（不会再跳过等待对端 Ack）
  ✓ magicLearned 已重置（接收侧会重新自校准魔数）
  ✓ magic 已清零
  结果: 3/3 通过
```

### 4.2 端到端（真实出站重连，故障注入）

```
MWB_SIMULATE_LINK_DEAD=8 /Applications/MWB.app/Contents/MacOS/MWBMacClientApp
```

```
[10:06:36.384] ✗ 故障注入：伪造链路死亡 → 立即把控制权交回 Mac，并开始自动重连…
[10:06:36.889] [连接] 开始重连 192.168.2.136:15101 …
[10:06:36.890] [连接] 会话状态已重置（handshakeDone / magicLearned）—— 本次将真正等待对端 Ack
[10:06:39.014] [握手] 收到对端 Handshake ×10
[10:06:39.020] [握手] 双向认证完成 ✓  对端机器名 = bunkr-2  对端 MachineID = 0x307e878d   ← ★ 修复前绝不会出现
[10:06:39.020] [重连] ✓ 链路已恢复（鼠标发送线程已重启），键鼠可以继续跨屏
```

**阴性对照**：修复前同一条路径的日志（本文件 §1.1，09:53:51）—— 1 个 Handshake、无认证完成行。

### 4.3 全量自检

```
keycap 36/36 · mouse-map 54/54 · keymap 22/22 · clip-bundle 22/22
standby-guard 14/14 · mouse-sender-supervisor 10/10
clip-race 通过 · input-inject-race 通过 · conn-reconnect-reset 通过   ← 9 组全绿
```

### 4.4 产物与装机

- `__TEXT` 999424 / 符号 7625 = **release**（非 debug）
- `codesign --verify --deep --strict /Applications/MWB.app` 通过
- 新符号已在包内：`reconnectResetSelfTest` / `PendingBatch` / `injectRaceSelfTest` / `remoteInjectLock`
- 装机后：双连接均 `双向认证完成`、待机唤醒已上膛、电源断言恰 **1** 条、无新崩溃报告

---

## 5. 复现与排查命令速查

```bash
# 看出站重连是不是"假握手"：缺这一行就是旧代码的行为
/usr/bin/grep -a "双向认证完成" /tmp/mwb_gui.log | tail

# 会话状态是否被重置（新代码才有）
/usr/bin/grep -a "会话状态已重置" /tmp/mwb_gui.log

# 当前连接（出站 + 回连两条 ESTABLISHED 属常态）
lsof -nP -iTCP | /usr/bin/grep -E ":1510[01]"

# 主动制造一次真实出站重连来验证（§26：环境变量只能直接跑 bundle 内可执行文件，
# 不能用 open --env）
pkill -f "/Applications/MWB.app/Contents/MacOS/MWBMacClientApp"
nohup env MWB_SIMULATE_LINK_DEAD=8 \
  /Applications/MWB.app/Contents/MacOS/MWBMacClientApp > /tmp/v.log 2>&1 &
```

---

## 6. 遗留与后续

- **接收侧仍无活性超时**：`setRecvTimeout(0)` 让"对端沉默"永远判不出来。
  本次靠"握手必须等到 Ack"解决了**重连**这一环；若将来出现"连上之后对端中途装死"，
  可考虑给接收循环加一个几倍于心跳周期的读超时。**本次不动**（改动面大）。
- **Windows 侧状态未知**：本次没能拿到 Windows 端的日志/界面状态。
  但 10:00 重启 Mac 后 Windows **立刻主动回连并完成握手**，且端到端重连验证通过
  ⇒ 有充分理由认为 Windows 侧是健康的，错位完全由 Mac 侧的假握手造成。
- **fd 残留**：`reconnect()` 路径上偶见 `CLOSED` 状态的 fd 未回收（本次现场 4 条）。
  无害（不影响功能），属连接对象的生命周期问题，另行处理。
