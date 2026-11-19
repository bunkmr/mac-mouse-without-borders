# 跨屏待机唤醒：为什么「照抄 MWB 协议」行不通，以及最终怎么做

> 2026-09-19 ｜ 对应版本 v1.4.3（未发布）
> 需求原文：「win 端的 mwb 软件可以在电脑睡眠后鼠标晃进来后退出睡眠状态，
> 这个软件没有这个功能，能参考 win 中 mwb 协议增加这个功能吗？」

## 0. 结论先说（三句话）

1. **PowerToys MWB 里确实有个 `Awake(21)` 包，但它不是唤醒包，语义正好相反** ——
   它是「**别睡**」（防屏保心跳），不是「醒醒」。
2. **Windows 那边"鼠标一撞过去就醒"，不是 MWB 的唤醒能力** ——
   是它的"睡眠"压根没睡死（仅显示器关闭 / Modern Standby）：MWB 进程还在跑、socket 还在收，
   收到 `Mouse(123)` 后走 `SendInput` 注入，而**注入的输入会重置系统空闲计时器**，
   系统于是自然退出低功耗状态。换句话说，那是「输入注入」的副产品。
3. **macOS 的睡眠是真挂起**（用户态进程冻结、socket 不再收包），
   所以"睡着的 Mac 收到 MWB 包再醒来"在应用层**物理上不可能** —— 改协议也没用。
   最终改用等价手段：**不让系统进入空闲睡眠，但允许屏幕熄灭**（屏幕照常省电），
   收到远端键鼠包时再用 `IOPMAssertionDeclareUserActivity` 把屏幕点亮。
   观感与 Windows 那边一致。

---

## 1. PowerToys 源码取证（不是推测）

从 `microsoft/PowerToys` 的 `src/modules/MouseWithoutBorders/App/` 取原始源码逐行核对。

### 1.1 `Awake` 的真实语义 = 防屏保

`Core/PackageType.cs`：

```csharp
Heartbeat = 20,
Awake = 21,
HideMouse = 50,
```

`Class/Common.cs` —— 发送侧（注意触发条件）：

```csharp
internal static void SendAwakeBeat()
{
    if (!Common.RunOnLogonDesktop && !Common.RunOnScrSaverDesktop && WinAPI.IsMyDesktopActive() &&
        Setting.Values.BlockScreenSaver && lastRealInputEventCount != Event.RealInputEventCount)
    {
        SendPackage(ID.ALL, PackageType.Awake);   // 本机有人类输入 → 广播 Awake
    }
    else
    {
        SendHeartBeat();                          // 否则退化成普通心跳
    }
    lastInputEventCount = Event.InputEventCount;
    lastRealInputEventCount = Event.RealInputEventCount;
}

internal static void HumanBeingDetected()
{
    if (lastInputEventCount == Event.InputEventCount)      // 本机此刻没有新输入
    {
        if (!Common.RunOnLogonDesktop && !Common.RunOnScrSaverDesktop && WinAPI.IsMyDesktopActive())
        {
            PokeMyself();                                   // 随机晃 10 下鼠标
        }
    }
    lastInputEventCount = Event.InputEventCount;
}
```

`Core/Receiver.cs` —— 接收侧：

```csharp
case PackageType.Awake:
    Package.PackageReceived.Heartbeat++;
    _ = MachineStuff.AddToMachinePool(package);
    Common.HumanBeingDetected();
    break;
```

**读法**：A 机"有人在用" → 广播 `Awake(21)` → B 机 `HumanBeingDetected()` →
若 B 机此刻没人碰 → `PokeMyself()` 晃鼠标 → **B 机不容易进屏保/空闲**。

⇒ 这是「**我这边有人，你也别睡**」，与"把睡着的机器叫醒"是两件事。
`Awake` 也**不携带任何唤醒指令**，接收侧只做了"加机器池 + 戳自己"。

### 1.2 那 Windows 为什么"一晃就醒"？

`Class/InputSimulation.cs`，鼠标注入一律走 `SendInput`：

```csharp
internal static void MoveMouse(int x, int y)
{
    mouse_input.mi.dwFlags = (int)(NativeMethods.MOUSEEVENTF.MOVE | NativeMethods.MOUSEEVENTF.ABSOLUTE);
    Common.DoSomethingInTheInputSimulationThread(() =>
    {
        InputHook.RealData = false;
        SendInputEx(mouse_input);          // ← 真实 HID 注入
    });
}
```

`SendInput` 注入的是**系统级输入事件**，会重置 Windows 的空闲计时器
（并点亮已关闭的显示器 / 把 Modern Standby 的系统拽出来）。

所以真实链路是：

```
Windows 处于"仅显示器关闭 / Modern Standby"（进程与网卡都还活着）
   → MWB 收到 Mouse(123) → SendInput 注入 → 空闲计时器归零 → 系统退出低功耗状态
```

**MWB 源码里没有任何 WoL / 魔术包 / `SetThreadExecutionState` / 唤醒 API 调用**
（全文检索 `awake|wakeup|wake_on|WakeOnLan|MagicPacket|SetThreadExecutionState` 只命中
`SendAwakeBeat` 与 `PackageType.Awake` 两处）。这个事实排除了"照抄协议包"的可能。

---

## 2. macOS 侧的硬约束

本机实测（`pmset -g custom`）：

| 项 | 电池 | 插电 |
|---|---|---|
| `sleep`（系统空闲睡眠，分钟） | 1 | 1 |
| `displaysleep`（显示器睡眠，分钟） | 2 | 20 |
| `hibernatemode` | 3（安全睡眠：内存保持供电） | 3 |
| `powernap` | 1 | 1 |
| `tcpkeepalive` | 1 | 1 |
| **`womp`**（Wake on Magic Packet） | **0** | **1** |

睡眠后哪些通路还有效：

- ❌ **应用层 socket**：进程被冻结，收不到任何包（无论 TCP/UDP）——**与协议无关**。
- ❌ **Power Nap**：系统自用（邮件 / 备份 / 查找我的 Mac），第三方 App 挂不上去。
- ❌ **`tcpkeepalive`**：给系统服务（Bonjour / 返回我的 Mac）的 TCP keepalive 用，
  我们这条 UDP 通道用不上。
- ⚠️ **`womp`**：硬件级魔术包唤醒，**只对以太网有效**；且官方 MWB **不发魔术包**。
- ❌ **合盖 / 手动「睡眠」**：强制真挂起，任何应用层断言都挡不住。

⇒ 「真睡眠 + 被 MWB 包唤醒」在 macOS 上**没有**可行路径。

---

## 3. 实现：StandbyGuard

> `Sources/MWBMacClientCore/StandbyGuard.swift`（新增）

两件事，缺一不可：

### ① 持有一条「阻止**系统**空闲睡眠」断言

```swift
IOPMAssertionCreateWithName(
    kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
    IOPMAssertionLevel(kIOPMAssertionLevelOn),
    "MWB 跨屏待机唤醒（屏幕可熄，系统不休眠）" as CFString, &id)
```

关键点：**只挡"系统"睡眠，不挡"显示器"睡眠**（不是 `PreventUserIdleDisplaySleep`）
⇒ **屏幕照常熄灭省电**，但 MWB 一直在线：心跳照发、包照收 ——
Windows 面板里这台 Mac 也就不会掉线，鼠标才推得过来。

### ② 远端键鼠包到达时点亮屏幕

收到 `Mouse(123)` / `Keyboard(122)` → `noteRemoteActivity()`：

```swift
guard CGDisplayIsAsleep(CGMainDisplayID()) != 0 else { return }   // 亮着就什么都不做
IOPMAssertionDeclareUserActivity("MWB 远端键鼠唤起屏幕" as CFString,
                                 kIOPMUserActiveLocal, &aid)
```

工程细节：

- **节流**：鼠标包 100Hz，屏幕状态查询限到 0.4s 一次；日志 3s 内只记一条。
- **放置位置**：在 `handle(_:)` 的 `.mouse` / `.keyboard` 两个 case **最前面** ——
  即便是"投放态收尾包"或"我方在控制远端时被守卫丢弃的包"，
  也足以说明对面有人在动鼠标，同样该点亮屏幕。
- **供电策略**：默认**仅在插电时生效**（`IOPSGetProvidingPowerSourceType`），
  电池供电时自动撤下断言、照常深度睡眠，不偷偷掉续航；插上电源 5s 内自动恢复。
- **收尾**：`Client.stop()` 里显式 `standby.stop()` 释放断言。

---

## 4. 验证

### 4.1 物理前提（先证再写代码）

临时 Swift 探针 + `pmset displaysleepnow` 快速熄屏做判据：

```
起始：显示器睡眠 = false
① pmset displaysleepnow 之后：显示器睡眠 = true
② IOPMAssertionDeclareUserActivity 返回 = 0（kIOReturnSuccess）
② 之后：显示器睡眠 = false          ← 屏幕真的被点亮了
③ PreventUserIdleSystemSleep 断言创建返回 = 0，id = 42828
```

`pmset -g assertions` 同步核对（断言窗口内）：

```
PreventUserIdleSystemSleep     1
   pid 99026(probe): [0x000ab6320001a74c] 00:00:02
     PreventUserIdleSystemSleep named: "MWB standby guard probe"
```

### 4.2 离线判据自检

`mwbmac --standby-guard-selftest`：穷举 `shouldHold(enabled:acOnly:onAC:)` 的 8 种组合，
期望恰好 3 种为真（关闭 → 0 种；开启 + 不限电源 → 2 种；开启 + 仅插电 + 插电 → 1 种）。

### 4.3 交互式自检（界面「唤醒自检」按钮）

点一下：3 秒后熄屏 → 3 秒后声明用户活动 → 报告屏幕是否被点亮。
不需要 Windows 在场。期间不能碰键鼠（真实输入会提前点亮屏幕，结论不作数）。

---

## 5. 已知限制（必须让用户知道）

| 场景 | 能否被 Windows 鼠标唤醒 |
|---|---|
| 仅显示器关闭（系统在跑） | ✅ 立即 |
| 系统空闲睡眠**前**已开启本功能 + 插电 | ✅ 系统压根不会睡，屏幕照常熄 |
| 电池供电（默认设置下） | ❌ 系统正常睡眠（可在界面关掉「仅插电时生效」强行开） |
| 手动「睡眠」/ 合盖 / 到点后的真睡眠 | ❌ 进程已冻结，只能靠硬件 WoL（有线 + `womp` + 对端发魔术包） |

**这不是实现偷懒，是 macOS 的机制**：真睡眠 = 用户态全冻结，
任何"睡眠中收包"的方案都不成立；能穿透睡眠的只有网卡硬件级 WoL。
