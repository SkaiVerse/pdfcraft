import UIKit
import QuartzCore

final class MetalView: UIView, UIKeyInput, UIGestureRecognizerDelegate, UIPencilInteractionDelegate, UIScribbleInteractionDelegate {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    var onOpenDialog: ((_ multiple: Bool, _ allowImages: Bool) -> Void)?
    var onSaveDialog: ((_ name: String, _ data: Data, _ saveAs: Bool) -> Void)?
    var onOpenURL: ((String) -> Void)?
    var onCopyText: ((String) -> Void)?
    var onPrintPDF: ((Data) -> Void)?
    var suspendFocus = false

    private(set) var handle: UnsafeMutableRawPointer?
    private var startFailed = false
    private var link: CADisplayLink?
    private var lastAppliedUiScale: Float = 0
    private var pointerInteraction: UIPointerInteraction?
    private var indirectPointerActive = false
    private var indirectPointerPressed = false
    private var currentCursorIcon: UInt32 = 0
    private var cursorViewPos: CGPoint?
    private let cursorLayer = CALayer()
    private let cursorOutlineLayer = CAShapeLayer()
    private let cursorFillLayer = CAShapeLayer()
    private var renderedCursorIcon: UInt32 = UInt32.max
    var wantsKeyboard = false
    private var softKeyboard = false
    private var keyboardDismissed = false
    private let emptyInput = UIView(frame: .zero)

    let vt = VirtualText()
    weak var inputDelegate: UITextInputDelegate?
    var markedTextStyle: [NSAttributedString.Key: Any]?
    lazy var vtTokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)

    private var pointerButton: Int32 = 0
    private var currentMods: UInt32 = 0
    private var heldKey: (hid: UInt32, mods: UInt32, text: String?, start: CFTimeInterval, last: CFTimeInterval)?

    // Apple Pencil state (hover + 250 ms stray-touch suppression + Squeeze palette)
    private var pencilTouch: UITouch?
    private var pencilHovering = false
    private var pencilLastSeen: CFTimeInterval = 0
    private var lastHover = CGPoint.zero
    private var lastConfirmedForce: Float?
    private let palmGrace: CFTimeInterval = 0.25
    private var squeezePalette: SqueezePaletteView?

    private var pencilNear: Bool {
        pruneTouches()
        let since = CACurrentMediaTime() - pencilLastSeen
        return pencilTouch != nil || (pencilHovering && since < 1.0) || since < palmGrace
    }

    // Direct-touch arbitration & 2-finger navigation state
    private var directTouches = Set<UITouch>()
    private var fingerTouch: UITouch?
    private var pendingFingerTouch: UITouch?
    private var pendingFingerPos = CGPoint.zero
    private var pendingFingerMods: UInt32 = 0
    private var fingerDispatchTimer: Timer?
    private var maxTouchCount = 0
    private var touchStartTime: CFTimeInterval = 0
    private var touchStartLocations: [ObjectIdentifier: CGPoint] = [:]
    private var multiTouchExceededSlop = false

    private var twoFingerPair: (ObjectIdentifier, ObjectIdentifier)?
    private var twoFingerStartMid = CGPoint.zero
    private var twoFingerStartSpan: CGFloat = 0
    private var twoFingerPrevMid = CGPoint.zero
    private var twoFingerPrevSpan: CGFloat = 0
    private var twoFingerPrevAngle: CGFloat = 0
    private var twoFingerTotalTwistRad: CGFloat = 0
    private var twoFingerRotateAnchorRad: CGFloat = 0
    private var twoFingerNavEngaged = false
    private let snapHaptic = UIImpactFeedbackGenerator(style: .light)

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .default

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1.0)
        metalLayer.framebufferOnly = true
        metalLayer.presentsWithTransaction = false
        metalLayer.maximumDrawableCount = 3
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        setupRecognizers()
        setupCursorLayers()
        let pencil = UIPencilInteraction()
        pencil.delegate = self
        addInteraction(pencil)
        let scribble = UIScribbleInteraction(delegate: self)
        addInteraction(scribble)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: MetalView, _) in
            view.pushTheme()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        link?.invalidate()
        if let h = handle {
            pdfcraft_ios_destroy(h)
        }
    }

    override var canBecomeFirstResponder: Bool { true }

    override var inputView: UIView? {
        softKeyboard ? nil : emptyInput
    }

    override func resignFirstResponder() -> Bool {
        heldKey = nil
        if softKeyboard {
            keyboardDismissed = true
            softKeyboard = false
        }
        return super.resignFirstResponder()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            ensureHandle()
            if link == nil {
                let displayLink = CADisplayLink(target: self, selector: #selector(tick))
                displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
                displayLink.add(to: .main, forMode: .common)
                link = displayLink
            }
            if !suspendFocus {
                becomeFirstResponder()
            }
        } else {
            link?.invalidate()
            link = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ensureHandle()
        if let h = handle {
            let scale = window?.screen.scale ?? traitCollection.displayScale
            let s = max(Float(scale), 1.0)
            metalLayer.contentsScale = CGFloat(s)
            let w = UInt32(max(bounds.width * CGFloat(s), 1))
            let ht = UInt32(max(bounds.height * CGFloat(s), 1))
            pdfcraft_ios_resize(h, w, ht, s)
            applyAdaptiveScale()
        }
    }

    private func ensureHandle() {
        guard handle == nil, !startFailed, bounds.width > 1, bounds.height > 1 else { return }
        let scale = Float(max(window?.screen.scale ?? traitCollection.displayScale, 1.0))
        metalLayer.contentsScale = CGFloat(scale)
        let w = UInt32(max(bounds.width * CGFloat(scale), 1))
        let ht = UInt32(max(bounds.height * CGFloat(scale), 1))

        var cb = PdfCraftCallbacks()
        cb.user = Unmanaged.passUnretained(self).toOpaque()
        cb.open_files = { user, multiple, allowImages in
            guard let user else { return }
            let view = Unmanaged<MetalView>.fromOpaque(user).takeUnretainedValue()
            DispatchQueue.main.async {
                view.onOpenDialog?(multiple != 0, allowImages != 0)
            }
        }
        cb.save_file = { user, cName, ptr, len, saveAs in
            guard let user, let cName else { return }
            let view = Unmanaged<MetalView>.fromOpaque(user).takeUnretainedValue()
            let name = String(cString: cName)
            let data = (ptr != nil && len > 0) ? Data(bytes: ptr!, count: len) : Data()
            DispatchQueue.main.async {
                view.onSaveDialog?(name, data, saveAs != 0)
            }
        }
        cb.write_file = { _, cPath, ptr, len in
            guard let cPath else { return 0 }
            let path = String(cString: cPath)
            let data = (ptr != nil && len > 0) ? Data(bytes: ptr!, count: len) : Data()
            return FileAccess.shared.write(path: path, data: data) ? 1 : 0
        }
        cb.open_url = { user, cUrl in
            guard let user, let cUrl else { return }
            let view = Unmanaged<MetalView>.fromOpaque(user).takeUnretainedValue()
            let url = String(cString: cUrl)
            DispatchQueue.main.async {
                view.onOpenURL?(url)
            }
        }
        cb.copy_text = { user, cText in
            guard let user, let cText else { return }
            let view = Unmanaged<MetalView>.fromOpaque(user).takeUnretainedValue()
            let text = String(cString: cText)
            DispatchQueue.main.async {
                view.onCopyText?(text)
            }
        }
        cb.print_pdf = { user, ptr, len in
            guard let user, let ptr, len > 0 else { return }
            let view = Unmanaged<MetalView>.fromOpaque(user).takeUnretainedValue()
            let data = Data(bytes: ptr, count: len)
            DispatchQueue.main.async {
                view.onPrintPDF?(data)
            }
        }

        let ptr = pdfcraft_ios_create(Unmanaged.passUnretained(metalLayer).toOpaque(), w, ht, scale, cb)
        if let ptr {
            handle = ptr
            pushTheme()
            applyAdaptiveScale()
        } else {
            startFailed = true
            pdfcraftLog("pdfcraft_ios_create returned null")
        }
    }

    private func adaptiveUIScale() -> Float {
        let width = bounds.width
        let height = bounds.height
        let minDim = min(width, height)
        if width < 500 {
            // Keep at least ~480 logical egui points across narrow portrait phones and Slide Over.
            return max(0.80, min(0.92, Float(width / 480.0)))
        } else if traitCollection.userInterfaceIdiom == .phone {
            // Landscape iPhone: compact vertical height needs breathing room for tall menus.
            return 0.94
        } else if width < 740 {
            return 1.02 // iPad Split View compact
        } else if traitCollection.userInterfaceIdiom == .pad {
            // Match desktop relative proportions scaled to Affinity-grade touch targets on 11"+ iPads.
            return minDim >= 800 ? 1.22 : 1.14
        }
        return 1.00
    }

    private func applyAdaptiveScale() {
        guard let h = handle else { return }
        let target = adaptiveUIScale()
        if abs(target - lastAppliedUiScale) > 0.01 {
            lastAppliedUiScale = target
            pdfcraft_ios_set_ui_scale(h, target)
        }
    }

    private func pushTheme() {
        guard let h = handle else { return }
        let dark = traitCollection.userInterfaceStyle == .dark
        pdfcraft_ios_set_dark(h, dark ? 1 : 0)
    }

    @objc private func tick() {
        guard let h = handle else { return }
        pruneTouches()
        updateKeyRepeat()
        let flags = pdfcraft_ios_frame(h)
        let cursor = pdfcraft_ios_cursor_icon(h)
        if cursor != currentCursorIcon {
            currentCursorIcon = cursor
            if indirectPointerActive && !pencilNear && pencilTouch == nil {
                pointerInteraction?.invalidate()
            }
        }
        updateCursorOverlay()
        let wants = (flags & 2) != 0
        if wants != wantsKeyboard {
            wantsKeyboard = wants
            if !wants {
                keyboardDismissed = false
                vt.reset()
            }
        }
        let show = wantsKeyboard && !keyboardDismissed
        if show != softKeyboard {
            softKeyboard = show
            reloadInputViews()
        }
    }

    private func pruneTouches() {
        if let t = pencilTouch, t.phase == .ended || t.phase == .cancelled { pencilTouch = nil }
        directTouches = directTouches.filter { $0.phase != .ended && $0.phase != .cancelled }
        if let p = pendingFingerTouch, p.phase == .ended || p.phase == .cancelled {
            fingerDispatchTimer?.invalidate()
            fingerDispatchTimer = nil
            pendingFingerTouch = nil
        }
        if let f = fingerTouch, f.phase == .ended || f.phase == .cancelled { cancelPendingOrActiveFinger() }
    }

    func saveState() {
        if let h = handle { pdfcraft_ios_save_state(h) }
    }

    func setFocused(_ focused: Bool) {
        if let h = handle { pdfcraft_ios_set_focused(h, focused ? 1 : 0) }
    }

    func didReceiveMemoryWarning() {
        if let h = handle { pdfcraft_ios_memory_warning(h) }
    }

    func deliverDialogFile(name: String, data: Data) {
        guard let h = handle else { return }
        data.withUnsafeBytes { raw in
            name.withCString { cName in
                let ptr = raw.bindMemory(to: UInt8.self).baseAddress
                pdfcraft_ios_dialog_file(h, cName, ptr, data.count)
            }
        }
    }

    func deliverDialogPath(path: String) {
        guard let h = handle else { return }
        path.withCString { pdfcraft_ios_dialog_path(h, $0) }
    }

    func rescanFonts() {
        if let h = handle { pdfcraft_ios_rescan_fonts(h) }
    }

    func deliverDialogEnd(ok: Bool) {
        if let h = handle {
            pdfcraft_ios_dialog_end(h, ok ? 1 : 0)
        }
    }

    func openExternalBytes(name: String, data: Data) {
        ensureHandle()
        guard let h = handle else { return }
        data.withUnsafeBytes { raw in
            name.withCString { cName in
                let ptr = raw.bindMemory(to: UInt8.self).baseAddress
                pdfcraft_ios_open_bytes(h, cName, ptr, data.count)
            }
        }
    }

    // MARK: Gestures & Pointer

    private func setupRecognizers() {
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        hover.delegate = self
        addGestureRecognizer(hover)

        let pointer = UIPointerInteraction(delegate: self)
        pointer.isEnabled = false
        addInteraction(pointer)
        pointerInteraction = pointer

        let wheel = UIPanGestureRecognizer(target: self, action: #selector(handleScrollPan(_:)))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        wheel.cancelsTouchesInView = false
        wheel.delegate = self
        addGestureRecognizer(wheel)

        // Trackpad 2-finger pinch (direct touch 2-finger pinch/pan/rotate is handled in the unified touch tracker).
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handleTrackpadPinch(_:)))
        pinch.allowedTouchTypes = []
        pinch.cancelsTouchesInView = false
        pinch.delegate = self
        addGestureRecognizer(pinch)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        longPress.allowableMovement = 12
        longPress.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        longPress.cancelsTouchesInView = false
        longPress.delegate = self
        addGestureRecognizer(longPress)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer is UIHoverGestureRecognizer { return true }
        if gestureRecognizer is UILongPressGestureRecognizer {
            return touch.type == .direct && !pencilNear && directTouches.count <= 1
        }
        if touch.type == .pencil { return false }
        if touch.type == .direct && pencilNear { return false }
        return true
    }

    private func tilt(altitude: Double, azimuth: CGVector) -> (Float, Float) {
        let upright = max(sin(altitude), 0.0001)
        let flat = cos(altitude)
        let tx = Float(atan2(Double(azimuth.dx) * flat, upright) * 180.0 / Double.pi)
        let ty = Float(atan2(Double(azimuth.dy) * flat, upright) * 180.0 / Double.pi)
        return (tx, ty)
    }

    private func setupCursorLayers() {
        cursorLayer.zPosition = 999
        cursorLayer.isHidden = true
        cursorOutlineLayer.fillColor = nil
        cursorOutlineLayer.strokeColor = UIColor.white.cgColor
        cursorOutlineLayer.lineWidth = 2.6
        cursorOutlineLayer.lineCap = .round
        cursorOutlineLayer.lineJoin = .round
        cursorOutlineLayer.shadowColor = UIColor.black.cgColor
        cursorOutlineLayer.shadowOpacity = 0.45
        cursorOutlineLayer.shadowRadius = 1.6
        cursorOutlineLayer.shadowOffset = CGSize(width: 0, height: 0.75)

        cursorFillLayer.fillColor = UIColor(white: 0.08, alpha: 0.96).cgColor
        cursorFillLayer.strokeColor = nil

        cursorLayer.addSublayer(cursorOutlineLayer)
        cursorLayer.addSublayer(cursorFillLayer)
        layer.addSublayer(cursorLayer)
    }

    private func updateCursorOverlay() {
        guard let pos = cursorViewPos, currentCursorIcon != 26 else {
            if !cursorLayer.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cursorLayer.isHidden = true
                CATransaction.commit()
            }
            return
        }

        let showOverlay: Bool
        var drawPos = pos
        if pencilTouch != nil {
            showOverlay = true
            drawPos = CGPoint(
                x: max(12, min(bounds.width - 12, pos.x - 14)),
                y: max(14, min(bounds.height - 14, pos.y - 22))
            )
        } else if pencilHovering {
            showOverlay = true
        } else if indirectPointerActive {
            showOverlay = currentCursorIcon != 0
        } else {
            showOverlay = false
        }

        guard showOverlay, let path = Self.pointerCursorPath(for: currentCursorIcon) else {
            if !cursorLayer.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cursorLayer.isHidden = true
                CATransaction.commit()
            }
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if renderedCursorIcon != currentCursorIcon {
            renderedCursorIcon = currentCursorIcon
            let cgPath = path.cgPath
            cursorOutlineLayer.path = cgPath
            cursorFillLayer.path = cgPath
        }
        cursorLayer.position = drawPos
        cursorLayer.isHidden = false
        CATransaction.commit()
    }

    private func setIndirectPointerActive(_ active: Bool) {
        if active {
            let needsEnable = !indirectPointerActive || (pointerInteraction?.isEnabled == false)
            indirectPointerActive = true
            if needsEnable {
                pointerInteraction?.isEnabled = true
                pointerInteraction?.invalidate()
            }
        } else if indirectPointerActive || (pointerInteraction?.isEnabled == true) {
            indirectPointerActive = false
            pointerInteraction?.isEnabled = false
        }
    }

    @objc private func handleHover(_ gr: UIHoverGestureRecognizer) {
        guard let h = handle else { return }
        let p = gr.location(in: self)
        let isPencil = gr.zOffset > 0
        switch gr.state {
        case .began, .changed:
            lastHover = p
            cursorViewPos = p
            if isPencil {
                pencilHovering = true
                pencilLastSeen = CACurrentMediaTime()
                setIndirectPointerActive(false)
                cancelPendingOrActiveFinger()
                let (tx, ty) = tilt(altitude: Double(gr.altitudeAngle), azimuth: gr.azimuthUnitVector(in: self))
                var roll: Float = 0
                if #available(iOS 17.5, *) { roll = Float(gr.rollAngle * 180.0 / CGFloat.pi) }
                pdfcraft_ios_pen_hover(h, Float(p.x), Float(p.y), tx, ty, roll)
            } else {
                if !pencilNear {
                    setIndirectPointerActive(true)
                }
                pdfcraft_ios_pointer_moved(h, Float(p.x), Float(p.y))
            }
            updateCursorOverlay()
        case .ended, .cancelled:
            if pencilHovering {
                pencilHovering = false
                pencilLastSeen = CACurrentMediaTime()
                if pencilTouch == nil {
                    cursorViewPos = nil
                }
                pdfcraft_ios_pen_hover_end(h)
            } else if !indirectPointerPressed {
                cursorViewPos = nil
                pdfcraft_ios_pointer_gone(h)
            }
            updateCursorOverlay()
        default:
            break
        }
    }

    // MARK: Apple Pencil Interaction & Scribble

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        guard let h = handle else { return }
        snapHaptic.impactOccurred()
        pdfcraft_ios_toggle_eraser(h)
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended, let h = handle else { return }
        snapHaptic.impactOccurred()
        if let existing = squeezePalette {
            existing.dismiss()
            squeezePalette = nil
            return
        }
        let loc = (lastHover != .zero) ? lastHover : CGPoint(x: bounds.midX, y: bounds.midY)
        let palette = SqueezePaletteView(centerAt: loc, in: self) { [weak self] cmd in
            guard let self = self, let h = self.handle else { return }
            self.snapHaptic.impactOccurred()
            cmd.withCString { pdfcraft_ios_run_command(h, $0) }
            self.squeezePalette = nil
        } onDismiss: { [weak self] in
            self?.squeezePalette = nil
        }
        squeezePalette = palette
        addSubview(palette)
        palette.animateIn()
    }

    func scribbleInteraction(_ interaction: UIScribbleInteraction, shouldBeginAt location: CGPoint) -> Bool {
        // Allow Scribble only when an actual editable PDF/UI text field has focus (`wantsKeyboard`).
        wantsKeyboard
    }

    @objc private func handleScrollPan(_ gr: UIPanGestureRecognizer) {
        guard let h = handle, gr.state != .ended, gr.state != .cancelled, gr.state != .failed else { return }
        let loc = gr.location(in: self)
        if loc.x.isFinite, loc.y.isFinite, pointerButton == 0, !pencilNear {
            cursorViewPos = loc
            setIndirectPointerActive(true)
            pdfcraft_ios_pointer_moved(h, Float(loc.x), Float(loc.y))
            updateCursorOverlay()
        }
        let delta = gr.translation(in: self)
        gr.setTranslation(.zero, in: self)
        if abs(delta.x) > 0.01 || abs(delta.y) > 0.01 {
            let mods = modsFromFlags(gr.modifierFlags)
            currentMods = mods
            pdfcraft_ios_scroll(h, Float(delta.x), Float(delta.y), mods, 0)
        }
    }

    @objc private func handleTrackpadPinch(_ gr: UIPinchGestureRecognizer) {
        guard let h = handle else { return }
        if gr.state == .changed && gr.scale.isFinite && gr.scale > 0 {
            let loc = gr.location(in: self)
            pdfcraft_ios_zoom(h, Float(gr.scale), Float(loc.x), Float(loc.y))
            gr.scale = 1.0
        }
    }

    @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
        guard gr.state == .began, directTouches.count <= 1, !multiTouchExceededSlop, let h = handle else { return }
        let p = gr.location(in: self)
        snapHaptic.impactOccurred()
        pdfcraft_ios_long_press(h, Float(p.x), Float(p.y))
    }

    // MARK: Touch Arbitration & 2-Finger Navigation

    private func cancelPendingOrActiveFinger() {
        fingerDispatchTimer?.invalidate()
        fingerDispatchTimer = nil
        pendingFingerTouch = nil
        if let f = fingerTouch, let h = handle {
            let p = f.location(in: self)
            pdfcraft_ios_finger(h, 3, Float(p.x), Float(p.y), currentMods)
            fingerTouch = nil
        }
    }

    private func dispatchPendingFinger() {
        fingerDispatchTimer?.invalidate()
        fingerDispatchTimer = nil
        guard let t = pendingFingerTouch, let h = handle else {
            pendingFingerTouch = nil
            return
        }
        pendingFingerTouch = nil
        if directTouches.count == 1 && directTouches.contains(t) {
            fingerTouch = t
            pdfcraft_ios_finger(h, 0, Float(pendingFingerPos.x), Float(pendingFingerPos.y), pendingFingerMods)
        }
    }

    private func sortedDirectPair() -> (UITouch, UITouch)? {
        guard directTouches.count == 2 else { return nil }
        let arr = Array(directTouches)
        if ObjectIdentifier(arr[0]).hashValue <= ObjectIdentifier(arr[1]).hashValue {
            return (arr[0], arr[1])
        }
        return (arr[1], arr[0])
    }

    private func resetTwoFingerNav() {
        if twoFingerNavEngaged, let h = handle {
            pdfcraft_ios_pointer_gone(h)
        }
        twoFingerPair = nil
        twoFingerNavEngaged = false
        twoFingerTotalTwistRad = 0
        twoFingerRotateAnchorRad = 0
    }

    private func updateTwoFingerStateIfNeeded() {
        guard let (t0, t1) = sortedDirectPair() else {
            if twoFingerPair != nil {
                resetTwoFingerNav()
            }
            return
        }
        let idPair = (ObjectIdentifier(t0), ObjectIdentifier(t1))
        let p0 = t0.location(in: self)
        let p1 = t1.location(in: self)
        let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
        let dx = p1.x - p0.x
        let dy = p1.y - p0.y
        let span = hypot(dx, dy)
        let ang = atan2(dy, dx)

        if twoFingerPair == nil || twoFingerPair! != idPair {
            cancelPendingOrActiveFinger()
            twoFingerPair = idPair
            twoFingerStartMid = mid
            twoFingerStartSpan = span
            twoFingerPrevMid = mid
            twoFingerPrevSpan = span
            twoFingerPrevAngle = ang
            twoFingerTotalTwistRad = 0
            twoFingerRotateAnchorRad = 0
            twoFingerNavEngaged = false
            snapHaptic.prepare()
            return
        }

        var dAng = ang - twoFingerPrevAngle
        if dAng > .pi { dAng -= 2 * .pi } else if dAng < -.pi { dAng += 2 * .pi }
        twoFingerTotalTwistRad += dAng

        let panDist = hypot(mid.x - twoFingerStartMid.x, mid.y - twoFingerStartMid.y)
        let pinchDist = abs(span - twoFingerStartSpan)
        let rotateEngageRad: CGFloat = 18.0 * .pi / 180.0

        if !twoFingerNavEngaged {
            if panDist > 6.0 || pinchDist > 6.0 || abs(twoFingerTotalTwistRad) >= rotateEngageRad {
                twoFingerNavEngaged = true
                multiTouchExceededSlop = true
                cancelPendingOrActiveFinger()
            }
        }

        guard let h = handle, twoFingerNavEngaged else {
            twoFingerPrevMid = mid
            twoFingerPrevSpan = span
            twoFingerPrevAngle = ang
            return
        }

        let dMid = CGPoint(x: mid.x - twoFingerPrevMid.x, y: mid.y - twoFingerPrevMid.y)
        pdfcraft_ios_pointer_moved(h, Float(mid.x), Float(mid.y))
        if abs(dMid.x) > 0.01 || abs(dMid.y) > 0.01 {
            pdfcraft_ios_scroll(h, Float(dMid.x), Float(dMid.y), currentMods, 0)
        }
        if twoFingerPrevSpan > 4.0 && span > 4.0 {
            let scale = span / twoFingerPrevSpan
            if abs(scale - 1.0) > 0.0005 {
                pdfcraft_ios_zoom(h, Float(scale), Float(mid.x), Float(mid.y))
            }
        }
        let stepRad: CGFloat = 45.0 * .pi / 180.0
        let deltaTwist = twoFingerTotalTwistRad - twoFingerRotateAnchorRad
        if abs(deltaTwist) >= stepRad {
            let cw: Int32 = deltaTwist > 0 ? 1 : 0
            twoFingerRotateAnchorRad += (deltaTwist > 0 ? stepRad : -stepRad)
            pdfcraft_ios_rotate_view(h, cw)
            snapHaptic.impactOccurred()
        }

        twoFingerPrevMid = mid
        twoFingerPrevSpan = span
        twoFingerPrevAngle = ang
    }

    private func resolvedPencilForce(for t: UITouch) -> Float {
        let maxF = t.maximumPossibleForce
        let rawNorm: Float = maxF > 0 ? Float(min(1.0, max(0.0, t.force / maxF))) : 0.25
        let est = t.estimatedProperties.contains(.force) || t.estimatedPropertiesExpectingUpdates.contains(.force)
        if !est && rawNorm > 1e-4 {
            let confirmed = max(0.0009765625, min(1.0, rawNorm))
            lastConfirmedForce = confirmed
            return confirmed
        }
        if let last = lastConfirmedForce {
            return last
        }
        let fallback: Float = rawNorm > 1e-4 ? max(0.0009765625, min(1.0, rawNorm)) : 0.25
        return fallback
    }

    private func sendPencilTouch(_ t: UITouch, phase: Int32, mods: UInt32) {
        guard let h = handle else { return }
        let p = t.preciseLocation(in: self)
        let force = resolvedPencilForce(for: t)
        let (tx, ty) = tilt(altitude: Double(t.altitudeAngle), azimuth: t.azimuthUnitVector(in: self))
        var roll: Float = 0
        if #available(iOS 17.5, *) { roll = Float(t.rollAngle * 180.0 / CGFloat.pi) }
        pdfcraft_ios_pen(h, phase, Float(p.x), Float(p.y), force, tx, ty, roll, mods)
    }

    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        for t in touches where t.type == .pencil {
            _ = resolvedPencilForce(for: t)
        }
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let h = handle else { return }
        if !suspendFocus && !isFirstResponder { becomeFirstResponder() }
        let mods = modsFromFlags(event?.modifierFlags ?? [])
        currentMods = mods
        for t in touches {
            let p = t.location(in: self)
            switch t.type {
            case .indirectPointer:
                indirectPointerPressed = true
                cursorViewPos = p
                setIndirectPointerActive(true)
                pointerButton = (event?.buttonMask.contains(.secondary) == true) ? 1 : 0
                pdfcraft_ios_pointer_moved(h, Float(p.x), Float(p.y))
                pdfcraft_ios_pointer_button(h, Float(p.x), Float(p.y), pointerButton, 1, mods)
                updateCursorOverlay()
            case .pencil:
                cursorViewPos = p
                setIndirectPointerActive(false)
                resetTwoFingerNav()
                directTouches.removeAll()
                cancelPendingOrActiveFinger()
                pencilTouch = t
                pencilLastSeen = CACurrentMediaTime()
                lastConfirmedForce = nil
                lastHover = p
                sendPencilTouch(t, phase: 0, mods: mods)
                updateCursorOverlay()
            default:
                if pencilNear { continue }
                if directTouches.isEmpty {
                    touchStartTime = CACurrentMediaTime()
                    multiTouchExceededSlop = false
                    maxTouchCount = 0
                }
                directTouches.insert(t)
                touchStartLocations[ObjectIdentifier(t)] = p
                maxTouchCount = max(maxTouchCount, directTouches.count)
                if maxTouchCount >= 2 {
                    cancelPendingOrActiveFinger()
                    updateTwoFingerStateIfNeeded()
                } else if directTouches.count == 1 {
                    pendingFingerTouch = t
                    pendingFingerPos = p
                    pendingFingerMods = mods
                    fingerDispatchTimer?.invalidate()
                    fingerDispatchTimer = Timer.scheduledTimer(withTimeInterval: 0.045, repeats: false) { [weak self] _ in
                        self?.dispatchPendingFinger()
                    }
                }
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let h = handle else { return }
        let mods = modsFromFlags(event?.modifierFlags ?? [])
        currentMods = mods
        for t in touches {
            let p = t.location(in: self)
            switch t.type {
            case .indirectPointer:
                cursorViewPos = p
                if !pencilNear {
                    setIndirectPointerActive(true)
                }
                pdfcraft_ios_pointer_moved(h, Float(p.x), Float(p.y))
                updateCursorOverlay()
            case .pencil:
                guard t === pencilTouch else { continue }
                cursorViewPos = p
                pencilLastSeen = CACurrentMediaTime()
                // Forward all 240 Hz coalesced samples cleanly; predicted samples are intentionally not
                // injected as PointerMoved events so fast ink strokes never commit overshoot tails.
                let samples = event?.coalescedTouches(for: t) ?? [t]
                for s in samples {
                    sendPencilTouch(s, phase: 1, mods: mods)
                }
                _ = event?.predictedTouches(for: t)
                updateCursorOverlay()
            default:
                guard directTouches.contains(t) else { continue }
                if let start = touchStartLocations[ObjectIdentifier(t)] {
                    let dx = p.x - start.x
                    let dy = p.y - start.y
                    if (dx * dx + dy * dy) > (15.0 * 15.0) {
                        multiTouchExceededSlop = true
                    }
                }
                if directTouches.count == 2 {
                    updateTwoFingerStateIfNeeded()
                    continue
                }
                if t === pendingFingerTouch {
                    let dx = p.x - pendingFingerPos.x
                    let dy = p.y - pendingFingerPos.y
                    if (dx * dx + dy * dy) > (8.0 * 8.0) {
                        dispatchPendingFinger()
                        if fingerTouch != nil {
                            pdfcraft_ios_finger(h, 1, Float(p.x), Float(p.y), mods)
                        }
                    }
                    continue
                }
                if t === fingerTouch {
                    pdfcraft_ios_finger(h, 1, Float(p.x), Float(p.y), mods)
                }
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, event: event, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, event: event, cancelled: true)
    }

    private func finishTouches(_ touches: Set<UITouch>, event: UIEvent?, cancelled: Bool) {
        guard let h = handle else { return }
        let mods = modsFromFlags(event?.modifierFlags ?? [])
        currentMods = mods
        for t in touches {
            let p = t.location(in: self)
            switch t.type {
            case .indirectPointer:
                indirectPointerPressed = false
                cursorViewPos = p
                pdfcraft_ios_pointer_button(h, Float(p.x), Float(p.y), pointerButton, 0, mods)
                pointerButton = 0
                updateCursorOverlay()
            case .pencil:
                if t === pencilTouch {
                    sendPencilTouch(t, phase: cancelled ? 3 : 2, mods: mods)
                    pencilTouch = nil
                    pencilLastSeen = CACurrentMediaTime()
                    lastConfirmedForce = nil
                    if !pencilHovering {
                        cursorViewPos = nil
                    }
                    updateCursorOverlay()
                }
            default:
                if t === pendingFingerTouch {
                    fingerDispatchTimer?.invalidate()
                    fingerDispatchTimer = nil
                    pendingFingerTouch = nil
                    if !cancelled && maxTouchCount == 1 && !pencilNear {
                        pdfcraft_ios_finger(h, 0, Float(pendingFingerPos.x), Float(pendingFingerPos.y), pendingFingerMods)
                        pdfcraft_ios_finger(h, 2, Float(p.x), Float(p.y), mods)
                    }
                }
                directTouches.remove(t)
                if twoFingerPair != nil && directTouches.count < 2 {
                    resetTwoFingerNav()
                }
                if t === fingerTouch {
                    pdfcraft_ios_finger(h, cancelled ? 3 : 2, Float(p.x), Float(p.y), mods)
                    fingerTouch = nil
                }
                if directTouches.isEmpty {
                    let tapDuration = CACurrentMediaTime() - touchStartTime
                    if !cancelled && !multiTouchExceededSlop && tapDuration < 0.45 && !pencilNear {
                        if maxTouchCount == 3 {
                            // 3-finger tap -> Redo (⇧⌘Z)
                            tapKey(0x1D, mods: 8 | 1)
                        } else if maxTouchCount == 2 {
                            // 2-finger tap -> Undo (⌘Z)
                            tapKey(0x1D, mods: 8)
                        }
                    }
                    maxTouchCount = 0
                    touchStartLocations.removeAll()
                    multiTouchExceededSlop = false
                }
            }
        }
    }

    // MARK: Hardware Keyboard & UIKeyInput

    private func modsFromFlags(_ flags: UIKeyModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.shift) { m |= 1 }
        if flags.contains(.control) { m |= 2 }
        if flags.contains(.alternate) { m |= 4 }
        if flags.contains(.command) { m |= 8 }
        return m
    }

    /// Only real typing keys emit text: letters, digits, punctuation, space and keypad.
    /// Arrows, Return, Tab, Escape, and F-keys stay key presses (never typed text).
    private func typesText(_ hid: UInt32) -> Bool {
        if (0x04...0x27).contains(hid) { return true }
        if (0x2C...0x38).contains(hid) { return true }
        if (0x54...0x63).contains(hid) && hid != 0x58 { return true }
        return false
    }

    private func printable(_ s: String) -> String? {
        guard !s.isEmpty else { return nil }
        let ok = s.unicodeScalars.allSatisfy {
            $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value)
        }
        return ok ? s : nil
    }

    /// Routes ⌘C / ⌘X / ⌘V through UIPasteboard and egui clipboard events.
    private func clipboardShortcut(hid: UInt32, mods: UInt32) -> Bool {
        guard mods == 8, let h = handle else { return false }
        switch hid {
        case 0x06: // C
            pdfcraft_ios_clipboard_action(h, 0, nil)
            return true
        case 0x1B: // X
            pdfcraft_ios_clipboard_action(h, 1, nil)
            return true
        case 0x19: // V
            let s = UIPasteboard.general.string ?? ""
            s.withCString { pdfcraft_ios_clipboard_action(h, 2, $0) }
            return true
        default:
            return false
        }
    }

    private func handlePress(_ press: UIPress, down: Bool) -> Bool {
        guard let key = press.key, let h = handle else { return false }
        let mods = modsFromFlags(key.modifierFlags)
        currentMods = mods
        pdfcraft_ios_mods(h, mods)
        let hid = UInt32(key.keyCode.rawValue)
        if (0xE0...0xE7).contains(hid) { return true }
        if down {
            if clipboardShortcut(hid: hid, mods: mods) { return true }
            pdfcraft_ios_key(h, hid, 1, 0, mods)
            var text: String? = nil
            if typesText(hid) && (mods & (8 | 2)) == 0 {
                text = printable(key.characters)
            }
            if let t = text {
                t.withCString { pdfcraft_ios_text(h, $0) }
            }
            let now = CACurrentMediaTime()
            heldKey = (hid, mods, text, now, now)
        } else {
            pdfcraft_ios_key(h, hid, 0, 0, mods)
            if heldKey?.hid == hid { heldKey = nil }
        }
        return true
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses where !handlePress(p, down: true) { rest.insert(p) }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses where !handlePress(p, down: false) { rest.insert(p) }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        heldKey = nil
        super.pressesCancelled(presses, with: event)
    }

    // Priority UIKeyCommand registration for ⌘ shortcuts (excluding OS-reserved ⌘H, ⌘Q, ⌘W)
    private static let commandKeys: [UIKeyCommand] = {
        let letters = Array("abcdefgijklmnoprstuvxyz0123456789-=[];',./\\`").map { String($0) }
        let specials = [
            UIKeyCommand.inputUpArrow,
            UIKeyCommand.inputDownArrow,
            UIKeyCommand.inputLeftArrow,
            UIKeyCommand.inputRightArrow,
            UIKeyCommand.inputPageUp,
            UIKeyCommand.inputPageDown,
            UIKeyCommand.inputHome,
            UIKeyCommand.inputEnd,
        ]
        let mods: [UIKeyModifierFlags] = [
            .command,
            [.command, .shift],
            [.command, .alternate],
            [.command, .shift, .alternate],
        ]
        var list: [UIKeyCommand] = []
        for input in letters + specials {
            for m in mods {
                let c = UIKeyCommand(input: input, modifierFlags: m, action: #selector(MetalView.commandKey(_:)))
                c.wantsPriorityOverSystemBehavior = true
                list.append(c)
            }
        }
        return list
    }()

    override var keyCommands: [UIKeyCommand]? { MetalView.commandKeys }

    private static func hid(for s: String) -> UInt32? {
        switch s {
        case UIKeyCommand.inputUpArrow: return 0x52
        case UIKeyCommand.inputDownArrow: return 0x51
        case UIKeyCommand.inputLeftArrow: return 0x50
        case UIKeyCommand.inputRightArrow: return 0x4F
        case UIKeyCommand.inputPageUp: return 0x4B
        case UIKeyCommand.inputPageDown: return 0x4E
        case UIKeyCommand.inputHome: return 0x4A
        case UIKeyCommand.inputEnd: return 0x4D
        default: break
        }
        guard s.unicodeScalars.count == 1, let u = s.lowercased().unicodeScalars.first else { return nil }
        switch u {
        case "a"..."z": return 0x04 + (u.value - 97)
        case "1"..."9": return 0x1E + (u.value - 49)
        case "0": return 0x27
        case "-": return 0x2D
        case "=", "+": return 0x2E
        case "[": return 0x2F
        case "]": return 0x30
        case "\\": return 0x31
        case ";": return 0x33
        case "'": return 0x34
        case "`": return 0x35
        case ",": return 0x36
        case ".": return 0x37
        case "/": return 0x38
        default: return nil
        }
    }

    @objc func commandKey(_ cmd: UIKeyCommand) {
        guard let h = handle, let input = cmd.input, let hid = MetalView.hid(for: input) else { return }
        let mods = modsFromFlags(cmd.modifierFlags)
        currentMods = mods
        if clipboardShortcut(hid: hid, mods: mods) { return }
        pdfcraft_ios_key(h, hid, 1, 0, mods)
        pdfcraft_ios_key(h, hid, 0, 0, mods)
    }

    func tapKey(_ hid: UInt32, mods: UInt32 = 0) {
        guard let h = handle else { return }
        pdfcraft_ios_key(h, hid, 1, 0, mods)
        pdfcraft_ios_key(h, hid, 0, 0, mods)
    }

    private func updateKeyRepeat() {
        guard let h = handle, var k = heldKey else { return }
        let now = CACurrentMediaTime()
        if now - k.start >= 0.40 && now - k.last >= 0.035 {
            k.last = now
            heldKey = k
            pdfcraft_ios_key(h, k.hid, 1, 1, k.mods)
            if let text = k.text, !text.isEmpty {
                text.withCString { pdfcraft_ios_text(h, $0) }
            }
        }
    }

    var hasText: Bool { true }

    func insertText(_ text: String) {
        guard let h = handle else { return }
        vt.marked = nil
        vt.advance(by: text == "\n" ? 0 : text.count)
        if text == "\n" {
            pdfcraft_ios_key(h, 0x28, 1, 0, 0)
            pdfcraft_ios_key(h, 0x28, 0, 0, 0)
        } else {
            text.withCString { pdfcraft_ios_text(h, $0) }
        }
    }

    func deleteBackward() {
        guard let h = handle else { return }
        vt.advance(by: -1)
        pdfcraft_ios_key(h, 0x2A, 1, 0, 0)
        pdfcraft_ios_key(h, 0x2A, 0, 0, 0)
    }
}

// MARK: - Apple Pencil Squeeze Floating Curved Arc Palette

final class SqueezePaletteView: UIView {
    struct ToolItem {
        let cmd: String
        let name: String
        let systemIcon: String
    }

    private static let tools: [ToolItem] = [
        ToolItem(cmd: "view.select_tool", name: "Select", systemIcon: "arrow.up.left"),
        ToolItem(cmd: "comment.ink", name: "Draw", systemIcon: "pencil.tip"),
        ToolItem(cmd: "comment.freehand_highlight", name: "Highlight", systemIcon: "highlighter"),
        ToolItem(cmd: "comment.eraser", name: "Eraser", systemIcon: "eraser"),
        ToolItem(cmd: "comment.note", name: "Sticky Note", systemIcon: "note.text"),
        ToolItem(cmd: "comment.freetext", name: "Text Box", systemIcon: "textformat"),
    ]

    private let platter = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterialDark))
    private let onSelect: (String) -> Void
    private let onDismiss: () -> Void
    private var arcPath = UIBezierPath()

    init(centerAt point: CGPoint, in container: UIView, onSelect: @escaping (String) -> Void, onDismiss: @escaping () -> Void) {
        self.onSelect = onSelect
        self.onDismiss = onDismiss
        super.init(frame: container.bounds)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backgroundColor = .clear

        let midRadius: CGFloat = 160.0
        let thickness: CGFloat = 66.0
        let rIn: CGFloat = midRadius - thickness / 2.0
        let rOut: CGFloat = midRadius + thickness / 2.0
        let spanDeg: CGFloat = 120.0
        let spanRad = spanDeg * .pi / 180.0
        let startAngle: CGFloat = -(.pi / 2.0) - (spanRad / 2.0)
        let endAngle: CGFloat = -(.pi / 2.0) + (spanRad / 2.0)

        var curCenter = CGPoint(x: point.x, y: point.y + 70.0)
        let minX = rOut + 20.0
        let maxX = max(minX, container.bounds.width - rOut - 20.0)
        curCenter.x = max(minX, min(maxX, curCenter.x))
        if curCenter.y - rOut < 40.0 {
            curCenter.y = 40.0 + rOut
        }
        if curCenter.y > container.bounds.height - 30.0 {
            curCenter.y = max(40.0 + rOut, container.bounds.height - 30.0)
        }

        platter.frame = container.bounds
        addSubview(platter)

        let path = SqueezePaletteView.buildArcPath(center: curCenter, rIn: rIn, rOut: rOut, startAngle: startAngle, endAngle: endAngle)
        self.arcPath = path

        let maskLayer = CAShapeLayer()
        maskLayer.path = path.cgPath
        platter.layer.mask = maskLayer

        let borderLayer = CAShapeLayer()
        borderLayer.path = path.cgPath
        borderLayer.fillColor = UIColor.clear.cgColor
        borderLayer.strokeColor = UIColor.white.withAlphaComponent(0.20).cgColor
        borderLayer.lineWidth = 1.0
        layer.addSublayer(borderLayer)

        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.45
        layer.shadowRadius = 16
        layer.shadowOffset = CGSize(width: 0, height: 6)

        let btnSize: CGFloat = 38.0
        let count = SqueezePaletteView.tools.count
        let marginRad: CGFloat = 0.14
        let usableStart = startAngle + marginRad
        let usableEnd = endAngle - marginRad
        for (i, tool) in SqueezePaletteView.tools.enumerated() {
            let frac = CGFloat(i) / CGFloat(max(1, count - 1))
            let angle = usableStart + (usableEnd - usableStart) * frac
            let bx = curCenter.x + midRadius * cos(angle) - (btnSize / 2.0)
            let by = curCenter.y + midRadius * sin(angle) - (btnSize / 2.0)

            let btn = UIButton(type: .system)
            btn.frame = CGRect(x: bx, y: by, width: btnSize, height: btnSize)
            btn.layer.cornerRadius = btnSize / 2.0
            btn.backgroundColor = UIColor.white.withAlphaComponent(0.12)
            btn.tintColor = .white
            btn.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
            btn.layer.borderWidth = 0.8

            let img = UIImage(systemName: tool.systemIcon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
            btn.setImage(img, for: .normal)
            btn.accessibilityLabel = tool.name
            btn.tag = i
            btn.addTarget(self, action: #selector(toolTapped(_:)), for: .touchUpInside)

            addSubview(btn)
        }

        let tapBg = UITapGestureRecognizer(target: self, action: #selector(bgTapped(_:)))
        addGestureRecognizer(tapBg)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func buildArcPath(center: CGPoint, rIn: CGFloat, rOut: CGFloat, startAngle: CGFloat, endAngle: CGFloat) -> UIBezierPath {
        let path = UIBezierPath()
        let capRadius = (rOut - rIn) / 2.0
        let midRadius = (rIn + rOut) / 2.0
        path.addArc(withCenter: center, radius: rIn, startAngle: startAngle, endAngle: endAngle, clockwise: true)
        let endMid = CGPoint(x: center.x + midRadius * cos(endAngle), y: center.y + midRadius * sin(endAngle))
        path.addArc(withCenter: endMid, radius: capRadius, startAngle: endAngle - .pi, endAngle: endAngle, clockwise: false)
        path.addArc(withCenter: center, radius: rOut, startAngle: endAngle, endAngle: startAngle, clockwise: false)
        let startMid = CGPoint(x: center.x + midRadius * cos(startAngle), y: center.y + midRadius * sin(startAngle))
        path.addArc(withCenter: startMid, radius: capRadius, startAngle: startAngle, endAngle: startAngle + .pi, clockwise: false)
        path.close()
        return path
    }

    func animateIn() {
        transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        alpha = 0.0
        UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.78, initialSpringVelocity: 0, options: [.curveEaseOut]) {
            self.transform = .identity
            self.alpha = 1.0
        }
    }

    func dismiss() {
        UIView.animate(withDuration: 0.15, animations: {
            self.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
            self.alpha = 0.0
        }, completion: { _ in
            self.removeFromSuperview()
            self.onDismiss()
        })
    }

    @objc private func toolTapped(_ sender: UIButton) {
        let tool = SqueezePaletteView.tools[sender.tag]
        onSelect(tool.cmd)
        dismiss()
    }

    @objc private func bgTapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        if !arcPath.contains(p) {
            dismiss()
        }
    }
}

// MARK: - Pointer Cursor Icons (Desktop Parity)

extension MetalView: UIPointerInteractionDelegate {
    func pointerInteraction(
        _ interaction: UIPointerInteraction,
        regionFor request: UIPointerRegionRequest,
        defaultRegion: UIPointerRegion
    ) -> UIPointerRegion? {
        guard indirectPointerActive, !pencilNear, pencilTouch == nil else {
            return nil
        }
        if let h = handle, pointerButton == 0 {
            let p = request.location
            cursorViewPos = p
            pdfcraft_ios_pointer_moved(h, Float(p.x), Float(p.y))
            updateCursorOverlay()
        }
        return UIPointerRegion(rect: bounds, identifier: NSNumber(value: currentCursorIcon))
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        guard indirectPointerActive, !pencilNear, pencilTouch == nil else {
            return nil
        }
        switch currentCursorIcon {
        case 0:
            // Default: keep the native iPadOS system pointer.
            return nil
        default:
            // Hide the blurry translucent system blob while MetalView draws a crisp dual-contrast desktop cursor.
            return UIPointerStyle.hidden()
        }
    }

    private static func strokeToFill(_ stroke: CGMutablePath, width: CGFloat = 1.75) -> UIBezierPath {
        let filled = stroke.copy(
            strokingWithWidth: width,
            lineCap: .round,
            lineJoin: .round,
            miterLimit: 4.0
        )
        return UIBezierPath(cgPath: filled)
    }

    private static func addArrowHead(_ path: CGMutablePath, tip: CGPoint, dir: CGVector, len: CGFloat = 4.2, spread: CGFloat = 3.2) {
        let mag = hypot(dir.dx, dir.dy)
        guard mag > 0.001 else { return }
        let ux = dir.dx / mag
        let uy = dir.dy / mag
        let px = -uy
        let py = ux
        path.move(to: CGPoint(x: tip.x - ux * len + px * spread, y: tip.y - uy * len + py * spread))
        path.addLine(to: tip)
        path.addLine(to: CGPoint(x: tip.x - ux * len - px * spread, y: tip.y - uy * len - py * spread))
    }

    private static func pointerCursorPath(for icon: UInt32) -> UIBezierPath? {
        switch icon {
        case 0:
            // Default pointer arrow with tip at (0, 0).
            let p = UIBezierPath()
            p.move(to: CGPoint(x: 0.0, y: 0.0))
            p.addLine(to: CGPoint(x: 0.0, y: 15.0))
            p.addLine(to: CGPoint(x: 3.8, y: 11.4))
            p.addLine(to: CGPoint(x: 6.6, y: 17.0))
            p.addLine(to: CGPoint(x: 8.8, y: 15.9))
            p.addLine(to: CGPoint(x: 6.0, y: 10.3))
            p.addLine(to: CGPoint(x: 10.8, y: 10.3))
            p.close()
            return p

        case 2:
            // Text I-beam.
            let g = CGMutablePath()
            g.move(to: CGPoint(x: 0, y: -8.5))
            g.addLine(to: CGPoint(x: 0, y: 8.5))
            g.move(to: CGPoint(x: -3.5, y: -8.5))
            g.addLine(to: CGPoint(x: 3.5, y: -8.5))
            g.move(to: CGPoint(x: -3.5, y: 8.5))
            g.addLine(to: CGPoint(x: 3.5, y: 8.5))
            return strokeToFill(g, width: 1.65)

        case 3:
            // VerticalText horizontal I-beam.
            let g = CGMutablePath()
            g.move(to: CGPoint(x: -8.5, y: 0))
            g.addLine(to: CGPoint(x: 8.5, y: 0))
            g.move(to: CGPoint(x: -8.5, y: -3.5))
            g.addLine(to: CGPoint(x: -8.5, y: 3.5))
            g.move(to: CGPoint(x: 8.5, y: -3.5))
            g.addLine(to: CGPoint(x: 8.5, y: 3.5))
            return strokeToFill(g, width: 1.65)

        case 1:
            // PointingHand: clean raised-index hand silhouette.
            let p = UIBezierPath()
            p.move(to: CGPoint(x: -2.0, y: -9.5))
            p.addLine(to: CGPoint(x: -2.0, y: -1.0))
            p.addLine(to: CGPoint(x: 0.2, y: -1.0))
            p.addLine(to: CGPoint(x: 0.2, y: -2.2))
            p.addLine(to: CGPoint(x: 2.5, y: -2.2))
            p.addLine(to: CGPoint(x: 2.5, y: -1.4))
            p.addLine(to: CGPoint(x: 4.8, y: -1.4))
            p.addLine(to: CGPoint(x: 4.8, y: -0.2))
            p.addLine(to: CGPoint(x: 6.8, y: 0.4))
            p.addLine(to: CGPoint(x: 6.8, y: 6.0))
            p.addCurve(to: CGPoint(x: 2.0, y: 9.5), controlPoint1: CGPoint(x: 6.8, y: 8.4), controlPoint2: CGPoint(x: 4.6, y: 9.5))
            p.addLine(to: CGPoint(x: -2.8, y: 9.5))
            p.addLine(to: CGPoint(x: -7.5, y: 3.4))
            p.addLine(to: CGPoint(x: -6.0, y: 1.8))
            p.addLine(to: CGPoint(x: -4.2, y: 3.2))
            p.addLine(to: CGPoint(x: -4.2, y: -9.5))
            p.addCurve(to: CGPoint(x: -2.0, y: -9.5), controlPoint1: CGPoint(x: -4.2, y: -10.8), controlPoint2: CGPoint(x: -2.0, y: -10.8))
            p.close()
            // Shift so the index fingertip aligns with the click hotspot (0, 0).
            p.apply(CGAffineTransform(translationX: 3.1, y: 9.5))
            return p

        case 4:
            // Crosshair.
            let g = CGMutablePath()
            g.move(to: CGPoint(x: -9, y: 0))
            g.addLine(to: CGPoint(x: 9, y: 0))
            g.move(to: CGPoint(x: 0, y: -9))
            g.addLine(to: CGPoint(x: 0, y: 9))
            return strokeToFill(g, width: 1.65)

        case 5:
            // Grab (open hand).
            let g = CGMutablePath()
            // Four fingers + thumb fan into palm.
            g.move(to: CGPoint(x: -4.8, y: 1.0))
            g.addLine(to: CGPoint(x: -5.4, y: -5.5))
            g.move(to: CGPoint(x: -1.8, y: 0.0))
            g.addLine(to: CGPoint(x: -2.0, y: -8.2))
            g.move(to: CGPoint(x: 1.6, y: 0.0))
            g.addLine(to: CGPoint(x: 1.8, y: -8.0))
            g.move(to: CGPoint(x: 4.8, y: 1.2))
            g.addLine(to: CGPoint(x: 5.5, y: -5.2))
            g.move(to: CGPoint(x: -4.5, y: 4.5))
            g.addLine(to: CGPoint(x: -8.2, y: 0.5))
            g.addRoundedRect(in: CGRect(x: -5.2, y: 0.2, width: 10.4, height: 7.5), cornerWidth: 3.6, cornerHeight: 3.6)
            return strokeToFill(g, width: 2.0)

        case 6:
            // Grabbing (closed fist).
            let g = CGMutablePath()
            g.addRoundedRect(in: CGRect(x: -5.6, y: -3.2, width: 11.2, height: 8.8), cornerWidth: 3.8, cornerHeight: 3.8)
            g.move(to: CGPoint(x: -2.6, y: -3.2))
            g.addLine(to: CGPoint(x: -2.6, y: 0.8))
            g.move(to: CGPoint(x: 0.2, y: -3.2))
            g.addLine(to: CGPoint(x: 0.2, y: 0.8))
            g.move(to: CGPoint(x: 3.0, y: -3.2))
            g.addLine(to: CGPoint(x: 3.0, y: 0.8))
            return strokeToFill(g, width: 2.0)

        case 7, 8:
            // Move / AllScroll (4-way arrows).
            let g = CGMutablePath()
            g.move(to: CGPoint(x: -9, y: 0))
            g.addLine(to: CGPoint(x: 9, y: 0))
            g.move(to: CGPoint(x: 0, y: -9))
            g.addLine(to: CGPoint(x: 0, y: 9))
            addArrowHead(g, tip: CGPoint(x: -9, y: 0), dir: CGVector(dx: -1, dy: 0), len: 3.4, spread: 2.6)
            addArrowHead(g, tip: CGPoint(x: 9, y: 0), dir: CGVector(dx: 1, dy: 0), len: 3.4, spread: 2.6)
            addArrowHead(g, tip: CGPoint(x: 0, y: -9), dir: CGVector(dx: 0, dy: -1), len: 3.4, spread: 2.6)
            addArrowHead(g, tip: CGPoint(x: 0, y: 9), dir: CGVector(dx: 0, dy: 1), len: 3.4, spread: 2.6)
            return strokeToFill(g, width: 1.75)

        case 9, 13:
            // ResizeHorizontal / ResizeColumn.
            let g = CGMutablePath()
            g.move(to: CGPoint(x: -9, y: 0))
            g.addLine(to: CGPoint(x: 9, y: 0))
            addArrowHead(g, tip: CGPoint(x: -9, y: 0), dir: CGVector(dx: -1, dy: 0))
            addArrowHead(g, tip: CGPoint(x: 9, y: 0), dir: CGVector(dx: 1, dy: 0))
            if icon == 13 {
                g.move(to: CGPoint(x: 0, y: -6))
                g.addLine(to: CGPoint(x: 0, y: 6))
            }
            return strokeToFill(g, width: 1.8)

        case 10, 14:
            // ResizeVertical / ResizeRow.
            let g = CGMutablePath()
            g.move(to: CGPoint(x: 0, y: -9))
            g.addLine(to: CGPoint(x: 0, y: 9))
            addArrowHead(g, tip: CGPoint(x: 0, y: -9), dir: CGVector(dx: 0, dy: -1))
            addArrowHead(g, tip: CGPoint(x: 0, y: 9), dir: CGVector(dx: 0, dy: 1))
            if icon == 14 {
                g.move(to: CGPoint(x: -6, y: 0))
                g.addLine(to: CGPoint(x: 6, y: 0))
            }
            return strokeToFill(g, width: 1.8)

        case 11:
            // ResizeNwSe.
            let g = CGMutablePath()
            g.move(to: CGPoint(x: -7, y: -7))
            g.addLine(to: CGPoint(x: 7, y: 7))
            addArrowHead(g, tip: CGPoint(x: -7, y: -7), dir: CGVector(dx: -1, dy: -1))
            addArrowHead(g, tip: CGPoint(x: 7, y: 7), dir: CGVector(dx: 1, dy: 1))
            return strokeToFill(g, width: 1.8)

        case 12:
            // ResizeNeSw.
            let g = CGMutablePath()
            g.move(to: CGPoint(x: 7, y: -7))
            g.addLine(to: CGPoint(x: -7, y: 7))
            addArrowHead(g, tip: CGPoint(x: 7, y: -7), dir: CGVector(dx: 1, dy: -1))
            addArrowHead(g, tip: CGPoint(x: -7, y: 7), dir: CGVector(dx: -1, dy: 1))
            return strokeToFill(g, width: 1.8)

        case 15, 16:
            // ZoomIn / ZoomOut.
            let g = CGMutablePath()
            g.addEllipse(in: CGRect(x: -7.5, y: -7.5, width: 12.0, height: 12.0))
            g.move(to: CGPoint(x: 3.0, y: 3.0))
            g.addLine(to: CGPoint(x: 8.5, y: 8.5))
            g.move(to: CGPoint(x: -4.2, y: -1.5))
            g.addLine(to: CGPoint(x: 1.2, y: -1.5))
            if icon == 15 {
                g.move(to: CGPoint(x: -1.5, y: -4.2))
                g.addLine(to: CGPoint(x: -1.5, y: 1.2))
            }
            return strokeToFill(g, width: 1.75)

        case 17, 18:
            // NotAllowed / NoDrop.
            let g = CGMutablePath()
            g.addEllipse(in: CGRect(x: -8.0, y: -8.0, width: 16.0, height: 16.0))
            g.move(to: CGPoint(x: -5.4, y: 5.4))
            g.addLine(to: CGPoint(x: 5.4, y: -5.4))
            return strokeToFill(g, width: 1.9)

        case 19:
            // Copy (+).
            let g = CGMutablePath()
            g.move(to: CGPoint(x: -5, y: 0))
            g.addLine(to: CGPoint(x: 5, y: 0))
            g.move(to: CGPoint(x: 0, y: -5))
            g.addLine(to: CGPoint(x: 0, y: 5))
            return strokeToFill(g, width: 2.0)

        case 20, 23, 24:
            // Alias / Help / ContextMenu: small chevron / badge cursor.
            let g = CGMutablePath()
            g.addEllipse(in: CGRect(x: -6.5, y: -6.5, width: 13.0, height: 13.0))
            return strokeToFill(g, width: 1.8)

        case 21, 22:
            // Wait / Progress.
            let g = CGMutablePath()
            g.move(to: CGPoint(x: -5.5, y: -7.5))
            g.addLine(to: CGPoint(x: 5.5, y: -7.5))
            g.addLine(to: CGPoint(x: -5.5, y: 7.5))
            g.addLine(to: CGPoint(x: 5.5, y: 7.5))
            g.closeSubpath()
            return strokeToFill(g, width: 1.65)

        case 25:
            // Cell (+ outline).
            let g = CGMutablePath()
            g.move(to: CGPoint(x: -8, y: 0))
            g.addLine(to: CGPoint(x: 8, y: 0))
            g.move(to: CGPoint(x: 0, y: -8))
            g.addLine(to: CGPoint(x: 0, y: 8))
            return strokeToFill(g, width: 3.0)

        default:
            return nil
        }
    }
}
