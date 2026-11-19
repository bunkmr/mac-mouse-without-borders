# 整合审计：轨迹球助手 × Mouse Without Borders

日期：2026-11-19
对象：`MWBMacClient-RawHID`（v1.5.0「鼠标助手」）
来源：`projects/鼠标辅助`（轨迹球助手）+ `projects/smouse/MWBMacClient`（MWB v1.4.6+）

---

## 一、能力归属（为什么不会打架）

两套引擎原本各管一摊，整合的关键是**让每一层只被一个引擎接管**。

| 能力 | 归属 | 事件层 / 机制 | 为什么不能给另一家 |
|------|------|---------------|--------------------|
| 灵敏度 / 加速度 | `HIDController` | IOHIDSystem 参数层（`HIDPointerResolution` / `HIDMouseAcceleration`，16.16 定点） | 写设备服务层不生效，且会与系统层值不一致（"看着改了其实没改"） |
| 指针曲线（系统/线性/渐进） | `ButtonEngine` | `.cgSessionEventTap`，headInsert，defaultTap | 必须晚于 MWB 的 `.cghidEventTap`，否则改写后的位置又被 MWB 当原始位移读走 |
| 本机滚轮速度 / 反向 | `ButtonEngine` | 同上，改 `scrollWheel` 三种 delta | 同层改写才能覆盖 point / fixedPt / line 三套字段 |
| 跨屏位移 | `RawPointerSource` | IOHIDManager 原始 counts + 时间窗标定 | CGEvent delta 在本机恒为 0（实测），只能拿原始 HID 计数 |
| 按键映射 | MWB `mouseButtonBindings` | `.cghidEventTap` | **本引擎不订阅 otherMouseDown/Up**，否则一次按键触发两个动作 |

事件顺序天然是：MWB（设备层）→ 助手（会话层）。助手在「正在控制远端」时对所有事件直接放行，不参与改写。

---

## 二、冲突矩阵：同一功能的两处入口

| 功能 | 助手原来的位置 | MWB 的位置 | 整合后归属 | 处理 |
|------|----------------|------------|------------|------|
| 中键 / 侧键动作 | 按钮映射（2/3/4 → 中键/粘贴/复制） | 「键盘映射 → 鼠标按键」，按 本机/远端 × 点按/滚动/拖动 六种组合 | **MWB** | 助手不再接管按键；`buttonMappings` 仅作存档保留 |
| 滚轮反向 | 本机滚轮反向（垂直/水平） | 「发送 / 接收」两个跨屏方向的反转 | **各自保留，语义不同** | UI 上加交叉说明，避免当成同一个开关 |
| 指针速度 | CPI + 加速度 + 4 档预设 | 「基础设置 → 远端速度」（跨屏增益 1.5×） | **各自保留** | 一个管本机手感，一个管跨屏位移倍数 |
| 曲线 / 加速策略 | 系统/线性/渐进 + 预设 | 无 | **助手** | 已并入「指针」页 |

> 判定规则：**同一个物理输入，只能有一个引擎决定它变成什么**。
> 按键交给 MWB（它区分本机/远端），滚轮分两层（本机改写 / 跨屏方向），指针速度分两个维度（本机参数 / 跨屏倍数）。

---

## 三、审计发现的问题（均已修复）

### P0-1 用户指针基线被悄悄改掉

用户基线是 **340 CPI / 0.6875**，实际被改成过 **300 / 0.85**。

根因是两个缺陷叠加：

1. `start()` 的「异常退出自愈」调用 `restoreOriginals()`，但此时 `hid` 还没 `captureOriginals()`，
   该方法因 `resolutionExistedAtCapture == nil` **直接跳过** —— 自愈是**空操作**，
   只把脏标记清了，系统里那组脏值原样留着，下一次 `apply` 继续用它。
2. `SIGTERM` / `SIGINT` 分支直接 `exit(0)`，**不走 `applicationWillTerminate`**，
   所以 `pkill` / `kill` / 命令行停止这些最常用的退出方式**从不还原指针参数**，
   脏标记长期停在 1，每次重启都被判成「异常退出」。

修复：
- 新增 `HIDController.assumeOriginals(sensitivity:acceleration:)`，异常退出路径把**用户当前配置**
  登记为基线（而不是把读到的脏值当原始值，也不是写死出厂值 —— 后者会让用户「一退出就手感突变」）。
- 信号处理分支补上 `MouseAssistEngine.shared.stop()`。

### P0-2 `defaultResolution = 400` 是作者偏好，不是系统出厂值

该常量只在「参数原本不存在」或「备份值不健康」时使用，这两种情况都意味着
**我们无从知道用户原来是什么**，唯一正确的目标是回出厂值。改为 **600**。

### P1-1 指针页缺少 `.padding(12)`

其他四个页签都以 `.padding(12)` 结尾，指针页漏了。后果不只是"文字贴边"：
内容从面板左边缘开始、右对齐的数值标签（340 / 0.69）被裁掉，且 VStack 的
固有宽度大于面板宽度，**连带把上方页签栏一起裁切**。已与其余页签对齐。

### P1-2 迁移日志打印的是未加载的设置

`migrateLegacySettingsIfNeeded()` 在 `settings = store.load()` **之前**执行，
日志里读 `settings.sensitivity` 拿到的是内存初值 400，而不是刚搬过来的 340。
排查时会据此误判「迁移没生效」。改为解码搬迁数据后打印。

### P2 死代码：`otherMouseDown/Up` 分支不可达

掩码里已去掉这两个事件，switch 中的分支永远进不去。保留实现（将来若要交还按键有用），
但加了显式警示：**恢复掩码前必须先关掉 MWB 的按键绑定**。

---

## 四、功能补齐（"能存不能用"）

`PointerSnapshot` 原来只暴露 6 个字段，导致下列设置**磁盘里有、引擎也照它工作、界面却没有入口**：

- 线性曲线的倍数（`linearGain`）
- 渐进曲线的满速增益 / 硬度（`progressiveMaxGain` / `progressiveExponent`）
- 滚轮垂直 / 水平反向（`scrollReverseVertical` / `scrollReverseHorizontal`）
- 滚轮是否作用于触控板（`scrollAffectsTrackpad`）
- 策略预设名（`activeStrategyName`）

已全部补进快照与「指针」页，并把 4 档预设做成下拉（`StrategyPreset` 结构体，
因为 Swift 不支持元组成员上的 key path，`ForEach(_, id: \.name)` 需要它）。

---

## 五、验证记录

| 场景 | 方法 | 结果 |
|------|------|------|
| 正常启动应用参数 | 启动后读 IOHIDSystem | 340 CPI / 0.6875 ✅ |
| 退出还原（SIGTERM） | 改脏现场后 `pkill -TERM` | 参数回基线，`dirty=0` ✅（修复前 `dirty` 恒为 1） |
| 异常退出自愈 | 手动写 300/0.85 + `dirty=1` 后启动 | 日志告警 → 系统变 340/0.6875 ✅ |
| 自愈后的退出还原 | 承上，再 `SIGTERM` | 停在 340/0.6875，`dirty=0` ✅ |
| 指针页版式（默认态） | `MWB_RENDER_PANEL` 离屏快照 | 431pt / 可用 624pt，无裁切 ✅ |
| 指针页版式（全展开） | 临时改初值渲染 | 599pt / 可用 624pt，无裁切 ✅ |

> 离屏渲染**不会触发 `onAppear`**（`PanelSnapshot` 只取 `tabBody`），
> 所以快照里显示的一直是 `@State` 初值。要验证依赖设置的分支，
> 必须临时改初值再编译 —— 这点已写在此备忘，避免下次误判。

---

## 六、仍未处理（需真实操作验证）

- 曲线（线性/渐进）与滚轮改写的**手感**：合成事件只能证明"改写了"，
  真实体感需要人用轨迹球实际拨动。
- `ButtonEngine` 的 tap 挂在**主 RunLoop**：主线程忙时鼠标事件会被拖累。
  MWB 的 tap 在独立线程。此为原轨迹球助手既有设计，未改（改动面大），
  若日后出现"面板打开时鼠标发涩"再考虑搬到独立 RunLoop。
- `isControllingRemote` 由捕获线程写、主线程读，无同步。arm64 上 Bool 不会撕裂，
  实测无异常，标记为 P3 记录在案。
