import SwiftUI

/// `--render-preview DIR` draws the app's own window into PNG files, for the README. Every process in it is
/// made up. The window is never put on screen, and no process, menu bar item or Chrome is touched.
@MainActor
enum Preview {
    static func write(to dir: URL) throws -> [String] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var names: [String] = []
        func save(_ name: String, _ shot: Shot) throws {
            try shot.png().write(to: dir.appendingPathComponent(name + ".png"), options: .atomic)
            names.append(name + ".png")
        }
        let table = Shot(root())
        try save("groups", table)
        try table.open("Claude Code: photo-album")
        try save("group-open", table)
        for step in 1...8 {
            try table.scrollSideways(to: Double(step) / 8)
            try save("scrolled-\(step)", table)
        }
        try save("guesses", Shot(root(onlyWeak: true)))
        for count in 1...4 { try save("search-\(count)", Shot(root(search: String("node".prefix(count))))) }
        let chrome = ChromeStore()
        chrome.tasks = ChromeTasks.ranked(chromeTasks)
        try save("chrome", Shot(RootView(tab: "chrome", chrome: chrome)))
        return names
    }

    /// The first picture alone, for the self-test.
    static func groups() throws -> Data { try Shot(root()).png() }

    private static func root(search: String = "", onlyWeak: Bool = false) -> RootView {
        RootView(pane: ResponsiblePane(store: RespStore(fixed: sample), search: search, onlyWeak: onlyWeak))
    }

    /// The real view in a window that is never ordered in.
    @MainActor
    private final class Shot {
        private let window: NSWindow
        private let host: NSHostingView<RootView>

        init(_ view: RootView) {
            NSApplication.shared.setActivationPolicy(.prohibited)
            host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 904, height: 620)
            window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            settle()
        }

        func open(_ group: String) throws {
            let outline = try table()
            guard let row = RespRows.build(sample).firstIndex(where: { $0.name == group }) else {
                throw Failure(message: "no group called \(group)")
            }
            outline.expandItem(outline.item(atRow: row))
            settle()
        }

        /// 0 is the first column, 1 the last.
        func scrollSideways(to part: Double) throws {
            let outline = try table()
            guard let scroll = outline.enclosingScrollView else { throw Failure(message: "the table does not scroll") }
            let clip = scroll.contentView
            let x = (outline.frame.width - clip.bounds.width) * part
            clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
            scroll.reflectScrolledClipView(clip)
            // On screen the headings follow by themselves.
            if let headings = outline.headerView?.superview as? NSClipView {
                headings.scroll(to: NSPoint(x: x, y: headings.bounds.minY))
            }
            settle()
        }

        func png() throws -> Data {
            let size = host.bounds.size
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
                throw Failure(message: "could not make a bitmap")
            }
            bitmap.size = size
            // A hosting view leaves the window's own background out, so paint it first.
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            window.appearance?.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                host.bounds.fill()
            }
            NSGraphicsContext.restoreGraphicsState()
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else {
                throw Failure(message: "could not encode the PNG")
            }
            return data
        }

        private func table() throws -> NSOutlineView {
            func find(_ view: NSView) -> NSOutlineView? {
                (view as? NSOutlineView) ?? view.subviews.lazy.compactMap(find).first
            }
            guard let hit = find(host) else { throw Failure(message: "the view has no table") }
            return hit
        }

        /// Give SwiftUI and the table a few turns of the run loop to fill in their rows.
        private func settle() {
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }
    }

    struct Failure: Error, CustomStringConvertible {
        var message: String
        var description: String { message }
    }

    // MARK: - made-up data

    /// (group, how it is known, [(process, MB, compressed MB, CPU %, threads)]). Biggest group first.
    private static let table: [(String, String, [(String, Int, Int, Double, Int)])] = [
        ("Claude Code: photo-album", "CLAUDE_CODE_SESSION_NAME (under Terminal)", [
            ("node thumbnails.js", 4812, 1630, 142.6, 23), ("python3 face_groups.py", 2310, 410, 88.1, 14),
            ("node dev-server.js", 1204, 296, 6.4, 19), ("Claude Code", 612, 88, 3.2, 17),
            ("esbuild", 186, 40, 0.8, 12), ("zsh", 9, 4, 0, 1)]),
        ("Google Chrome", "responsible", [
            ("Google Chrome", 842, 120, 4.1, 46), ("Google Chrome Helper (Renderer)", 1310, 260, 11.7, 21),
            ("Google Chrome Helper (Renderer)", 706, 180, 2.0, 19), ("Google Chrome Helper (GPU)", 624, 72, 5.3, 28)]),
        ("Codex", "responsible", [
            ("Codex", 688, 140, 2.2, 38), ("node test-watch.js", 1480, 520, 37.4, 22), ("codex", 244, 60, 1.1, 16)]),
        ("Sample Editor", "responsible", [
            ("Sample Editor", 934, 210, 3.8, 41), ("node language-server.js", 720, 300, 1.4, 13)]),
        ("Docker", "responsible", [("Virtual Machine Service", 1420, 610, 9.6, 18), ("Docker", 212, 90, 0.4, 24)]),
        ("launchd: com.example.nightly-backup", "launchd label", [("python3 backup.py", 536, 20, 21.5, 4)]),
        ("Terminal: ~/code/chess-game", "responsible + cwd", [
            ("node replay.js", 388, 244, 0, 11), ("python3 train.py", 96, 80, 0, 3)]),
        ("recipe-worker", "REAPER_AF_OWNER", [("node import-recipes.js", 342, 30, 12.9, 11)]),
        ("Music", "responsible", [("Music", 296, 64, 1.2, 22)]),
        ("cwd: ~/code/weather-map", "working dir", [("node tiles.js", 208, 150, 0, 11)]),
        ("Terminal", "responsible (weak: terminal or script)", [("Terminal", 142, 38, 0.3, 9), ("ssh", 8, 2, 0, 1)]),
        ("UNATTRIBUTED", "none", [("helper-tool", 34, 12, 0, 3)]),
        ("macOS (system)", "system path or other user", [("WindowServer", 1120, 90, 14.2, 25), ("mds_stores", 210, 70, 0.9, 7),
                                      ("kernel_task", -1, -1, 7.1, 640)]),
    ]

    static let sample: RespSample = {
        let physical: Int64 = 24 << 30, cores = 10
        var pid = 4310
        var procs: [RespSample.Proc] = [], groups: [RespSample.Group] = []
        for (g, (label, via, members)) in table.enumerated() {
            let mine = members.enumerated().map { i, m -> RespSample.Proc in
                pid += 7
                let readable = m.1 >= 0, system = label.hasPrefix("macOS")
                return RespSample.Proc(
                    pid: pid, ppid: 1, uid: system ? 0 : 501, user: system ? "root" : "example", name: m.0,
                    path: "/example/\(m.0)", start: 1_700_000_000 + pid, age_s: 5400 + 7919 * ((g * 5 + i) % 23),
                    mem: readable ? Int64(m.1) << 20 : nil, cmprs: readable ? Int64(m.2) << 20 : nil, cpu: m.3,
                    threads: m.4, ports: m.4 * 9 + 31, disk_r_bps: system ? nil : Int64(m.3 * 3100),
                    disk_w_bps: system ? nil : Int64(m.3 * 5200), readable: readable, group: label,
                    via: m.0 == label ? "bundle" : via)
            }
            let mem = mine.compactMap(\.mem).reduce(0, +), cpu = mine.compactMap(\.cpu).reduce(0, +)
            groups.append(.init(label: label, mem: mem, cmprs: nil, cpu: cpu, disk_r_bps: nil, disk_w_bps: nil,
                                count: mine.count, pids: mine.map(\.pid),
                                ram_share: Double(mem) / Double(physical) * 100, cpu_share: cpu / Double(cores)))
            procs += mine
        }
        groups.sort { ($0.mem ?? 0) > ($1.mem ?? 0) }
        return RespSample(
            ts: 0, window_s: 1, cores: cores,
            memory: .init(physical: physical, used: 21_940 << 20, app: 14_310 << 20, wired: 3_270 << 20,
                          compressed: 4_360 << 20, compressed_holds: 9_800 << 20, cached: 1_890 << 20,
                          swap_used: 5_210 << 20, swap_total: 6 << 30,
                          pressure: "warning"),
            groups: groups, procs: procs, unattributed: 1, unreadable: 1, zombie_parents: [])
    }()

    private static let chromeTasks: [ChromeTasks.Item] = [
        .init(kind: "Tab", name: "Photo Album: 2,400 thumbnails", memoryMB: 1310, cpu: 11.7, pid: 5102),
        .init(kind: "Browser", name: "Browser", memoryMB: 842, cpu: 4.1, pid: 5001),
        .init(kind: "Tab", name: "Chess Game: replay viewer", memoryMB: 706, cpu: 2.0, pid: 5140),
        .init(kind: "GPU Process", name: "GPU Process", memoryMB: 624, cpu: 5.3, pid: 5008),
        .init(kind: "Tab", name: "Recipe Site: draft post", memoryMB: 388, cpu: 0.6, pid: 5166),
        .init(kind: "Extension", name: "Example Reader", memoryMB: 121, cpu: 0.1, pid: 5031),
    ]
}
