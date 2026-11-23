import UIKit

private final class Keycap: UIButton {
    var restColor = UIColor.secondarySystemGroupedBackground
    var highlightChanged: ((Keycap) -> Void)?
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard let row = superview as? UIStackView, let keys = row.superview as? TypingKeys else {
            return super.point(inside: point, with: event)
        }
        return bounds.insetBy(dx: -row.spacing / 2, dy: -keys.spacing / 2).contains(point)
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            backgroundColor = isHighlighted ? .systemGray2 : restColor
            layer.shadowOpacity = isHighlighted ? 0 : 0.22
            highlightChanged?(self)
        }
    }
}

/// The typing surface is independent of the ring transport and can be used offline.
final class TypingKeys: UIStackView {
    var insert: (String) -> Void = { _ in }
    var backspace: () -> Void = {}
    var moveCursor: (Int) -> Void = { _ in }
    private var cursorOriginX: CGFloat = 0
    private var movingCursor = false
    private enum Page { case letters, numbers, symbols }
    private enum Shift { case lower, upper, locked }
    private var page = Page.letters
    private var shift = Shift.lower
    private var lastShiftTap = 0.0
    private var letters: [(String, UIButton)] = []
    private weak var middleLetterRow: UIStackView?
    private var shiftButton: UIButton?
    private var returnButton: UIButton?
    var showsCharacterPreviews = true
    private let preview = UILabel()
    private weak var previewKey: UIButton?
    private var repeatDelete: Timer?
    private var returnKeyType = UIReturnKeyType.default

    override init(frame: CGRect) {
        super.init(frame: frame)
        axis = .vertical
        distribution = .fillEqually
        spacing = 7
        preview.backgroundColor = .secondarySystemGroupedBackground
        preview.textColor = .label
        preview.font = .systemFont(ofSize: 31)
        preview.textAlignment = .center
        preview.layer.cornerRadius = 7
        preview.layer.masksToBounds = true
        preview.isUserInteractionEnabled = false
        preview.isAccessibilityElement = false
        preview.isHidden = true
        build()
        addSubview(preview)
    }

    required init(coder: NSCoder) { fatalError("Programmatic keyboard") }

    // The visual gutters belong to the nearest key. Keep the indented ends of
    // the middle row empty and leave the toolbar and system keyboard area alone.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        guard hit != nil, !(hit is UIControl), !isHidden, bounds.contains(point) else { return hit }
        var nearest: UIButton?
        var minimum = CGFloat.infinity
        for case let row as UIStackView in arrangedSubviews {
            for case let button as UIButton in row.arrangedSubviews {
                let rect = button.convert(button.bounds, to: self)
                guard rect.insetBy(dx: -row.spacing / 2, dy: -spacing / 2).contains(point) else { continue }
                let distance = hypot(point.x - rect.midX, point.y - rect.midY)
                if distance < minimum { nearest = button; minimum = distance }
            }
        }
        return nearest ?? hit
    }

    func reset(for proxy: UITextDocumentProxy) {
        stopDeleting()
        lastShiftTap = 0
        let next: Page
        switch proxy.keyboardType {
        case .numberPad, .decimalPad, .numbersAndPunctuation, .phonePad: next = .numbers
        default: next = .letters
        }
        if shift != .lower { shift = .lower; updateLetters() }
        if page != next { switchPage(next) }
        followContext(proxy)
    }

    func followContext(_ proxy: UITextDocumentProxy) {
        let nextReturn = proxy.returnKeyType ?? .default
        if nextReturn != returnKeyType { returnKeyType = nextReturn; updateReturn() }
        applyCase(before: proxy.documentContextBeforeInput ?? "", capitalization: proxy.autocapitalizationType)
    }

    func applyCase(before: String, capitalization: UITextAutocapitalizationType?) {
        guard shift != .locked else { return }
        let capitalize: Bool
        switch capitalization {
        case .allCharacters: capitalize = true
        case .words: capitalize = before.last?.isWhitespace ?? true
        case .sentences:
            let followsSentence = before.last(where: { !$0.isWhitespace }).map { ".!?".contains($0) } ?? true
            capitalize = before.isEmpty || before.last == "\n" ||
                (before.last?.isWhitespace == true && followsSentence)
        default: capitalize = false
        }
        let next: Shift = capitalize ? .upper : .lower
        guard next != shift else { return }
        shift = next
        updateLetters()
    }

    private func key(_ title: String, icon: String? = nil, modifier: Bool = false, action: @escaping () -> Void) -> Keycap {
        let button = Keycap(type: .custom)
        button.tintColor = .label
        button.restColor = modifier ? .systemGray4 : .secondarySystemGroupedBackground
        button.backgroundColor = button.restColor
        button.setTitleColor(.label, for: .normal)
        button.addAction(UIAction { _ in UIDevice.current.playInputClick() }, for: .touchDown)
        button.layer.cornerRadius = 6
        button.layer.cornerCurve = .continuous
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.22
        button.layer.shadowOffset = CGSize(width: 0, height: 1)
        button.layer.shadowRadius = 0
        button.titleLabel?.font = .systemFont(ofSize: modifier ? 16 : 22)
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let icon {
            button.setImage(UIImage(systemName: icon), for: .normal)
        } else { button.setTitle(title, for: .normal) }
        button.accessibilityLabel = title
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    private func row(_ buttons: [UIButton], inset: CGFloat = 0) -> UIStackView {
        let row = UIStackView(arrangedSubviews: buttons)
        row.distribution = .fillEqually
        row.spacing = 4
        row.layoutMargins = UIEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
        row.isLayoutMarginsRelativeArrangement = inset > 0
        addArrangedSubview(row)
        return row
    }

    override func layoutSubviews() {
        if let middleLetterRow {
            // Half a key pitch centers nine equal-width keys under the ten above.
            let inset = (bounds.width + middleLetterRow.spacing) / 20
            if middleLetterRow.layoutMargins.left != inset {
                middleLetterRow.layoutMargins = UIEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
            }
        }
        super.layoutSubviews()
    }

    private func character(_ value: String) -> UIButton {
        let button = key(value) { [weak self] in
            guard let self else { return }
            let output = self.page == .letters && self.shift != .lower ? value.uppercased() : value
            self.lastShiftTap = 0
            self.insert(output)
        }
        button.highlightChanged = { [weak self] key in self?.showPress(key) }
        if page == .letters { letters.append((value, button)) }
        return button
    }

    private func showPress(_ key: Keycap) {
        guard showsCharacterPreviews, key.isHighlighted else {
            if previewKey === key { preview.isHidden = true; previewKey = nil }
            return
        }
        previewKey = key
        let rect = key.convert(key.bounds, to: self)
        let width = max(42, rect.width + 8)
        preview.frame = CGRect(x: min(max(0, rect.midX - width / 2), bounds.width - width),
                               y: rect.minY - 39, width: width, height: 40)
        preview.text = key.currentTitle
        preview.isHidden = false
        bringSubviewToFront(preview)
    }

    private func switchPage(_ next: Page) {
        page = next
        lastShiftTap = 0
        build()
    }

    private func build() {
        preview.isHidden = true
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        letters.removeAll()
        shiftButton = nil
        let upper: [String], middle: [String], lower: [String]
        let left: UIButton
        switch page {
        case .letters:
            upper = Array("qwertyuiop").map(String.init)
            middle = Array("asdfghjkl").map(String.init)
            lower = Array("zxcvbnm").map(String.init)
            left = key("Shift", icon: "shift", modifier: true) { [weak self] in self?.tapShift() }
            shiftButton = left
        case .numbers:
            upper = Array("1234567890").map(String.init)
            middle = ["-", "/", ":", ";", "(", ")", "$", "&", "@", "\""]
            lower = [".", ",", "?", "!", "'"]
            left = key("#+=", modifier: true) { [weak self] in self?.switchPage(.symbols) }
        case .symbols:
            upper = ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="]
            middle = ["_", "\\", "|", "~", "<", ">", "€", "£", "¥", "•"]
            lower = [".", ",", "?", "!", "'"]
            left = key("123", modifier: true) { [weak self] in self?.switchPage(.numbers) }
        }
        let topRow = row(upper.map(character))
        let middleRow = row(middle.map(character), inset: page == .letters ? 1 : 0)
        middleLetterRow = page == .letters ? middleRow : nil
        let delete = key("Delete", icon: "delete.left", modifier: true) { [weak self] in self?.backspace() }
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(holdDelete(_:)))
        hold.minimumPressDuration = 0.38
        delete.addGestureRecognizer(hold)
        let lowerKeys = lower.map(character)
        let lowerRow = row([left] + lowerKeys + [delete])
        if page == .letters, let letter = topRow.arrangedSubviews.first {
            lowerRow.distribution = .fill
            for key in lowerKeys { key.widthAnchor.constraint(equalTo: letter.widthAnchor).isActive = true }
            left.widthAnchor.constraint(equalTo: delete.widthAnchor).isActive = true
        }

        let mode = key(page == .letters ? "123" : "ABC", modifier: true) { [weak self] in
            guard let self else { return }
            self.switchPage(self.page == .letters ? .numbers : .letters)
        }
        let space = key("space") { [weak self] in self?.insert(" ") }
        space.titleLabel?.font = .systemFont(ofSize: 16)
        space.accessibilityHint = "Hold and slide to move the cursor"
        let trackpad = UILongPressGestureRecognizer(target: self, action: #selector(trackCursor(_:)))
        trackpad.minimumPressDuration = 0.35
        trackpad.cancelsTouchesInView = true
        space.addGestureRecognizer(trackpad)
        let enter = key("return", modifier: true) { [weak self] in self?.insert("\n") }
        returnButton = enter
        let bottom = row([mode, space, enter])
        bottom.distribution = .fill
        mode.widthAnchor.constraint(equalTo: bottom.widthAnchor, multiplier: 0.20).isActive = true
        enter.widthAnchor.constraint(equalTo: bottom.widthAnchor, multiplier: 0.24).isActive = true
        updateLetters()
        updateReturn()
    }

    private func tapShift() {
        let now = ProcessInfo.processInfo.systemUptime
        if lastShiftTap > 0 && now - lastShiftTap < 0.4 {
            shift = .locked
            lastShiftTap = 0
        } else {
            shift = shift == .lower ? .upper : .lower
            lastShiftTap = now
        }
        updateLetters()
    }

    private func updateLetters() {
        for (lower, button) in letters {
            let title = shift == .lower ? lower : lower.uppercased()
            button.setTitle(title, for: .normal)
            button.accessibilityLabel = title
        }
        let icon = shift == .locked ? "capslock.fill" : shift == .upper ? "shift.fill" : "shift"
        shiftButton?.setImage(UIImage(systemName: icon), for: .normal)
        shiftButton?.accessibilityValue = shift == .locked ? "Caps lock" : shift == .upper ? "On" : "Off"
    }

    private func updateReturn() {
        let labels: [UIReturnKeyType: String] = [.go: "go", .search: "search", .next: "next",
            .send: "send", .done: "done", .join: "join", .continue: "continue"]
        let title = labels[returnKeyType] ?? "return"
        let isReturn = returnKeyType == .default
        returnButton?.setTitle(isReturn ? nil : title, for: .normal)
        returnButton?.setImage(isReturn ? UIImage(systemName: "return") : nil, for: .normal)
        returnButton?.accessibilityLabel = title
    }

    @objc private func trackCursor(_ gesture: UILongPressGestureRecognizer) {
        let x = gesture.location(in: self).x
        switch gesture.state {
        case .began:
            cursorOriginX = x
            movingCursor = true
            (gesture.view as? UIButton)?.setTitle("Move cursor", for: .normal)
        case .changed where movingCursor:
            let step: CGFloat = 9
            let offset = Int((x - cursorOriginX) / step)
            guard offset != 0 else { return }
            cursorOriginX += CGFloat(offset) * step
            moveCursor(offset)
        case .ended, .cancelled, .failed:
            movingCursor = false
            (gesture.view as? UIButton)?.setTitle("space", for: .normal)
        default: break
        }
    }

    @objc private func holdDelete(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .began {
            stopDeleting()
            backspace()
            let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in self?.backspace() }
            RunLoop.main.add(timer, forMode: .common)
            repeatDelete = timer
        } else if [.ended, .cancelled, .failed].contains(gesture.state) { stopDeleting() }
    }

    func stopDeleting() {
        repeatDelete?.invalidate()
        repeatDelete = nil
    }
}
