import AppKit

final class QuickFinder: NSWindowController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    enum Scope {
        case files, symbols

        var title: String {
            switch self {
            case .files: return "Files and folders"
            case .symbols: return "Symbols"
            }
        }

        var prompt: String {
            switch self {
            case .files: return "Find a file or folder"
            case .symbols: return "Find a symbol"
            }
        }
    }

    enum Target {
        case file(String)
        case folder(String)
        case symbol(String)
    }

    private struct Entry {
        let target: Target
        let name: String
        let detail: String
        let icon: String
        let path: String
        let line: Int?
        var breadcrumb = ""
        let nameKey: String
        let detailKey: String
        let priority: Int
        let references: Int

        init(target: Target, name: String, detail: String, icon: String, path: String, line: Int? = nil, priority: Int, references: Int = 0) {
            self.target = target
            self.name = name
            self.detail = detail
            self.icon = icon
            self.path = path
            self.line = line
            self.priority = priority
            self.references = references
            nameKey = name.lowercased()
            detailKey = detail.lowercased()
        }

        func rank(_ query: String) -> Int? {
            if query.isEmpty || nameKey == query { return 0 }
            if case .folder = target, detailKey == query || detailKey + "/" == query { return 0 }
            if nameKey.hasPrefix(query) { return 1 }
            if nameKey.contains(query) { return 2 }
            if detailKey.contains(query) { return 3 }
            var letters = query.makeIterator()
            var next = letters.next()
            for letter in nameKey where letter == next {
                next = letters.next()
                if next == nil { return 4 }
            }
            return nil
        }
    }

    private let entries: [Entry]
    private var matches: [Entry] = []
    private let search = NSSearchField()
    private let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 552, height: 320))
    private let empty = NSTextField(labelWithString: "No matches")
    private let onChoose: (Target) -> Void

    init(index: AtlasIndex, scope: Scope, onChoose: @escaping (Target) -> Void) {
        self.onChoose = onChoose
        let references = index.refs.map { refs in
            refs.filter { $0.inferred != true }.map { $0.to }
        } ?? index.calls.map { $0.to }
        let counts = references.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        var folders = Set<String>()
        var entries = index.files.flatMap { file -> [Entry] in
            var results: [Entry] = []
            if scope == .files {
                let name = file.path.split(separator: "/").last.map(String.init) ?? file.path
                let parent = file.path.split(separator: "/").dropLast().joined(separator: "/")
                var folder = parent
                while !folder.isEmpty && folders.insert(folder).inserted {
                    let path = folder as NSString
                    let ancestor = path.deletingLastPathComponent
                    results.append(Entry(target: .folder(folder), name: path.lastPathComponent,
                                         detail: folder, icon: "folder.fill",
                                         path: ancestor.isEmpty ? "." : ancestor, priority: 1))
                    folder = ancestor
                }
                results.append(Entry(target: .file(file.path), name: name, detail: file.path, icon: "doc.text",
                                     path: parent.isEmpty ? "." : parent, priority: 1))
            }
            if scope == .symbols {
                results += file.symbols.map { symbol in
                    let line = RealLines.of(file.path, symbol.startLine)
                    return Entry(target: .symbol(symbol.id), name: symbol.name,
                                 detail: "\(symbol.kind)  \(file.path):\(line)", icon: "curlybraces",
                                 path: file.path, line: line, priority: symbol.navigationPriority ?? 2,
                                 references: counts[symbol.id, default: 0])
                }
            }
            return results
        }
        let groups = Dictionary(grouping: entries.indices) { entries[$0].icon + "/" + entries[$0].nameKey }
        for group in groups.values where group.count > 1 {
            var counts: [Substring: Int] = [:]
            let paths = group.map { index -> [Substring] in
                let path = entries[index].path
                var suffixes = path.indices.reversed().compactMap { position -> Substring? in
                    guard path[position] == "/" else { return nil }
                    return path[path.index(after: position)...]
                }
                suffixes.append(path[...])
                for suffix in suffixes { counts[suffix, default: 0] += 1 }
                return suffixes
            }
            for (index, suffixes) in zip(group, paths) {
                if let unique = suffixes.first(where: { counts[$0] == 1 }) {
                    entries[index].breadcrumb = String(unique)
                } else {
                    let line = entries[index].line.map { ":\($0)" } ?? ""
                    let path = entries[index].path
                    entries[index].breadcrumb = "./" + path + line
                }
            }
        }
        self.entries = entries
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: 420),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Quick Finder"
        panel.isReleasedWhenClosed = false
        super.init(window: panel)

        guard let content = panel.contentView else { return }
        search.placeholderString = scope.prompt
        search.setAccessibilityLabel(scope.prompt)
        search.delegate = self
        let scopeLabel = NSTextField(labelWithString: index.review == nil ? scope.title : "\(scope.title) in diff snapshot")
        scopeLabel.textColor = .secondaryLabelColor
        scopeLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result")))
        table.autoresizingMask = [.width]
        table.headerView = nil
        table.rowHeight = 40
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(chooseClicked)
        table.setAccessibilityLabel("Finder results")

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        let stack = NSStackView(views: [search, scopeLabel, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        empty.translatesAutoresizingMaskIntoConstraints = false
        empty.textColor = .secondaryLabelColor
        content.addSubview(empty)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            search.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 300),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 24),
        ])
        panel.delegate = self
        panel.initialFirstResponder = search
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func controlTextDidChange(_ notification: Notification) { refresh() }

    private func refresh() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        matches = entries.enumerated().compactMap { offset, entry -> (Int, Int, Entry)? in
            entry.rank(query).map { ($0, offset, entry) }
        }.sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            if lhs.2.priority != rhs.2.priority { return lhs.2.priority < rhs.2.priority }
            if lhs.2.references != rhs.2.references {
                return lhs.2.references > rhs.2.references
            }
            return (lhs.2.nameKey, lhs.2.detailKey, lhs.1) < (rhs.2.nameKey, rhs.2.detailKey, rhs.1)
        }.map { $0.2 }
        table.reloadData()
        empty.isHidden = !matches.isEmpty
        if !matches.isEmpty { select(0) }
    }

    private func select(_ row: Int) {
        guard !matches.isEmpty else { return }
        let row = min(max(row, 0), matches.count - 1)
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        switch command {
        case #selector(NSResponder.moveUp(_:)): select(table.selectedRow - 1)
        case #selector(NSResponder.moveDown(_:)): select(table.selectedRow + 1)
        case #selector(NSResponder.insertNewline(_:)): choose(table.selectedRow)
        case #selector(NSResponder.cancelOperation(_:)): dismiss()
        default: return false
        }
        return true
    }

    @objc private func chooseClicked() { choose(table.clickedRow) }

    private func choose(_ row: Int) {
        guard matches.indices.contains(row) else { return }
        dismiss()
        onChoose(matches[row].target)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender.sheetParent != nil else { return true }
        dismiss()
        return false
    }

    private func dismiss() {
        if let window, let parent = window.sheetParent { parent.endSheet(window) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { matches.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = matches[row]
        let cell = NSTableCellView()
        let icon = NSImageView()
        let label: String
        switch entry.target {
        case .file: label = "File"; icon.contentTintColor = .systemBlue
        case .folder: label = "Folder"; icon.contentTintColor = .systemOrange
        case .symbol: label = "Symbol"; icon.contentTintColor = .systemPurple
        }
        icon.image = NSImage(systemSymbolName: entry.icon, accessibilityDescription: label)
        icon.widthAnchor.constraint(equalToConstant: 21).isActive = true
        let title = NSTextField(labelWithString: entry.name)
        title.lineBreakMode = .byTruncatingTail
        let detail = NSTextField(labelWithString: entry.detail)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingMiddle
        let heading = NSStackView(views: [title])
        heading.orientation = .horizontal
        heading.spacing = 12
        if !entry.breadcrumb.isEmpty {
            let path = NSTextField(labelWithString: entry.breadcrumb)
            path.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            path.textColor = .secondaryLabelColor
            path.lineBreakMode = .byTruncatingMiddle
            heading.addArrangedSubview(path)
        }
        let labels = NSStackView(views: [heading, detail])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 1
        let rowView = NSStackView(views: [icon, labels])
        rowView.alignment = .centerY
        rowView.spacing = 8
        rowView.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(rowView)
        NSLayoutConstraint.activate([
            rowView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            rowView.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            rowView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.textField = title
        cell.imageView = icon
        return cell
    }
}
