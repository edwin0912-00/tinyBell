#if canImport(AppKit)
import AppKit
import IOKit.pwr_mgt
import TinyBellCore

/// Full-screen kiosk overlay on the child's Mac. One borderless window per
/// screen, held at `.screenSaver` level and dimmed near black. Messages and
/// locks share a scrollable reader and a fixed set of child-facing actions.
final class LockOverlay: NSObject, NSTextViewDelegate {
    /// Called when the child dismisses a message with the "read" button.
    var onChildDismiss: (() -> Void)?
    /// Called with the text of a quick reply just before the message is dismissed.
    var onReply: ((String) -> Void)?
    /// Opens the family conversation above this overlay without dismissing it.
    var onOpenMessages: (() -> Void)?
    var onOpenRoutine: (() -> Void)?
    /// Opens the structured assignment when one is available.
    var onOpenStudy: (() -> Void)?
    /// Saves an inline answer to the selected family recipient. `true` means
    /// saved locally by tinyBell; it does not claim Telegram delivery.
    var onTypedReply: ((FamilyRecipient, String, @escaping (Bool) -> Void) -> Void)?

    /// The quick replies shown next to "Прочитав" on a message.
    static let quickReplies = ["Ок", "Іду", "Ще 5 хв"]
    static let maximumReplyLength = 2_000

    private var windows: [NSWindow] = []
    private var current: OverlayScreen = .hidden
    private var currentStyle: PerimeterStyle = .none
    private var currentReplyKey: String?
    private var studyAvailable = false
    private var selectedRecipient: FamilyRecipient = .parent1
    private var replyText = ""
    private var replyStatus = ""
    private var replyIsSending = false
    private var replyTextViews: [NSTextView] = []
    private var replySendButtons: [FlatButton] = []
    private var replyCounts: [NSTextField] = []
    private var replyStatusLabels: [NSTextField] = []
    private var recipientButtonPairs: [(FlatButton, FlatButton)] = []
    private var studyButtons: [FlatButton] = []
    private var utilityRows: [NSStackView] = []

    private static let lockedCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle,
    ]
    private static let lockedPresentationOptions: NSApplication.PresentationOptions = [
        .disableProcessSwitching,
        .disableForceQuit,
        .disableSessionTermination,
        .disableHideApplication,
        .hideDock,
        .hideMenuBar,
    ]

    func setStudyAvailable(_ available: Bool) {
        studyAvailable = available
        for (index, button) in studyButtons.enumerated() {
            button.isHidden = !available
            guard index < utilityRows.count,
                  let parent = utilityRows[index].superview else { continue }
            let row = utilityRows[index]
            let rowWidth: CGFloat = available ? 734 : 502
            row.frame = NSRect(x: (parent.bounds.width - rowWidth) / 2,
                               y: row.frame.origin.y, width: rowWidth, height: 48)
        }
    }

    func render(_ screen: OverlayScreen, style: PerimeterStyle) {
        guard screen != current || style != currentStyle else { return }
        current = screen
        currentStyle = style

        let nextReplyKey: String?
        switch screen {
        case .hidden:
            nextReplyKey = nil
        case .message(let text):
            nextReplyKey = "message:\(text)"
        case .locked(let text):
            nextReplyKey = "locked:\(text)"
        }
        if nextReplyKey != currentReplyKey { resetReplyComposer() }
        currentReplyKey = nextReplyKey

        switch screen {
        case .hidden:
            tearDown()
        case .message(let text):
            present(text: text, dismissible: true, style: style)
        case .locked(let text):
            present(text: text, dismissible: false, style: style)
        }
    }

    /// Keep a manual lock above newly activated windows and in the active
    /// Space without rebuilding the reader or losing a child's typed reply.
    func maintainLockVisibility() {
        guard case .locked = current else { return }
        NSApp.presentationOptions = Self.lockedPresentationOptions
        for window in windows {
            window.collectionBehavior = Self.lockedCollectionBehavior
            window.orderFrontRegardless()
        }
    }

    private func present(text: String, dismissible: Bool, style: PerimeterStyle) {
        tearDown()
        // Wake a sleeping display so the child actually sees the overlay.
        var activity: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("tinyBell overlay" as CFString, kIOPMUserActiveLocal, &activity)
        // Keep the existing manual lock behavior and visible overlay policy.
        NSApp.presentationOptions = Self.lockedPresentationOptions
        for screen in NSScreen.screens {
            windows.append(makeWindow(in: screen.frame, text: text, dismissible: dismissible, style: style))
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeWindow(in frame: NSRect, text: String, dismissible: Bool, style: PerimeterStyle) -> NSWindow {
        let window = LockOverlayWindow(
            contentRect: frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("tinybell-lock-overlay")
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = NSColor.black.withAlphaComponent(0.92)
        window.collectionBehavior = Self.lockedCollectionBehavior
        window.ignoresMouseEvents = false
        window.hidesOnDeactivate = false

        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        content.identifier = NSUserInterfaceItemIdentifier("lock-overlay-content")
        content.wantsLayer = true

        if let perimeter = Perimeter.makeLayer(style: style, bounds: content.bounds) {
            perimeter.zPosition = 10   // above the dim, below the text
            content.layer?.addSublayer(perimeter)
        }

        let title = Look.label(dismissible ? "Повідомлення" : "tinyBell · екран заблоковано",
                               size: 17, weight: .semibold, color: Look.muted)
        title.alignment = .center
        title.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(title)

        let viewportWidth = min(frame.width * 0.92, 1_240)
        let bottomWidth = max(0, frame.width - 48)
        let reader = makeReader(text: text, dismissible: dismissible,
                                width: viewportWidth, screenHeight: frame.height)
        pendingReplyTextView = reader.replyTextView
        let readerScroll = NSScrollView(frame: .zero)
        readerScroll.identifier = NSUserInterfaceItemIdentifier("lock-overlay-reader")
        readerScroll.borderType = .noBorder
        readerScroll.drawsBackground = true
        readerScroll.backgroundColor = Look.card.withAlphaComponent(0.44)
        readerScroll.hasVerticalScroller = true
        readerScroll.hasHorizontalScroller = false
        readerScroll.autohidesScrollers = false
        readerScroll.wantsLayer = true
        readerScroll.layer?.cornerRadius = 20
        readerScroll.layer?.borderWidth = 1
        readerScroll.layer?.borderColor = Look.hairline.cgColor
        readerScroll.documentView = reader.document
        readerScroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(readerScroll)

        let bottom = makeBottomControls(width: bottomWidth, dismissible: dismissible)
        bottom.identifier = NSUserInterfaceItemIdentifier("lock-overlay-bottom")
        bottom.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(bottom)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            title.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            title.heightAnchor.constraint(equalToConstant: 24),

            readerScroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 14),
            readerScroll.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            readerScroll.widthAnchor.constraint(equalToConstant: viewportWidth),
            readerScroll.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -18),

            bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
            bottom.heightAnchor.constraint(equalToConstant: bottom.frame.height),
        ])

        window.contentView = content
        window.initialFirstResponder = reader.replyTextView
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        _ = window.makeFirstResponder(reader.replyTextView)
        return window
    }

    private func makeReader(text: String, dismissible: Bool, width: CGFloat, screenHeight: CGFloat)
        -> (document: FlippedView, replyTextView: NSTextView) {
        let fontSize = Self.readerFontSize(for: text)
        let readerFont = Look.font(fontSize, .semibold)
        let documentWidth = max(320, width)
        let textWidth = max(260, documentWidth - 64)
        let textAttributes: [NSAttributedString.Key: Any] = [.font: readerFont]
        let measured = (text as NSString).boundingRect(
            with: NSSize(width: textWidth, height: 100_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: textAttributes
        ).size
        let readerTextHeight = max(fontSize * 1.4, ceil(measured.height))
        let bottomHeight: CGFloat = dismissible ? 314 : 250
        let viewportHeight = max(120, screenHeight - 102 - bottomHeight)
        let documentHeight = max(viewportHeight, readerTextHeight + 48)
        let labelY = max(24, (documentHeight - readerTextHeight) / 2)

        let document = FlippedView(frame: NSRect(x: 0, y: 0, width: documentWidth, height: documentHeight))
        document.identifier = NSUserInterfaceItemIdentifier("lock-overlay-reader-document")
        let label = NSTextField(wrappingLabelWithString: text)
        label.identifier = NSUserInterfaceItemIdentifier("lock-overlay-message")
        label.font = readerFont
        label.textColor = .white
        label.alignment = .center
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = true
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        label.cell?.wraps = true
        label.frame = NSRect(x: 32, y: labelY, width: textWidth, height: readerTextHeight + 8)
        document.addSubview(label)

        let replyTextView = LockReplyTextView(frame: .zero)
        replyTextView.identifier = NSUserInterfaceItemIdentifier("lock-overlay-reply-input")
        replyTextView.delegate = self
        replyTextView.isRichText = false
        replyTextView.importsGraphics = false
        replyTextView.isVerticallyResizable = true
        replyTextView.isHorizontallyResizable = false
        replyTextView.minSize = NSSize(width: 0, height: 60)
        replyTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: 100_000)
        replyTextView.autoresizingMask = [.width]
        replyTextView.textContainer?.containerSize = NSSize(width: max(260, width - 80), height: 100_000)
        replyTextView.textContainer?.widthTracksTextView = true
        replyTextView.textContainer?.lineBreakMode = .byWordWrapping
        replyTextView.font = Look.font(14)
        replyTextView.textColor = Look.text
        replyTextView.insertionPointColor = Look.text
        replyTextView.drawsBackground = false
        replyTextView.textContainerInset = NSSize(width: 8, height: 7)
        replyTextView.frame = NSRect(x: 0, y: 0, width: max(1, width - 60), height: 56)
        replyTextView.string = replyText
        replyTextView.isEditable = !replyIsSending

        return (document, replyTextView)
    }

    private func makeBottomControls(width: CGFloat, dismissible: Bool) -> FlippedView {
        let composerHeight: CGFloat = 190
        let utilityHeight: CGFloat = 48
        let quickHeight: CGFloat = dismissible ? 52 : 0
        let gap: CGFloat = 12
        let totalHeight = composerHeight + gap + utilityHeight + (dismissible ? gap + quickHeight : 0)
        let bottom = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: totalHeight))

        let composer = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: composerHeight))
        composer.identifier = NSUserInterfaceItemIdentifier("lock-overlay-reply-composer")
        composer.wantsLayer = true
        composer.layer?.backgroundColor = Look.card.withAlphaComponent(0.96).cgColor
        composer.layer?.cornerRadius = 16
        composer.layer?.borderWidth = 1
        composer.layer?.borderColor = Look.hairline.cgColor
        bottom.addSubview(composer)

        let replyHeading = Look.label("Відповідь батькам", size: 12, weight: .semibold, color: Look.muted)
        replyHeading.frame = NSRect(x: 16, y: 8, width: 220, height: 16)
        composer.addSubview(replyHeading)

        let parent1 = FlatButton(title: "Опікун 1", kind: selectedRecipient == .parent1 ? .primary : .card,
                              size: NSSize(width: 128, height: 34), fontSize: 13, weight: .semibold, cornerRadius: 11)
        let parent2 = FlatButton(title: "Опікун 2", kind: selectedRecipient == .parent2 ? .primary : .card,
                               size: NSSize(width: 128, height: 34), fontSize: 13, weight: .semibold, cornerRadius: 11)
        parent1.identifier = NSUserInterfaceItemIdentifier("lock-overlay-recipient-parent1")
        parent2.identifier = NSUserInterfaceItemIdentifier("lock-overlay-recipient-parent2")
        parent1.frame = NSRect(x: 16, y: 28, width: 128, height: 34)
        parent2.frame = NSRect(x: 152, y: 28, width: 128, height: 34)
        parent1.onTap = { [weak self] in self?.selectRecipient(.parent1) }
        parent2.onTap = { [weak self] in self?.selectRecipient(.parent2) }
        composer.addSubview(parent1)
        composer.addSubview(parent2)
        recipientButtonPairs.append((parent1, parent2))

        let textScroll = NSScrollView(frame: NSRect(x: 16, y: 70, width: max(1, width - 32), height: 72))
        textScroll.borderType = .noBorder
        textScroll.drawsBackground = true
        textScroll.backgroundColor = Look.page
        textScroll.hasVerticalScroller = true
        textScroll.autohidesScrollers = true
        textScroll.wantsLayer = true
        textScroll.layer?.cornerRadius = 10
        textScroll.layer?.borderWidth = 1
        textScroll.layer?.borderColor = Look.hairline.cgColor
        let replyTextView = currentReplyTextView
        replyTextView.frame = NSRect(x: 0, y: 0, width: max(1, width - 60), height: 56)
        replyTextView.textContainer?.containerSize = NSSize(width: max(1, width - 60), height: 100_000)
        replyTextView.textContainer?.widthTracksTextView = true
        textScroll.documentView = replyTextView
        composer.addSubview(textScroll)
        replyTextViews.append(replyTextView)

        let status = Look.label(replyStatus, size: 11, color: replyStatusColor)
        status.frame = NSRect(x: 16, y: 153, width: max(120, width - 302), height: 22)
        status.lineBreakMode = .byTruncatingTail
        composer.addSubview(status)
        replyStatusLabels.append(status)

        let count = Look.label("\(replyText.count) / \(Self.maximumReplyLength)", size: 10, color: Look.muted)
        count.alignment = .right
        count.frame = NSRect(x: max(16, width - 280), y: 155, width: 94, height: 18)
        composer.addSubview(count)
        replyCounts.append(count)

        let send = FlatButton(title: replyIsSending ? "Зберігаємо…" : "Надіслати", kind: .primary,
                              size: NSSize(width: 160, height: 36), fontSize: 13,
                              weight: .semibold, cornerRadius: 11)
        send.identifier = NSUserInterfaceItemIdentifier("lock-overlay-reply-send")
        send.frame = NSRect(x: max(16, width - 176), y: 148, width: 160, height: 36)
        send.isEnabled = !replyIsSending && !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        send.onTap = { [weak self] in self?.sendTypedReply() }
        composer.addSubview(send)
        replySendButtons.append(send)

        let utilityRow = NSStackView()
        utilityRow.identifier = NSUserInterfaceItemIdentifier("lock-overlay-utility-actions")
        utilityRow.orientation = .horizontal
        utilityRow.alignment = .centerY
        utilityRow.distribution = .gravityAreas
        utilityRow.spacing = 12
        utilityRow.translatesAutoresizingMaskIntoConstraints = false
        let family = FlatButton(title: "Написати Опікуну 1 / Опікуну 2", kind: .card,
                                size: NSSize(width: 260, height: utilityHeight), fontSize: 14,
                                weight: .semibold, cornerRadius: 14)
        family.onTap = { [weak self] in self?.onOpenMessages?() }
        let routine = FlatButton(title: "Мій день · справи", kind: .quiet,
                                 size: NSSize(width: 230, height: utilityHeight), fontSize: 14,
                                 weight: .semibold, cornerRadius: 14)
        routine.onTap = { [weak self] in self?.onOpenRoutine?() }
        let study = FlatButton(title: "Відкрити завдання", kind: .quiet,
                               size: NSSize(width: 220, height: utilityHeight), fontSize: 14,
                               weight: .semibold, cornerRadius: 14)
        study.isHidden = !studyAvailable
        study.onTap = { [weak self] in self?.onOpenStudy?() }
        utilityRow.addArrangedSubview(family)
        utilityRow.addArrangedSubview(routine)
        utilityRow.addArrangedSubview(study)
        let utilityWidth: CGFloat = studyAvailable ? 734 : 502
        utilityRow.frame = NSRect(x: (width - utilityWidth) / 2,
                                  y: composerHeight + gap, width: utilityWidth, height: utilityHeight)
        bottom.addSubview(utilityRow)
        studyButtons.append(study)
        utilityRows.append(utilityRow)

        if dismissible {
            let replies = Self.quickReplies.map { text -> FlatButton in
                let button = FlatButton(title: text, kind: .card,
                                        size: NSSize(width: text == "Ще 5 хв" ? 150 : 136, height: quickHeight),
                                        fontSize: 15, weight: .medium, cornerRadius: 14)
                button.onTap = { [weak self] in self?.replyTapped(text) }
                return button
            }
            let read = FlatButton(title: "Прочитав", kind: .primary,
                                  size: NSSize(width: 190, height: quickHeight), fontSize: 17,
                                  weight: .semibold, cornerRadius: 14)
            read.onTap = { [weak self] in self?.dismissTapped() }
            let quickRow = NSStackView(views: replies + [read])
            quickRow.identifier = NSUserInterfaceItemIdentifier("lock-overlay-quick-actions")
            quickRow.orientation = .horizontal
            quickRow.alignment = .centerY
            quickRow.distribution = .gravityAreas
            quickRow.spacing = 12
            let quickWidth: CGFloat = 648
            quickRow.frame = NSRect(x: (width - quickWidth) / 2,
                                    y: composerHeight + gap + utilityHeight + gap,
                                    width: quickWidth, height: quickHeight)
            bottom.addSubview(quickRow)
        }

        return bottom
    }

    // The text view is created as part of the reader tuple before the bottom
    // controls are laid out; this accessor is set by makeWindow for each display.
    private var currentReplyTextView: NSTextView {
        guard let textView = pendingReplyTextView else {
            let fallback = LockReplyTextView(frame: .zero)
            fallback.delegate = self
            fallback.isRichText = false
            fallback.font = Look.font(14)
            fallback.textColor = Look.text
            fallback.drawsBackground = false
            fallback.textContainerInset = NSSize(width: 8, height: 7)
            fallback.string = replyText
            fallback.isEditable = !replyIsSending
            return fallback
        }
        return textView
    }
    private var pendingReplyTextView: NSTextView?

    private var replyStatusColor: NSColor { replyStatus.hasPrefix("Не збережено") ? Look.alert : Look.muted }

    private func selectRecipient(_ recipient: FamilyRecipient) {
        selectedRecipient = recipient
        updateRecipientAppearance()
    }

    private func updateRecipientAppearance() {
        for (parent1, parent2) in recipientButtonPairs {
            parent1.setSelectedAppearance(selectedRecipient == .parent1)
            parent2.setSelectedAppearance(selectedRecipient == .parent2)
        }
    }

    func textDidChange(_ notification: Notification) {
        guard let source = notification.object as? NSTextView else { return }
        var text = source.string
        if text.count > Self.maximumReplyLength { text = String(text.prefix(Self.maximumReplyLength)) }
        replyText = text
        replyStatus = ""
        for view in replyTextViews where view !== source {
            if view.string != text { view.string = text }
        }
        if source.string != text {
            let location = min(source.selectedRange().location, (text as NSString).length)
            source.string = text
            source.setSelectedRange(NSRange(location: location, length: 0))
        }
        refreshReplyChrome()
    }

    private func sendTypedReply() {
        guard !replyIsSending else { return }
        let text = replyText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= Self.maximumReplyLength else { return }
        guard let send = onTypedReply else {
            replyStatus = "Не збережено. Спробуй ще раз."
            refreshReplyChrome()
            return
        }

        let recipient = selectedRecipient
        let requestScope = currentReplyKey
        replyIsSending = true
        replyStatus = "Зберігаємо відповідь…"
        refreshReplyChrome()
        send(recipient, text) { [weak self] saved in
            DispatchQueue.main.async {
                guard let self = self, self.currentReplyKey == requestScope else { return }
                self.replyIsSending = false
                if saved {
                    if self.replyText == text {
                        self.replyText = ""
                        for view in self.replyTextViews { view.string = "" }
                    }
                    self.replyStatus = "Збережено на Mac. Telegram ще не підтверджено."
                } else {
                    self.replyStatus = "Не збережено. Текст лишився — спробуй ще раз."
                }
                self.refreshReplyChrome()
            }
        }
    }

    private func refreshReplyChrome() {
        for count in replyCounts { count.stringValue = "\(replyText.count) / \(Self.maximumReplyLength)" }
        for label in replyStatusLabels {
            label.stringValue = replyStatus
            label.textColor = replyStatusColor
        }
        for button in replySendButtons {
            button.title = replyIsSending ? "Зберігаємо…" : "Надіслати"
            button.isEnabled = !replyIsSending && !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        for view in replyTextViews { view.isEditable = !replyIsSending }
        updateRecipientAppearance()
    }

    private func resetReplyComposer() {
        selectedRecipient = .parent1
        replyText = ""
        replyStatus = ""
        replyIsSending = false
        replyTextViews.removeAll()
        replySendButtons.removeAll()
        replyCounts.removeAll()
        replyStatusLabels.removeAll()
        recipientButtonPairs.removeAll()
        studyButtons.removeAll()
        utilityRows.removeAll()
        pendingReplyTextView = nil
    }

    private static func readerFontSize(for text: String) -> CGFloat {
        switch text.count {
        case 0..<90: return 44
        case 90..<220: return 36
        case 220..<420: return 29
        case 420..<650: return 24
        default: return 20
        }
    }

    private func dismissTapped() {
        onChildDismiss?()
    }

    // Send the quick reply first, then close the message (existing behavior).
    private func replyTapped(_ text: String) {
        onReply?(text)
        onChildDismiss?()
    }

    private func tearDown() {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        replyTextViews.removeAll()
        replySendButtons.removeAll()
        replyCounts.removeAll()
        replyStatusLabels.removeAll()
        recipientButtonPairs.removeAll()
        studyButtons.removeAll()
        utilityRows.removeAll()
        pendingReplyTextView = nil
        NSApp.presentationOptions = []
    }

#if LOCK_READER_QA
    /// Construct a real native overlay at a synthetic size for UI smoke tests.
    func qaPresent(text: String, dismissible: Bool, size: NSSize) -> NSWindow? {
        tearDown()
        resetReplyComposer()
        currentReplyKey = dismissible ? "message:\(text)" : "locked:\(text)"
        current = dismissible ? .message(text: text) : .locked(text: text)
        currentStyle = .none
        NSApp.presentationOptions = []
        let frame = NSRect(origin: .zero, size: size)
        let window = makeWindow(in: frame, text: text, dismissible: dismissible, style: .none)
        windows.append(window)
        return window
    }
#endif
}

private final class LockOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class LockReplyTextView: NSTextView {}

private extension FlatButton {
    func setSelectedAppearance(_ selected: Bool) {
        layer?.backgroundColor = (selected ? Look.amber : Look.card).cgColor
        layer?.borderColor = Look.hairline.cgColor
        layer?.borderWidth = selected ? 0 : 1
        // Keep text legible in both selected and unselected recipient states.
        subviews.compactMap { $0 as? NSTextField }.first?.textColor = selected ? Look.page : Look.text
    }
}
#endif
