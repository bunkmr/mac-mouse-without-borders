// OrderedOutbox.swift
// 「必须保序、但不许阻塞事件 tap」的那一类包的待发队列。
//
// 【为什么不能跟鼠标移动包用同一个信箱】
// 移动包是幂等的：第 N 帧天然覆盖第 N−1 帧，所以 `MouseMoveMailbox` 只留最新一帧，
// 旧的直接丢。但**按键、滚轮不能这么干**：
//   · 丢一个 DOWN 或 UP → Windows 那边键位卡住/漏击；
//   · 丢一个滚轮刻度 → 用户滚了但页面没动（这正是之前的体感问题之一）。
// 所以它们必须按原始顺序、一个不漏地发出去。
//
// 【但也不能在 tap 回调里同步写 socket】
// `connection.send` 最终是阻塞的 `CFWriteStreamWrite`（写超时 2s）。链路一抖
// （本机 WiFi 实测每 500ms 一次 60~85ms 尖峰），tap 回调就被卡住 ——
// 系统在等我们返回，整个输入流一起停顿。移动包早就因为这条改走了信箱，
// 按键/滚轮却还留在同步路径上，于是「鼠标一顿一顿」仍有残留。
//
// 【做法】一个有界 FIFO，由同一条发送线程消费：
//   · tap 回调只做「加锁 + 追加」就返回；
//   · 顺序由队列本身保证，消费端串行 send；
//   · 相邻的同类包可以就地合并，减少实际写次数：
//       – 移动包：替换队尾（位置幂等）；
//       – 同向滚轮：累加 delta（累加等价于连续滚几个刻度，对端按累加值处理一致）；
//       – 反向滚轮**不合并**（正负抵消会让用户「滚了没反应」）。
//
// 【线程安全】所有状态在 NSLock 后。投递方是 tap 线程/主线程，取走方是发送线程。

import Foundation

public final class OrderedOutbox {

    /// 滚轮包的两个 flags（与 Win32 一致；InputController 里同名常量是文件私有的，
    /// 这里单独定义，避免把这个纯数据结构的依赖引到控制器上）。
    private static let wmMouseWheel: Int32 = 0x020A
    private static let wmMouseHWheel: Int32 = 0x020E

    private let lock = NSLock()
    private var items: [DataPacket] = []

    /// 队列上限。人手速度（含连滚）远达不到 256；到顶说明消费端已经卡死，
    /// 此时丢**队头**并计数，比无限增长把内存吃光要好。
    private let capacity = 256

    public private(set) var submitted = 0
    public private(set) var sent = 0
    /// 被合并掉的包数（移动包替换 + 同向滚轮累加）
    public private(set) var coalesced = 0
    /// 因队列满而丢弃的包数（正常应长期为 0；非 0 说明发送线程或链路出了问题）
    public private(set) var dropped = 0

    public init() {}

    /// 追加一个必须保序的包（按键 / 滚轮 / 其它）。
    /// 返回 `true` = 队列由空变非空，调用方需要唤醒发送线程。
    @discardableResult
    public func submit(_ packet: DataPacket) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        // ① 与队尾合并：只在"同类且可安全合并"时进行。
        //    能用队尾判断，是因为消费端严格 FIFO —— 队尾就是最后会发出去的那个。
        if let last = items.last, canMerge(last: last, with: packet) {
            var merged = last
            if isMove(packet) {
                merged.mouseX = packet.mouseX
                merged.mouseY = packet.mouseY
            } else {
                merged.mouseWheel = last.mouseWheel &+ packet.mouseWheel
            }
            items[items.count - 1] = merged
            coalesced += 1
            submitted += 1
            return false                       // 队列本来就是非空，不需要唤醒
        }

        let wasEmpty = items.isEmpty
        if items.count >= capacity {
            items.removeFirst()
            dropped += 1
        }
        items.append(packet)
        submitted += 1
        return wasEmpty
    }

    /// 仅当队列**已经非空**时把移动包也排进来，返回是否入队。
    ///
    /// 【为什么需要它】移动包平时走信箱（合流、不排队）。但一旦 outbox 里已经有
    /// 按键/滚轮包，移动包就不能再走信箱了：信箱会被消费端**优先取走**，
    /// 于是后发生的移动插到了先发生的按键前面。最典型的后果就是
    /// 「跨屏瞬间补发的 DOWN 被后来的 MOVE 顶到后面，Windows 收到的是先悬停后按下」，
    /// 拖拽依旧会断。这里让移动包在 outbox 忙时排队，顺序就守住了。
    @discardableResult
    public func submitMoveIfBusy(_ packet: DataPacket) -> Bool {
        lock.lock()
        let busy = !items.isEmpty
        lock.unlock()
        guard busy else { return false }
        _ = submit(packet)
        return true
    }

    public func takeFirst() -> DataPacket? {
        lock.lock()
        defer { lock.unlock() }
        guard !items.isEmpty else { return nil }
        let p = items.removeFirst()
        sent += 1
        return p
    }

    /// 链路断开/停止发送时清空：这些包已经过期，重连后再补发只会让对端
    /// 收到一串「迟到很久的点击」。
    public func discardPending() {
        lock.lock()
        defer { lock.unlock() }
        dropped += items.count
        items.removeAll(keepingCapacity: true)
    }

    public var isPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !items.isEmpty
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return items.count
    }

    public var summary: String {
        lock.lock()
        defer { lock.unlock() }
        return "排队 \(items.count) 条 / 投递 \(submitted) / 发出 \(sent) / 合并 \(coalesced)"
             + (dropped > 0 ? " / ⚠️丢弃 \(dropped)" : "")
    }

    // MARK: - 判定

    private func isMove(_ p: DataPacket) -> Bool {
        p.type == .mouse && p.mouseFlags == InputController.mouseMoveFlag
    }

    private func isWheel(_ p: DataPacket) -> Bool {
        p.type == .mouse
            && (p.mouseFlags == Self.wmMouseWheel || p.mouseFlags == Self.wmMouseHWheel)
    }

    private func canMerge(last: DataPacket, with new: DataPacket) -> Bool {
        if isMove(last) && isMove(new) { return true }
        guard isWheel(last), isWheel(new), last.mouseFlags == new.mouseFlags else { return false }
        // 反向不合并：+120 与 −120 相加为 0，等于把用户的两下滚轮吞掉。
        return (last.mouseWheel >= 0) == (new.mouseWheel >= 0)
    }

    // MARK: - 离线自检
    //
    // 【为什么要离线断言】这套队列一旦写错，症状全在真机上、而且都很"玄"：
    //   · 合并跨过了按键包 → 「按下后拖拽断掉」（正是这次要修的问题重现）；
    //   · 反向滚轮被合并 → 「滚了没反应」；
    //   · 队列满时丢错东西 → 「偶尔少一次点击」。
    // 这些用肉眼极难复现，只能靠断言把顺序钉死。
    // 自检：`mwbmac --outbox-selftest`
    public static func selfTest() -> (pass: Int, total: Int, fails: [String]) {
        var pass = 0
        var fails: [String] = []
        func check(_ name: String, _ cond: Bool) {
            if cond { pass += 1 } else { fails.append(name) }
        }
        func move(_ x: Int32, _ y: Int32) -> DataPacket {
            var p = DataPacket(type: .mouse)
            p.mouseFlags = InputController.mouseMoveFlag
            p.mouseX = x; p.mouseY = y
            return p
        }
        func button(_ flag: Int32) -> DataPacket {
            var p = DataPacket(type: .mouse)
            p.mouseFlags = flag
            return p
        }
        func wheel(_ delta: Int32, horizontal: Bool = false) -> DataPacket {
            var p = DataPacket(type: .mouse)
            p.mouseFlags = horizontal ? wmMouseHWheel : wmMouseWheel
            p.mouseWheel = delta
            return p
        }
        let down: Int32 = 0x0201     // WM_LBUTTONDOWN
        let up: Int32 = 0x0202       // WM_LBUTTONUP

        // ① 空队列
        let q1 = OrderedOutbox()
        check("空队列取不到东西", q1.takeFirst() == nil)
        check("空队列 isPending = false", !q1.isPending)

        // ② 按键必须按原顺序、一个不少
        let q2 = OrderedOutbox()
        q2.submit(button(down))
        q2.submit(button(up))
        check("两次按键按原顺序取出",
              q2.takeFirst()?.mouseFlags == down && q2.takeFirst()?.mouseFlags == up)
        check("取完后为空", !q2.isPending)

        // ③ 连续移动包合并成最新一帧
        let q3 = OrderedOutbox()
        q3.submit(move(1, 1))
        q3.submit(move(2, 2))
        q3.submit(move(3, 3))
        let m3 = q3.takeFirst()
        check("连续移动只留最后一帧", m3?.mouseX == 3 && m3?.mouseY == 3)
        check("移动合并计数 = 2", q3.coalesced == 2)
        check("移动合并后队列为空", !q3.isPending)

        // ④ ★ 合并不得跨过按键包（拖拽断裂的根因）
        let q4 = OrderedOutbox()
        q4.submit(button(down))
        q4.submit(move(10, 10))
        q4.submit(move(20, 20))
        q4.submit(button(up))
        check("DOWN 在最前", q4.takeFirst()?.mouseFlags == down)
        let m4 = q4.takeFirst()
        check("移动被合成为中途最新一帧", m4?.mouseX == 20 && m4?.mouseFlags == InputController.mouseMoveFlag)
        check("UP 仍在移动之后", q4.takeFirst()?.mouseFlags == up)
        check("合并没有跨过按键", q4.coalesced == 1)

        // ⑤ 同向滚轮累加（省写次数，语义等价）
        let q5 = OrderedOutbox()
        q5.submit(wheel(120))
        q5.submit(wheel(120))
        let w5 = q5.takeFirst()
        check("同向滚轮合并为 240", w5?.mouseWheel == 240)
        check("合并后只剩一条", !q5.isPending)

        // ⑥ 反向滚轮绝不合并（否则正负抵消 = 用户滚了没反应）
        let q6 = OrderedOutbox()
        q6.submit(wheel(120))
        q6.submit(wheel(-120))
        let a6 = q6.takeFirst(), b6 = q6.takeFirst()
        check("反向滚轮保留两条", a6?.mouseWheel == 120 && b6?.mouseWheel == -120)

        // ⑦ 水平/垂直不互相合并
        let q7 = OrderedOutbox()
        q7.submit(wheel(120))
        q7.submit(wheel(120, horizontal: true))
        check("水平与垂直各占一条",
              q7.takeFirst()?.mouseFlags == wmMouseWheel && q7.takeFirst()?.mouseFlags == wmMouseHWheel)

        // ⑧ submitMoveIfBusy：空队列不接管（让移动包继续走信箱）
        let q8 = OrderedOutbox()
        check("队列空时移动包不被接管", q8.submitMoveIfBusy(move(1, 1)) == false)
        check("没接管时队列仍为空", !q8.isPending)
        q8.submit(button(down))
        check("队列忙时移动包被接管", q8.submitMoveIfBusy(move(5, 5)) == true)
        check("顺序为 DOWN → MOVE",
              q8.takeFirst()?.mouseFlags == down
                && q8.takeFirst()?.mouseX == 5)

        // ⑨ 容量上限：丢最旧的并计数，不无限增长
        let q9 = OrderedOutbox()
        for i in 0..<300 { q9.submit(button(Int32(1000 + i))) }
        check("队列长度被限制在上限内", q9.count == 256)
        check("丢弃计数 = 44", q9.dropped == 44)
        check("留下的是较新的那批", q9.takeFirst()?.mouseFlags == 1044)

        // ⑩ discardPending 清空
        let q10 = OrderedOutbox()
        q10.submit(button(down)); q10.submit(button(up))
        q10.discardPending()
        check("discardPending 后为空", !q10.isPending && q10.takeFirst() == nil)

        // ⑪ 并发不崩，且计数自洽
        let q11 = OrderedOutbox()
        let group = DispatchGroup()
        let dq = DispatchQueue(label: "outbox.selftest", attributes: .concurrent)
        for _ in 0..<2 {
            group.enter()
            dq.async {
                for i in 0..<5_000 { _ = q11.takeFirst(); q11.submit(button(Int32(i))) }
                group.leave()
            }
        }
        group.wait()
        check("并发后计数自洽（投递 = 发出 + 合并 + 剩余 + 丢弃）",
              q11.submitted == q11.sent + q11.coalesced + q11.count + q11.dropped)

        return (pass, pass + fails.count, fails)
    }
}
