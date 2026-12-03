import AppKit
import SwiftUI

/// 表格单元格 ↔ 源文本的映射。
///
/// 预览里的表格是 `Grid` 渲染出来的，点击要能落到「源文本里的那一段」，才能只改这个格子。
/// 这里按 GFM 表格语法把每一行重新切成单元格，记下每格内容在**表格块源码**里的区间。
///
/// 只做定位，不参与渲染——渲染仍然走 `BlockNode.table`。
/// 所以它算错最多是「点不中格子」，不会改坏文档（和 `PreviewInlineMap` 同一条原则）。
struct PreviewTableCellMap {

    struct Cell: Equatable {
        /// -1 = 表头，0... = 数据行
        let row: Int
        let column: Int
        /// 相对表格块源码的区间：已去掉前后空白、不含两侧的 `|`
        let range: NSRange
    }

    let cells: [Cell]
    /// 规范列数（按表头算）。渲染的 `columnCount` 也以它为准。
    let columnCount: Int

    func cell(row: Int, column: Int) -> Cell? {
        cells.first { $0.row == row && $0.column == column }
    }

    /// 按「先表头、再逐行」的顺序取下一个 / 上一个格子（Tab 用）。
    /// 按行列找而不是按区间找：写回之后区间会变，行列不会。
    func neighbor(row: Int, column: Int, forward: Bool) -> Cell? {
        guard let index = cells.firstIndex(where: { $0.row == row && $0.column == column })
        else { return nil }
        let target = forward ? index + 1 : index - 1
        return cells.indices.contains(target) ? cells[target] : nil
    }

    // MARK: - 构建

    static func build(_ source: String) -> PreviewTableCellMap {
        let ns = source as NSString
        let lines = lineRanges(of: ns)

        var headerCells: [NSRange]?
        var rows: [[NSRange]] = []
        var columnCount = 0
        var sawDelimiter = false

        for line in lines {
            let cells = splitCells(ns, line: line)
            guard !cells.isEmpty else { continue }

            if !sawDelimiter, cells.allSatisfy({ isDelimiter($0, in: ns) }) {
                sawDelimiter = true
                columnCount = headerCells?.count ?? 0
                continue
            }

            if headerCells == nil {
                headerCells = cells
                // 没有分隔行（不是合法表格）时，第一行也当表头
                if !sawDelimiter { continue }
            } else {
                rows.append(cells)
            }
        }

        // 合法的 GFM 表格一定有分隔行；走到这里还没有，说明表头之后没再见过东西
        if columnCount == 0 { columnCount = headerCells?.count ?? 0 }

        var result: [Cell] = []
        if let headerCells {
            for column in 0..<columnCount where column < headerCells.count {
                result.append(Cell(row: -1,
                                   column: column,
                                   range: trimmed(ns, headerCells[column])))
            }
        }
        for (rowIndex, row) in rows.enumerated() {
            for column in 0..<columnCount where column < row.count {
                result.append(Cell(row: rowIndex,
                                   column: column,
                                   range: trimmed(ns, row[column])))
            }
        }
        return PreviewTableCellMap(cells: result, columnCount: columnCount)
    }

    private static func lineRanges(of ns: NSString) -> [NSRange] {
        var ranges: [NSRange] = []
        var index = 0
        repeat {
            var start = 0
            var end = 0
            var contentsEnd = 0
            ns.getLineStart(&start, end: &end, contentsEnd: &contentsEnd,
                            for: NSRange(location: index, length: 0))
            ranges.append(NSRange(location: start, length: max(0, contentsEnd - start)))
            guard end > index else { break }
            index = end
        } while index < ns.length
        return ranges
    }

    /// 按未转义、不在行内代码里的 `|` 切分；行首行尾的分隔符不产生空单元格。
    static func splitCells(_ ns: NSString, line: NSRange) -> [NSRange] {
        let end = NSMaxRange(line)
        guard end > line.location else { return [] }

        var cells: [NSRange] = []
        var start = line.location
        var index = line.location
        var inCode = false

        while index < end {
            let char = ns.character(at: index)
            if char == 0x5C {                       // `\`：转义，连同下一个字符一起跳过
                index += min(2, end - index)
                continue
            }
            if char == 0x60 {                       // 反引号：行内代码里的 `|` 不算分隔
                inCode.toggle()
                index += 1
                continue
            }
            if char == 0x7C, !inCode {              // `|`
                cells.append(NSRange(location: start, length: index - start))
                start = index + 1
            }
            index += 1
        }
        cells.append(NSRange(location: start, length: end - start))

        // `| a | b |` 切出来是 ["", " a ", " b ", ""]：首尾这两段是分隔符本身，不是空单元格
        if let first = cells.first, first.length == 0 { cells.removeFirst() }
        if let last = cells.last, last.length == 0,
           end > line.location, ns.character(at: end - 1) == 0x7C {
            cells.removeLast()
        }
        return cells
    }

    /// 去掉前后空白后剩下一串 `-`（可带对齐冒号）就是分隔行
    private static func isDelimiter(_ range: NSRange, in ns: NSString) -> Bool {
        var body = ns.substring(with: range).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return false }
        if body.hasPrefix(":") { body.removeFirst() }
        if body.hasSuffix(":") { body.removeLast() }
        guard !body.isEmpty else { return false }
        return body.allSatisfy { $0 == "-" }
    }

    /// 只削前后的空格与制表符：留下两侧对齐用的空白，写回时原样保留
    private static func trimmed(_ ns: NSString, _ range: NSRange) -> NSRange {
        var start = range.location
        var end = NSMaxRange(range)
        while start < end, isBlank(ns.character(at: start)) { start += 1 }
        while end > start, isBlank(ns.character(at: end - 1)) { end -= 1 }
        return NSRange(location: start, length: end - start)
    }

    private static func isBlank(_ char: unichar) -> Bool {
        char == 0x20 || char == 0x09
    }
}

// MARK: - 单元格编辑器

/// 单元格里的文本视图：单行、无边框、Enter 提交、Esc 取消、Tab 换格。
final class PreviewCellTextView: NSTextView {

    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    /// true = 下一个格子，false = 上一个（Shift-Tab）
    var onMoveSibling: ((Bool) -> Void)?
    var pendingCaret = 0

    private var didAutoFocus = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !didAutoFocus else { return }
        didAutoFocus = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
            let length = (self.string as NSString).length
            self.setSelectedRange(NSRange(location: min(max(0, self.pendingCaret), length),
                                          length: 0))
        }
    }

    override func keyDown(with event: NSEvent) {
        if handleKey(event.keyCode, shift: event.modifierFlags.contains(.shift)) { return }
        super.keyDown(with: event)
    }

    /// 返回 true = 这个键被单元格编辑接管了。
    ///
    /// 单独抽成方法是为了自检能直接验映射：造 `NSEvent` 喂 `keyDown` 在本机不稳
    /// （上一轮用 `NSEvent.mouseEvent(.mouseEntered)` 造事件直接把进程挂死过），
    /// 而键位映射本身是纯逻辑，没必要冒那个险。
    @discardableResult
    func handleKey(_ keyCode: UInt16, shift: Bool) -> Bool {
        switch keyCode {
        case 53:                        // esc
            onCancel?()
            return true
        case 36, 76:                    // return / enter
            onSubmit?()
            return true
        case 48:                        // tab / shift-tab
            onMoveSibling?(!shift)
            return true
        default:
            return false
        }
    }

    /// 文字在格子里垂直居中：格子高度由渲染态的 `Text` 决定，
    /// 编辑器跟着它走，视觉上才不会「点一下文字往上跳」。
    override func layout() {
        super.layout()
        let height = layoutManager?.defaultLineHeight(for: typingFont) ?? typingFont.pointSize
        let inset = max(0, (bounds.height - height) / 2)
        if abs(textContainerInset.height - inset) > 0.5 {
            textContainerInset = NSSize(width: horizontalInset, height: inset)
        }
    }

    /// 与单元格 `.padding(.horizontal, 10)` 对齐
    var horizontalInset: CGFloat = 10
    var typingFont: NSFont = .systemFont(ofSize: 13)
}

/// 表格单元格的就地编辑器（`NSViewRepresentable`）。
///
/// 和正文的就地编辑同一套规则：框里放的是**这个格子的原文**，
/// 标记（`**` / `` ` `` / `[..](..)`）画成透明、内容按渲染样式画。
/// 写回只替换这一个格子的区间，两侧的 `|` 和空格都不动。
struct PreviewCellEditor: NSViewRepresentable {

    let text: String
    let appearance: PreviewLiveStyler.Appearance
    let caretIndex: Int
    let onTextChange: (String) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void
    let onMoveSibling: (Bool) -> Void
    let onEndEditing: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> PreviewCellTextView {
        let textView = PreviewCellTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.isRichText = true
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        // 不跟着视图宽度换行：单元格只有一行，换行就等于把后半截藏起来
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.typingFont = PreviewLiveStyler.baseFont(appearance)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.usesFindBar = false
        textView.importsGraphics = false
        textView.smartInsertDeleteEnabled = false

        textView.onSubmit = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onSubmit()
        }
        textView.onCancel = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onCancel()
        }
        textView.onMoveSibling = { [weak coordinator = context.coordinator] forward in
            coordinator?.parent.onMoveSibling(forward)
        }
        textView.pendingCaret = caretIndex

        context.coordinator.mount(textView)
        return textView
    }

    func updateNSView(_ textView: PreviewCellTextView, context: Context) {
        context.coordinator.parent = self
        textView.typingFont = PreviewLiveStyler.baseFont(appearance)
        context.coordinator.sync(textView)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {

        var parent: PreviewCellEditor
        private weak var textView: PreviewCellTextView?
        private var appliedAppearance: PreviewLiveStyler.Appearance?
        private var mounted = false
        private var cachedText = ""
        private var cachedMapValue: PreviewInlineMap?
        private var styling = false
        private var skipping = false
        private var previousCaret = -1

        init(_ parent: PreviewCellEditor) {
            self.parent = parent
        }

        func mount(_ view: PreviewCellTextView) {
            textView = view
            view.string = parent.text
            let caret = skipHidden(clamp(parent.caretIndex), forward: true)
            view.setSelectedRange(NSRange(location: caret, length: 0))
            previousCaret = caret
            restyle()
            mounted = true
        }

        func sync(_ view: PreviewCellTextView) {
            if view.string != parent.text {
                let selection = view.selectedRange()
                view.string = parent.text
                let length = (view.string as NSString).length
                view.setSelectedRange(NSRange(location: min(selection.location, length), length: 0))
                restyle()
            } else if appliedAppearance != parent.appearance {
                restyle()
            }
        }

        private func clamp(_ index: Int) -> Int {
            min(max(0, index), (parent.text as NSString).length)
        }

        private func restyle() {
            guard let textView, let storage = textView.textStorage else { return }
            if textView.hasMarkedText() { return }   // 输入法组合中，别动属性

            let attributed = PreviewLiveStyler.attributed(cachedMap(for: textView.string),
                                                          appearance: parent.appearance)
            styling = true
            let selection = textView.selectedRange()
            let undo = textView.undoManager
            let undoWasEnabled = undo?.isUndoRegistrationEnabled ?? false
            undo?.disableUndoRegistration()
            storage.beginEditing()
            storage.setAttributes([:], range: NSRange(location: 0, length: storage.length))
            if attributed.length > 0 {
                attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length),
                                               options: []) { attributes, range, _ in
                    storage.addAttributes(attributes, range: range)
                }
            }
            storage.endEditing()
            if undoWasEnabled { undo?.enableUndoRegistration() }
            if selection.location <= storage.length {
                textView.setSelectedRange(selection)
            }
            textView.typingAttributes = [
                .font: PreviewLiveStyler.baseFont(parent.appearance),
                .foregroundColor: PreviewLiveStyler.baseColor(parent.appearance)
            ]
            styling = false
            appliedAppearance = parent.appearance
        }

        private func cachedMap(for text: String) -> PreviewInlineMap {
            if text == cachedText, let cachedMapValue { return cachedMapValue }
            let map = PreviewInlineMap.build(text)
            cachedText = text
            cachedMapValue = map
            return map
        }

        func textDidChange(_ notification: Notification) {
            guard !styling, let textView, textView.hasMarkedText() == false else { return }
            parent.onTextChange(textView.string)
            restyle()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView, mounted, !styling else { return }
            let selection = textView.selectedRange()
            guard selection.length == 0 else {
                previousCaret = selection.location
                return
            }
            if skipping {
                previousCaret = selection.location
                return
            }
            let caret = selection.location
            let target = skipHidden(caret, forward: caret > previousCaret)
            if target != caret {
                skipping = true
                textView.setSelectedRange(NSRange(location: target, length: 0))
                skipping = false
            }
            previousCaret = target
        }

        private func skipHidden(_ caret: Int, forward: Bool) -> Int {
            let map = cachedMap(for: parent.text)
            for range in PreviewLiveStyler.hiddenRanges(map)
            where caret > range.location && caret < NSMaxRange(range) {
                return forward ? NSMaxRange(range) : range.location
            }
            return caret
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.onEndEditing()
        }
    }
}
