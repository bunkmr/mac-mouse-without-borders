# 诊断：App 无声消失 —— SIGPIPE 静默杀进程（裸 fd 改造引入的回归）

> 2026-09-23 · 触发提问：「软件上次的退出是正常的吗」
> 结论：**不正常**。进程是被 `SIGPIPE` 直接终止的，一天发生 3 次。

---

## 0. 一句话

v1.4.3 把 I/O 从 `CFStreamCreatePairWithSocket` 换成裸 fd 时，**丢掉了 CFStream 内建的
`SO_NOSIGPIPE` 等价保护**。于是「链路刚断、socket 已被对端 RST，而发送线程还在写」的那个窗口里，
内核抛出的 `SIGPIPE`（默认动作 = **立即终止进程**）把 App 直接带走 —— 不可捕获、写不出日志、
不产生崩溃报告。**这是本项目自己引入的回归，此前从未发生。**

---

## 1. 现象与第一轮取证（为什么这么难查）

用户问的是"上次退出正常吗"，但**所有常规证据都指向"正常"**：

| 证据源 | 观察 | 误导性 |
|---|---|---|
| `/tmp/mwb_gui.prev.log` | 停在 `[18:04:14.220] [重连] 第 2 次尝试将在 1.0s 后开始` | 既无 `[GUI] 收到退出信号`，也无 `[GUI] 退出 MWB` ⇒ 看起来像"日志被切走了" |
| `DiagnosticReports/*.ips` | 09-19 之后**一份都没有** | 「没有崩溃报告 = 没崩」—— **错的**，SIGPIPE 不是崩溃 |
| 界面/用户感知 | App 就那样没了 | 无任何提示 |

**唯一能查出真相的地方是系统日志**（`launchd` 记录进程终止方式）：

```
$ /usr/bin/log show --style compact --start "2026-09-23 18:03:30" --end "2026-09-23 18:06:00" \
    --predicate 'eventMessage CONTAINS "MWBMacClientApp"'
…
2026-09-23 18:04:14.501 Df launchd[1] [gui/501/application.com.laozhao.mwb…[7186]:]
    exited due to SIGPIPE | sent by MWBMacClientApp[7186], ran for 3764788ms
2026-09-23 18:04:14.501 Df powerd[99] Process MWBMacClientApp.7186 ClientDied
    PreventUserIdleSystemSleep "MWB 跨屏待机唤醒…" age:01:02:40
```

- `sent by MWBMacClientApp[7186]` = **自己给自己发的**（内核代表该进程投递），不是被外部 `kill`。
- `ran for 3764788ms` ≈ 62 分 38 秒，与断言 `age:01:02:40` 吻合 ⇒ 17:01:31 启动，18:04:14 死亡。

### 一天不是一次，而是三次

```
$ /usr/bin/log show --start "2026-09-23 00:00:00" --end "2026-09-23 20:15:00" \
    --predicate 'eventMessage CONTAINS "SIGPIPE" AND eventMessage CONTAINS "MWB"'
2026-09-23 16:06:42.085  exited due to SIGPIPE  [5288]  ran for 5209732ms  (≈86.8 分钟)
2026-09-23 17:01:07.313  exited due to SIGPIPE  [6879]  ran for   10127ms  (≈10 秒！)
2026-09-23 18:04:14.501  exited due to SIGPIPE  [7186]  ran for 3764788ms  (≈62.7 分钟)
```

### 关键对照：以前从没发生过

```
$ /usr/bin/log show --start "2026-09-15 00:00:00" --end "2026-09-23 00:00:00" \
    --predicate 'eventMessage CONTAINS "SIGPIPE" AND eventMessage CONTAINS "MWBMacClientApp"'
（空）
```

而 `/Applications/MWB.app` 里二进制的 mtime 是 **09-23 14:39** —— 三次死亡**全部**发生在这个
时间点之后。⇒ 时间线完全吻合，锁定为本次改动引入。

---

## 2. 根因

### 2.1 SIGPIPE 是什么行为

当进程 `write()/send()` 一个**对端已关闭（收到 FIN/RST）**的 socket 时，内核会向本进程投递
`SIGPIPE`。它的默认处置是 `SIG_DFL` = **terminate**，而且：

- **不可被 `DispatchSource`/`NSException` 之类捕获** —— 信号级终止，没有 unwind，没有 dealloc；
- **不产生崩溃报告**（不是 crash，是"正常"终止）；
- **不会执行任何清理代码** ⇒ 日志队列里排队的行直接丢失（本工程 `appendLog` 是
  `logQueue.async` 异步落盘，见 `AppDelegate.swift:356`）—— **所以"日志里没有退出记录"完全不能
  证明"退出是正常的"**。这是本次排查最大的认知陷阱。

### 2.2 为什么以前没事、现在有事

| 版本 | I/O 实现 | SIGPIPE 保护 |
|---|---|---|
| v1.4.2 及以前 | `CFStreamCreatePairWithSocket` | CFStream 内部等价设置了 `SO_NOSIGPIPE` ⇒ 写死 socket 只返回 `EPIPE` |
| v1.4.3（裸 fd 改造） | `Darwin.read/write(socketFD, …)` | **没有任何保护** ⇒ 写死 socket = 进程死亡 |

代码里搜不到任何 `signal(SIGPIPE, …)` 或 `SO_NOSIGPIPE`
（唯一的 `signal(sig, SIG_IGN)` 在 `AppDelegate.swift:977`，那是给 SIGTERM/SIGINT 装
`DispatchSource` 的，与 SIGPIPE 无关）。

### 2.3 触发窗口 = 断链/重连

`18:04` 那次的时间线（`prev.log` 上下文）把因果写得很清楚：

```
[18:04:09.515] [GUI] 链路断开：对端已关闭连接或读超时
[18:04:10.034] [连接] 开始重连 192.168.2.136:15101 …
[18:04:11.678] [监听] 收到来自 192.168.2.136 的回连，开始握手…
[18:04:14.220] [握手] 接收超时/中断
[18:04:14.220] [重连] ✗ 失败: readFailed
[18:04:14.220] [重连] 第 2 次尝试将在 1.0s 后开始
                  ↓ 0.28 秒后
[18:04:14.501] launchd: exited due to SIGPIPE
```

链路一断、socket 变死，而**发送线程（鼠标 200Hz / 回显心跳）不会立刻知道**，
它的下一次 `writeRaw` 就是踩雷的那一脚。所以死亡总是出现在重连窗口里。

### 2.4 四处裸 fd 写点（全部要豁免）

| 文件 | 位置 | 用途 | 风险 |
|---|---|---|---|
| `Connection.swift` | `writeRaw` → `Darwin.write` | 主通道（鼠标/键盘/心跳/剪贴板控制包） | 高（200Hz） |
| `ClipboardChannel.swift` | `connectToHost` 返回的 fd → `writeAll/send` | 拉大剪贴板（照片常见 >1MB） | **最高**（传输中链路断掉几乎必踩） |
| `ClipboardChannel.swift` | `accept` 得到的 `peerFD` → 同上 | Windows 主动来拉时 | 高 |
| `mwbmac/main.swift` | 伪对端 `Darwin.write` | 自检用 | 低（但也要） |

---

## 3. 修复（双保险）

### ① 进程级兜底（幂等）

`Connection.swift`：

```swift
    private static let sigpipeIgnored: Void = {
        signal(SIGPIPE, SIG_IGN)
    }()

    /// 幂等：确保进程级已忽略 SIGPIPE（任何 socket 建立前都应完成）。
    public static func installSIGPIPEIgnore() { _ = sigpipeIgnored }
```

调用点前移到最早：`MWBMacClientApp.swift` 的 `AppDelegate.init()` 第一行、
`mwbmac/main.swift` 的 `CommandLine.arguments` 之后。

### ② 每个 socket 上精准豁免（macOS 特有）

原来 `applySocketOptions` 只管 `TCP_NODELAY` 与 `SO_SNDTIMEO`，现在加上第三项，
并把纯 `setsockopt` 部分拆成 `static func applyCoreSocketOptions(fd:)`
（拆出来是为了让自检能在**真实 socket** 上 `getsockopt` 读回来断言，
而不是只断言"函数被调过"这种弱证据）：

```swift
    static func applyCoreSocketOptions(fd: Int32) {
        installSIGPIPEIgnore()               // ★ ① 进程级兜底
        var one: Int32 = 1
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, …)
        // ★ ② 本 socket 精准豁免：写死连接时只回 EPIPE，不再抛 SIGPIPE
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, …)
        …SO_SNDTIMEO…
    }
```

另加一个只设 `SO_NOSIGPIPE` 的 `MWBConnection.noSIGPIPE(fd:)`，供**自己管超时**的
剪贴板通道使用（它有独立的 6s 超时，不能套用主通道的 2s），在
`startListener()` / `accept` 后 / `connectToHost` 后三处调用。

> 为什么两个都要？`SO_NOSIGPIPE` 是 per-socket，作用域精准、不影响将来链接进来的第三方库；
> 但只要有**一处漏设**就会重演事故。进程级 `SIG_IGN` 是兜底，两者互补。

---

## 4. 验证

### 4.1 新自检（含阳性对照）

```
$ mwbmac --sigpipe-selftest
SIGPIPE 防护自检（回归「断链重连窗口里 App 无声消失」）
  ✓ 进程级兜底 installSIGPIPEIgnore() 已执行（幂等）
  ✓ socket 级 SO_NOSIGPIPE = 1（getsockopt 返回 0，读回值 1）
  ✓ 写已死 socket → -1/EPIPE 且进程存活（write 返回 -1，errno = 32 (EPIPE)）
结果: 3/3 通过                       ← exit 0

$ mwbmac --sigpipe-selftest-raw
阳性对照：恢复 SIGPIPE 默认处置，往已死 socket 写 —— 预期本进程被信号杀死（141）
                                    ← exit 141   ✅ 真的被杀了
```

**阳性对照的意义**：`--sigpipe-selftest-raw` 把处置恢复成 `SIG_DFL` 后做**同一个写操作**，
它必须真的把进程杀掉。如果它反而打印出 97/98/99 之类的返回码，说明此环境下"写死 socket"
**根本不会产生 SIGPIPE**，那么前面那个 3/3 就是空跑 —— 这种"永远通过的自检"必须被钉死。

判据设计上刻意**不去读信号处置的值**（Swift 里 `sig_t` 是 C 函数指针、不遵循 `Equatable`，
位转比较既绕又脆），而是验行为：③ 号用例用的是一个**故意不设任何 socket 选项**的裸
`socketpair` —— 它保命只可能来自进程级 `SIG_IGN`。

### 4.2 全量回归（14 组全绿）

```
--clip-bundle-selftest              exit=0  22 通过, 0 失败
--clip-image-selftest               exit=0  16/16
--mouse-mailbox-selftest            exit=0  20/20
--mouse-sender-supervisor-selftest  exit=0  10/10
--input-inject-race-selftest        exit=0  通过
--clip-race-selftest                exit=0  通过
--reconnect-backoff-selftest        exit=0  通过
--listener-retention-selftest       exit=0  通过
--conn-reconnect-reset-selftest     exit=0  通过
--standby-guard-selftest            exit=0  14/14
--mouse-map-selftest                exit=0  54/54
--keycap-selftest                   exit=0  36/36
--keymap-selftest                   exit=0  22/22
--sigpipe-selftest                  exit=0  3/3      ← 新增
```

### 4.3 装机后运行态

- 二进制字节扫描（**中文串必须用 Python `bytes.count()`**，`/usr/bin/grep -ac` 对中文
  又一次给出 0 —— 见 §5 教训）：
  `忽略SIGPIPE=on` ×1、`sigpipeSelfTest` ×3、`installSIGPIPEIgnore` ×3、
  `noSIGPIPE` ×2、`SIG_IGN` ×2 ⇒ 新代码确实在包里。
- 日志出现新文案（端到端证明每个 socket 都设上了）：
  ```
  [20:22:14.925] [MWB] [连接] socket 选项: TCP_NODELAY=on 写超时=2s 忽略SIGPIPE=on
  ```
- 握手正常：出站 + 回连均 `双向认证完成 ✓ bunkr-2 / MachineID = 0x307e878d`。
- `pmset -g assertions` 仍恰 1 条 `PreventUserIdleSystemSleep`（待机唤醒未受影响）。
- 日志中 `收到退出信号|退出 MWB` 计数 = 0（进程仍在正常运行）。

---

## 5. 判据与教训（可复用）

1. **「App 莫名消失」的第一查项是 `log show` 里的 SIGPIPE**，不是崩溃报告：
   ```
   /usr/bin/log show --style compact --start "<T-3min>" --end "<T+3min>" \
     --predicate 'eventMessage CONTAINS "SIGPIPE" AND eventMessage CONTAINS "<进程名>"'
   ```
   判据文案：`exited due to SIGPIPE | sent by <自己>`（`sent by` 是自己 = 内核代表自己投递，
   不是外部 `kill`）；退出码 **141**（128+13）。
2. **"日志里没有退出记录"不能证明"正常退出"**。本工程 `appendLog` 是
   `logQueue.async` 异步落盘 ⇒ 被信号终止时**队列里未执行的行全丢**。要判退出方式，
   只能靠 launchd（`log show`）或 `codesign`/崩溃报告，别靠应用自己的日志。
3. **裸 fd 必须自带 `SO_NOSIGPIPE`**。任何"从 CFStream/NSStream 改成裸 fd"的重构，
   都要把这一项列进 checklist —— 这次就是漏了它。CFStream 替你挡住了，你改掉它就得自己挡。
4. **回归定位靠"变更点 × 现象首次出现"的交叉**：`/Applications` 二进制 mtime = 14:39，
   三次 SIGPIPE 全在其后，且 09-15~09-22 查询为空 —— 三条证据闭环，无需猜测。
5. **老坑复发：查二进制里的中文串一律用 Python `bytes.count()`**。
   本次 `/usr/bin/grep -ac "忽略SIGPIPE=on" <bin>` 返回 **0**，而日志里明明打印了这一行、
   Python 扫描也确认存在 1 次。差点据此误判"装机没生效"。
6. **阳性对照是自检的命**。`--sigpipe-selftest-raw` 必须死（141），否则 3/3 全绿也没意义。
