import AppKit
import SwiftUI

// MARK: - Virtualized AppKit table with optional in-row message wrapping.
struct RuntimeLogTable: NSViewRepresentable {
    // 设置菜单与原生表格共用列定义，保持名称、顺序和初始宽度一致。
    // 时间与等级预留完整日期和文字宽度，更新时再按字号调整最小值。
    static let columns: [(identifier: String, title: String, width: CGFloat)] = [("time", "时间", 210), ("level", "等级", 90), ("subsystem", "子系统", 90), ("category", "分类", 80), ("process", "进程", 80), ("thread", "线程", 86), ("message", "正文", 700)]
    // 外观变化刷新原生绘制与已缓存的单元格，保留日志、选区和阅读位置。
    @Environment(\.colorScheme) private var colorScheme
    let entries: [RuntimeLogEntry]
    @Binding var selectedIDs: Set<UInt64>
    let visibleColumns: Set<String>
    // 外部持久化字号用于正文和行高测量，元数据默认跟随。
    let fontSize: CGFloat
    let wrapsMessages: Bool
    let followsLatest: Bool
    // 查找高亮与滚动请求独立于 selectedIDs，保留原有文字选区。
    let findText: String
    let currentFindID: UInt64?
    let findNavigationRevision: Int
    let isCurrentSession: () -> Bool
    // 历史页放大正文时限制时间和等级列的字号，为换行后的正文保留空间。
    var maximumMetadataFontSize: CGFloat? = nil
    // 历史阅读器沿用默认 nil，仅工程页注入文件导出入口。
    var exportFile: ((String, RuntimeLogEntry) -> Void)? = nil
    var isExportingFile = false
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let table = RuntimeTableView()
        table.selectionCoordinator = context.coordinator
        table.style = .plain
        table.backgroundColor = NSColor(RunnerPalette.content)
        table.usesAlternatingRowBackgroundColors = false
        table.rowHeight = 24
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        // 明确区分选择与链接打开，避免复制 URL 时误跳转。
        table.toolTip = "单击选择整条，拖动选择文字；⌘ + 单击打开链接。复制后保持当前位置。"
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: 100, height: 33))
        for (identifier, title, width) in Self.columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
            column.title = title
            column.width = width
            column.minWidth = identifier == "message" ? 280 : width
            column.headerCell = LogHeaderCell(textCell: title)
            column.resizingMask = identifier == "message" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            table.addTableColumn(column)
            // 首次展示就应用偏好，避免默认元数据列短暂闪现。
            column.isHidden = !visibleColumns.contains(identifier)
        }
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.backgroundColor = NSColor(RunnerPalette.content)
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        context.coordinator.tableView = table
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        scroll.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        scroll.effectiveAppearance.performAsCurrentDrawingAppearance { context.coordinator.update(self) }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var entries: [RuntimeLogEntry] = []
        var entryIDs: [UInt64] = []
        // 字号变化触发完整重排，避免复用旧字体或旧行高。
        private var fontSize: CGFloat = 12
        private var metadataFontSize: CGFloat = 12
        // 外观变化时刷新已缓存的等级文字和行背景颜色。
        private var colorScheme: ColorScheme?
        private var singleLineHeight: CGFloat { let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular); return max(24, ceil(font.ascender - font.descender + font.leading) + 8) }
        private var wrapsMessages = false
        private var findText = ""
        private var currentFindID: UInt64?
        private var findNavigationRevision = -1
        // 列显隐也会改变 Message 的可用宽度，需要使换行高度缓存失效。
        private var visibleColumns: Set<String> = []
        private var messageWidth: CGFloat = 700
        private var rowHeights: [UInt64: CGFloat] = [:]
        private let measurementCell = NSTextFieldCell(textCell: "")
        // 每个会话独立的串行后台匹配器只缓存颜色范围，主线程不执行正则。
        private let highlighter = RuntimeLogHighlighter()
        var isApplyingSnapshot = false
        var wasFollowing = false
        var isTrackingSelection = false
        private var snapshot: RuntimeLogTable?
        private var anchorID: UInt64?
        // 字符选区按日志 ID 保存 UTF-16 范围；nil 表示沿用整行复制，追加不扩大已有选区。
        private var textRanges: [UInt64: NSRange]?
        weak var tableView: NSTableView?
        private let timestampFormatter: DateFormatter
        override init() {
            // 固定公历格式，完整展示日期和毫秒时间。
            timestampFormatter = DateFormatter()
            timestampFormatter.locale = Locale(identifier: "en_US_POSIX")
            timestampFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            super.init()
            // 用与 Message 相同的原生文本单元测量，行高缓存随宽度和换行开关失效。
            measurementCell.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            measurementCell.isScrollable = false; measurementCell.wraps = true; measurementCell.usesSingleLineMode = false; measurementCell.lineBreakMode = .byWordWrapping
        }

        // 鼠标跟踪期间只接收最新快照，松手后再改变行高和行结构。
        func update(_ value: RuntimeLogTable) {
            snapshot = value
            guard !isTrackingSelection, let table = tableView, let scroll = table.enclosingScrollView else { return }
            table.toolTip = value.exportFile == nil ? "单击选择整条，拖动选择文字；⌘ + 单击打开链接。复制后保持当前位置。" : "单击选择整条，拖动选择文字；右键或 ⌘ + 单击路径导出到下载目录（Android 支持目录），⌘ + 单击网页链接打开网页。"
            // 在改列宽之前记录阅读位置，并屏蔽原生列调整触发的递归更新。
            isApplyingSnapshot = true
            defer { isApplyingSnapshot = false }
            let position = scroll.contentView.bounds.origin
            let topRow = table.row(at: NSPoint(x: 0, y: position.y))
            let topID = logID(at: topRow)
            let offset = topRow >= 0 ? position.y - table.rect(ofRow: topRow).minY : 0
            // 主题刷新沿用快照恢复路径，不更改字号、跟随状态或选中日志。
            let appearanceChanged = colorScheme != value.colorScheme
            colorScheme = value.colorScheme
            if appearanceChanged { table.backgroundColor = NSColor(RunnerPalette.content); scroll.backgroundColor = NSColor(RunnerPalette.content); table.headerView?.needsDisplay = true }
            // 按当前字号预留完整时间和等级文字宽度，保留用户主动加宽的列。
            let metadataSize = min(value.fontSize, value.maximumMetadataFontSize ?? value.fontSize)
            let metadataFont = NSFont.monospacedSystemFont(ofSize: metadataSize, weight: .regular)
            var metadataWidthChanged = false
            for (identifier, sample, padding) in [("time", "2000-12-31 23:59:59.999", CGFloat(40)), ("level", "UNKNOWN", CGFloat(20))] {
                if let column = table.tableColumns.first(where: { $0.identifier.rawValue == identifier }) {
                    let minimum = ceil((sample as NSString).size(withAttributes: [.font: metadataFont]).width) + padding
                    let width = max(column.width, minimum)
                    metadataWidthChanged = metadataWidthChanged || width != column.width
                    column.minWidth = minimum
                    column.width = width
                }
            }
            let columnsChanged = visibleColumns != value.visibleColumns || metadataWidthChanged
            if columnsChanged { for column in table.tableColumns { column.isHidden = !value.visibleColumns.contains(column.identifier.rawValue) }; let metadataWidth = table.tableColumns.filter { !$0.isHidden && $0.identifier.rawValue != "message" }.reduce(CGFloat.zero) { $0 + $1.width }; if let message = table.tableColumns.first(where: { $0.identifier.rawValue == "message" }) { message.width = max(message.minWidth, scroll.contentSize.width - metadataWidth) }; table.tile(); visibleColumns = value.visibleColumns }
            let identifiers = value.entries.map(\.id)
            let width = table.tableColumns.first { $0.identifier.rawValue == "message" }?.width ?? 700
            let findChanged = findText != value.findText || currentFindID != value.currentFindID
            let findLayoutChanged = !value.wrapsMessages && currentFindID != value.currentFindID
            let navigateFind = findNavigationRevision != value.findNavigationRevision
            findText = value.findText; currentFindID = value.currentFindID; findNavigationRevision = value.findNavigationRevision
            let messageWidthChanged = (value.wrapsMessages || value.currentFindID != nil) && abs(width - messageWidth) > 0.5
            let layoutChanged = findLayoutChanged || fontSize != value.fontSize || metadataFontSize != metadataSize || columnsChanged || wrapsMessages != value.wrapsMessages || messageWidthChanged
            let appended = identifiers.count > entryIDs.count && identifiers.starts(with: entryIDs)
            let needsReload = identifiers != entryIDs || layoutChanged
            let resumeFollowing = value.followsLatest && !wasFollowing
            wasFollowing = value.followsLatest
            if needsReload {
                let previousCount = table.numberOfRows
                let appendOnly = appended && !layoutChanged
                if layoutChanged { rowHeights.removeAll(keepingCapacity: true) } else if !appended { let valid = Set(identifiers); rowHeights = rowHeights.filter { valid.contains($0.key) } }
                entries = value.entries; entryIDs = identifiers; wrapsMessages = value.wrapsMessages; messageWidth = width
                // 测量字体与渲染字体同步更新，单行及自动换行都为大字号预留足够高度。
                fontSize = value.fontSize
                metadataFontSize = metadataSize
                measurementCell.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
                table.rowHeight = singleLineHeight
                // 纯追加只插入新行，选择与阅读位置仍按稳定 ID 保留。
                if appendOnly { table.insertRows(at: IndexSet(integersIn: previousCount..<numberOfRows(in: table)), withAnimation: []) } else { table.reloadData() }
                var restored = position
                if let topID, let index = entryIDs.firstIndex(of: topID) { let frame = table.rect(ofRow: index); restored.y = max(0, frame.minY + min(offset, max(0, frame.height - 1))) }
                scroll.contentView.scroll(to: restored); scroll.reflectScrolledClipView(scroll.contentView)
            }
            // 只刷新现有视图，避免 reloadData 重新估算变高日志导致滚动位置跳动。
            if appearanceChanged { table.enumerateAvailableRowViews { rowView, row in guard self.entries.indices.contains(row) else { return }; let entry = self.entries[row]; rowView.backgroundColor = NSColor(row % 2 == 0 ? RunnerPalette.content : RunnerPalette.chrome.opacity(0.55)); if let logRow = rowView as? LogRowView { logRow.accentColor = NSColor(entry.level.displayColor) }; rowView.needsDisplay = true; for column in table.tableColumns.indices { guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) else { continue }; if let message = cell as? LogMessageCell { let wraps = self.wrapsMessages || entry.id == self.currentFindID; let text = wraps ? entry.displayMessage : String(entry.displayMessage.prefix(while: { $0 != "\n" && $0 != "\r" })); message.configure(text, level: entry.level, wraps: wraps, fontSize: self.fontSize, selection: self.textRanges?[entry.id], highlighter: self.highlighter); message.showFind(self.findText, active: entry.id == self.currentFindID) } else if let metadata = cell as? LogTextCell { metadata.field.textColor = NSColor(table.tableColumns[column].identifier.rawValue == "level" ? entry.level.displayColor : RunnerPalette.text) } } } }
            let rows = rowIndexes(for: value.selectedIDs)
            // 过滤、淘汰或清空后只保留仍然可见且选中的原文范围。
            if let textRanges { let valid = value.selectedIDs.intersection(identifiers); let retained = textRanges.filter { valid.contains($0.key) }; self.textRanges = retained.isEmpty ? nil : retained; refreshTextSelection() }
            if table.selectedRowIndexes != rows { table.selectRowIndexes(rows, byExtendingSelection: false) }
            if let anchorID, !identifiers.contains(anchorID) || value.selectedIDs.isEmpty { self.anchorID = nil }
            // 查询或当前命中变化只刷新可见文字高亮，原有词法着色任务不会覆盖临时背景。
            if findChanged { let visible = table.rows(in: table.visibleRect); if visible.location != NSNotFound { for row in visible.location..<min(table.numberOfRows, NSMaxRange(visible)) { messageCell(at: row)?.showFind(findText, active: entries[row].id == currentFindID); if let rowView = table.rowView(atRow: row, makeIfNecessary: false) as? LogRowView { rowView.isFindTarget = entries[row].id == currentFindID } } } }
            if navigateFind, let currentFindID, let row = entryIDs.firstIndex(of: currentFindID) { table.scrollRowToVisible(row); table.layoutSubtreeIfNeeded(); if let cell = messageCell(at: row) { cell.showFind(findText, active: true); cell.revealFirstFind(in: table) } }
            if value.followsLatest && (appended || resumeFollowing || layoutChanged) && !entryIDs.isEmpty && value.selectedIDs.isEmpty { table.scrollRowToVisible(table.numberOfRows - 1) }
        }

        // Message 列或窗口宽度变化时重排；快照应用期间不递归刷新。
        func tableViewColumnDidResize(_ notification: Notification) { guard !isApplyingSnapshot, let snapshot else { return }; update(snapshot) }

        // 一条日志对应一行，换行不会增加可选择的伪记录。
        private func logID(at row: Int) -> UInt64? { entries.indices.contains(row) ? entries[row].id : nil }
        private func rowIndexes(for ids: Set<UInt64>) -> IndexSet { IndexSet(entries.indices.filter { ids.contains(entries[$0].id) }) }
        private var tableSelection: Set<UInt64> { Set(tableView?.selectedRowIndexes.compactMap { logID(at: $0) } ?? []) }
        // 在本表内跟踪真实 mouseUp；NSTableView.mouseDown 返回不代表原生手势已经完成。
        func trackSelection(_ event: NSEvent) {
            guard let table = tableView, let window = table.window else { return }
            let clickedRow = table.row(at: table.convert(event.locationInWindow, from: nil))
            window.makeFirstResponder(table)
            isTrackingSelection = true
            defer { endSelection() }
            guard let clickedID = logID(at: clickedRow), let clickedIndex = entryIDs.firstIndex(of: clickedID) else { textRanges = nil; refreshTextSelection(); table.deselectAll(nil); return }
            // 正文无修饰键拖动按字符选择；修饰键和其他列继续使用原有整行多选。
            let modifiers = event.modifierFlags.intersection([.shift, .command, .control, .option])
            // Command 仅在点击链接时用于打开；其他位置继续沿用整行多选。
            if let cell = messageCell(at: clickedRow), cell.frame.contains(cell.superview?.convert(event.locationInWindow, from: nil) ?? .zero) {
                // 文件路径优先按原设备导出，拖动或新会话均取消本次点击动作。
                if modifiers == .command, event.clickCount == 1, snapshot?.exportFile != nil, entries[clickedRow].fileOrigin != nil, let file = cell.fileReference(at: event.locationInWindow) {
                    trackFileClick(file, entry: entries[clickedRow], cell: cell, window: window)
                    return
                }
                if modifiers == .command, event.clickCount == 1, let url = cell.url(at: event.locationInWindow) {
                    trackLinkClick(url, cell: cell, window: window)
                    return
                }
                if modifiers.isEmpty {
                    trackTextSelection(event, row: clickedRow, cell: cell)
                    return
                }
            }
            textRanges = nil; refreshTextSelection()
            let original = tableSelection
            let extending = event.modifierFlags.contains(.shift)
            let toggling = event.modifierFlags.contains(.command)
            if !extending { anchorID = clickedID } else if anchorID == nil { anchorID = entryIDs.first(where: original.contains) ?? clickedID }
            let anchor = anchorID.flatMap { entryIDs.firstIndex(of: $0) } ?? clickedIndex
            func select(through index: Int) {
                let range = Set(entryIDs[min(anchor, index)...max(anchor, index)])
                let ids = toggling ? (extending || !original.contains(clickedID) ? original.union(range) : original.subtracting(range)) : range
                table.selectRowIndexes(rowIndexes(for: ids), byExtendingSelection: false)
            }
            select(through: clickedIndex)
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if next.type == .leftMouseUp { break }
                table.autoscroll(with: next)
                let point = table.convert(next.locationInWindow, from: nil)
                let row = table.row(at: point)
                let index = entries.indices.contains(row) ? row : (point.y < 0 ? 0 : entries.count - 1)
                select(through: index)
            }
        }
        // 等待同一链接上的松手才打开；任何拖动都取消跳转，并保留原有选区。
        private func trackLinkClick(_ url: URL, cell: LogMessageCell, window: NSWindow) {
            var dragged = false
            while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if event.type == .leftMouseUp {
                    if !dragged, cell.url(at: event.locationInWindow) == url, snapshot?.isCurrentSession() == true {
                        NSWorkspace.shared.open(url)
                    }
                    return
                }
                dragged = true
            }
        }

        // 右键命中的行决定文件列表；已有文字选区仅在改选其他行时清理。
        func contextMenu(for event: NSEvent) -> NSMenu? {
            guard let table = tableView else {
                return nil
            }
            let row = table.row(at: table.convert(event.locationInWindow, from: nil))
            if entries.indices.contains(row), !table.selectedRowIndexes.contains(row) {
                textRanges = nil
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                refreshTextSelection()
            }
            guard !table.selectedRowIndexes.isEmpty else {
                return nil
            }
            table.window?.makeFirstResponder(table)
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.addItem(RuntimeFileMenuItem("复制") { [weak self] in self?.copyLogs() })
            if entries.indices.contains(row), entries[row].fileOrigin != nil, snapshot?.exportFile != nil {
                let entry = entries[row]
                var seen = Set<String>()
                let files = RuntimeLogFileReference.references(in: entry.displayMessage).filter { seen.insert($0.path).inserted }
                if !files.isEmpty {
                    menu.addItem(.separator())
                }
                for file in files {
                    let item = RuntimeFileMenuItem("导出到下载：" + URL(fileURLWithPath: file.path).lastPathComponent) { [weak self] in
                        self?.export(path: file.path, entry: entry)
                    }
                    item.toolTip = file.path
                    item.isEnabled = snapshot?.isExportingFile != true
                    menu.addItem(item)
                }
            }
            return menu
        }

        private func trackFileClick(_ file: RuntimeLogFileReference, entry: RuntimeLogEntry, cell: LogMessageCell, window: NSWindow) {
            var dragged = false
            while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if event.type == .leftMouseUp {
                    if !dragged, cell.fileReference(at: event.locationInWindow)?.path == file.path {
                        export(path: file.path, entry: entry)
                    }
                    return
                }
                dragged = true
            }
        }

        private func export(path: String, entry: RuntimeLogEntry) {
            guard snapshot?.isCurrentSession() == true, snapshot?.isExportingFile != true else {
                return
            }
            snapshot?.exportFile?(path, entry)
        }
        // 只访问当前命中的单元格，字符命中与正文显示共用 TextKit 排版，支持中文和组合字符。
        private func messageCell(at row: Int) -> LogMessageCell? { guard let table = tableView, let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "message" }) else { return nil }; return table.view(atColumn: column, row: row, makeIfNecessary: true) as? LogMessageCell }
        private func textOffset(for event: NSEvent, in cell: LogMessageCell) -> Int { cell.layoutSubtreeIfNeeded(); return min((cell.textView.string as NSString).length, cell.textView.characterIndexForInsertion(at: cell.textView.convert(event.locationInWindow, from: nil))) }
        // 仅给可见单元格绘制字符选区，滚动复用时由 viewFor 同步，不重建整张表。
        private func refreshTextSelection() { guard let table = tableView else { return }; let visible = table.rows(in: table.visibleRect); guard visible.location != NSNotFound else { return }; for row in visible.location..<NSMaxRange(visible) { if let cell = messageCell(at: row), let id = logID(at: row) { cell.showSelection(textRanges?[id]) } } }
        // 普通点击仍选择整行；拖动精确到字符，双击按原生词边界选择，跨行只复制首尾截取和中间原文。
        private func trackTextSelection(_ event: NSEvent, row: Int, cell: LogMessageCell) {
            guard let table = tableView, let window = table.window else {
                return
            }
            let offset = textOffset(for: event, in: cell)
            let initial = event.clickCount > 1 ? cell.textView.selectionRange(forProposedRange: NSRange(location: offset, length: 0), granularity: event.clickCount > 2 ? .selectByParagraph : .selectByWord) : NSRange(location: offset, length: 0)
            anchorID = entries[row].id
            textRanges = event.clickCount > 1 ? [entries[row].id: initial] : nil
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            refreshTextSelection()
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if next.type == .leftMouseUp {
                    break
                }
                table.autoscroll(with: next)
                let point = table.convert(next.locationInWindow, from: nil)
                let hitRow = table.row(at: point)
                let endRow = entries.indices.contains(hitRow) ? hitRow : (point.y < 0 ? 0 : entries.count - 1)
                guard let endCell = messageCell(at: endRow) else {
                    continue
                }
                let endOffset = textOffset(for: next, in: endCell)
                let forwards = endRow > row || (endRow == row && endOffset >= initial.location)
                let startOffset = forwards ? initial.location : NSMaxRange(initial)
                var ranges: [UInt64: NSRange] = [:]
                for index in min(row, endRow)...max(row, endRow) {
                    let length = (entries[index].displayMessage as NSString).length
                    let lower = index == min(row, endRow) ? (forwards ? startOffset : endOffset) : 0
                    let upper = index == max(row, endRow) ? (forwards ? max(endOffset, index == row ? NSMaxRange(initial) : 0) : startOffset) : length
                    ranges[entries[index].id] = NSRange(location: min(lower, length), length: max(0, min(upper, length) - min(lower, length)))
                }
                textRanges = ranges
                table.selectRowIndexes(IndexSet(integersIn: min(row, endRow)...max(row, endRow)), byExtendingSelection: false)
                refreshTextSelection()
            }
        }
        // Binding 写入不会刷新旧 View 的缓存值；变化后只接受 SwiftUI 发来的新快照。
        private func endSelection() { isTrackingSelection = false; if !commitSelection(), let snapshot { update(snapshot) } }
        @discardableResult private func commitSelection() -> Bool {
            guard let snapshot else { return false }
            // 旧表格的迟到鼠标事件不得把复用的日志 ID 写入新 Run。
            guard snapshot.isCurrentSession() else { return true }
            let selection = tableSelection.intersection(snapshot.entries.map(\.id))
            let changed = snapshot.selectedIDs != selection
            if snapshot.selectedIDs != selection { snapshot.selectedIDs = selection }
            return changed
        }
        func selectAllLogs() { guard let tableView else { return }; textRanges = nil; refreshTextSelection(); anchorID = entryIDs.first; tableView.selectRowIndexes(rowIndexes(for: Set(entryIDs)), byExtendingSelection: false); commitSelection() }
        func copyLogs() {
            guard let snapshot, snapshot.isCurrentSession() else { return }
            let selection = tableSelection
            // 字符复制与显示正文使用相同范围，隐藏 iOS 前缀编号后仍准确保留选中文字、换行和缩进。
            let messages = snapshot.entries.filter { selection.contains($0.id) }.compactMap { entry -> String? in guard let textRanges else { return entry.displayMessage }; guard let range = textRanges[entry.id], NSMaxRange(range) <= (entry.displayMessage as NSString).length else { return nil }; return (entry.displayMessage as NSString).substring(with: range) }
            let copiedText = messages.joined(separator: "\n")
            guard !copiedText.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(copiedText, forType: .string)
        }
        func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposedSelectionIndexes: IndexSet) -> IndexSet {
            return IndexSet(proposedSelectionIndexes.filter { logID(at: $0) != nil })
        }
        func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard entries.indices.contains(row), wrapsMessages || entries[row].id == currentFindID else { return singleLineHeight }
            let entry = entries[row]
            if let height = rowHeights[entry.id] { return height }
            measurementCell.stringValue = entry.displayMessage
            let height = max(singleLineHeight, ceil(measurementCell.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(1, messageWidth - 12), height: CGFloat.greatestFiniteMagnitude)).height) + 8)
            rowHeights[entry.id] = height
            return height
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = LogRowView()
            view.backgroundColor = NSColor(row % 2 == 0 ? RunnerPalette.content : RunnerPalette.chrome.opacity(0.55))
            if entries.indices.contains(row) { view.accentColor = NSColor(entries[row].level.displayColor); view.isFindTarget = entries[row].id == currentFindID }
            return view
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard entries.indices.contains(row), let identifier = tableColumn?.identifier else { return nil }
            let entry = entries[row]
            // 正文立即显示，高亮异步更新颜色；显示、命中和复制始终使用完整原文。
            if identifier.rawValue == "message" { let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? LogMessageCell ?? LogMessageCell(identifier: identifier); let wraps = wrapsMessages || entry.id == currentFindID; let text = wraps ? entry.displayMessage : String(entry.displayMessage.prefix(while: { $0 != "\n" && $0 != "\r" })); cell.configure(text, level: entry.level, wraps: wraps, fontSize: fontSize, selection: textRanges?[entry.id], highlighter: highlighter); cell.showFind(findText, active: entry.id == currentFindID); return cell }
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? LogTextCell ?? LogTextCell(identifier: identifier)
            let text: String
            switch identifier.rawValue {
            case "time": text = timestampFormatter.string(from: entry.timestamp)
            // 等级同时使用明确文字与颜色，避免只能依赖圆点辨认。
            case "level": text = entry.displayLevel
            case "subsystem": text = entry.subsystem.isEmpty ? "—" : entry.subsystem
            case "category": text = entry.category.isEmpty ? "—" : entry.category
            case "process": text = entry.process.isEmpty ? "—" : entry.process
            case "thread": text = entry.thread.isEmpty ? "—" : entry.thread
            default: text = wrapsMessages ? entry.displayMessage : String(entry.displayMessage.prefix(while: { $0 != "\n" && $0 != "\r" }))
            }
            // 仅 Message 可换行，元数据保持单行并对齐日志顶部。
            cell.wrapsMessage = identifier.rawValue == "message" && wrapsMessages
            // 元数据保持原有文本样式，正文高亮由独立单元格处理。
            cell.field.font = identifier.rawValue == "subsystem" || identifier.rawValue == "category" || identifier.rawValue == "process" ? NSFont.systemFont(ofSize: metadataFontSize) : NSFont.monospacedSystemFont(ofSize: metadataFontSize, weight: .regular)
            cell.field.textColor = NSColor(identifier.rawValue == "level" ? entry.level.displayColor : RunnerPalette.text)
            cell.field.stringValue = text
            cell.toolTip = identifier.rawValue == "message" ? nil : text
            return cell
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isApplyingSnapshot, !isTrackingSelection else { return }
            // 键盘改变整行选择时结束旧字符选区，避免复制范围与当前行选择不一致。
            textRanges = nil; refreshTextSelection()
            if tableSelection.count == 1 { anchorID = tableSelection.first }
            commitSelection()
        }
    }
}

// 后台只传递原文 UTF-16 范围和样式，AppKit 颜色与文本存储留在主线程。
private struct RuntimeLogToken: Sendable {
    enum Style: Sendable { case key, string, number, literal, location, error, warning }
    let range: NSRange
    let style: Style
    // 缓存只存词法样式，动态颜色随实际窗口主题解析。
    @MainActor var color: NSColor { switch style { case .key: return NSColor(RunnerPalette.syntaxKey); case .string: return NSColor(RunnerPalette.syntaxString); case .number: return NSColor(RunnerPalette.syntaxNumber); case .literal: return NSColor(RunnerPalette.syntaxLiteral); case .location: return NSColor(RunnerPalette.syntaxLocation); case .error: return NSColor(RunnerPalette.danger); case .warning: return NSColor(RunnerPalette.warning) } }
}

// 单会话串行匹配，取消的排队任务直接退出；只缓存有界的纯数据，不持有视图。
private actor RuntimeLogHighlighter {
    private final class CachedTokens: NSObject { let tokens: [RuntimeLogToken]; init(_ tokens: [RuntimeLogToken]) { self.tokens = tokens } }
    private let cache = NSCache<NSString, CachedTokens>()
    private static let trailingPunctuation = CharacterSet(charactersIn: ".,;:!?)]}")
    // 六个捕获组依次是双引号字符串、URL、文件路径、明确级别、数值/单位和布尔/null；固定表达式只编译一次。
    private static let tokens = try! NSRegularExpression(pattern: #"("(?:\\[^\r\n]|[^"\\\r\n])*")|((?i:\b(?:https?|file)://)[^\s<>"']+)|((?<![\p{L}\p{N}_./\\])(?:[A-Za-z]:[\\/]|~?/|\.\.?/)[^\s<>"'{}\[\],;]+)|((?<![\p{L}\p{N}_])(?:[VDIWEF](?=/)|\[(?i:TRACE|DEBUG|INFO|NOTICE|WARN(?:ING)?|ERROR|FAULT|FATAL)\]|(?:TRACE|DEBUG|INFO|NOTICE|WARN(?:ING)?|ERROR|FAULT|FATAL)\b))|((?<![\p{L}\p{N}_.])(?:0[xX][0-9A-Fa-f]+|[+-]?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?(?:ns|[uµμ]s|ms|min|s|h|%|KiB|MiB|GiB|KB|MB|GB|B)?)(?![\p{L}\p{N}_]|\.[0-9]))|((?<![\p{L}\p{N}_])(?:true|false|null)(?![\p{L}\p{N}_]))"#)
    init() { cache.countLimit = 512; cache.totalCostLimit = 8 * 1_024 * 1_024 }

    // 仅扫描有界 UTF-16 前缀，避免 Swift 原生字符串随机索引开销；预算只限制着色，不截断显示和复制。
    func highlight(_ text: String) -> [RuntimeLogToken] {
        guard !Task.isCancelled else { return [] }; let cacheKey = text as NSString; if let cached = cache.object(forKey: cacheKey) { return cached.tokens }
        var units = Array(text.utf16.prefix(8_192)); if let last = units.last, (0xD800...0xDBFF).contains(last) { units.removeLast() }; guard !units.isEmpty else { return [] }; let source = units.withUnsafeBufferPointer { NSString(characters: $0.baseAddress!, length: $0.count) }; let input = source as String; let deadline = ContinuousClock.now.advanced(by: .milliseconds(8)); var result: [RuntimeLogToken] = []
        // reportProgress 在尚未找到匹配时也检查取消与时限，防止单次昂贵查找绕过数量上限。
        Self.tokens.enumerateMatches(in: input, options: [.reportProgress], range: NSRange(location: 0, length: source.length)) { match, _, stop in
            guard !Task.isCancelled, ContinuousClock.now < deadline, result.count < 512 else { stop.pointee = true; return }; guard let match else { return }
            var range = match.range
            let style: RuntimeLogToken.Style
            if match.range(at: 1).location != NSNotFound { let before = Self.neighbor(in: source, from: range.location - 1, step: -1); let after = Self.neighbor(in: source, from: NSMaxRange(range), step: 1); style = after == 58 && (before == nil || before == 123 || before == 44) ? .key : .string }
            else if match.range(at: 2).location != NSNotFound || match.range(at: 3).location != NSNotFound { while range.length > 0, let scalar = UnicodeScalar(source.character(at: NSMaxRange(range) - 1)), Self.trailingPunctuation.contains(scalar) { range.length -= 1 }; style = .location }
            else if match.range(at: 4).location != NSNotFound { style = Self.levelStyle(source.substring(with: range)) }
            else if match.range(at: 5).location != NSNotFound { style = .number }
            else { style = .literal }
            if range.length > 0 { result.append(RuntimeLogToken(range: range, style: style)) }
        }
        // 取消结果不缓存；达到预算后的部分着色可复用，避免滚动时重复消耗相同预算。
        guard !Task.isCancelled else { return [] }; cache.setObject(CachedTokens(result), forKey: cacheKey, cost: cacheKey.length * 2 + result.count * 32 + 256); return result
    }

    // 跳过 JSON 标点旁的空白，支持缩进、嵌套对象以及独立采集的一行键值，不改动转义字符串。
    private static func neighbor(in text: NSString, from start: Int, step: Int) -> unichar? { var index = start; while index >= 0 && index < text.length { let value = text.character(at: index); if value != 32 && value != 9 && value != 10 && value != 13 { return value }; index += step }; return nil }
    // 完整级别词、方括号级别以及 I/tag 形式着色，JSON 中的 "error" 已由字符串规则消费。
    private static func levelStyle(_ text: String) -> RuntimeLogToken.Style { switch text.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).uppercased() { case "E", "F", "ERROR", "FAULT", "FATAL": return .error; case "W", "WARN", "WARNING": return .warning; case "I", "INFO", "NOTICE": return .string; default: return .key } }
}

// 快捷键只在日志表为第一响应者时生效，不拦截文本编辑，也不发送进程信号。
private final class RuntimeTableView: NSTableView {
    weak var selectionCoordinator: RuntimeLogTable.Coordinator?
    override func mouseDown(with event: NSEvent) { selectionCoordinator?.trackSelection(event) }
    override func selectAll(_ sender: Any?) { guard window?.firstResponder === self else { super.selectAll(sender); return }; selectionCoordinator?.selectAllLogs() }
    @objc func copy(_ sender: Any?) { guard window?.firstResponder === self else { return }; selectionCoordinator?.copyLogs() }
    // 右键菜单复用当前选区和快捷键复制路径，不改变已拖选的文字。
    override func menu(for event: NSEvent) -> NSMenu? {
        selectionCoordinator?.contextMenu(for: event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.charactersIgnoringModifiers?.lowercased() == "c", modifiers == .control || modifiers == .command { copy(nil); return true }
        if event.charactersIgnoringModifiers?.lowercased() == "a", modifiers == .command { selectAll(nil); return true }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) { if performKeyEquivalent(with: event) { return }; super.keyDown(with: event) }
}

// 原生菜单项持有本次动作，日志追加不替换正在跟踪的文件列表。
private final class RuntimeFileMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func invoke() { handler() }
}

// Native header and row colors avoid the platform's purple selection and header tint.
private final class LogHeaderCell: NSTableHeaderCell {
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        NSColor(RunnerPalette.chrome).setFill()
        cellFrame.fill()
        let inset: CGFloat = stringValue == "时间" ? 20 : 8
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(RunnerPalette.secondary)]
        (stringValue as NSString).draw(at: NSPoint(x: cellFrame.minX + inset, y: cellFrame.minY + 9), withAttributes: attributes)
    }
}

private final class LogRowView: NSTableRowView {
    var accentColor = NSColor(RunnerPalette.accent)
    // 当前命中使用描边，不复用或改变用户的行选择。
    var isFindTarget = false { didSet { needsDisplay = true } }
    private func drawFindTarget() { if isFindTarget { NSColor(RunnerPalette.teal).setStroke(); let path = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1)); path.lineWidth = 2; path.stroke() } }
    override func drawBackground(in dirtyRect: NSRect) { backgroundColor.setFill(); bounds.fill(); NSColor(RunnerPalette.rowSeparator).setFill(); NSRect(x: 20, y: bounds.height - 1, width: max(0, bounds.width - 40), height: 1).fill(); drawFindTarget() }
    // 整行蓝底与正文着色分开绘制，全选时清楚标示范围，同时保留语法颜色和查找描边。
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor(RunnerPalette.logSelectionBackground).setFill()
        bounds.fill()
        accentColor.setFill()
        NSRect(x: 2, y: 2, width: 3, height: bounds.height - 2).fill()
        drawFindTarget()
    }
    override var isEmphasized: Bool { get { false } set {} }
}

// 每个可见 Message 保留独立 TextKit 布局，不合并大日志缓冲，鼠标事件仍统一由表格跟踪。
private final class LogMessageCell: NSTableCellView {
    let textView = LogMessageTextView(frame: .zero)
    // 在点击时识别当前行链接，避免逐帧扫描大日志；只允许网页协议。
    private static let urlDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    // 文件与网页共用字符命中，点击空白或已隐藏的截断文字不会触发操作。
    private func characterIndex(at windowPoint: NSPoint) -> Int? {
        layoutSubtreeIfNeeded()
        guard let layout = textView.layoutManager, let container = textView.textContainer else { return nil }
        let point = textView.convert(windowPoint, from: nil)
        guard textView.bounds.contains(point) else { return nil }
        let origin = textView.textContainerOrigin
        let local = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        layout.ensureLayout(for: container)
        let glyph = layout.glyphIndex(for: local, in: container)
        guard glyph < layout.numberOfGlyphs, layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(local) else { return nil }
        return layout.characterIndexForGlyph(at: glyph)
    }
    func fileReference(at windowPoint: NSPoint) -> RuntimeLogFileReference? {
        guard let index = characterIndex(at: windowPoint) else {
            return nil
        }
        return RuntimeLogFileReference.references(in: textView.string).first { NSLocationInRange(index, $0.range) }
    }
    func url(at windowPoint: NSPoint) -> URL? {
        guard let index = characterIndex(at: windowPoint) else {
            return nil
        }
        let text = textView.string
        let matches = Self.urlDetector?.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) ?? []
        guard let match = matches.first(where: { NSLocationInRange(index, $0.range) }), let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    // 单元格持有可取消任务，复用与离屏撤销旧结果，不累积已滚走日志的后台匹配。
    private var highlightTask: Task<Void, Never>?
    private var configurationID = UUID()
    private var findRanges: [NSRange] = []
    private var activeFind = false
    private var selectionRange: NSRange?
    deinit { highlightTask?.cancel() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { highlightTask?.cancel() } }
    override var isFlipped: Bool { true }
    // 单行也使用动态行高，避免放大后文字被固定高度裁切。
    override func layout() { super.layout(); textView.frame = NSRect(x: 8, y: 4, width: max(0, bounds.width - 12), height: max(0, bounds.height - 8)) }
    init(identifier: NSUserInterfaceItemIdentifier) { super.init(frame: .zero); self.identifier = identifier; textView.isEditable = false; textView.isSelectable = false; textView.drawsBackground = false; textView.textContainerInset = .zero; textView.textContainer?.lineFragmentPadding = 0; textView.textContainer?.widthTracksTextView = true; textView.textContainer?.heightTracksTextView = false; textView.isVerticallyResizable = false; textView.isHorizontallyResizable = false; addSubview(textView) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    // 先完整显示基础文本，串行后台匹配后只批量更新颜色，保留当前字符选区与布局。
    func configure(_ text: String, level: RuntimeLogLevel, wraps: Bool, fontSize: CGFloat, selection: NSRange?, highlighter: RuntimeLogHighlighter) { highlightTask?.cancel(); configurationID = UUID(); let requestID = configurationID; let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail; let baseColor = level == .error || level == .fault || level == .warning ? NSColor(level.displayColor) : NSColor(RunnerPalette.text); let plain = NSAttributedString(string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular), .foregroundColor: baseColor, .paragraphStyle: paragraph]); textView.textContainer?.maximumNumberOfLines = wraps ? 0 : 1; textView.textContainer?.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail; textView.textStorage?.setAttributedString(plain); showSelection(selection); needsLayout = true; highlightTask = Task(priority: .utility) { [weak self] in let tokens = await highlighter.highlight(text); guard !Task.isCancelled, let self, self.configurationID == requestID, self.window != nil, let storage = self.textView.textStorage else { return }; storage.beginEditing(); for token in tokens where NSMaxRange(token.range) <= storage.length { storage.addAttribute(.foregroundColor, value: token.color, range: token.range) }; storage.endEditing() } }
    // 搜索使用临时背景，字符选区最后叠加；原始文本与异步词法着色完全不变。
    func showFind(_ query: String, active: Bool) { activeFind = active; findRanges = []; let text = textView.string as NSString; if !query.isEmpty { var offset = 0; while offset < text.length { let range = text.range(of: query, options: [.caseInsensitive], range: NSRange(location: offset, length: text.length - offset), locale: .current); guard range.location != NSNotFound, range.length > 0 else { break }; findRanges.append(range); offset = NSMaxRange(range) } }; showSelection(selectionRange) }
    func showSelection(_ range: NSRange?) { selectionRange = range; let full = NSRange(location: 0, length: (textView.string as NSString).length); textView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full); textView.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full); for match in findRanges { let visible = NSIntersectionRange(match, full); if visible.length > 0 { textView.layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(activeFind ? 0.6 : 0.3), forCharacterRange: visible) } }; if let range { let visible = NSIntersectionRange(range, full); if visible.length > 0 { textView.layoutManager?.addTemporaryAttributes([.backgroundColor: NSColor(RunnerPalette.selectionBackground), .foregroundColor: NSColor.white], forCharacterRange: visible) } }; textView.needsDisplay = true }
    // 长日志可能高于视口，定位首个实际命中文字，而不是只把整行底部滚入视口。
    func revealFirstFind(in table: NSTableView) { guard let range = findRanges.first, let layout = textView.layoutManager, let container = textView.textContainer else { return }; layoutSubtreeIfNeeded(); layout.ensureLayout(for: container); let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil); let rect = layout.boundingRect(forGlyphRange: glyphs, in: container); table.scrollToVisible(table.convert(rect, from: textView).insetBy(dx: 0, dy: -12)) }

}

// 仅借用原生文本的绘制与字符命中能力，避免子视图抢走跨日志拖选和复制快捷键。
private final class LogMessageTextView: NSTextView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .iBeam) }
}

private final class LogTextCell: NSTableCellView {
    let field = NSTextField(labelWithString: "")
    // 高度由 table delegate 统一测量；固定顶部内边距避免多行时元数据居中。
    var wrapsMessage = false { didSet { field.cell?.isScrollable = !wrapsMessage; field.cell?.wraps = wrapsMessage; field.usesSingleLineMode = !wrapsMessage; field.maximumNumberOfLines = wrapsMessage ? 0 : 1; field.lineBreakMode = wrapsMessage ? .byWordWrapping : .byTruncatingTail; needsLayout = true } }
    override var isFlipped: Bool { true }
    // 元数据使用与正文相同的动态内容高度。
    override func layout() { super.layout(); let inset: CGFloat = identifier?.rawValue == "time" ? 28 : 8; field.frame = NSRect(x: inset, y: 4, width: max(0, bounds.width - inset - 4), height: max(0, bounds.height - 8)) }
    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        field.font = identifier.rawValue == "subsystem" || identifier.rawValue == "category" || identifier.rawValue == "process" ? NSFont.systemFont(ofSize: 12) : NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        field.lineBreakMode = .byTruncatingTail
        addSubview(field)
        textField = field
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
