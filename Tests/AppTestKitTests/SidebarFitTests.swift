import AppKit
import Testing
@testable import AppTestKit

@MainActor
@Suite("The sidebar's place in the window")
struct SidebarFitTests {
    final class Rows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        func numberOfRows(in tableView: NSTableView) -> Int { 4 }
        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? { NSTextField(labelWithString: "Row") }
    }

    let rows = Rows()

    func table(x: CGFloat, y: CGFloat) -> NSTableView {
        let table = NSTableView(frame: NSRect(x: x, y: y, width: 100, height: 200))
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.dataSource = rows
        table.delegate = rows
        table.reloadData()
        return table
    }

    func window(_ views: [NSView]) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        views.forEach { window.contentView?.addSubview($0) }
        window.contentView?.layoutSubtreeIfNeeded()
        views.compactMap { $0 as? NSTableView }.forEach { _ = $0.rowView(atRow: 0, makeIfNecessary: true) }
        return window
    }

    @Test("rows inside the window fit")
    func inside() {
        let fit = SidebarFit(window: window([table(x: 0, y: 50)]))
        #expect(fit.fits, "\(fit.detail)")
    }

    @Test("rows pushed above the window don't, and the detail says where they are")
    func above() {
        let fit = SidebarFit(window: window([table(x: 0, y: 250)]))
        #expect(!fit.fits)
        #expect(fit.detail.hasPrefix("first row ") && fit.detail.hasSuffix("in 0.0 to 300.0, drawn"), "\(fit.detail)")
    }

    @Test("the leftmost list is the sidebar")
    func leftmost() {
        #expect(SidebarFit(window: window([table(x: 200, y: 250), table(x: 0, y: 50)])).fits)
        #expect(!SidebarFit(window: window([table(x: 200, y: 50), table(x: 0, y: 250)])).fits)
    }

    @Test("no window or no list is a failure, not a pass")
    func nothing() {
        #expect(!SidebarFit(window: nil).fits)
        #expect(SidebarFit(window: window([])).detail == "no list in the window")
    }

    @Test("the window gets its size back")
    func sizeBack() async {
        let window = window([table(x: 0, y: 50)])
        window.contentMinSize = NSSize(width: 200, height: 100)
        let frame = window.frame
        _ = await SidebarFit.atSmallestSize(of: window, settle: .zero)
        #expect(window.frame == frame)
    }
}
