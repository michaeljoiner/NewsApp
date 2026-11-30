import AppKit
import SwiftUI
import XCTest
@testable import NewsApp

@MainActor
final class ArticleListLayoutTests: XCTestCase {
    func testFirstSelectedRowMeetsTopOfViewport() async throws {
        for width in [420.0, 720.0] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 400),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: Fixture(selected: 3))
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            var table: NSTableView?
            for _ in 0..<40 {
                host.layoutSubtreeIfNeeded()
                table = findTable(in: host)
                if let table, table.numberOfRows > 0 { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let list = try XCTUnwrap(table)
            let scroll = try XCTUnwrap(list.enclosingScrollView)
            for selection in [3, 0] {
                host.rootView = Fixture(selected: selection)
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(list.selectedRow, selection)
                let firstRow = list.convert(list.rect(ofRow: 0), to: scroll.contentView)
                let gap = firstRow.minY - scroll.contentView.bounds.minY
                XCTAssertEqual(gap, 0, accuracy: 0.5,
                               "First row leaves a strip at width \(width), selection \(selection)")
            }
        }
    }

    private func findTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { self.findTable(in: $0) }.first
    }

    private struct Fixture: View {
        let selected: Int
        var body: some View {
            List(selection: .constant(Optional(selected))) {
                ForEach(0..<8) { row in
                    Text("Article \(row)").frame(height: 80).tag(Optional(row))
                        .listRowBackground((row == selected ? Color.blue : Color.clear).background(ListTopInsetZeroer()))
                }
            }
            .modifier(ArticleListChromeModifier())
        }
    }
}
