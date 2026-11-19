# 诊断：Windows 端 MWB 连接风暴（`CloseAnUnusedSocket` / `REOPEN_WHEN_WSAECONNRESET` 死循环）

- **日期**：2026-09-23
- **现象**：Windows 日志 12 秒内出现 ~50 次「连上 → 被重置 → 立刻重连」；
  用户体感是「Mac 连不上 Windows / 鼠标推过去没反应 / Windows 端 MWB 一度自己退出」。
- **结论**：**我们自己把回连连接关掉了**。`MWBListener` 收下回连后**没有任何人持有**它，
  握手成功的一瞬间对象就析构、fd 被关 → 对端看到 RST →
  Windows 的 `REOPEN_WHEN_WSAECONNRESET` 立刻重连 → 死循环。
  **回归来源 = 2026-09-22 那次「fd 泄漏修复」新增的 `deinit`。**

---

## 1. Windows 日志逐行解读

```
[4]  CloseAnUnusedSocket: MacBook-Pro-2:2|error      ← 关掉一条 error 状态的 socket
[5]  Connecting to: MacBook-pro-2                    ← 立刻重连
[9]  =====> Connected: [::ffff:192.168.2.136]:61425 => MacBook-pro-2: 192.168.2.246
[12] Closing duplicated socket MacBook-pro-2:        ← 它认为这条是重复的
[13] Machine got trusted: ..., Is client: True
[15..23] Skipping the rest of the handshake packages. ×9
[24] TcpSendData: Exception writing to the socket: 远程主机强迫关闭了一个现有的连接   ← RST
[28] TcpRecvData: The socket is no longer connected, it could have been closed by the remote host.
[57] UpdateClientSockets: REOPEN_WHEN_WSAECONNRESET   ← ★ 关键：被重置就"立刻重开"，不等退避
[60] Connecting to: MacBook-pro-2
```

三个要点：

1. `远程主机强迫关闭了一个现有的连接` = **WSAECONNRESET**，是**对端（Mac）**把连接打掉的；
   Windows 只是受害者。
2. `REOPEN_WHEN_WSAECONNRESET` 让 Windows **跳过退避、立即重连**，所以频率不是"几秒一次"而是
   每秒 3 次。
3. `Closing duplicated socket` 说明 Windows 同时看到多条自称同一台 Mac 的连接 —— 见 §4。

## 2. Mac 侧取证

| 指标 | 数值 |
|---|---|
| `[监听] 收到来自 192.168.2.136 的回连` | **13313** |
| `[监听] 回连握手成功 ✓` | **13111**（207 次失败：writeFailed 159 / readFailed 42 / handshakeFailed 6） |
| 实测速率 | 最近 20000 行（6 分 26 秒）= **1068 次 ≈ 2.8 次/秒** |

**A/B 对照（决定性）**：

| 版本 | 覆盖时段 | 回连次数 |
|---|---|---|
| 改动前（`/tmp/mwb_gui.before-restart.log`） | 14 小时 | **5** |
| 改动后（当前 `mwb_gui.log`） | ~30 小时（含休眠空窗） | **13313** |

只可能是 2026-09-22 那次改动引入的。那次同时做了三件事：
重连退避曲线、僵尸实例防护、**fd 泄漏修复（`receiveLoop` 退出调 `close()` + 新增 `deinit` 关 fd）**。

## 3. 根因：没有人持有回连连接

`Sources/MWBMacClientCore/Listener.swift`：

```swift
case .success:
    onLog?("[监听] 回连握手成功 ✓  \(hostStr)")
    onPeerConnected?(conn)        // ← 只有这一句，之后 serve() 就返回了
```

而 `MWBConnection.startReceiveLoop()` 是：

```swift
receiveThread = Thread { [weak self] in self?.receiveLoop(generation: gen) }   // ← weak！
```

`Client` 侧的 `onPeerConnected` 也不留引用（只设 `onLog`/`onPacket`/`startReceiveLoop`），
`MWBListener` 自己也没有容器 ⇒ **`serve()` 一返回，`conn` 引用计数归零**。

于是：

```
握手成功 ──► serve() 返回 ──► 对象析构
                                 ├─ deinit: close(fd)          ← 09-22 新加的
                                 └─ （关掉时接收队列里还有对端刚发的包 → 内核发 RST 而不是 FIN）
                                        └─► Windows 收到 RST ──► REOPEN_WHEN_WSAECONNRESET
                                              ──► 立即重连 ──► 又握手成功 ──► 又析构 ···  死循环
```

**为什么 09-22 之前没炸**：那时 `deinit` 不存在，"没人持有"只是让 fd **泄漏**（对象死了但
socket 还开着）。Windows 收不到 RST，就不会触发 `REOPEN_WHEN_WSAECONNRESET`，
只在它自己的写超时后慢慢重连 —— 所以旧版本 14 小时只有 5 次。

**为什么 `REOPEN` 会把速率拉到每秒 3 次**：整个循环里 Mac 的握手只要 ~30ms
（日志实测 `14:26:35.650 → 14:26:35.680`），剩下的是 Windows 的重开节奏。

## 4. 顺带挖出的第二个问题：CFStream 偷偷 dup 了 fd

`lsof` 显示**同一个 socket 出现在两个 fd 上**：

```
5u  TCP 192.168.2.246:50083->192.168.2.136:15101 (ESTABLISHED)
13u TCP 192.168.2.246:50083->192.168.2.136:15101 (ESTABLISHED)   ← 同内核地址 0xc8e870ea
```

`CFStreamCreatePairWithSocket` 会自己再 dup 一份 fd 交给流。后果是 `close()` **关不掉 TCP 连接**：

现场一个实例攒下 **4 条僵尸 ESTABLISHED 连接 + 6 个 `CLOSED` 残留 fd**。
Windows 看到"同一台 Mac 开了 4 条连接"就反复 `Closing duplicated socket`，
而**每次 `reconnect()` 又新增一条**——这正好解释了 Windows 日志里的重复 socket。

## 5. 修复

| 文件 | 改动 |
|---|---|
| `Listener.swift` | 新增 `live: [MWBConnection]`（`NSLock` 保护）＋ `adopt()`：**先接住再交给上层**；顺手清理已死的；超过上限（24）回收最旧的；`stop()` 关掉全部 |
| `Connection.swift` | ① 全部 I/O 改**裸 fd**（`Darwin.read`/`Darwin.write`），删掉 `CFStream` —— 从根上消灭 dup，「关 fd」变成确定操作；② `deinit` 关 fd 时**打告警日志**（再犯一眼可见）；③ `close()` 打日志（含角色 `主动`/`回连`） |
| `Client.swift` | `stop()` 里 `listener?.stop()` —— 否则用户断开后 Windows 再回连会挂在"已停用客户端"上 |
| `mwbmac/main.swift` | 新增 `--listener-retention-selftest` |

## 6. 验证

- **新自检 `--listener-retention-selftest`：4/4 通过**
  ① 断开本地强引用后对象仍活着（=真的接住了）
  ② 超过上限后回收最旧的（live=3/上限 3）
  ③ 被回收的那条已关闭并释放（无僵尸 fd）
  ④ `stop()` 清空并关闭全部回连
- **阳性对照**：把 `adopt()` 里的 `live.append(conn)` 去掉 → **1/4 失败**
  ⇒ 这条自检确实能抓到这个 bug，不是"永远通过"的空测试。
- **全量自检 11 组全绿**（36+54+22+22+1+1+1+1+14+10+4）。
- **装机后实测（判据）**：

| 指标 | 修复前 | 修复后 |
|---|---|---|
| 回连速率 | **2.8 次/秒** | 启动后 70 秒 1 次，**之后 5 分钟 0 次** |
| 与 Windows 的 TCP | 4 僵尸 ESTABLISHED + 6 CLOSED | **1 出站 + 1 回连 ESTABLISHED，0 CLOSED** |
| 同一 socket 的 fd 数 | 2（CFStream dup） | 1 |
| `析构时 socket 仍开着` 告警 | —— | **0 条** |
| 握手 | 每次成功但立刻被重置 | 双向认证完成 ✓（主通道 + 回连各一次） |
| 电源断言 | 1 | 1 |

## 7. 判据与教训（可复用）

1. **一个对象"能不能活下来"必须显式设计**：`Thread { [weak self] ... }` 起线程时，
   **线程不持有对象**。凡是"创建后交给回调"的对象，回调方必须留强引用。
2. **`close()` 在接收队列有未读数据时会发 RST（不是 FIN）**。RST 会被对端的
   "收到 ECONNRESET 就立刻重连"逻辑放大成风暴 —— 所以**永不读的连接比关闭它更"安全"**，
   这也正是旧版本"泄漏着反而没事"的原因。
3. **排查这类对端风暴，先在本地找"谁把连接弄死了"**：Windows 那句
   `远程主机强迫关闭了一个现有的连接` 已经把责任指向了 Mac。
4. **`lsof` 里同一 socket 出现在两个 fd 上 = 有人在 dup**。本项目里就是 `CFStream`；
   凡是要"确定地关掉 fd"，就该用裸 fd。
5. **日志只有 `[HH:MM:SS]` 时，别按小时 grep**（会跨天）。本次先用
   `tail -N | grep -c` 框出"窗口起止时间 + 计数"来测速率，才没被 09-22/09-23 同小时记录骗到。
