//
//  TrackRowsTable.swift
//  kmgccc_player
//
//  The AppKit table that draws a long track list: rows are SwiftUI views
//  hosted in reused cells, built only for the visible height. Callers
//  describe rows by index, so a list can be a full array or an ID list
//  whose rows arrive later.
//

import AppKit
import MuciModels
import SwiftUI

struct TrackRowsTable<RowContent: View, DataRevision: Equatable, Presentation: Equatable>: NSViewRepresentable {
    let rowCount: Int
    /// Changes when the rows themselves change: the table reloads.
    let dataRevision: DataRevision
    /// Changes when only their look changes: visible rows are rebuilt in place.
    let presentation: Presentation
    /// While a row is being dragged, updates wait: reloading a hosting cell
    /// destroys its active gesture.
    let holdsUpdates: Bool
    let rowID: (Int) -> AnyHashable
    let rowHeight: (Int) -> CGFloat
    let rowContent: (Int) -> RowContent
    /// A row is about to be shown (built, or rebuilt in place).
    let onRowPrepared: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> TrackRowsContainerView {
        let container = TrackRowsContainerView()
        let tableView = container.tableView
        tableView.dataSource = context.coordinator
        tableView.delegate = context.coordinator
        context.coordinator.attach(tableView: tableView)
        return container
    }

    func updateNSView(_ nsView: TrackRowsContainerView, context: Context) {
        context.coordinator.update(self)
    }

    static func dismantleNSView(_ nsView: TrackRowsContainerView, coordinator: Coordinator) {
        nsView.tableView.delegate = nil
        nsView.tableView.dataSource = nil
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private weak var tableView: NSTableView?
        private var table: TrackRowsTable?

        private let cellIdentifier = NSUserInterfaceItemIdentifier("TrackRowsHostingCell")
        private let cells = NSHashTable<TrackRowsCellView<RowContent>>.weakObjects()

        func attach(tableView: NSTableView) {
            self.tableView = tableView
        }

        func detach() {
            // Include cells already held by AppKit's reuse queue.
            for cell in cells.allObjects { cell.releaseHostedContent() }
            cells.removeAllObjects()
            tableView = nil
            table = nil
        }

        func update(_ table: TrackRowsTable) {
            // Apply changes after mouse-up and the drop animation, using the
            // latest inputs from SwiftUI.
            if table.holdsUpdates, self.table != nil { return }
            let dataChanged = self.table?.dataRevision != table.dataRevision
                || self.table?.rowCount != table.rowCount
            let presentationChanged = self.table?.presentation != table.presentation
            self.table = table

            guard let tableView else { return }
            if dataChanged {
                tableView.reloadData()
            } else if presentationChanged {
                refreshHostedRows(in: tableView)
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            table?.rowCount ?? 0
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard let table, row < table.rowCount else { return Constants.Layout.TrackRow.height }
            return table.rowHeight(row)
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let table, row < table.rowCount else { return nil }
            let cell = (tableView.makeView(withIdentifier: cellIdentifier, owner: self) as? TrackRowsCellView<RowContent>)
                ?? TrackRowsCellView<RowContent>(identifier: cellIdentifier)
            cells.add(cell)
            cell.setRootView(TrackRowsCellContent(rowID: table.rowID(row), content: table.rowContent(row)))
            table.onRowPrepared(row)
            return cell
        }

        func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
            // Keep the hosted SwiftUI graph while the cell waits in the reuse
            // queue. Rebuilding it for every row that scrolls back in costs a
            // full hosting-view setup per row and drops the cover the row had
            // already decoded. The pool stays bounded by the visible height.
        }

        func selectionShouldChange(in tableView: NSTableView) -> Bool {
            false
        }

        private func refreshHostedRows(in tableView: NSTableView) {
            guard let table else { return }
            // Apply the latest inputs to every materialized hosting root
            // while retaining each row's artwork and tint state.
            tableView.enumerateAvailableRowViews { rowView, index in
                guard index < table.rowCount,
                      let cell = rowView.view(atColumn: 0) as? TrackRowsCellView<RowContent>
                else { return }
                cell.setRootView(TrackRowsCellContent(rowID: table.rowID(index), content: table.rowContent(index)))
                table.onRowPrepared(index)
            }
        }
    }
}

@MainActor
final class TrackRowsContainerView: NSView {
    let tableView = NSTableView(frame: .zero)
    private let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("TrackRowsColumn"))

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        tableView.style = .plain
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.intercellSpacing = .zero
        tableView.selectionHighlightStyle = .none
        tableView.gridStyleMask = []
        tableView.backgroundColor = .clear
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.allowsColumnSelection = false
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = false
        tableView.usesAutomaticRowHeights = false
        tableView.rowHeight = Constants.Layout.TrackRow.height
        tableView.focusRingType = .none
        tableView.autoresizingMask = [.width, .height]
        addSubview(tableView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        tableView.frame = bounds
        column.width = bounds.width
    }
}

private struct TrackRowsCellContent<Content: View>: View {
    let rowID: AnyHashable
    let content: Content

    var body: some View { content.id(rowID) }
}

@MainActor
private final class TrackRowsCellView<Content: View>: NSTableCellView {
    private var hostingView: NSHostingView<TrackRowsCellContent<Content>>?
    private var hostingConstraints: [NSLayoutConstraint] = []

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func setRootView(_ rootView: TrackRowsCellContent<Content>) {
        if let hostingView {
            hostingView.rootView = rootView
            return
        }

        let hostingView = NSHostingView(rootView: rootView)
        // NSTableView and the cell constraints own this row's dimensions.
        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostingView)
        hostingConstraints = [
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ]
        NSLayoutConstraint.activate(hostingConstraints)
        self.hostingView = hostingView
    }

    func releaseHostedContent() {
        guard let hostingView else { return }
        if let responder = window?.firstResponder as? NSView,
           responder === hostingView || responder.isDescendant(of: hostingView) {
            window?.makeFirstResponder(nil)
        }
        NSLayoutConstraint.deactivate(hostingConstraints)
        hostingConstraints.removeAll()
        hostingView.removeFromSuperview()
        self.hostingView = nil
    }
}
