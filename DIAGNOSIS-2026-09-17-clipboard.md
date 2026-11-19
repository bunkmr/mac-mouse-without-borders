# 剪贴板「图片 / 文件」通道诊断与修复（2026-09-17）

## 用户报的现象

> ① 文本复制粘贴已经没问题，但**复制图片过不去**（是没传过去，还是解包有问题？）
> ② 在 Mac 上给鼠标侧键配了 ⌘C/⌘V，穿越到 Windows 后失效

关键补充：用户认为**「调整文本解析之前是可以相互复制照片的」** —— 即怀疑文本打包串那次改动造成回归。

## 结论（有据可查，不是猜）

**图片（位图）剪贴板在这份 Mac 客户端里从来没有实现过**，所以"图片过不去"不是打包串改动造成的回归：

| 证据 | 内容 |
| --- | --- |
| 源码（v1.3 与改动前的工作树一致） | 收 `ClipboardImage(125)` 分片时是 `clipboard.dropPending()` —— **显式丢弃**；`CopyClipboard` 轮询本机时只读 `pasteboard.string(forType: .string)`，**图片根本没有发送分支** |
| 发布仓库 git 历史 | v1.3→v1.4 只改了 `ClipboardSync.swift`(+92) / 新增 `ClipboardBundle.swift` / `main.swift`(+121)，**没有一行图片代码** |
| 已装版本 17 小时日志（`/tmp/mwb_gui.log`，855KB） | 只有"本机复制了 N 个字符 / 已发送 N 个分片"，**没有任何一次图片或文件事件** —— 说明那次尝试在协议层没有任何收发 |
| PowerToys 源码 | Windows 端图片是 `ClipboardImage(125)`（≤1MB）或 `Clipboard(69)` 心跳（>1MB）；helper 取剪贴板顺序是 **`ContainsText()` 先于 `ContainsImage()`**（`FormHelper.cs:272`） |

**用户记忆里"能互传照片"最可能是「复制照片文件」这条路**——它一直可用，本次现场复测也通过：

```
[14:12:19.015] [MWB] [文件] 检测到复制: mwb_photo_test.txt
[14:12:19.018] [文件] 已暂存 mwb_photo_test.txt（20 B）
[14:12:19.479] [MWB] [文件] 已发出 MWB 原生拖放信令（PostAction=desktop） → 等待对端拉取
[14:12:19.552] [剪贴板] 对端连入（192.168.2.136），开始 ShakeHand…
[14:12:19.594] [剪贴板] ✓ 已推送 mwb_photo_test.txt（20 B）→ 对端将存到 桌面\MouseWithoutBorders\
```

即：Finder 里 ⌘C 一个文件 → 暂存 → 拖放信令 → Windows **回连我们 15100 拉走** → 落到
`%USERPROFILE%\Desktop\MouseWithoutBorders\`。这条路与打包串改动无关，现在仍然是通的。

## 协议事实（逐行核对 PowerToys）

| 项 | 事实 |
| --- | --- |
| 图片载荷 | **PNG 原始字节，不压缩不编码**（`FormHelper.cs`: `im.Save(ms, ImageFormat.Png)`）→ 48 字节/片 → `ClipboardImage(125)`；末批 `ClipboardDataEnd(76)` 收尾 |
| 图片上限 | `FormHelper.MAX_IMAGE_SIZE = 50MB`（超了 Windows 直接不发，只记日志） |
| 1MB 阈值 | `Clipboard.MAX_CLIPBOARD_DATA_SIZE_CAN_BE_SENT_INSTANTLY_TCP = 1MB`，**超过就不直推** |
| >1MB 的走法 | 发 `Clipboard(69)` 心跳 → **对端回连数据持有方的 15100 拉**，头是 1024 字节定长 `"{字节数}*image"` / `"{字节数}*text"`（64KB/块） |
| **拉取的唯一触发点** | Windows 侧 `Receiver.cs`: `case PackageType.MachineSwitched` → `Des==自己` **且 30 秒内收到过心跳** → `GetRemoteClipboard()` → `ConnectAndGetData()` |
| 拉不动时的退路 | `ConnectAndGetData` 若判定"拿不到客户端连接"，改发 `ClipboardAsk(78)` 让持有方**反向推** |
| 复制文件（Ctrl+C） | `CheckClipboardEx(isFilePath: true)` → `LastDragDropFile = 路径` + `SendClipboardBeat()`（**同样要我们去拉**）；头里带的是 **Windows 路径**，接收端按路径存文件 |
| 超时常量 | `BIG_CLIPBOARD_DATA_TIMEOUT = 30000` ms；文件上限 `100MB` |

## 本次修复（7 处）

1. **Mac→Win 图片**：`ClipboardSync` 增加 `onLocalImage` + PNG 取值（`.png` 直接用，`.tiff` 转 PNG）；
   `Client.sendClipboardImage()`：≤1MB 走 `ClipboardImage(125)` 分片直推，>1MB 发心跳并把 PNG
   暂存到 `clipboardChannel.pendingClipboardPayload` 等对端来拉。
2. **Win→Mac 图片**：`ClipboardImage(125)` 分片按 `isImage` 单独累积，`DataEnd` 后 `acceptRemoteImage`
   解码写板（同时写 `.png` 与 `.tiff`）。
3. **★ 补发 `MachineSwitched(77)`**：`Client.handedControlToRemote()`，由 `input.onSwitchChanged(true)`
   （控制权交给 Windows 的那一刻）触发。**这是 >1MB 载荷唯一能被拉走的时机**，
   真实照片基本都 >1MB —— 缺它等于大图必丢。AppDelegate 里用 `[weak c]` 捕获避免循环引用。
4. **Win→Mac 大载荷**：收 `Clipboard(69)` 心跳（以及 `MachineSwitched`）时主动去对端 15100
   `fetchPayload()` 拉；3 秒去重、切机补拉 0.5 秒去重；超过 30 秒的心跳不再追。
5. **Win→Mac 复制文件**：收心跳 → 拉 → 头里是路径 ⇒ 走 `handleReceivedFile` 落盘（以前心跳包被
   静默忽略，这条路是**真的断的**）。
6. **Mac→Win 大文本**：`sendClipboardText` 增加 >1MB 分支（以前是直接"文本过大已跳过"）。
7. **别再发"文件缩略图"**：`pollLocal` 增加 `!hasLocalFileURL()` 闸门 —— Finder ⌘C 图片文件时
   剪贴板常同时带 `public.file-url` 与缩略图，否则会走图片分支把**缩略小图**发过去。

另有配套：`ClipboardSync.imageSelfTest()` + CLI `mwbmac --clip-image-selftest`（16 项断言）。

## 验证

- 离线自检：`--clip-image-selftest` **16/16**、`--clip-bundle-selftest` **22/22**、
  `--clip-write-selftest` **6/6**（写板后 `public.html` 存在、纯文本干净无前缀）。
- release 装机：符号数 5691、`__TEXT` 673K（release 指纹），新字符串全部命中已装二进制；
  重启后日志出现「快捷键映射：…；图片剪贴板同步=开」、双向认证 ✓ 对端=bunkr-2。
- 现场复测：Mac→Win 复制文件通道通过（见上）。

## 待用户实测（真机项）

1. Mac 截图（⇧⌘⌃4）→ Windows `Ctrl+V` 出图（纯图片、无文本 ⇒ 不被 `ContainsText` 抢走）。
2. Mac 里复制一张**真实照片**（>1MB）→ **30 秒内把鼠标移到 Windows**（PowerToys 的机制就是
   靠这次切机触发回拉）→ Windows `Ctrl+V`。
3. Windows 上用截图工具复制 → 回 Mac `⌘V`。
4. Windows 资源管理器 `Ctrl+C` 一个照片文件 → Mac 落到 `~/Desktop/MouseWithoutBorders/`。
