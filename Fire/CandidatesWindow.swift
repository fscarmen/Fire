//
//  FireCandidatesWindow.swift
//  Fire
//
//  Created by 虚幻 on 2019/9/16.
//  Copyright © 2019 qwertyyb. All rights reserved.
//

import SwiftUI
import InputMethodKit

typealias CandidatesData = (list: [Candidate], hasPrev: Bool, hasNext: Bool)

class CandidatesWindow: NSPanel, NSWindowDelegate {
    let hostingView = NSHostingView(rootView: CandidatesView(candidates: [], origin: ""))
    var inputController: FireInputController?
    private var notificationObservers: [NSObjectProtocol] = []
    // 保存 globalMonitor 引用以便在 deinit 中移除，防止内存泄漏
    private var globalMonitor: Any?
    /// 刷新候选时忽略紧随的悬停事件，防止 SwiftUI 异步触发覆盖复位值
    private var refreshing = false
    /// 合并「刷新保护期」的复位任务：原来每次按键都会排一个 0.2s 的 asyncAfter，
    /// 快速输入时同时间存在几十个任务，这里只保留最后一个。
    private var refreshResetTask: DispatchWorkItem?
    /// 是否已经跑过预热布局
    private var warmedUp = false

    /// 预热 SwiftUI 渲染图。
    ///
    /// 候选窗对象在 activateServer（切到输入框）时就已经创建，但真正的首次布局——
    /// 字体获取、候选文本测量、Auto Layout 求值、图层建立——会推迟到第一次
    /// 候选窗真正弹出时才发生，于是"刚点进输入框、打第一个字"时候选框出现明显迟疑。
    /// 这里用一条临时候选在窗口不可见的状态下先跑一遍完整布局，把这份一次性开销
    /// 前移到焦点切换时（用户感知不到），之后弹出即可直接出图。
    func warmUp() {
        guard !warmedUp else { return }
        // 窗口已经可见说明预热来晚了（用户已经开始打字），此时绝不能改动视图内容，
        // 否则会覆盖正在显示的候选词。
        guard !isVisible else {
            warmedUp = true
            return
        }
        warmedUp = true

        // 注意：hostingView.rootView 是只读属性，取出的结构体副本改了不会回写，
        // 必须每次通过 hostingView.rootView.xxx 赋值才能让 SwiftUI 收到更新。
        // 保存当前状态，预热结束后原样恢复，避免预热内容残留或被误判为"内容未变"
        let savedCandidates = hostingView.rootView.candidates
        let savedOrigin = hostingView.rootView.origin
        let savedHasNext = hostingView.rootView.hasNext
        let savedHasPrev = hostingView.rootView.hasPrev
        let savedSelected = hostingView.rootView.selectedIndex

        // 用两个候选（含序号与候选提示）覆盖更完整的排版分支，预热更彻底
        hostingView.rootView.candidates = [
            Candidate(code: "a", text: "工", type: .wb),
            Candidate(code: "ab", text: "戈", type: .wb),
        ]
        hostingView.rootView.origin = "a"
        hostingView.rootView.hasNext = true
        hostingView.rootView.hasPrev = false
        hostingView.rootView.selectedIndex = 0
        flushLayout()

        hostingView.rootView.candidates = savedCandidates
        hostingView.rootView.origin = savedOrigin
        hostingView.rootView.hasNext = savedHasNext
        hostingView.rootView.hasPrev = savedHasPrev
        hostingView.rootView.selectedIndex = savedSelected
        flushLayout()
    }

    /// 让 SwiftUI 立即完成布局。
    ///
    /// 根视图内容变化会改变候选窗的期望尺寸，原来要等下一个 runloop 由
    /// windowDidResize 通知回来才纠正，表现为"先按上一次的尺寸出现在旧位置、
    /// 再跳一次到正确位置"的双帧。这里在定位前先把布局跑完，让这一帧就用对尺寸。
    private func flushLayout() {
        hostingView.layoutSubtreeIfNeeded()
        contentView?.layoutSubtreeIfNeeded()
    }

    private func armRefreshGuard() {
        refreshing = true
        refreshResetTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            self?.refreshing = false
            self?.refreshResetTask = nil
        }
        refreshResetTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: task)
    }

    /// 防止鼠标点击候选窗时切换焦点到正在输入的APP（NSPanel + nonactivatingPanel）
    override var canBecomeKey: Bool { false }
    /// 防止候选窗成为主窗口，避免输入法 App 被激活
    override var canBecomeMain: Bool { false }

    func windowDidMove(_ notification: Notification) {
        /* windowDidMove会先于windowDidResize调用，所以需要
         * 在DispatchQueue.main.async中调用，以便能拿到最新的窗口大小
         **/
        DispatchQueue.main.async {
            self.limitFrameInScreen()
        }
    }

    func windowDidResize(_ notification: Notification) {
        /* 窗口大小变化时，确保不会超出当前屏幕范围，
         * 但是输入第一个字符时，也即窗口初次显示时，不会触发此事件, 所以需要配合windowDidMove方法一起使用
         */
        limitFrameInScreen()
    }

    func setSelectedIndex(_ index: Int) {
        hostingView.rootView.selectedIndex = index
    }
    
    func setState(original: String?, candidatesData: CandidatesData?, selectedIndex: Int?) {
        armRefreshGuard()
        if let candidatesData = candidatesData {
            hostingView.rootView.candidates = candidatesData.list
            hostingView.rootView.hasNext = candidatesData.hasNext
            hostingView.rootView.hasPrev = candidatesData.hasPrev
        }
        if let original = original {
            hostingView.rootView.origin = original
        }
        if let selectedIndex = selectedIndex {
            hostingView.rootView.selectedIndex = selectedIndex
        }
        hostingView.rootView.onCandidateHover = { [weak self] index in
            guard let self = self, !self.refreshing else { return }
            self.hostingView.rootView.selectedIndex = index
            self.inputController?.selectedIndex = index
        }
    }

    func setCandidates(
        _ candidatesData: CandidatesData,
        originalString: String,
        topLeft: NSPoint,
        selectedIndex: Int = 0
    ) {
        // 从 Fire.shared 获取当前激活的 inputController，确保鼠标点击选词时能找到
        if inputController == nil {
            inputController = Fire.shared.activeInputController
        }
        FireLog.input.debug("origin top left: \(String(describing: topLeft), privacy: .public)")
        FireLog.input.debug("candidates: \(String(describing: candidatesData))")
        // 只改选中项时不重设原点，避免贴边窗口先回到光标处再被拉回
        if isVisible && sameContent(candidatesData, originalString: originalString) {
            hostingView.rootView.selectedIndex = selectedIndex
            orderFrontRegardless()
            return
        }
        armRefreshGuard()
        hostingView.rootView.candidates = candidatesData.list
        hostingView.rootView.origin = originalString
        hostingView.rootView.hasNext = candidatesData.hasNext
        hostingView.rootView.hasPrev = candidatesData.hasPrev
        hostingView.rootView.selectedIndex = selectedIndex
        hostingView.rootView.onCandidateHover = { [weak self] index in
            guard let self = self, !self.refreshing else { return }
            self.hostingView.rootView.selectedIndex = index
            self.inputController?.selectedIndex = index
        }
        // 先把布局跑完再定位：否则 frame.size 还是上一轮的内容尺寸，
        // clampedTopLeft / setFrameTopLeftPoint 会先按旧尺寸摆一次、再被
        // windowDidResize 拉回，表现为候选窗"跳出后再位移"的抖动。
        flushLayout()
        placeAtClampedTopLeft(topLeft)
        self.orderFrontRegardless()
//        NSApp.setActivationPolicy(.prohibited)
    }

    /// 内容 + 选中项都未变时只把窗口置前。
    /// 返回 true 表示调用方不必再查光标坐标（那是一次 IPC）。
    @discardableResult
    func isUnchanged(_ candidatesData: CandidatesData, originalString: String, selectedIndex: Int) -> Bool {
        guard isVisible else { return false }
        let root = hostingView.rootView
        guard root.origin == originalString,
              root.candidates == candidatesData.list,
              root.hasNext == candidatesData.hasNext,
              root.hasPrev == candidatesData.hasPrev,
              root.selectedIndex == selectedIndex else { return false }
        orderFrontRegardless()
        return true
    }

    /// 候选列表、输入码和翻页状态都未变，仅选中下标可能变化
    private func sameContent(_ candidatesData: CandidatesData, originalString: String) -> Bool {
        let root = hostingView.rootView
        return root.origin == originalString
            && root.candidates == candidatesData.list
            && root.hasNext == candidatesData.hasNext
            && root.hasPrev == candidatesData.hasPrev
    }

    /// 直接放到贴边后的位置。已经在该位置时不再 setFrame，避免先移出屏幕再被异步拉回。
    private func placeAtClampedTopLeft(_ topLeft: NSPoint) {
        let target = clampedTopLeft(topLeft, size: frame.size)
        let current = NSPoint(x: frame.minX, y: frame.maxY)
        if abs(current.x - target.x) < 0.5 && abs(current.y - target.y) < 0.5 {
            return
        }
        setFrameTopLeftPoint(target)
    }

    func bindEvents() {
        let events: [NotificationObserver] = [
            (CandidatesView.candidateSelected, { [weak self] notification in
                if let candidate = notification.userInfo?["candidate"] as? Candidate {
                    self?.inputController?.insertCandidate(candidate, confirmed: true)
                }
            }),
            (CandidatesView.prevPageBtnTapped, { [weak self] _ in self?.inputController?.prevPage() }),
            (CandidatesView.nextPageBtnTapped, { [weak self] _ in self?.inputController?.nextPage() }),
        ]
        // 保存 observer token 以便 deinit 时移除，防止通知回调悬挂导致崩溃
        events.forEach { (observer) in
            let token = NotificationCenter.default.addObserver(
                forName: observer.name, object: nil, queue: nil, using: observer.callback)
            notificationObservers.append(token)
        }
    }

    deinit {
        // 移除所有通知监听器和全局事件监视器，防止对象释放后仍有回调被执行
        notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)

        level = NSWindow.Level(rawValue: NSWindow.Level.RawValue(CGShieldingWindowLevel()))
        styleMask = .init(arrayLiteral: .fullSizeContentView, .borderless, .nonactivatingPanel)
        isReleasedWhenClosed = false
        backgroundColor = NSColor.clear
        isOpaque = false
        hidesOnDeactivate = false
        worksWhenModal = true
        // isOpaque = false 使窗口支持透明度，配合 Liquid Glass 毛玻璃效果
        delegate = self
        setSizePolicy()
        bindEvents()
    }

    private func limitFrameInScreen() {
        let current = NSPoint(x: frame.minX, y: frame.maxY)
        let origin = clampedTopLeft(current, size: frame.size)
        if abs(origin.x - current.x) < 0.5 && abs(origin.y - current.y) < 0.5 {
            return
        }
        setFrameTopLeftPoint(origin)
    }

    private func setSizePolicy() {
        // 窗口大小可根据内容变化
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.wantsLayer = true
        guard self.contentView != nil else {
            return
        }
        self.contentView?.addSubview(hostingView)
        self.contentView?.leftAnchor.constraint(equalTo: hostingView.leftAnchor).isActive = true
        self.contentView?.rightAnchor.constraint(equalTo: hostingView.rightAnchor).isActive = true
        self.contentView?.topAnchor.constraint(equalTo: hostingView.topAnchor).isActive = true
        self.contentView?.bottomAnchor.constraint(equalTo: hostingView.bottomAnchor).isActive = true
    }

    private func transformTopLeft(originalTopLeft: NSPoint) -> NSPoint {
        clampedTopLeft(originalTopLeft, size: frame.size)
    }

    private func clampedTopLeft(_ originalTopLeft: NSPoint, size: NSSize) -> NSPoint {
        FireLog.input.debug("transformTopLeft: \(String(describing: self.frame), privacy: .public)")

        let screenPadding: CGFloat = 6

        var left = originalTopLeft.x
        var top = originalTopLeft.y
        if let curScreen = Utils.shared.getScreenFromPoint(originalTopLeft) {
            let screen = curScreen.frame

            if originalTopLeft.x + size.width > screen.maxX - screenPadding {
                left = screen.maxX - size.width - screenPadding
            }
            if originalTopLeft.y - size.height < screen.minY + screenPadding {
                top = screen.minY + size.height + screenPadding
            }
        }
        return NSPoint(x: left, y: top)
    }

    static let shared = CandidatesWindow()
}
