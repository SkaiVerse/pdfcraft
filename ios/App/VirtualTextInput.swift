import UIKit

/// Crash-safe `UITextInput` bridge so iPadOS soft-keyboard cursor gestures (spacebar trackpad
/// drag, text selection) and CJK/dictation composition work cleanly with PDFCraft's egui fields
/// without triggering PencilKit Scribble out-of-bounds tokenizer crashes.
final class VirtualText {
    let length = 1_000_000
    var anchor = 500_000
    var focus = 500_000
    var marked: String?
    var floating = false
    var floatLast = CGPoint.zero
    var carryX: CGFloat = 0
    var carryY: CGFloat = 0

    func advance(by n: Int) {
        let f = min(max(focus + n, 0), length)
        focus = f
        anchor = f
    }

    func reset() {
        anchor = 500_000
        focus = 500_000
        marked = nil
        floating = false
        carryX = 0
        carryY = 0
    }
}

final class VTPosition: UITextPosition {
    let offset: Int
    init(_ offset: Int) {
        self.offset = offset
        super.init()
    }
}

final class VTRange: UITextRange {
    let lo: VTPosition
    let hi: VTPosition
    init(_ a: Int, _ b: Int) {
        lo = VTPosition(min(a, b))
        hi = VTPosition(max(a, b))
        super.init()
    }
    override var start: UITextPosition { lo }
    override var end: UITextPosition { hi }
    override var isEmpty: Bool { lo.offset == hi.offset }
}

final class VTSelectionRect: UITextSelectionRect {
    private let _rect: CGRect
    init(_ rect: CGRect) {
        self._rect = rect
        super.init()
    }
    override var rect: CGRect { _rect }
    override var writingDirection: NSWritingDirection { .natural }
    override var containsStart: Bool { true }
    override var containsEnd: Bool { true }
    override var isVertical: Bool { false }
}

extension MetalView: UITextInput {

    // MARK: Selection & Spacebar Trackpad Cursor

    var selectedTextRange: UITextRange? {
        get { wantsKeyboard ? VTRange(vt.anchor, vt.focus) : nil }
        set {
            guard wantsKeyboard, let r = newValue as? VTRange else { return }
            vtSelect(lo: r.lo.offset, hi: r.hi.offset)
            inputDelegate?.selectionDidChange(self)
        }
    }

    private func vtSelect(lo s: Int, hi e: Int) {
        guard wantsKeyboard else { return }
        if vt.floating && s == e && vt.anchor == vt.focus { return }
        let oldLo = min(vt.anchor, vt.focus)
        let oldHi = max(vt.anchor, vt.focus)
        if s == oldLo && e == oldHi { return }
        var newAnchor = s
        var newFocus = e
        if s == e {
            newAnchor = s
            newFocus = s
        } else if oldLo == oldHi {
            if e != oldHi { newAnchor = s; newFocus = e } else { newAnchor = e; newFocus = s }
        } else if s != oldLo && e == oldHi {
            newFocus = s
            newAnchor = e
        } else if e != oldHi && s == oldLo {
            newFocus = e
            newAnchor = s
        } else if vt.focus >= vt.anchor {
            newFocus = e
            newAnchor = s
        } else {
            newFocus = s
            newAnchor = e
        }
        let dx = newFocus - vt.focus
        let selecting = newAnchor != newFocus
        for _ in 0..<min(abs(dx), 400) {
            tapKey(dx > 0 ? 0x4F : 0x50, mods: selecting ? 1 : 0)
        }
        vt.anchor = newAnchor
        vt.focus = newFocus
    }

    @objc(beginFloatingCursorAtPoint:)
    func beginFloatingCursor(at point: CGPoint) {
        guard wantsKeyboard else { return }
        vt.floating = true
        vt.floatLast = point
        vt.carryX = 0
        vt.carryY = 0
    }

    @objc(updateFloatingCursorAtPoint:)
    func updateFloatingCursor(at point: CGPoint) {
        guard wantsKeyboard, vt.floating else { return }
        vt.carryX += point.x - vt.floatLast.x
        vt.carryY += point.y - vt.floatLast.y
        vt.floatLast = point
        let stepX: CGFloat = 9
        let stepY: CGFloat = 22
        var guardCount = 0
        while vt.carryX >= stepX && guardCount < 60 { tapKey(0x4F, mods: 0); vt.carryX -= stepX; guardCount += 1 }
        while vt.carryX <= -stepX && guardCount < 60 { tapKey(0x50, mods: 0); vt.carryX += stepX; guardCount += 1 }
        while vt.carryY >= stepY && guardCount < 60 { tapKey(0x51, mods: 0); vt.carryY -= stepY; guardCount += 1 }
        while vt.carryY <= -stepY && guardCount < 60 { tapKey(0x52, mods: 0); vt.carryY += stepY; guardCount += 1 }
    }

    @objc(endFloatingCursor)
    func endFloatingCursor() {
        vt.floating = false
    }

    // MARK: Document Bounds & Crash Guards

    var markedTextRange: UITextRange? {
        vt.marked == nil ? nil : VTRange(vt.focus, vt.focus)
    }

    var beginningOfDocument: UITextPosition { VTPosition(0) }
    var endOfDocument: UITextPosition { VTPosition(wantsKeyboard ? vt.length : 0) }
    var tokenizer: UITextInputTokenizer { vtTokenizer }
    var textInputView: UIView { self }

    /// Always return exact-length padding for any valid `VTRange` so UIKit / PencilKit
    /// `UITextInputStringTokenizer` never throws `NSRangeException` on `rangeOfCharacterFromSet:`.
    func text(in range: UITextRange) -> String? {
        guard let r = range as? VTRange else { return "" }
        let count = min(vt.length, max(0, r.hi.offset - r.lo.offset))
        return count > 0 ? String(repeating: " ", count: count) : ""
    }

    func replace(_ range: UITextRange, withText text: String) {
        insertText(text)
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        vt.marked = markedText
    }

    func unmarkText() {
        if let text = vt.marked, !text.isEmpty {
            vt.marked = nil
            insertText(text)
        }
        vt.marked = nil
    }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let a = fromPosition as? VTPosition, let b = toPosition as? VTPosition else { return nil }
        return VTRange(a.offset, b.offset)
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let p = position as? VTPosition else { return nil }
        let limit = wantsKeyboard ? vt.length : 0
        return VTPosition(min(max(p.offset + offset, 0), limit))
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        guard let p = position as? VTPosition else { return nil }
        let delta: Int
        switch direction {
        case .right: delta = offset
        case .left: delta = -offset
        case .up: delta = -offset * 40
        case .down: delta = offset * 40
        @unknown default: delta = offset
        }
        let limit = wantsKeyboard ? vt.length : 0
        return VTPosition(min(max(p.offset + delta, 0), limit))
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let a = position as? VTPosition, let b = other as? VTPosition else { return .orderedSame }
        if a.offset < b.offset { return .orderedAscending }
        if a.offset > b.offset { return .orderedDescending }
        return .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let a = from as? VTPosition, let b = toPosition as? VTPosition else { return 0 }
        return b.offset - a.offset
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        guard let r = range as? VTRange else { return nil }
        switch direction {
        case .right, .down: return r.hi
        case .left, .up: return r.lo
        @unknown default: return r.hi
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let p = position as? VTPosition else { return nil }
        let limit = wantsKeyboard ? vt.length : 0
        switch direction {
        case .right, .down: return VTRange(p.offset, min(p.offset + 1, limit))
        case .left, .up: return VTRange(max(p.offset - 1, 0), p.offset)
        @unknown default: return VTRange(p.offset, p.offset)
        }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .natural
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    func firstRect(for range: UITextRange) -> CGRect {
        CGRect(x: bounds.midX, y: bounds.midY, width: 2, height: 24)
    }

    func caretRect(for position: UITextPosition) -> CGRect {
        CGRect(x: bounds.midX, y: bounds.midY, width: 2, height: 24)
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        [VTSelectionRect(firstRect(for: range))]
    }

    func closestPosition(to point: CGPoint) -> UITextPosition? { VTPosition(wantsKeyboard ? vt.focus : 0) }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? { VTPosition(wantsKeyboard ? vt.focus : 0) }

    func characterRange(at point: CGPoint) -> UITextRange? {
        let off = wantsKeyboard ? vt.focus : 0
        return VTRange(off, off)
    }
}
