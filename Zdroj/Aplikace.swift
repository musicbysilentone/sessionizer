import AppKit
import SwiftUI

@main
struct Spusteni {
    @MainActor static let delegate = Delegat()

    @MainActor static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

@MainActor
final class Delegat: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = Model()
    private var window: NSWindow?
    private var panel: NSPanel?
    private var odpocty: [NSPanel] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = menu()

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "SESSIONIZER"
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = NSColor(red: 0.055, green: 0.047, blue: 0.078, alpha: 1)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: HlavniObrazovka(model: model))
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window

        model.onFaze = { [weak self] faze in self?.zmena(faze) }
        model.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func zmena(_ faze: Faze) {
        odpocty.forEach { $0.orderOut(nil) }
        odpocty = []
        if faze == .odpocet {
            ukazOdpocet()
            return
        }
        if faze == .nahrava {
            ukazPanel()
        } else {
            panel?.orderOut(nil)
            if faze != .uklada { window?.makeKeyAndOrderFront(nil) }
        }
    }

    /// Odpočítávání na každém displeji. Klikání jím projde do oken pod ním.
    private func ukazOdpocet() {
        odpocty = NSScreen.screens.map { screen in
            let new = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
            new.level = .screenSaver
            new.isOpaque = false
            new.backgroundColor = .clear
            new.hasShadow = false
            new.ignoresMouseEvents = true
            new.hidesOnDeactivate = false
            new.isReleasedWhenClosed = false
            new.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            new.contentView = NSHostingView(rootView: Odpocitavani(model: model))
            new.setFrame(screen.frame, display: true)
            new.orderFrontRegardless()
            return new
        }
    }

    private func ukazPanel() {
        if panel == nil {
            let new = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 72),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            new.level = .floating
            new.isOpaque = false
            new.backgroundColor = .clear
            new.hasShadow = true
            new.isMovableByWindowBackground = true
            new.hidesOnDeactivate = false
            new.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            new.contentView = KlikaciView(rootView: MaleOvladani(model: model))
            if let screen = NSScreen.main?.visibleFrame {
                new.setFrameOrigin(NSPoint(x: screen.midX - 240, y: screen.minY + 24))
            }
            panel = new
        }
        panel?.orderFrontRegardless()
    }

    /// Zavření okna při nahrávání ho jen schová, nahrává se dál.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if model.faze == .odpocet || model.faze == .nahrava || model.faze == .uklada {
            sender.orderOut(nil)
            return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window?.makeKeyAndOrderFront(nil)
        return true
    }

    /// Ukončení při nahrávání video nejdřív uloží.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.faze == .uklada { return .terminateCancel }
        guard model.faze == .nahrava else { return .terminateNow }
        model.zastav { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    private func menu() -> NSMenu {
        let main = NSMenu()
        let item = NSMenuItem()
        main.addItem(item)
        let app = NSMenu()
        app.addItem(withTitle: "Skrýt SESSIONIZER", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Ukončit SESSIONIZER", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = app
        return main
    }
}
