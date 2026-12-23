import SwiftUI

/// The Responsible tab: every process, grouped by the app macOS holds responsible.
///
/// `sampler/responsible.py` decides groups, attribution and every number; this file decodes
/// its JSON and draws it. Kills go back through the sampler too, which re-checks pid and
/// start time so a recycled pid is not signalled.

// ---------------------------------------------------------------- decoded sample
struct RespSample: Codable {
    var ts: Int
    var window_s: Double
    var cores: Int
    var memory: Mem
    var groups: [Group]
    var procs: [Proc]
    var unattributed: Int
    var unreadable: Int
    var zombie_parents: [ZombieParent]

    struct ZombieParent: Codable {
        var pid: Int
        var name: String
        var count: Int
    }

    struct Mem: Codable {
        var physical: Int64
        var used: Int64
        var app: Int64
        var wired: Int64
        var compressed: Int64
        var compressed_holds: Int64
        var cached: Int64
        var swap_used: Int64?
        var swap_total: Int64?
        var pressure: String
    }

    struct Group: Codable {
        var label: String
        var mem: Int64?          // nil when no member could be read
        var cmprs: Int64?
        var cpu: Double?
        var disk_r_bps: Int64?
        var disk_w_bps: Int64?
        var count: Int
        var pids: [Int]
        var ram_share: Double?
        var cpu_share: Double?
    }

    struct Proc: Codable {
        var pid: Int
        var ppid: Int
        var uid: Int
        var user: String
        var name: String
        var path: String
        var start: Int
        var age_s: Int
        var mem: Int64?
        var cmprs: Int64?
        var cpu: Double?
        var threads: Int?
        var ports: Int?
        var disk_r_bps: Int64?
        var disk_w_bps: Int64?
        var readable: Bool
        var group: String
        var via: String
    }
}

// ---------------------------------------------------------------- one table row
/// Groups and their members share one type so SwiftUI's Table can disclose children.
/// Sort keys are non-optional: an unreadable value sorts as -1, i.e. below every real 0,
/// and renders as "--" (never as an invented 0).
struct RespRow: Identifiable {
    var id: String
    var isGroup: Bool
    var name: String
    var mem: Int64
    var ramShare: Double
    var cmprs: Int64
    var cpu: Double
    var cpuShare: Double
    var diskR: Int64
    var diskW: Int64
    var threads: Int
    var ports: Int
    var count: Int
    var pid: Int
    var ageS: Int
    var user: String
    var via: String
    var weak: Bool
    var killSpecs: [String]
    var children: [RespRow]?
}

enum RespRows {
    /// Weak = we fell back to a terminal, a script or a working directory. The filter shows
    /// these alongside the unattributed.
    static func isWeak(_ via: String) -> Bool {
        via == "none" || via.contains("weak") || via.contains("cwd") || via == "working dir"
            || via == "TERM_PROGRAM"
    }

    /// Pure: sample -> rows, groups biggest first, members biggest first.
    static func build(_ s: RespSample, onlyWeak: Bool = false, search: String = "") -> [RespRow] {
        let physical = Double(max(1, s.memory.physical))
        let capacity = Double(max(1, s.cores * 100))
        var byGroup: [String: [RespSample.Proc]] = [:]
        for p in s.procs { byGroup[p.group, default: []].append(p) }
        let needle = search.lowercased()
        var rows: [RespRow] = []
        for g in s.groups {
            var members = byGroup[g.label] ?? []
            if onlyWeak { members = members.filter { isWeak($0.via) || $0.group == "UNATTRIBUTED" } }
            if !needle.isEmpty && !g.label.lowercased().contains(needle) {
                members = members.filter { $0.name.lowercased().contains(needle)
                    || $0.path.lowercased().contains(needle) || String($0.pid) == needle }
            }
            if members.isEmpty { continue }
            let kids = members.sorted { ($0.mem ?? -1) > ($1.mem ?? -1) }.map { p in
                RespRow(id: "p\(p.pid)", isGroup: false, name: p.name, mem: p.mem ?? -1,
                        ramShare: p.mem.map { Double($0) / physical * 100 } ?? -1, cmprs: p.cmprs ?? -1,
                        cpu: p.cpu ?? -1, cpuShare: p.cpu.map { $0 / capacity * 100 } ?? -1,
                        diskR: p.disk_r_bps ?? -1, diskW: p.disk_w_bps ?? -1,
                        threads: p.threads ?? -1, ports: p.ports ?? -1, count: 1, pid: p.pid,
                        ageS: p.age_s, user: p.user, via: p.via, weak: isWeak(p.via),
                        killSpecs: ["\(p.pid):\(p.start)"], children: nil)
            }
            let filtered = onlyWeak || !needle.isEmpty
            rows.append(roll(id: "g\(g.label)", name: g.label, kids: kids,
                             exact: filtered ? nil : (g.mem ?? -1, g.ram_share ?? -1,
                                                      g.cpu ?? -1, g.cpu_share ?? -1)))
        }
        return rows
    }

    /// One summary row over process rows. `exact` carries the sampler's own totals; without
    /// it (a filtered view) the row sums what is actually shown.
    static func roll(id: String, name: String, kids: [RespRow],
                     exact: (Int64, Double, Double, Double)?) -> RespRow {
        // Sum the readable values; if there are none the total is unreadable too (-1).
        func total<N: SignedNumeric & Comparable>(_ value: KeyPath<RespRow, N>) -> N {
            let known = kids.map { $0[keyPath: value] }.filter { $0 >= 0 }
            return known.isEmpty ? -1 : known.reduce(0, +)
        }
        return RespRow(
            id: id, isGroup: true, name: name,
            mem: exact?.0 ?? total(\.mem),
            ramShare: exact?.1 ?? total(\.ramShare),
            cmprs: total(\.cmprs),
            cpu: exact?.2 ?? total(\.cpu),
            cpuShare: exact?.3 ?? total(\.cpuShare),
            diskR: total(\.diskR),
            diskW: total(\.diskW),
            threads: total(\.threads),
            ports: total(\.ports),
            count: kids.count, pid: kids.count == 1 ? kids[0].pid : -1,
            ageS: kids.map(\.ageS).max() ?? 0, user: Set(kids.map(\.user)).sorted().joined(separator: ","),
            via: Set(kids.map(\.via)).count == 1 ? kids[0].via : "mixed",
            weak: kids.contains { $0.weak }, killSpecs: kids.flatMap(\.killSpecs), children: kids)
    }

    /// Rows sorted at both levels (group, process) by the table's sort order.
    static func sorted(_ rows: [RespRow], using order: [KeyPathComparator<RespRow>]) -> [RespRow] {
        rows.sorted(using: order).map { r in
            var r = r
            r.children = r.children.map { sorted($0, using: order) }
            return r
        }
    }

    static func find(_ id: RespRow.ID, in rows: [RespRow]) -> RespRow? {
        for r in rows {
            if r.id == id { return r }
            if let c = r.children, let hit = find(id, in: c) { return hit }
        }
        return nil
    }
}

// ---------------------------------------------------------------- formatting
enum Fmt {
    static func bytes(_ b: Int64) -> String {
        if b < 0 { return "--" }
        let mb = Double(b) / 1_048_576
        return mb >= 1024 ? String(format: "%.2f GB", mb / 1024) : String(format: "%.0f MB", mb)
    }
    static func rate(_ bps: Int64) -> String {
        if bps < 0 { return "--" }
        if bps == 0 { return "0" }
        let kb = Double(bps) / 1024
        return kb >= 1024 ? String(format: "%.1f MB/s", kb / 1024) : String(format: "%.0f KB/s", kb)
    }
    static func pct(_ v: Double) -> String { v < 0 ? "--" : String(format: "%.1f", v) }
    static func int(_ v: Int) -> String { v < 0 ? "--" : "\(v)" }
    static func age(_ s: Int) -> String {
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h\((s % 3600) / 60)m" }
        return "\(s / 86400)d\((s % 86400) / 3600)h"
    }
}

// ---------------------------------------------------------------- the memory strip's explainers
/// Hover text for every number in the memory strip: plain English and a rough severity guide.
enum MemExplain {
    static let items: [String: String] = [
        "Physical": "The RAM chips in this Mac. Fixed. Everything below is measured against it.",
        "Used": "App + Wired + Compressed. Running at 90%+ is normal on macOS and NOT a problem on "
         + "its own: macOS fills spare RAM on purpose. Watch Pressure and Swap instead.",
        "App": "Memory apps asked for and are using (their heaps, caches, web pages). This is "
         + "what quitting an app gets back. Big and rising in one app = that app is the culprit.",
        "Wired": "Memory the kernel has pinned and can never compress or swap (drivers, GPU, "
         + "the kernel itself). The normal size varies by Mac. If it keeps climbing, suspect a driver.",
        "Compressed": "RAM holding squeezed-up pages macOS compressed instead of swapping. Some is "
         + "healthy. Several GB and rising means the Mac is short of RAM and spending CPU on it.",
        "Cached": "File contents kept in RAM so they open fast. Freed instantly when anything "
         + "needs the space, so it is effectively free memory. Large is good.",
        "Swap": "Pages written out to the SSD because RAM ran out. Reading them back is ~1000x "
         + "slower than RAM, so heavy swapping makes the Mac feel stuck. A little is normal; several "
         + "GB and growing is the slowdown. Swap files also take disk space.",
        "Pressure": "macOS's own verdict. Normal = fine. Warning = it is compressing and swapping "
         + "hard; things slow down. Critical = it will start killing or freezing apps. The single "
         + "most trustworthy number here.",
    ]
    static func text(_ key: String) -> String { items[key] ?? "" }
}

enum ColumnHelp {
    static let memory = "Same number as Activity Monitor's Memory column (phys_footprint): what the "
        + "process owns in RAM PLUS what macOS compressed or swapped out for it. So yes, it includes swap."
    static let ramShare = "Memory as a share of this Mac's physical RAM: this process's or group's "
        + "contribution to memory pressure."
    static let compressed = "Part of Memory that macOS has compressed or swapped. High here = this "
        + "process is what the Mac is paging."
    static let cpu = "CPU over the last sample window. 100 = one full core."
    static let cpuShare = "CPU as a share of ALL cores: contribution to CPU pressure. 100 = machine saturated."
    static let disk = "Bytes read/written per second over the sample window. Other users' processes "
        + "show -- because macOS only lets their owner (or root) read this."
    static let threads = "Threads. Rarely matters by itself; worth a look only if it keeps rising."
    static let ports = "Mach ports (macOS IPC handles). Hundreds is normal for a GUI app. A count "
        + "that rises every refresh is a port leak, which can eventually destabilise the whole Mac."
    static let via = "How we know who owns it. 'responsible' = macOS says so. Anything with "
        + "'weak', 'cwd' or 'none' is a guess, and is what the Unattributed filter shows."
}

// ---------------------------------------------------------------- sampler runner
enum RespSampler {
    /// Bundled by build.sh. There is no fallback path: without its sampler the app says so.
    static var script: String? { Bundle.main.path(forResource: "responsible", ofType: "py") }
    static let python = "/usr/bin/python3"

    static func run(_ args: [String], timeout: TimeInterval = 30) -> RunResult {
        guard let s = script else {
            return RunResult(exitCode: 2, output: "[ERROR] responsible.py is not in the app bundle. "
                             + "Build with ./build.sh and run build/reaper-af.app.\n")
        }
        return Runner.run(python, ["-I", s] + args, timeout: timeout)
    }

    static func sample() -> Result<RespSample, Error> {
        let r = run(["sample", "--interval", "1"])
        guard r.exitCode == 0, let line = r.output.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let d = line.data(using: .utf8) else {
            return .failure(NSError(domain: "reaper-af", code: Int(r.exitCode),
                                    userInfo: [NSLocalizedDescriptionKey: r.output.prefix(400).description]))
        }
        return Result { try JSONDecoder().decode(RespSample.self, from: d) }
    }

    static func kill(_ specs: [String], force: Bool) -> RunResult {
        run(["kill"] + specs + ["--signal", force ? "KILL" : "TERM"])
    }
}

// ---------------------------------------------------------------- store
@MainActor
final class RespStore: ObservableObject {
    @Published var sample: RespSample?
    @Published var error: String?
    @Published var busy = false
    @Published var message: String?
    private var loop: Task<Void, Never>?
    private let live: Bool

    /// `fixed` shows one given sample and never runs the sampler. Only `--render-preview` uses it.
    init(fixed: RespSample? = nil) {
        live = fixed == nil
        sample = fixed
    }

    /// Refresh every 5s while the tab is on screen, like Activity Monitor's default. Nothing
    /// runs while the tab is hidden, so the tab costs nothing when nobody is looking.
    func start() {
        guard live, loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }
    func stop() { loop?.cancel(); loop = nil }

    func refresh() async {
        busy = true
        let r = await Task.detached { RespSampler.sample() }.value
        switch r {
        case .success(let s): sample = s; error = nil
        case .failure(let e): error = e.localizedDescription
        }
        busy = false
    }

    func kill(_ row: RespRow, force: Bool) {
        let specs = row.killSpecs
        message = "$ responsible.py kill \(specs.joined(separator: " ")) --signal \(force ? "KILL" : "TERM")"
        Task {
            let r = await Task.detached { RespSampler.kill(specs, force: force) }.value
            message = (message ?? "") + "\n" + r.output.trimmingCharacters(in: .whitespacesAndNewlines)
            await refresh()
        }
    }
}

// ---------------------------------------------------------------- views
struct ResponsiblePane: View {
    @StateObject private var store: RespStore
    @ViewState private var order = [KeyPathComparator(\RespRow.mem, order: .reverse)]
    @ViewState private var onlyWeak: Bool
    @ViewState private var search: String
    @ViewState private var selection: RespRow.ID?
    @ViewState private var killing: (RespRow, Bool)?

    @MainActor
    init(store: RespStore? = nil, search: String = "", onlyWeak: Bool = false) {
        _store = StateObject(wrappedValue: store ?? RespStore())
        _search = State(initialValue: search)
        _onlyWeak = State(initialValue: onlyWeak)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let s = store.sample { MemoryStrip(m: s.memory) }
            HStack(spacing: 10) {
                Toggle("Unattributed and weak only", isOn: $onlyWeak).toggleStyle(.checkbox)
                TextField("Search name, path or pid", text: $search).textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                    .help(["Memory: " + ColumnHelp.memory, "RAM %: " + ColumnHelp.ramShare,
                           "Compressed: " + ColumnHelp.compressed, "CPU %: " + ColumnHelp.cpu,
                           "CPU share: " + ColumnHelp.cpuShare, "Disk: " + ColumnHelp.disk,
                           "Threads: " + ColumnHelp.threads, "Ports: " + ColumnHelp.ports,
                           "How we know: " + ColumnHelp.via].joined(separator: "\n\n"))
                Spacer()
                if let s = store.sample {
                    Text("\(s.procs.count) processes, \(s.groups.count) groups, "
                         + "\(s.unattributed) unattributed, \(s.unreadable) not readable")
                        .font(.caption).foregroundStyle(.secondary)
                        .help("Other users' processes show memory, CPU, threads and ports from top, "
                              + "but no disk rate: macOS only lets their owner or root read that.")
                }
                if store.busy { ProgressView().controlSize(.small) }
            }.padding(.horizontal, 12).padding(.vertical, 6)
            if let e = store.error { Text("[ERROR] \(e)").foregroundStyle(.red).font(.caption).padding(.horizontal, 12) }
            table
            if let m = store.message {
                Divider()
                ScrollView { Text(m).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8) }.frame(maxHeight: 90)
            }
        }
        .onAppear { store.start() }
        .onDisappear { store.stop() }
        .confirmationDialog(killTitle, isPresented: .init(get: { killing != nil }, set: { if !$0 { killing = nil } })) {
            if let (row, force) = killing {
                Button(force ? "Force kill \(row.killSpecs.count)" : "Quit \(row.killSpecs.count)", role: .destructive) {
                    store.kill(row, force: force); killing = nil
                }
            }
            Button("Cancel", role: .cancel) { killing = nil }
        } message: {
            Text(killing.map { r, force in
                "\(r.name): \(r.killSpecs.count) process(es).\n\n"
                + (force ? "SIGKILL: ends them at once. Unsaved work in them is lost."
                         : "SIGTERM: asks them to exit, like Quit. Most save first.")
                + "\n\nEach pid is re-checked against its start time first, so a reused pid is never hit."
            } ?? "")
        }
    }

    private var killTitle: String {
        guard let (r, force) = killing else { return "" }
        return (force ? "Force kill " : "Quit ") + (r.isGroup ? "group \(r.name)?" : "\(r.name)?")
    }

    private var rows: [RespRow] {
        guard let s = store.sample else { return [] }
        return RespRows.sorted(RespRows.build(s, onlyWeak: onlyWeak, search: search), using: order)
    }

    private var table: some View {
        Table(of: RespRow.self, selection: $selection, sortOrder: $order) {
            Group {
                TableColumn("Name", value: \RespRow.name) { r in
                    HStack(spacing: 4) {
                        if r.weak { Image(systemName: "questionmark.circle").foregroundStyle(.orange)
                            .help("Owner is a guess (terminal, script or working directory)") }
                        Text(r.isGroup ? "\(r.name)  (\(r.count))" : r.name)
                            .fontWeight(r.isGroup ? .semibold : .regular).lineLimit(1)
                    }
                }.width(min: 220, ideal: 320)
                TableColumn("Memory", value: \RespRow.mem) { r in Text(Fmt.bytes(r.mem)).monospacedDigit() }
                    .width(80)
                TableColumn("RAM %", value: \RespRow.ramShare) { r in Text(Fmt.pct(r.ramShare)).monospacedDigit() }
                    .width(52)
                TableColumn("Compressed", value: \RespRow.cmprs) { r in Text(Fmt.bytes(r.cmprs)).monospacedDigit() }
                    .width(80)
                TableColumn("CPU %", value: \RespRow.cpu) { r in Text(Fmt.pct(r.cpu)).monospacedDigit() }
                    .width(56)
                TableColumn("CPU share", value: \RespRow.cpuShare) { r in Text(Fmt.pct(r.cpuShare)).monospacedDigit() }
                    .width(62)
            }
            Group {
                TableColumn("Disk read", value: \RespRow.diskR) { r in Text(Fmt.rate(r.diskR)).monospacedDigit() }
                    .width(74)
                TableColumn("Disk write", value: \RespRow.diskW) { r in Text(Fmt.rate(r.diskW)).monospacedDigit() }
                    .width(74)
                TableColumn("Threads", value: \RespRow.threads) { r in Text(Fmt.int(r.threads)).monospacedDigit() }
                    .width(56)
                TableColumn("Ports", value: \RespRow.ports) { r in Text(Fmt.int(r.ports)).monospacedDigit() }
                    .width(56)
                TableColumn("PID", value: \RespRow.pid) { r in Text(verbatim: r.pid < 0 ? "" : "\(r.pid)").monospacedDigit() }
                    .width(56)
                TableColumn("Age", value: \RespRow.ageS) { r in Text(Fmt.age(r.ageS)).monospacedDigit() }
                    .width(56)
                TableColumn("User", value: \RespRow.user) { r in Text(r.user).lineLimit(1) }.width(70)
                TableColumn("How we know", value: \RespRow.via) { r in Text(r.via).lineLimit(1).foregroundStyle(.secondary) }
                    .width(min: 120, ideal: 200)
            }
        } rows: {
            ForEach(rows) { g in
                if let kids = g.children, kids.count > 1 {
                    DisclosureTableRow(g) {
                        ForEach(kids) { TableRow($0) }
                    }
                } else {
                    TableRow(g)
                }
            }
        }
        .contextMenu(forSelectionType: RespRow.ID.self) { ids in
            if let id = ids.first, let row = find(id) {
                Button("Quit \(row.isGroup ? "group" : "process") (SIGTERM)") { killing = (row, false) }
                Button("Force kill \(row.isGroup ? "group" : "process") (SIGKILL)") { killing = (row, true) }
                Divider()
                Button("Copy pid:start") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.killSpecs.joined(separator: " "), forType: .string)
                }
            }
        }
    }

    private func find(_ id: RespRow.ID) -> RespRow? { RespRows.find(id, in: rows) }
}

struct MemoryStrip: View {
    let m: RespSample.Mem
    var body: some View {
        HStack(spacing: 14) {
            cell("Physical", Fmt.bytes(m.physical))
            cell("Used", Fmt.bytes(m.used))
            cell("App", Fmt.bytes(m.app))
            cell("Wired", Fmt.bytes(m.wired))
            cell("Compressed", Fmt.bytes(m.compressed))
            cell("Cached", Fmt.bytes(m.cached))
            cell("Swap", Fmt.bytes(m.swap_used ?? -1), bad: (m.swap_used ?? 0) > 4 << 30)
            cell("Pressure", m.pressure.capitalized, bad: m.pressure != "normal")
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.secondary.opacity(0.06))
    }

    private func cell(_ k: String, _ v: String, bad: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption2).foregroundStyle(.secondary)
            Text(v).font(.callout.monospacedDigit()).foregroundStyle(bad ? .red : .primary)
        }
        .help(MemExplain.text(k))
    }
}
