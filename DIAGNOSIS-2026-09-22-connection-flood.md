# 诊断：Windows 端 MWB 自己退出 + Mac 连不上（2026-09-22 早）

## 1. 现场

用户报「今天刚打开电脑，win 电脑上显示是这样的，mac 端也连接不到 win 了」，两张截图：

- **Windows**：`Mouse Without Borders has been terminated, too many connections.`
  下面是 10 行 `bunkr-2<=MacBook-Pro-2:invalidkey`（中间夹一行 `:error`）。
- **Windows（Helper）**：`Unable to connect to Mouse Without Borders process, clipboard sharing is no longer working.`
  —— Helper 的报错是**结果**：主进程 MWB.exe 已经不在了，它自然连不上。

## 2. 取证

### 2.1 Mac 侧的密钥**没有变过**

安全码是握手能否成立的唯一前提，所以先排它。本机 `com.laozhao.mwb` 的六个历史备份：

| 备份文件 | 时间 | securityKey | machineName |
|---|---|---|---|
| `mwb_ud_backup_v143.plist` | 09-19 11:20 | `sX6+rG6?kP6,bM5-` | MacBook-Pro-2 |
| `mwb_ud_backup_render.plist` | 09-19 11:26 | 同上 | 同上 |
| `mwb_ud_backup_r2.plist` | 09-19 11:28 | 同上 | 同上 |
| `mwb_ud_backup_r3.plist` | 09-19 11:30 | 同上 | 同上 |
| `mwb_ud_b_r4.plist` | 09-19 11:31 | 同上 | 同上 |
| `mwb_old_defaults.plist` | 09-20 10:05 | 同上 | — |

当前实际值也是这一份 ⇒ **不是"截图脱敏"改坏了密钥**（09-19 的脱敏流程是把备份写回去的），
也**不是本机密钥被谁改过**。而 `MacBook-Pro-2` 正是 Windows 弹框里那个名字，说明本机对外
声明的机器名也和长期一致。

### 2.2 时间线（`/tmp/mwb_gui.log`）

```
09-21 23:05:05  最后一次正常：双向认证完成 + 回连握手成功（对端 bunkr-2 / ID 0x307e878d）
09-21 23:08:23  ✗ 对端已关闭连接或读超时 → 开始自动重连（Windows 关机/睡眠）
09-21 23:08:24  首次重连：socket 就绪、发了预热块，但对端**一个字节都没回** → 握手超时
                （对端在关机过程中，TCP 被接住但不处理 —— 属预期）
09-22 04:24     同上，此时计数器已到 1240+
09-22 08:00     计数器 2463（**一夜 9 小时轰了 2400+ 次**）
09-22 08:31:31  [GUI] 开始连接          ← 用户在界面上点「连接」
09-22 08:31:40  [GUI] 开始连接          ← 又点
09-22 08:31:51  [GUI] 开始连接          ← 又点（三次 = 三个 MWBClient 实例）
09-22 08:3x     Windows 刚开机 → MWB 启动 → 我们的连接洪水撞上去 → 连续 invalidkey
                → MWB 自我保护 `too many connections` → **退出**（用户截图）
09-22 08:35:28  socket 就绪（MWB 又被拉起/重试）→ 08:35:29 回连握手成功 → 08:35:36 链路恢复
09-22 08:35:19  [GUI] 开始连接（第 4 次）
09-22 08:47:01  新版装机后：双通道握手成功（对端 MachineID 仍是 0x307e878d）
```

**关键反证**：`08:35` 和 `08:47` 用的**还是同一把安全码**，握手就成功了 ⇒
`invalidkey` **不是"两边安全码真的不一致"**，而是 MWB 在**启动窗口期**（设置/安全码尚未加载完）
把我们的握手判为非法；我们轰得太狠，把它自己的保护阈值顶穿了。

## 3. 根因（两条，都是我们这边的）

### 3.1 重连退避长期封顶 8 秒且**永不放弃**

`Client.scheduleReconnect()` 原式：`min(0.5 * 2^min(n-1,4), 8.0)` ⇒ 第 5 次之后永远是 8s，
加上每次连接 5s 超时 = **每 13.5 秒一次，一夜 2400+ 次**。

连接本身对我们没成本，但**对端 MWB 会记连接数**。它刚启动的那几秒最脆弱：
每来一次非法握手就记一次，很快撞上它自己的 `too many connections` 保护 —— 于是它自杀，
Mac 再连就只剩"端口无人监听"。**慢下来反而是能连上的前提。**

### 3.2 `connect()` 会留下僵尸客户端

`AppDelegate.connect()` 里：

```swift
let c = MWBClient(...)          // ← 每次都新建
...
case .success: self?.client = c  // ← 只在成功时留引用；旧的那个从没被停过
```

而 `MWBClient.run()` 一起来就是"常驻"的：一条连接 + 一个重连看门狗 + 一条鼠标发送线程
+ 一个电源断言持有者。**只建不停** ⇒ 旧实例变成僵尸，继续按退避去连对端。

日志铁证：`08:31` 三次「开始连接」，随后两套计数器同时在跑：

```
[08:34:59] [重连] 第 2434 次尝试将在 8.0s 后开始     ← 旧的僵尸实例
[08:35:06] [重连] 第 18   次尝试将在 8.0s 后开始     ← 新实例
[08:35:12] [重连] 第 2435 次尝试将在 8.0s 后开始
[08:35:19] [重连] 第 19   次尝试将在 8.0s 后开始
```

两条循环叠加 ⇒ 对端的连接洪水翻倍。这也解释了另两处早就该修的东西：

- **`lsof` 里 28 个 `CLOSED` 残留 fd**：Windows 每次回连我们 15101，对端走后
  `receiveLoop` 只置 `isClosed = true`、**不关 fd** ⇒ fd 只增不减。
- **日志出现两套完全不同量级的重连计数**（2434 / 18），一开始会把人引到"是不是两个进程"
  的沟里 —— 其实是同一个进程里的两个 Client 实例。

## 4. 修改

### 4.1 `Sources/MWBMacClientCore/Client.swift`

抽出纯函数 + 重新定曲线（可被自检盯住）：

```swift
public static func reconnectBackoffDelay(attempt: Int) -> Double
// 1~5 次: 0.5 / 1 / 2 / 4 / 8   （对端重启通常几十秒内回来，重试要快）
// 6~10 次: 8
// 11~30 次: 30
// 31 次起: 60
```

新增 `--reconnect-backoff-selftest`：逐点断言曲线，并量化"对端离线 9 小时要重试多少次"，
判据 `< 700`（实测新 517 vs 旧 2400）。

另加长时间连不上时的**可操作提示**（第 20 / 100 / 每 500 次各打一条）：
「若 Windows 已开机，请确认托盘里 MWB 在运行（它有自我保护，可能已自行退出）+ 核对两边安全码」。

### 4.2 `Sources/MWBMacClientCore/Connection.swift`

```swift
// receiveLoop 退出时（读失败 = 对端走了）
close()                                  // 原来是 isClosed = true —— 只标记，不还 fd
...
deinit { if socketFD >= 0 { Darwin.close(socketFD); socketFD = -1 } }   // 兜底
```

### 4.3 `Sources/MWBMacClientApp/AppDelegate.swift`

- `connect()` 开头加 `guard !connecting else { return }`（`run()` 是秒级阻塞 I/O，
  期间连点按钮就是造实例）。
- 建新实例前先收旧的：`client?.stop()` + `client?.connection.close()` + 置空 + 停 pollTimer。
- 新增 `connectGeneration` 代号：异步回调里比对，**迟到的回调不许覆盖新实例**，
  且要把自己那份 `stop()` 掉。
- `run()` 失败分支也显式 `c.stop()`（它已经配过输入端与断言持有者）。
- `disconnect()` 里 `connectGeneration += 1` + `connecting = false`（作废在飞的请求）。

## 5. 验证

| 项 | 结果 |
|---|---|
| `--reconnect-backoff-selftest`（新） | 通过 ｜ 9 小时：**新 517 次 vs 旧 2400 次** |
| 全量自检 | **10 组全绿**（36+54+22+22+14+10+1+1+1+1） |
| 产物 | `__TEXT` 999424 / 符号 7629 = release；新符号 `reconnectBackoffDelay` 等在包内 |
| 签名 | `codesign --verify --deep --strict` 通过 |
| 装机 | 装后启动即双通道握手成功（对端 MachineID 仍是 `0x307e878d`） |
| 泄漏 fd | 装前 28 个 `CLOSED` → 新实例 **0 个** |
| 电源断言 | 恰 1 条（未被多实例撑成多条） |
| 崩溃报告 | 无新增 |

## 6. 给使用者的排查口径

1. Windows 上若再弹 `has been terminated, too many connections`：
   那是 **MWB 自己的保护**，不是 Windows 崩溃 —— 重新启动 MWB 即可。
2. 若 Mac 长时间连不上，先看 Windows 托盘里 MWB 是否在运行（它可能已自行退出）。
3. 只有**双方安全码真的不一致**时才需要重新配对；本机密钥已确认长期未变
   （六份备份一致），下次再怀疑它请先比对该备份链，别直接改密钥。

## 7. 仍未做的（刻意）

- 未在协议层解析对端 `invalidkey` 回包。MWB 的 `Handshake` 载荷字段语义我们只反推出了
  `Src`（真 MachineID 在这里），把 `invalidkey` 解析出来需要新的协议取证；
  本轮先用"退避 + 不造僵尸实例"把**触发条件**消掉，避免在没取证的前提下猜协议。
- 历史遗留的裸共享状态（`Client.peerIsDropping` / `dropMouseProbe` / `lastBigClipboardPullAt`）
  仍按 09-19 的结论不动（不致命，改动面大于收益）。
