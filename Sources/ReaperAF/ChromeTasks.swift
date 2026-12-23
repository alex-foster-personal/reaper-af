import ApplicationServices
import AppKit
import Foundation

/// Chrome's own Task Manager, read through the macOS accessibility API.
///
/// A renderer's command line does not say which tab it is, so `ps` gives cost without
/// identity. Chrome's Task Manager (Window > Task Manager) lists task name, memory, CPU and
/// process id together, and its table is exposed to accessibility.
///
/// "End task" here presses Chrome's own button. The tab stays in the strip and reloads when
/// clicked. It is NOT a discard: `beforeunload` does not run, so unsaved page state is lost.
enum ChromeTasks {

    /// Tasks that get an extra warning before a kill. Chrome's Task Manager shows a tab's
    /// title rather than its URL, so title words matter as much as host names. This is a
    /// hint only: a page that matches nothing can still hold unsaved work.
    static let protectedHosts = ["mail.google.com", "docs.google.com", "sheets.google.com", "localhost",
                                 "127.0.0.1", "github.com", "youtube.com", "figma.com", "notion.so"]
    static let protectedTitleWords = ["gmail", "inbox", "google docs", "google sheets", "figma", "notion",
                                      "youtube", "compose", "draft", "checkout", "- edit", "editing",
                                      "pull request", "issue #", "untitled"]

    struct Item: Identifiable {
        var id: Int { pid }
        var kind: String       // Tab, Subframe, GPU Process, Browser, Extension, ...
        var name: String
        var memoryMB: Int?     // nil when Chrome did not publish one. Never defaulted to 0.
        var cpu: Double?
        var pid: Int
        var isProtected: Bool {
            let l = name.lowercased()
            return protectedHosts.contains { l.contains($0) }
                || protectedTitleWords.contains { l.contains($0) }
        }
        /// Ending Browser quits Chrome, and the GPU process is shared by every tab.
        var killable: Bool { pid > 0 && kind != "Browser" && kind != "GPU Process" }
    }

    enum Failure: Error, CustomStringConvertible {
        case notTrusted, chromeNotRunning, noTaskManager, noTable
        case rowGone(Int), rowMoved(Int, Int), buttonDisabled, killFailed(Int), chromeOwn(String)
        var description: String {
            switch self {
            case .notTrusted: return "reaper-af needs Accessibility permission (System Settings > Privacy & Security > Accessibility)."
            case .chromeNotRunning: return "Google Chrome is not running."
            case .noTaskManager: return "Could not open Chrome's Task Manager window."
            case .noTable: return "Chrome's Task Manager exposed no table."
            case .rowGone(let p): return "pid \(p) is no longer in Chrome's Task Manager."
            case .rowMoved(let want, let got): return "refused: the table re-sorted (wanted pid \(want), row now holds \(got))."
            case .buttonDisabled: return "Chrome's End task button did not enable."
            case .chromeOwn(let k): return "refused: ending Chrome's \(k) would take down more than one tab."
            case .killFailed(let p): return "Chrome accepted End task but pid \(p) is still alive."
            }
        }
    }

    /// Ask macOS to add this app to the Accessibility list and show its prompt. A plain
    /// AX call does not add the row; only the prompting variant does.
    @discardableResult
    static func requestTrust() -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue()
                                       as String: true] as CFDictionary)
    }

    // MARK: - AX helpers

    private static func kids(_ e: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v) == .success,
              let a = v as? [AXUIElement] else { return [] }
        return a
    }
    private static func s(_ e: AXUIElement, _ k: String) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success else { return "" }
        if let x = v as? String { return x }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }
    private static func role(_ e: AXUIElement) -> String { s(e, kAXRoleAttribute as String) }

    /// A cell's text can sit on the cell or on a static-text child, depending on the column.
    private static func cellText(_ c: AXUIElement) -> String {
        for k in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] as [String] {
            let t = s(c, k)
            if !t.isEmpty { return t }
        }
        for child in kids(c) {
            let t = s(child, kAXValueAttribute as String)
            if !t.isEmpty { return t }
        }
        return ""
    }

    private static func chromeApp() throws -> AXUIElement {
        guard AXIsProcessTrusted() else { throw Failure.notTrusted }
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.google.Chrome" }) else { throw Failure.chromeNotRunning }
        return AXUIElementCreateApplication(app.processIdentifier)
    }

    private static func taskManagerWindow(_ ax: AXUIElement) -> AXUIElement? {
        kids(ax).first { s($0, kAXTitleAttribute as String).contains("Task Manager") }
    }

    /// Opens the Task Manager by driving Chrome's own menu. This brings Chrome forward, so
    /// it runs only when asked for, never on a timer.
    private static func openTaskManager(_ ax: AXUIElement) throws -> AXUIElement {
        if let w = taskManagerWindow(ax) { return w }
        var menuBar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXMenuBarAttribute as CFString, &menuBar) == .success,
              let bar = menuBar else { throw Failure.noTaskManager }
        // swiftlint:disable:next force_cast
        for item in kids(bar as! AXUIElement) where s(item, kAXTitleAttribute as String) == "Window" {
            for menu in kids(item) {
                for entry in kids(menu) where s(entry, kAXTitleAttribute as String) == "Task Manager" {
                    AXUIElementPerformAction(entry, kAXPressAction as CFString)
                    for _ in 0..<20 {
                        Thread.sleep(forTimeInterval: 0.15)
                        if let w = taskManagerWindow(ax) { return w }
                    }
                }
            }
        }
        throw Failure.noTaskManager
    }

    private static func findTable(_ e: AXUIElement, _ d: Int = 0) -> AXUIElement? {
        if d > 20 { return nil }
        if role(e) == "AXTable" { return e }
        for c in kids(e) { if let t = findTable(c, d + 1) { return t } }
        return nil
    }

    private static func endTaskButton(_ e: AXUIElement, _ d: Int = 0) -> AXUIElement? {
        if d > 16 { return nil }
        if role(e) == "AXButton", s(e, kAXDescriptionAttribute as String) == "End task" { return e }
        for c in kids(e) { if let b = endTaskButton(c, d + 1) { return b } }
        return nil
    }

    // MARK: - Parsing (pure, so the selftest can drive it without Chrome)

    /// "408 MB" or "1,024 MB" to whole megabytes. nil for "?" or an unknown unit.
    static func parseMemoryMB(_ text: String) -> Int? {
        let t = text.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
        let parts = t.split(whereSeparator: \.isWhitespace)
        guard parts.count == 2, let n = Double(parts[0]) else { return nil }
        switch parts[1].uppercased() {
        case "K", "KB": return Int(n / 1024)
        case "M", "MB": return Int(n)
        case "G", "GB": return Int(n * 1024)
        default: return nil
        }
    }

    /// Parse one row's cell strings. Returns nil for the header row and anything with no pid.
    static func parseRow(_ cells: [String]) -> Item? {
        guard cells.count >= 5 else { return nil }
        // A tab title is a web page's text. Control characters are dropped here, so no
        // listing or message built from a row can carry them to a terminal.
        let task = String(String.UnicodeScalarView(
            cells[0].unicodeScalars.filter { $0.properties.generalCategory != .control }))
        if task.hasPrefix("Column ") { return nil }          // the header row
        guard let pid = Int(cells[4].trimmingCharacters(in: .whitespaces)) else { return nil }

        var kind = task, name = task      // no "Kind: " prefix: the whole cell is both
        if let r = task.range(of: ": ") {
            kind = String(task[task.startIndex..<r.lowerBound])
            name = String(task[r.upperBound...])
        }
        // A cell Chrome did not fill stays absent: an invented 0 would sort a heavy tab last.
        let mem = parseMemoryMB(cells[1])
        let cpu = Double(cells[2].trimmingCharacters(in: .whitespaces))
        return Item(kind: kind, name: name, memoryMB: mem, cpu: cpu, pid: pid)
    }

    /// Sort for display: biggest first, unknown memory last but never dropped.
    static func ranked(_ ts: [Item]) -> [Item] {
        ts.sorted {
            switch ($0.memoryMB, $1.memoryMB) {
            case let (a?, b?): return a == b ? $0.pid < $1.pid : a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return $0.pid < $1.pid
            }
        }
    }

    // MARK: - Live

    static func read() throws -> [Item] {
        let ax = try chromeApp()
        let win = try openTaskManager(ax)
        guard let table = findTable(win) else { throw Failure.noTable }
        var out: [Item] = []
        for row in kids(table) where role(row) == "AXRow" {
            let cells = kids(row).map(cellText)
            if let t = parseRow(cells) { out.append(t) }
        }
        return ranked(out)
    }

    /// Select the row holding `pid` and press Chrome's End task.
    ///
    /// The table re-sorts live, so acting on a row index is a race that can end a different
    /// tab. The row is found by pid, and its pid is re-read just before the press.
    @discardableResult
    static func endTask(pid: Int) throws -> String {
        let ax = try chromeApp()
        let win = try openTaskManager(ax)
        guard let table = findTable(win) else { throw Failure.noTable }
        guard let button = endTaskButton(win) else { throw Failure.noTaskManager }

        let rows = kids(table).filter { role($0) == "AXRow" }
        guard let row = rows.first(where: { parseRow(kids($0).map(cellText))?.pid == pid })
        else { throw Failure.rowGone(pid) }

        AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        Thread.sleep(forTimeInterval: 0.35)

        // Re-read AFTER selecting: this is the check that makes the race safe.
        guard let now = parseRow(kids(row).map(cellText)) else { throw Failure.rowGone(pid) }
        guard now.pid == pid else { throw Failure.rowMoved(pid, now.pid) }
        guard now.killable else { throw Failure.chromeOwn(now.kind) }
        guard s(button, kAXEnabledAttribute as String) == "1" else { throw Failure.buttonDisabled }

        AXUIElementPerformAction(button, kAXPressAction as CFString)

        // Confirm the process actually went. Chrome accepting the press is not evidence.
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.2)
            if kill(pid_t(pid), 0) != 0 { return "ended \(now.kind): \(now.name) (pid \(pid))" }
        }
        throw Failure.killFailed(pid)
    }
}
