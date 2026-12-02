import Cocoa
import AutoZhuyinCore

/// "學到的詞": the candidates the user picked (user-history.json), listed so that one can
/// be forgotten. Opened from the phrase editor, in its process; each change is written to
/// the file at once and announced with `changedNotification`, and the input method reads
/// the file again.
final class LearnedWordsController: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let changedNotification = Notification.Name("com.autozhuyin.inputmethod.userHistoryChanged")
    static var fileURL: URL? { Shared.supportDir?.appendingPathComponent("user-history.json") }

    private var window: NSWindow!
    private let table = NSTableView()
    private let removeButton = NSButton(title: "忘記這個詞", target: nil, action: nil)
    private let summary = NSTextField(labelWithString: "")
    private var rows: [UserHistory.Learned] = []

    func show() {
        if window == nil { makeWindow() }
        reload()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 460),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "自動注音：學到的詞"
        window.minSize = NSSize(width: 380, height: 300)
        window.delegate = self
        window.isReleasedWhenClosed = false

        let note = NSTextField(wrappingLabelWithString:
            "你選過的候選字，下次會排在前面。很久沒再選的會自動淡化：之後每選 500 次別的字，次數減半，"
            + "少於 0.5 次就忘記。選錯或不想要的詞可以在這裡忘記。")
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor

        for (id, title, width) in [("phrase", "詞", 160.0), ("reading", "注音", 180.0), ("count", "次數", 60.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.style = .inset
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        removeButton.target = self
        removeButton.action = #selector(removeSelected(_:))
        removeButton.bezelStyle = .rounded
        removeButton.isEnabled = false
        let refresh = NSButton(title: "重新整理", target: self, action: #selector(refresh(_:)))
        refresh.bezelStyle = .rounded
        summary.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        summary.textColor = .secondaryLabelColor

        let bottomRow = NSStackView(views: [removeButton, summary, NSView(), refresh])
        let stack = NSStackView(views: [note, scroll, bottomRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        for row in [note, scroll, bottomRow] {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        }
        window.contentView = stack
        window.center()
    }

    /// What is in the file now (the input method writes it after each pick).
    private func current() -> UserHistory {
        UserHistory(data: Self.fileURL.map(UserHistory.load(from:)) ?? [:])
    }

    private func reload() {
        rows = current().learned
        table.reloadData()
        table.deselectAll(nil)
        summary.stringValue = "共 \(rows.count) 個"
    }

    @objc private func refresh(_ sender: Any?) { reload() }

    @objc private func removeSelected(_ sender: Any?) {
        guard let url = Self.fileURL else { return }
        let gone = table.selectedRowIndexes.map { rows[$0] }
        var data = UserHistory.load(from: url)
        let history = UserHistory(data: data) { data = $0 }
        for row in gone { history.remove(reading: row.reading, phrase: row.phrase) }
        if let json = try? JSONEncoder().encode(data) { try? json.write(to: url, options: .atomic) }
        DistributedNotificationCenter.default().postNotificationName(Self.changedNotification, object: nil,
                                                                     userInfo: nil, deliverImmediately: true)
        reload()
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column else { return nil }
        let r = rows[row]
        let text: String
        switch column.identifier.rawValue {
        case "phrase": text = r.phrase
        case "reading": text = r.reading.replacingOccurrences(of: "-", with: " ")
        default: text = String(format: "%.1f", r.count)
        }
        return NSTextField(labelWithString: text)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        removeButton.isEnabled = !table.selectedRowIndexes.isEmpty
    }
}
