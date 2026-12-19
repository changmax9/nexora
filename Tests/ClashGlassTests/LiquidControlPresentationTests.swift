import AppKit
import SwiftUI
import Testing
@testable import ClashGlassCore

/// Use real first-responder and mouse dispatch. Testing the bound strings alone
/// misses glass layers intercepting clicks or replacing the active field editor.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["NEXORA_PRESENTATION_TESTS"] == "1"))
func clearGlassKeepsSearchEditingAndRowActivationIndependent() async throws {
    _ = NSApplication.shared
    let state = GlassInteractionState()
    @Bindable var model = state
    let view = VStack(spacing: 8) {
        SearchCapsule(text: $model.query, placeholder: "搜索", clearLabel: "清空")
        Button { state.selections += 1 } label: {
            Text("东京").frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(LiquidRowStyle(selected: true))
    }
    .frame(width: 280, height: 72)
    let host = NSHostingView(rootView: view)
    let window = NSWindow(contentRect: .init(x: -5000, y: -5000, width: 280, height: 72),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFront(nil)
    defer { window.close() }
    try await Task.sleep(for: .milliseconds(120))

    func click(_ x: CGFloat, _ y: CGFloat) async throws {
        host.layoutSubtreeIfNeeded()
        let point = host.convert(CGPoint(x: x, y: host.isFlipped ? y : host.bounds.height - y), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            ))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(60))
    }

    try await click(80, 16)
    let editor = try #require(window.firstResponder as? NSTextView)
    editor.insertText("东京", replacementRange: editor.selectedRange())
    try await Task.sleep(for: .milliseconds(70))
    #expect(state.query == "东京")
    try await click(257, 16)
    #expect(state.query.isEmpty)
    #expect(state.selections == 0)
    let active = try #require(window.firstResponder as? NSTextView)
    active.insertText("新加坡", replacementRange: active.selectedRange())
    try await Task.sleep(for: .milliseconds(70))
    #expect(state.query == "新加坡")
    try await click(18, 56)
    #expect(state.selections == 1)
    #expect(state.query == "新加坡")
}

@MainActor @Observable
private final class GlassInteractionState {
    var query = ""
    var selections = 0
}

/// The selection track owns the only glass lens. Moving the pointer across an
/// idle choice must affect its label alone, including on a dark background.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["NEXORA_PRESENTATION_TESTS"] == "1"))
func hoveringAnUnselectedChoiceKeepsTheSurroundingPixelsClear() throws {
    _ = NSApplication.shared
    for scheme in [ColorScheme.dark, .light] {
        let button = Button(action: {}) {
            Rectangle().frame(width: 8, height: 8).frame(width: 64, height: 26)
        }
        .buttonStyle(LiquidChoiceStyle(selected: false, hovering: true))
        .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: button)
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        let middle = bitmap.pixelsHigh / 2
        // Check that the foreground rendered before checking its margins.
        #expect(try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: middle)).alphaComponent > 0.9)
        for x in [2, 8, bitmap.pixelsWide - 9, bitmap.pixelsWide - 3] {
            #expect(try #require(bitmap.colorAt(x: x, y: middle)).alphaComponent == 0)
        }
    }
}
