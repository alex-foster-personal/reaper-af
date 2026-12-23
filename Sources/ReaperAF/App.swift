import SwiftUI

struct ReaperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        WindowGroup("reaper-af") { RootView() }
            .defaultSize(width: 1280, height: 800)
    }
}

struct RootView: View {
    @StateObject private var chrome: ChromeStore
    @ViewState private var tab: String
    private let pane: ResponsiblePane

    @MainActor
    init(tab: String? = nil, chrome: ChromeStore? = nil, pane: ResponsiblePane? = nil) {
        _tab = State(initialValue: tab ?? Self.tabFromArguments)
        _chrome = StateObject(wrappedValue: chrome ?? ChromeStore())
        self.pane = pane ?? ResponsiblePane()
    }

    private static var tabFromArguments: String {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--tab"), i + 1 < a.count, a[i + 1] == "chrome" else { return "responsible" }
        return "chrome"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("", selection: $tab) {
                Text("Responsible").tag("responsible")
                Text("Chrome").tag("chrome")
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 300).padding(8)
            if tab == "chrome" {
                ChromePane(store: chrome)
                    .onAppear { if chrome.tasks.isEmpty { chrome.load() } }
            } else {
                pane
            }
        }
        .frame(minWidth: 880, minHeight: 620)
        .onReceive(NotificationCenter.default.publisher(for: .reaperShowChrome)) { _ in
            tab = "chrome"
            chrome.load()
        }
    }
}

@MainActor
final class ChromeStore: ObservableObject {
    @Published var tasks: [ChromeTasks.Item] = []
    @Published var error: String?
    @Published var message: String?
    @Published var busy = false

    func load() {
        guard !busy else { return }
        busy = true
        Task.detached {
            let result = Result { try ChromeTasks.read() }
            await MainActor.run {
                switch result {
                case .success(let t): self.tasks = t; self.error = nil
                case .failure(let e): self.tasks = []; self.error = "\(e)"
                }
                self.busy = false
            }
        }
    }

    func end(_ item: ChromeTasks.Item) {
        busy = true
        let pid = item.pid
        Task.detached {
            let result = Result { try ChromeTasks.endTask(pid: pid) }
            await MainActor.run {
                switch result {
                case .success(let s): self.message = "[OK] \(s)"
                case .failure(let e): self.message = "[ERROR] \(e)"
                }
                self.busy = false
                self.load()
            }
        }
    }
}

struct ChromePane: View {
    @ObservedObject var store: ChromeStore
    @ViewState private var killing: ChromeTasks.Item?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Chrome Task Manager").font(.headline)
                Spacer()
                if store.busy { ProgressView().controlSize(.small) }
                else { Button("Refresh") { store.load() } }
            }
            if let e = store.error {
                Text(e).font(.caption).foregroundStyle(.red)
                if e.contains("Accessibility") {
                    Button("Grant Accessibility") {
                        // Prompting adds the app to the list, so there is a row to switch on.
                        ChromeTasks.requestTrust()
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
            if let m = store.message {
                Text(m).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            List(store.tasks) { t in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(t.kind).font(.caption2).foregroundStyle(.secondary)
                        Text(t.name).lineLimit(1).truncationMode(.middle)
                    }
                    if t.isProtected {
                        Image(systemName: "lock.fill").foregroundStyle(.orange).help("May hold unsaved work")
                    }
                    Spacer()
                    // A reading Chrome did not publish shows as "--", never as 0.
                    Text(t.memoryMB.map { "\($0) MB" } ?? "--").monospacedDigit()
                    Text(t.cpu.map { String(format: "%.1f%%", $0) } ?? "--")
                        .monospacedDigit().foregroundStyle(.secondary).frame(width: 56, alignment: .trailing)
                    Button("End task") { killing = t }.disabled(!t.killable || store.busy)
                }
            }
            Text("Ending a task leaves the tab in place; it reloads when clicked. It is a kill, not a "
                 + "discard, so unsaved page state is lost.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .confirmationDialog("End this Chrome task?", isPresented: .init(
            get: { killing != nil }, set: { if !$0 { killing = nil } })) {
            if let k = killing {
                Button("End task \(String(k.pid))", role: .destructive) { store.end(k); killing = nil }
            }
            Button("Cancel", role: .cancel) { killing = nil }
        } message: {
            Text(killing.map { k in
                "\(k.name)\n\n"
                + (k.isProtected ? "This looks like a page that may hold unsaved work.\n\n" : "")
                + "Anything unsaved in the page is lost."
            } ?? "")
        }
    }
}
