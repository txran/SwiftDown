import AppKit
import SwiftUI

/// 预览块的「点击进入编辑」层。
///
/// **为什么不用 SwiftUI 的 `SpatialTapGesture`**：
/// 一是 `.textSelection(.enabled)` 会在正文上方盖一个选择层（`SelectionOverlay`），
/// 鼠标事件被它先吃掉，块上的手势收不到；二是这个手势在自检环境里没法用合成事件验证
/// （`window.sendEvent` 驱动不了 SwiftUI 的手势识别，同一份代码在小程序里能响应、
/// 在应用里不响应，验不出结论）。
///
/// 换成一层透明的 `NSView`：`mouseDown` 是 AppKit 本身的行为，事件肯定到得了；
/// 自检里直接对这个视图调 `mouseDown(with:)` 就能走完整的真实入口，不需要模拟器。
/// 代价是这层会盖住正文，所以文字选中改到「点进编辑态」里做（那里是真文本视图）。
///
/// **悬停也整条留在 AppKit**：光标用 `cursor rect` 声明、底色用子图层画，
/// 都不回 SwiftUI 改状态。早先的做法是「悬停 → 写 `@Published` → 整行重绘」，
/// 结果是重绘把跟踪区拆了重建、系统再补一次 `mouseEntered`，自己把自己转成死循环：
/// 鼠标停在表格上时，光标在箭头和 I 形之间高频闪跳（表格的 `Grid` 每轮都要重新量尺寸，
/// 这个环最难自己停下来），重绘还会让 SwiftUI 的悬停命中测试踩到半途失效的响应者。
final class PreviewClickLayerView: NSView {

    /// 点击回调：位置（左上原点）与这一层自己的尺寸。
    /// 表格单元格要按尺寸把落点换算成字符下标，所以尺寸一起给，省掉外面再套一层 GeometryReader。
    var onTap: ((CGPoint, CGSize) -> Void)?

    /// 是否画悬停底色。表格单元格关掉：格子本来就有边框，
    /// 每格再亮一块会显得很脏（光标形状已经说明「这里能点」）。
    var showsTint = true {
        didSet { applyTint() }
    }

    var isInteractive = true {
        didSet {
            guard isInteractive != oldValue else { return }
            window?.invalidateCursorRects(for: self)
            applyTint()
        }
    }

    /// 悬停光标。**用 `cursor rect` 声明，不用 `NSCursor.set()`**：
    /// `set()` 只活到下一次鼠标移动，AppKit 会按光标矩形把它复位；
    /// 两边来回抢就会变成「I 形 ↔ 箭头」的闪跳。
    var cursor: NSCursor = .arrow {
        didSet {
            guard cursor !== oldValue else { return }
            window?.invalidateCursorRects(for: self)
        }
    }

    private var trackingArea: NSTrackingArea?
    private(set) var isHovering = false
    /// 自检用：最近一次真正声明给系统的光标
    private(set) var declaredCursor: NSCursor?
    /// 自检用：悬停底色是否正在显示
    var isTintVisible: Bool { tintLayer.backgroundColor != nil }

    private let tintLayer = CALayer()

    /// 与 SwiftUI 同为「左上原点」，省掉一层 y 翻转换算
    override var isFlipped: Bool { true }

    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        tintLayer.cornerRadius = 6
        tintLayer.masksToBounds = true
        layer?.addSublayer(tintLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        // 和原先 SwiftUI 里的 `.padding(.horizontal, -8).padding(.vertical, -2)` 对齐：
        // 底色比行本身向外扩一圈，看起来是「托住这一块」而不是「框住文字」。
        withoutAnimation { tintLayer.frame = bounds.insetBy(dx: -8, dy: -2) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        declaredCursor = nil
        guard isInteractive else { return }
        addCursorRect(bounds, cursor: cursor)
        declaredCursor = cursor
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // 不可交互时（比如只读文档）把事件让出去，别防碍选中复制
        guard isInteractive else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        onTap?(point, bounds.size)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
        // 重建跟踪区时系统不会补发 `mouseEntered`，状态会卡在「以为鼠标在里面」。
        // 下一轮直接问窗口鼠标在哪，比依赖事件序列可靠。
        DispatchQueue.main.async { [weak self] in self?.refreshHoverFromMouse() }
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(true)
    }

    override func mouseExited(with event: NSEvent) {
        updateHover(false)
    }

    /// 悬停状态机：只在**真的变化**时动作。
    ///
    /// 幂等是这条的要点：只要重复回调还能挤出额外绘制，就还有机会把「重绘 → 跟踪区重建
    /// → 再回调」接成环。
    func updateHover(_ inside: Bool) {
        guard isHovering != inside else { return }
        isHovering = inside
        applyTint()
    }

    private func refreshHoverFromMouse() {
        guard let window else { return }
        guard isInteractive else {
            updateHover(false)
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        updateHover(bounds.contains(point))
    }

    private func applyTint() {
        guard isHovering, isInteractive, showsTint else {
            withoutAnimation { tintLayer.backgroundColor = nil }
            return
        }
        var color = NSColor.clear
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = NSColor.controlAccentColor.withAlphaComponent(0.06)
        }
        withoutAnimation { tintLayer.backgroundColor = color.cgColor }
    }

    private func withoutAnimation(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    /// 竖向滚轮要交还给外层页面：这层盖在正文上，
    /// 不转发的话「鼠标停在文字上就滚不动」（这个坑在代码块上踩过一次）。
    override func scrollWheel(with event: NSEvent) {
        var current = superview
        while let view = current {
            if let scrollView = view as? NSScrollView {
                scrollView.scrollWheel(with: event)
                return
            }
            current = view.superview
        }
        nextResponder?.scrollWheel(with: event)
    }
}

struct PreviewClickLayer: NSViewRepresentable {

    let isInteractive: Bool
    var cursor: NSCursor = .arrow
    var showsTint = true
    let onTap: (CGPoint, CGSize) -> Void

    func makeNSView(context: Context) -> PreviewClickLayerView {
        let view = PreviewClickLayerView()
        view.onTap = onTap
        view.cursor = cursor
        view.showsTint = showsTint
        view.isInteractive = isInteractive
        return view
    }

    func updateNSView(_ view: PreviewClickLayerView, context: Context) {
        view.onTap = onTap
        view.cursor = cursor
        view.showsTint = showsTint
        view.isInteractive = isInteractive
    }
}
