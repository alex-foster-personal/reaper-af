import AppKit
import SwiftUI

/// The menu bar item. It reads the sampler once a minute.
///
/// Chrome is deliberately not polled: reading its Task Manager opens and raises that window,
/// which would take the keyboard away every minute.
@MainActor
final class TrayController: NSObject {
    private var item: NSStatusItem?
    private var timer: Timer?
    private var sample: RespSample?
    private var sys = SystemStats.read()
    private let interval: TimeInterval = 60

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        self.item = item
        rebuild()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        sys = SystemStats.read()
        rebuild()
        Task.detached {
            let result = RespSampler.sample()
            await MainActor.run {
                self.sample = try? result.get()
                self.rebuild()
            }
        }
    }

    /// Menu bar text: process count, zombie count, load multiple when high. Pure.
    nonisolated static func buttonText(_ s: RespSample?, _ sys: SystemStats) -> String {
        guard let s else { return "--" }
        var bits = ["\(s.procs.count)"]
        let zombies = s.zombie_parents.reduce(0) { $0 + $1.count }
        if zombies > 0 { bits.append("\(zombies)z") }
        if sys.loadIsHigh { bits.append(String(format: "%.0fx", sys.loadPerCore)) }
        return bits.joined(separator: " ")
    }

    private func rebuild() {
        guard let item, let button = item.button else { return }
        button.image = NSImage(systemSymbolName: "list.bullet.indent", accessibilityDescription: "reaper-af")
        button.title = " " + Self.buttonText(sample, sys)
        item.menu = buildMenu()
    }

    private func row(_ text: String) -> NSMenuItem {
        let mi = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        mi.isEnabled = false
        return mi
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        mi.target = self
        return mi
    }

    private func buildMenu() -> NSMenu {
        let m = NSMenu()
        if let s = sample {
            m.addItem(row("Processes: \(s.procs.count)"))
            for z in s.zombie_parents.prefix(3) {
                m.addItem(row("Zombies: \(z.count) held by \(z.name) (pid \(z.pid))"))
            }
        } else {
            m.addItem(row("No process sample yet"))
        }
        m.addItem(.separator())
        m.addItem(row(String(format: "Load: %.2f per core (%d cores)", sys.loadPerCore, sys.cores)))
        m.addItem(row("RAM: " + (sys.memUsedPercent.map { String(format: "%.0f%% used", $0) } ?? "--")))
        m.addItem(row("Compressed: " + (sys.compressedMB.map { "\($0) MB" } ?? "--")))
        m.addItem(row("Swap: " + (sys.swapUsedMB.map { "\($0) MB" } ?? "--")))
        m.addItem(.separator())
        m.addItem(action("Open reaper-af", #selector(openWindow)))
        m.addItem(action("Chrome tasks...", #selector(openChrome)))
        m.addItem(action("Refresh now", #selector(refreshNow)))
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit reaper-af", action: #selector(NSApplication.terminate(_:)),
                             keyEquivalent: "q"))
        return m
    }

    @objc private func refreshNow() { refresh() }

    @objc private func openWindow() {
        NSApp.activate(ignoringOtherApps: true)
        for w in NSApp.windows where w.canBecomeMain {
            w.makeKeyAndOrderFront(nil)
            return
        }
        // The window was closed. Opening our own bundle makes SwiftUI build it again.
        NSWorkspace.shared.open(Bundle.main.bundleURL)
    }

    @objc private func openChrome() {
        openWindow()
        NotificationCenter.default.post(name: .reaperShowChrome, object: nil)
    }
}

extension Notification.Name {
    static let reaperShowChrome = Notification.Name("io.github.alex-foster-personal.reaper-af.showChrome")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let tray = TrayController()
    func applicationDidFinishLaunching(_ note: Notification) { tray.install() }
    /// Closing the window leaves the menu bar item running.
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }
}
