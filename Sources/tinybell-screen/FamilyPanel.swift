#if canImport(AppKit)
import AppKit
import TinyBellCore

/// The child's compact family conversation and its persistent menu-bar entry.
/// The screen agent supplies fresh daemon / relay state through `update` and
/// owns the send, read, call, and time-request transport through these closures.
final class FamilyPanel: NSObject, NSTextViewDelegate {
    enum Connection: Equatable {
        case unknown
        case connected
        case offline
    }

    enum Call: Equatable {
        case ready
        case busy
        case unavailable(String)
    }

    enum SendResult {
        case savedOnMac
        case failed(String)
    }

    private struct PendingSendKey: Hashable {
        let recipient: FamilyRecipient
        let text: String
    }

    var onSend: ((String, FamilyRecipient, String, @escaping (SendResult) -> Void) -> Void)?
    var onRead: ((String, FamilyRecipient, @escaping (Bool) -> Void) -> Void)?
    var onDraft: ((FamilyRecipient, String) -> Void)?
    var onCall: (() -> Void)?
    var onAskTime: (() -> Void)?
    var onRetry: ((String, FamilyRecipient, String) -> Void)?

    static let maximumMessageLength = 2_000

    private static let panelSize = NSSize(width: 400, height: 608)
    private static let panelLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)

    private let statusItem: NSStatusItem
    private let panel: FamilyConversationWindow
    private let rootView: FlippedView
    private let connectionLabel = Look.label("Перевіряємо зв’язок…", size: 12, color: Look.muted)
    private let lockLabel = Look.label("Доступний", size: 12, color: Look.muted)
    private let unreadLabel = Look.label("", size: 12, weight: .semibold, color: Look.amber)
    private let closeButton = FlatButton(title: "×", kind: .quiet, size: NSSize(width: 32, height: 32),
                                         fontSize: 23, weight: .regular, cornerRadius: 16)
    private var parent1Button: FlatButton!
    private var parent2Button: FlatButton!
    private let messagesScroll = NSScrollView(frame: NSRect(x: 14, y: 128, width: 372, height: 270))
    private let composerScroll = NSScrollView(frame: NSRect(x: 14, y: 473, width: 372, height: 66))
    private let composer = FamilyComposeTextView(frame: NSRect(x: 0, y: 0, width: 356, height: 56))
    private let characterCount = Look.label("0 / 2000", size: 11, color: Look.muted)
    private let sendButton = FlatButton(title: "Надіслати", kind: .primary, size: NSSize(width: 372, height: 40),
                                        fontSize: 15, weight: .semibold, cornerRadius: 12)
    private let callButton = FlatButton(title: "Подзвонити", kind: .card, size: NSSize(width: 180, height: 36),
                                        fontSize: 13, weight: .semibold, cornerRadius: 12)
    private let askTimeButton = FlatButton(title: "Попросити ще часу", kind: .card,
                                           size: NSSize(width: 180, height: 36),
                                           fontSize: 13, weight: .semibold, cornerRadius: 12)

    private var selectedRecipient: FamilyRecipient = .parent1
    private var connection: Connection = .unknown
    private var serviceProblem: String?
    private var pendingCount = 0
    private var unreadCount = 0
    private var isLocked = false
    private var lockReason: String?
    private var hasSnapshot = false
    private var lastContact: Date?
    private var messages: [FamilyMessage] = []
    private var messageFingerprint: [String] = []
    private var drafts: [String: String] = ["parent1": "", "parent2": ""]
    private var locallyEditedDrafts: Set<String> = []
    private var draftWorkItem: DispatchWorkItem?
    private var call: Call = .unavailable("Немає зв’язку")
    private var askPending = false
    private var sendInProgress = false
    private var pendingSendIDs: [PendingSendKey: String] = [:]
    private var readInFlight: Set<String> = []
    private var readAccepted: Set<String> = []

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        panel = FamilyConversationWindow(size: FamilyPanel.panelSize)
        rootView = FlippedView(frame: NSRect(origin: .zero, size: FamilyPanel.panelSize))
        super.init()
        configurePanel()
        configureStatusItem()
    }

    var isOpen: Bool { panel.isVisible }

    /// Apply the latest authoritative state. `drafts` is keyed by `parent1` and
    /// `parent2`, matching the daemon's private per-recipient draft map.
    func update(connection: Connection,
                pendingCount: Int,
                unreadCount: Int,
                locked: Bool,
                lockReason: String?,
                lastContact: Date?,
                messages: [FamilyMessage]?,
                drafts incomingDrafts: [String: String]?,
                call: Call,
                askPending: Bool,
                serviceProblem: String? = nil) {
        self.connection = connection
        self.serviceProblem = serviceProblem
        self.pendingCount = max(0, pendingCount)
        self.unreadCount = max(0, unreadCount)
        self.isLocked = locked
        self.lockReason = lockReason
        self.hasSnapshot = true
        self.lastContact = lastContact
        self.call = call
        self.askPending = askPending

        if let incomingDrafts = incomingDrafts {
            for recipientKey in ["parent1", "parent2"] {
                let serverText = incomingDrafts[recipientKey] ?? ""
                if locallyEditedDrafts.contains(recipientKey) {
                    if drafts[recipientKey] == serverText {
                        locallyEditedDrafts.remove(recipientKey)
                    }
                } else {
                    drafts[recipientKey] = Self.clampDraft(serverText)
                }
            }
            syncComposerFromDraft()
        }

        let newMessages = messages ?? []
        let newFingerprint = newMessages.map(Self.fingerprint)
        if newFingerprint != messageFingerprint {
            self.messages = newMessages
            messageFingerprint = newFingerprint
            refreshTranscript()
        } else {
            // A read receipt may arrive without any other visible row change.
            self.messages = newMessages
        }
        for message in newMessages where message.status == .read {
            readInFlight.remove(message.id)
            readAccepted.remove(message.id)
        }

        if panel.isVisible {
            panel.level = locked ? Self.panelLevel : .statusBar
            requestReadForVisibleMessages()
        }
        refreshHeader()
        refreshRecipientButtons()
        refreshActions()
    }

    /// Open the card without changing or dismissing the lock overlay.
    func open() {
        saveDraftNow(for: selectedRecipient)
        panel.level = isLocked ? Self.panelLevel : .statusBar
        placePanel()
        refreshHeader()
        refreshRecipientButtons()
        refreshTranscript()
        refreshActions()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        requestReadForVisibleMessages()
    }

    /// Hide only this card. Draft text remains in the screen agent and is also
    /// sent to the daemon before the window closes.
    func close() {
        saveDraftNow(for: selectedRecipient)
        panel.orderOut(nil)
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(statusItemTapped)
        button.toolTip = "tinyBell · відкривати сімейні повідомлення"
        statusItem.length = 34
        refreshStatusItem()
    }

    @objc private func statusItemTapped() {
        isOpen ? close() : open()
    }

    private func configurePanel() {
        panel.delegate = self
        panel.contentView = rootView
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = Look.page.withAlphaComponent(0.985).cgColor
        rootView.layer?.cornerRadius = 18
        rootView.layer?.masksToBounds = true
        rootView.layer?.borderWidth = 1
        rootView.layer?.borderColor = Look.hairline.cgColor

        let title = Look.label("tinyBell", size: 16, weight: .semibold)
        title.frame = NSRect(x: 14, y: 12, width: 100, height: 20)
        rootView.addSubview(title)

        unreadLabel.alignment = .right
        unreadLabel.frame = NSRect(x: 132, y: 14, width: 210, height: 18)
        rootView.addSubview(unreadLabel)

        closeButton.spokenLabel = "Закрити повідомлення"
        closeButton.frame = NSRect(x: 354, y: 7, width: 32, height: 32)
        closeButton.onTap = { [weak self] in self?.close() }
        rootView.addSubview(closeButton)

        connectionLabel.frame = NSRect(x: 14, y: 38, width: 360, height: 17)
        rootView.addSubview(connectionLabel)
        lockLabel.frame = NSRect(x: 14, y: 56, width: 360, height: 17)
        rootView.addSubview(lockLabel)

        let recipientTabs = FlippedView(frame: NSRect(x: 14, y: 80, width: 372, height: 38))
        recipientTabs.identifier = NSUserInterfaceItemIdentifier("family-recipient-tabs")
        rootView.addSubview(recipientTabs)
        buildRecipientButtons(in: recipientTabs)

        messagesScroll.borderType = .noBorder
        messagesScroll.drawsBackground = false
        messagesScroll.hasVerticalScroller = true
        messagesScroll.autohidesScrollers = true
        rootView.addSubview(messagesScroll)

        let actions = FlippedView(frame: NSRect(x: 14, y: 409, width: 372, height: 36))
        callButton.frame = NSRect(x: 0, y: 0, width: 180, height: 36)
        callButton.onTap = { [weak self] in self?.onCall?() }
        actions.addSubview(callButton)
        askTimeButton.frame = NSRect(x: 192, y: 0, width: 180, height: 36)
        askTimeButton.onTap = { [weak self] in self?.onAskTime?() }
        actions.addSubview(askTimeButton)
        rootView.addSubview(actions)

        let composeHeading = Look.label("Напиши повідомлення…", size: 12, color: Look.muted)
        composeHeading.frame = NSRect(x: 14, y: 452, width: 230, height: 17)
        rootView.addSubview(composeHeading)

        composerScroll.borderType = .noBorder
        composerScroll.drawsBackground = true
        composerScroll.backgroundColor = Look.card
        composerScroll.hasVerticalScroller = true
        composerScroll.autohidesScrollers = true
        composerScroll.wantsLayer = true
        composerScroll.layer?.cornerRadius = 12
        composerScroll.layer?.borderWidth = 1
        composerScroll.layer?.borderColor = Look.hairline.cgColor
        composer.isRichText = false
        composer.importsGraphics = false
        composer.isVerticallyResizable = true
        composer.isHorizontallyResizable = false
        composer.minSize = NSSize(width: 0, height: 56)
        composer.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: 100_000)
        composer.autoresizingMask = [.width]
        composer.textContainer?.containerSize = NSSize(width: 356, height: 100_000)
        composer.textContainer?.widthTracksTextView = true
        composer.font = Look.font(14)
        composer.textColor = Look.text
        composer.insertionPointColor = Look.text
        composer.drawsBackground = false
        composer.textContainerInset = NSSize(width: 8, height: 7)
        composer.delegate = self
        composer.onReturn = { [weak self] in self?.sendCurrentDraft() }
        composerScroll.documentView = composer
        rootView.addSubview(composerScroll)

        characterCount.alignment = .right
        characterCount.frame = NSRect(x: 200, y: 543, width: 186, height: 16)
        rootView.addSubview(characterCount)

        sendButton.frame = NSRect(x: 14, y: 557, width: 372, height: 40)
        sendButton.onTap = { [weak self] in self?.sendCurrentDraft() }
        rootView.addSubview(sendButton)

        refreshTranscript()
        refreshActions()
    }

    private func buildRecipientButtons(in tabs: NSView) {
        parent1Button = FlatButton(title: "Опікуну 1", kind: selectedRecipient == .parent1 ? .primary : .card,
                                size: NSSize(width: 180, height: 38), fontSize: 14, weight: .semibold,
                                cornerRadius: 12)
        parent1Button.frame = NSRect(x: 0, y: 0, width: 180, height: 38)
        parent1Button.onTap = { [weak self] in self?.select(.parent1) }
        tabs.addSubview(parent1Button)

        parent2Button = FlatButton(title: "Опікуну 2", kind: selectedRecipient == .parent2 ? .primary : .card,
                                 size: NSSize(width: 180, height: 38), fontSize: 14, weight: .semibold,
                                 cornerRadius: 12)
        parent2Button.frame = NSRect(x: 192, y: 0, width: 180, height: 38)
        parent2Button.onTap = { [weak self] in self?.select(.parent2) }
        tabs.addSubview(parent2Button)
    }

    private func refreshRecipientButtons() {
        parent1Button?.removeFromSuperview()
        parent2Button?.removeFromSuperview()
        guard let tabs = rootView.subviews.first(where: {
            $0.identifier == NSUserInterfaceItemIdentifier("family-recipient-tabs")
        }) else { return }
        buildRecipientButtons(in: tabs)
    }

    private func select(_ recipient: FamilyRecipient) {
        guard recipient != selectedRecipient else { return }
        saveDraftNow(for: selectedRecipient)
        selectedRecipient = recipient
        syncComposerFromDraft()
        refreshRecipientButtons()
        refreshTranscript()
        requestReadForVisibleMessages()
    }

    private func syncComposerFromDraft() {
        let key = Self.key(for: selectedRecipient)
        let text = drafts[key] ?? ""
        if composer.string != text {
            composer.string = text
            updateCharacterCount()
        }
    }

    private func refreshHeader() {
        connectionLabel.stringValue = connectionText
        connectionLabel.textColor = Look.muted
        if !hasSnapshot {
            lockLabel.stringValue = "Стан ще не підтверджено"
        } else {
            lockLabel.stringValue = isLocked
                ? "Заблоковано" + (lockReason?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                                    ? " · \(lockReason!)" : "")
                : "Доступний"
        }
        unreadLabel.stringValue = unreadCount == 0 ? "" : "\(unreadCount) непрочитані"
        panel.title = "tinyBell · \(connectionText)"
        refreshStatusItem()
    }

    private var connectionText: String {
        if let problem = serviceProblem { return problem }
        switch connection {
        case .unknown: return "Перевіряємо зв’язок…"
        case .offline:
            return pendingCount > 0 ? "Немає зв’язку · Є недоставлені" : "Немає зв’язку"
        case .connected:
            return pendingCount > 0 ? "Є недоставлені" : "Зв’язок працює"
        }
    }

    private func refreshStatusItem() {
        guard let button = statusItem.button else { return }
        let color: NSColor
        if isLocked {
            color = Look.alert
        } else if connection != .connected || pendingCount > 0 || serviceProblem != nil {
            color = Look.amber
        } else {
            color = NSColor.systemGreen
        }
        let glyph = isLocked ? "🔒" : "🔔"
        let title = NSMutableAttributedString(string: "●", attributes: [
            .font: NSFont.systemFont(ofSize: 8, weight: .bold),
            .foregroundColor: color,
        ])
        title.append(NSAttributedString(string: " \(glyph)", attributes: [
            .font: NSFont.systemFont(ofSize: 13),
        ]))
        button.attributedTitle = title
        let lockText: String
        if !hasSnapshot {
            lockText = "Стан перевіряється"
        } else {
            lockText = isLocked ? "Заблоковано" + (lockReason.map { ": \($0)" } ?? "") : "Доступний"
        }
        let unreadText = unreadCount == 0 ? "" : "; \(unreadCount) непрочитані"
        let contactText = lastContact.map { "; останній контакт \(Self.timeString($0))" } ?? "; контакту ще не було"
        button.toolTip = "tinyBell · \(connectionText) · \(lockText)\(unreadText) · \(pendingCount) недоставлених\(contactText)"
        button.setAccessibilityLabel("tinyBell. \(lockText). \(connectionText)\(unreadText)")
    }

    private func refreshActions() {
        switch call {
        case .ready:
            callButton.title = "Подзвонити Опікуну 1"
            callButton.isEnabled = true
        case .busy:
            callButton.title = "Розмова триває"
            callButton.isEnabled = false
        case .unavailable(let reason):
            callButton.title = reason
            callButton.isEnabled = false
        }
        askTimeButton.title = askPending ? "Запит на розгляді" : "Попросити ще часу"
        askTimeButton.isEnabled = !askPending
    }

    private func refreshTranscript() {
        let visible = messages.filter { $0.recipient == selectedRecipient }.suffix(40)
        let width: CGFloat = 356
        let document = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        let rows = Array(visible)
        if rows.isEmpty {
            let empty = Look.label("Повідомлень ще немає", size: 13, color: Look.muted)
            empty.alignment = .center
            empty.frame = NSRect(x: 0, y: 18, width: width, height: 24)
            document.addSubview(empty)
            document.frame.size.height = 60
        } else {
            var y: CGFloat = 0
            for message in rows {
                let row = FamilyMessageBubble(message: message, width: width) { [weak self] in
                    self?.onRetry?(message.id, message.recipient, message.text)
                }
                row.frame.origin = NSPoint(x: 0, y: y)
                document.addSubview(row)
                y += row.frame.height + 8
            }
            document.frame.size.height = max(24, y)
        }
        messagesScroll.documentView = document
        DispatchQueue.main.async { [weak self, weak document] in
            guard let self = self, let document = document else { return }
            let maxY = max(0, document.frame.height - self.messagesScroll.contentView.bounds.height)
            self.messagesScroll.contentView.scroll(to: NSPoint(x: 0, y: maxY))
            self.messagesScroll.reflectScrolledClipView(self.messagesScroll.contentView)
        }
    }

    func textDidChange(_ notification: Notification) {
        let limited = Self.clampDraft(composer.string)
        if limited != composer.string {
            let selection = composer.selectedRange()
            composer.string = limited
            composer.setSelectedRange(NSRange(location: min(selection.location, (limited as NSString).length), length: 0))
        }
        let key = Self.key(for: selectedRecipient)
        drafts[key] = composer.string
        locallyEditedDrafts.insert(key)
        updateCharacterCount()
        scheduleDraftPersistence(for: selectedRecipient)
    }

    private func updateCharacterCount() {
        characterCount.stringValue = "\(composer.string.count) / \(Self.maximumMessageLength)"
        sendButton.isEnabled = !sendInProgress && !composer.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func sendCurrentDraft() {
        guard !sendInProgress else { return }
        let text = composer.string
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= Self.maximumMessageLength else { return }
        guard let onSend = onSend else {
            setSendFailure("Повідомлення не збережено. Спробуй ще раз.")
            return
        }

        commitScheduledDraft(for: selectedRecipient)
        sendInProgress = true
        updateCharacterCount()
        let recipient = selectedRecipient
        let pendingKey = PendingSendKey(recipient: recipient, text: text)
        let messageID: String
        if let existingID = pendingSendIDs[pendingKey] {
            messageID = existingID
        } else {
            let newID = UUID().uuidString
            pendingSendIDs[pendingKey] = newID
            messageID = newID
        }
        onSend(messageID, recipient, text) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.sendInProgress = false
                switch result {
                case .savedOnMac:
                    // The daemon's acknowledgement means local durable storage;
                    // Telegram delivery is shown only from a later message status.
                    if self.pendingSendIDs[pendingKey] == messageID {
                        self.pendingSendIDs.removeValue(forKey: pendingKey)
                    }
                    let key = Self.key(for: recipient)
                    if self.drafts[key] == text {
                        self.drafts[key] = ""
                        self.locallyEditedDrafts.insert(key)
                        if self.selectedRecipient == recipient { self.composer.string = "" }
                        self.onDraft?(recipient, "")
                    }
                    self.refreshHeader()
                    self.updateCharacterCount()
                case .failed(let error):
                    self.setSendFailure(error)
                }
            }
        }
    }

    private func setSendFailure(_ reason: String) {
        connectionLabel.stringValue = "Помилка збереження: \(reason)"
        connectionLabel.textColor = Look.alert
        updateCharacterCount()
    }

    private func scheduleDraftPersistence(for recipient: FamilyRecipient) {
        draftWorkItem?.cancel()
        let key = Self.key(for: recipient)
        let text = drafts[key] ?? ""
        let work = DispatchWorkItem { [weak self] in
            self?.onDraft?(recipient, text)
        }
        draftWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func commitScheduledDraft(for recipient: FamilyRecipient) {
        draftWorkItem?.cancel()
        draftWorkItem = nil
        onDraft?(recipient, drafts[Self.key(for: recipient)] ?? "")
    }

    private func saveDraftNow(for recipient: FamilyRecipient) {
        drafts[Self.key(for: recipient)] = composer.string
        commitScheduledDraft(for: recipient)
    }

    private func requestReadForVisibleMessages() {
        guard panel.isVisible, let onRead = onRead else { return }
        for message in messages where message.recipient == selectedRecipient &&
            message.direction == .incoming && message.status != .read {
            guard !readInFlight.contains(message.id), !readAccepted.contains(message.id) else { continue }
            readInFlight.insert(message.id)
            onRead(message.id, message.recipient) { [weak self] accepted in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.readInFlight.remove(message.id)
                    if accepted { self.readAccepted.insert(message.id) }
                }
            }
        }
    }

    private func placePanel() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let area = screen.visibleFrame
        var frame = NSRect(x: area.maxX - panel.frame.width - 14,
                           y: area.minY + 14,
                           width: panel.frame.width,
                           height: panel.frame.height)
        if frame.minX < area.minX { frame.origin.x = area.minX }
        if frame.maxY > area.maxY { frame.origin.y = area.maxY - frame.height }
        panel.setFrame(frame, display: true)
    }

    private static func key(for recipient: FamilyRecipient) -> String {
        switch recipient {
        case .parent1: return "parent1"
        case .parent2: return "parent2"
        }
    }

    private static func clampDraft(_ text: String) -> String {
        String(text.prefix(maximumMessageLength))
    }

    private static func fingerprint(_ message: FamilyMessage) -> String {
        let direction = message.direction == .incoming ? "incoming" : "outgoing"
        let status: String
        switch message.status {
        case .pending: status = "pending"
        case .deliveredToTelegram: status = "telegram"
        case .deliveredToMac: status = "mac"
        case .read: status = "read"
        case .failed: status = "failed"
        }
        return [message.id, key(for: message.recipient), direction, message.text,
                String(message.createdAt.timeIntervalSince1970), status].joined(separator: "\u{1f}")
    }

    fileprivate static func timeString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "uk_UA")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

extension FamilyPanel: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        saveDraftNow(for: selectedRecipient)
    }
}

private final class FamilyConversationWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    }
}

private final class FamilyComposeTextView: NSTextView {
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        guard event.keyCode == 36 || event.keyCode == 76,
              !event.modifierFlags.contains(.shift),
              !hasMarkedText() else {
            super.keyDown(with: event)
            return
        }
        onReturn?()
    }
}

private final class FamilyMessageBubble: FlippedView {
    init(message: FamilyMessage, width: CGFloat, retry: @escaping () -> Void) {
        let horizontalPadding: CGFloat = 12
        let bodyWidth = width - 2 * horizontalPadding
        let bodyFont = Look.font(13)
        let textSize = (message.text as NSString).boundingRect(
            with: NSSize(width: bodyWidth, height: 100_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: bodyFont]
        ).size
        let bodyHeight = max(18, ceil(textSize.height))
        let hasRetry = message.direction == .outgoing && message.status == .failed
        let height = 10 + 17 + 6 + bodyHeight + 8 + 22 + 10
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        wantsLayer = true
        layer?.backgroundColor = Look.card.cgColor
        layer?.cornerRadius = 12

        let sender: String
        if message.direction == .incoming {
            sender = message.recipient.displayName
        } else {
            sender = "Ви"
        }
        let header = Look.label("\(sender) · \(FamilyPanel.timeString(message.createdAt))",
                                size: 11, weight: .semibold, color: Look.muted)
        header.frame = NSRect(x: horizontalPadding, y: 8, width: bodyWidth, height: 17)
        addSubview(header)

        let body = NSTextField(wrappingLabelWithString: message.text)
        body.font = bodyFont
        body.textColor = Look.text
        body.drawsBackground = false
        body.isBezeled = false
        body.isEditable = false
        body.isSelectable = true
        body.lineBreakMode = .byWordWrapping
        body.maximumNumberOfLines = 0
        body.cell?.wraps = true
        body.frame = NSRect(x: horizontalPadding, y: 31, width: bodyWidth, height: bodyHeight)
        addSubview(body)

        let status = Look.label(Self.statusText(message.status), size: 10, color: Look.muted)
        status.frame = NSRect(x: horizontalPadding, y: height - 26,
                              width: hasRetry ? bodyWidth - 92 : bodyWidth, height: 16)
        addSubview(status)
        if hasRetry {
            let button = FlatButton(title: "Повторити", kind: .quiet, size: NSSize(width: 88, height: 24),
                                    fontSize: 11, weight: .semibold, cornerRadius: 8)
            button.frame = NSRect(x: width - 100, y: height - 29, width: 88, height: 24)
            button.onTap = retry
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { fatalError("FamilyMessageBubble is built in code") }

    private static func statusText(_ status: FamilyMessageStatus) -> String {
        switch status {
        case .pending: return "Збережено на Маку · очікує на доставку"
        case .deliveredToTelegram: return "Доставлено в Telegram"
        case .deliveredToMac: return "Доставлено на Мак"
        case .read: return "Прочитано в tinyBell"
        case .failed: return "Помилка доставки"
        }
    }
}
#endif
