import AppKit

if ShelfCheck.isAsked { ShelfCheck.run() }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.mainMenu = MainMenu.make()
    // Accessory = menu-bar only, no Dock icon.
    app.setActivationPolicy(.accessory)
    app.run()
}
