import Foundation

/// `--selftest` drives the pure rules with made-up fixtures. It signals no process, opens no
/// window and does not touch Chrome.
enum SelfTest {
    static func run() -> Int32 {
        var checks: [(String, Bool)] = []
        func ck(_ d: String, _ c: Bool) { checks.append((d, c)) }

        // --- Chrome Task Manager rows ------------------------------------------------
        let header = ["Column Task", "Column Memory footprint", "Column CPU", "Column Network", "Column Process ID"]
        ck("the header row is not a task", ChromeTasks.parseRow(header) == nil)
        let tab = ChromeTasks.parseRow(["Tab: Example Domain", "408 MB", "1.3", "0", "4321"])
        ck("a tab row parses into kind, name, memory and pid",
           tab?.kind == "Tab" && tab?.pid == 4321 && tab?.memoryMB == 408 && tab?.name == "Example Domain")
        ck("a thousands separator is read", ChromeTasks.parseMemoryMB("1,024 MB") == 1024)
        ck("kilobytes and gigabytes are converted",
           ChromeTasks.parseMemoryMB("2,048 K") == 2 && ChromeTasks.parseMemoryMB("1.5 GB") == 1536)
        let unknown = ChromeTasks.parseRow(["Dedicated worker: blob:https://example.com/x", "?", "?", "?", "7"])
        ck("an unpublished memory reading stays absent", unknown != nil && unknown?.memoryMB == nil)
        ck("a row with no numeric pid is dropped", ChromeTasks.parseRow(["Tab: x", "5 MB", "0.1", "0", "?"]) == nil)

        let hostile = ChromeTasks.parseRow(["Tab: a\u{1B}[2Jb\u{7}\u{9B}", "5 MB", "0.1", "0", "8"])
        ck("control characters in a tab title are dropped", hostile?.name == "a[2Jb")

        func item(_ kind: String, _ name: String, _ mb: Int?, _ pid: Int) -> ChromeTasks.Item {
            ChromeTasks.Item(kind: kind, name: name, memoryMB: mb, cpu: nil, pid: pid)
        }
        let ranked = ChromeTasks.ranked([item("Tab", "small", 10, 1), item("Tab", "unknown", nil, 2),
                                         item("Tab", "big", 400, 3)])
        ck("tasks are ranked heaviest first, unknown last and not dropped",
           ranked.map(\.name) == ["big", "small", "unknown"])
        ck("Chrome's Browser process cannot be ended", !item("Browser", "Browser", 300, 10).killable)
        ck("Chrome's GPU process cannot be ended", !item("GPU Process", "GPU Process", 300, 11).killable)
        ck("an ordinary tab can be ended", item("Tab", "Example Domain", 100, 12).killable)
        ck("a title that suggests unsaved work is flagged", item("Tab", "Draft - Example", 1, 13).isProtected)
        ck("an ordinary title is not flagged", !item("Tab", "Example Domain", 1, 14).isProtected)

        // --- Responsible tab rows, built from the sampler's JSON ----------------------
        func rp(_ pid: Int, _ group: String, mem: Int64?, via: String = "responsible") -> RespSample.Proc {
            RespSample.Proc(pid: pid, ppid: 1, uid: 501, user: "example", name: "p\(pid)", path: "/x",
                            start: 1000 + pid, age_s: 60, mem: mem, cmprs: nil, cpu: nil, threads: 4,
                            ports: 30, disk_r_bps: nil, disk_w_bps: 0, readable: mem != nil,
                            group: group, via: via)
        }
        let sample = RespSample(
            ts: 0, window_s: 1, cores: 8,
            memory: .init(physical: 16 << 30, used: 0, app: 0, wired: 0, compressed: 0,
                          compressed_holds: 0, cached: 0, swap_used: nil, swap_total: nil, pressure: "normal"),
            groups: [.init(label: "Sample Editor", mem: 3 << 30, cmprs: 0, cpu: 20, disk_r_bps: 0, disk_w_bps: 0,
                           count: 2, pids: [101, 102], ram_share: 18.8, cpu_share: 2.5),
                     .init(label: "Terminal", mem: 0, cmprs: 0, cpu: 0, disk_r_bps: 0, disk_w_bps: 0,
                           count: 1, pids: [103], ram_share: 0, cpu_share: 0)],
            procs: [rp(101, "Sample Editor", mem: 1 << 30), rp(102, "Sample Editor", mem: 2 << 30),
                    rp(103, "Terminal", mem: nil, via: "responsible (weak: terminal or script)")],
            unattributed: 0, unreadable: 1,
            zombie_parents: [.init(pid: 101, name: "p101", count: 3)])
        let rows = RespRows.build(sample)
        ck("members are nested under their group",
           rows.first?.name == "Sample Editor" && rows.first?.children?.count == 2)
        ck("a group kill carries every member's pid:start",
           rows.first?.killSpecs.sorted() == ["101:1101", "102:1102"])
        ck("members are biggest first", rows.first?.children?.first?.pid == 102)
        ck("an unreadable memory value shows as --", Fmt.bytes(rows.last?.children?.first?.mem ?? 0) == "--")
        ck("the weak filter keeps only weakly attributed groups",
           RespRows.build(sample, onlyWeak: true).map(\.name) == ["Terminal"])
        ck("searching by pid finds that process only",
           RespRows.build(sample, search: "102").first?.children?.map(\.pid) == [102])
        ck("a nested row can be found by id", RespRows.find("p101", in: rows)?.pid == 101)
        let dark = RespRows.build(sample).last
        ck("a group nobody could read totals to --, not 0",
           Fmt.bytes(dark?.cmprs ?? 0) == "--" && Fmt.rate(dark?.diskR ?? 0) == "--")
        ck("every memory strip label has hover text",
           ["Physical", "Used", "App", "Wired", "Compressed", "Cached", "Swap", "Pressure"]
               .allSatisfy { !MemExplain.text($0).isEmpty })

        // --- The drawing option, offscreen --------------------------------------------
        let drawn = MainActor.assumeIsolated { try? Preview.groups() }
        // A blank window packs into a few kilobytes; one with a full table does not.
        ck("the window draws its table offscreen", (drawn?.count ?? 0) > 100_000)

        // --- Menu bar ---------------------------------------------------------------
        let calm = SystemStats(loadPerCore: 0.8, cores: 8, memUsedPercent: 70, swapUsedMB: 0, compressedMB: 100)
        let busy = SystemStats(loadPerCore: 12, cores: 8, memUsedPercent: 99, swapUsedMB: 900, compressedMB: 900)
        ck("no sample shows --", TrayController.buttonText(nil, calm) == "--")
        ck("process and zombie counts are shown", TrayController.buttonText(sample, calm) == "3 3z")
        ck("a high load is badged", TrayController.buttonText(sample, busy) == "3 3z 12x")

        var bad = 0
        for (d, c) in checks {
            print("[\(c ? "PASS" : "FAIL")] \(d)")
            if !c { bad += 1 }
        }
        print("\(checks.count - bad)/\(checks.count) passed")
        return bad == 0 ? 0 : 1
    }
}
