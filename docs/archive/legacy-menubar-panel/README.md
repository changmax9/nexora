# Archived Legacy Menu Bar Liquid Glass Popover

These files are an archived backup of Nexora's previous left-click SwiftUI Liquid Glass menu bar popover (`NSPanel` + `NSHostingView` + global mouse dismiss monitors):

- `MenuBarPanelView.swift` (formerly `Sources/ClashGlassCore/Views/MenuBarPanelView.swift`)
- `MenuBarSearchField.swift` (formerly `Sources/ClashGlassCore/Views/MenuBarSearchField.swift`)
- `MenuBarSearchEditingTests.swift` (formerly `Tests/ClashGlassTests/MenuBarSearchEditingTests.swift`)
- `MenuBarPanelController.legacy.swift` (snapshot of `Sources/ClashGlass/MenuBarPanelController.swift` prior to the native `NSMenu` replacement)

## Why Archived

Replaced by a pure AppKit native `NSMenu` attached directly to `NSStatusItem.menu` (`Sources/ClashGlass/MenuBarPanelController.swift`), with native proxy-group submenus for node selection, Outbound Mode, TUN toggle, Connect/Disconnect, Open Main Window, and Quit:

- Instant native macOS menu interaction (left-click & right-click, keyboard navigation, native submenus)
- Zero `NSPanel`, zero `NSHostingView`, and zero `NSEvent` local/global mouse monitors in the menu bar host
- Removes unused SwiftUI popover code from the compiled `Nexora` binary while keeping a clean backup here if ever referenced again
