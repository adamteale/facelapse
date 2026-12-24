import AppKit
import SwiftUI
import FacelapseCore

@main
final class Main: NSObject, NSApplicationDelegate {
    static func main() {
        // Shader-source validation: exits non-zero with the compiler error
        // instead of crashing later at first renderer creation.
        if CommandLine.arguments.contains("--check-shaders") {
            if let err = TimelapseRenderer.validateShaders() {
                fputs("shader compile FAILED: \(err)\n", stderr)
                exit(1)
            }
            print("shaders OK")
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = Main()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenus()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Facelapse"
        window.contentView = NSHostingView(rootView: RootView())
        window.center()
        // Remember position + size across relaunches (autosave). Set AFTER
        // center: the first launch keeps the centered default; later
        // launches restore the saved frame from NSUserDefaults.
        window.setFrameAutosaveName("FacelapseMainWindow")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Bare SwiftPM executables get no menu bar — without an app menu there
    /// is no Quit item and Cmd+Q has nothing to trigger. Standard App menu
    /// + Window menu (Cmd+Q quit, Cmd+M minimize, About panel).
    private func setupMenus() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(
            title: "About Facelapse",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(
            title: "Hide Facelapse",
            action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        let hideOthers = NSMenuItem(
            title: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(
            title: "Quit Facelapse",
            action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(
            title: "Minimize",
            action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(NSMenuItem(
            title: "Zoom",
            action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }
}