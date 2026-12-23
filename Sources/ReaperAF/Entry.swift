import SwiftUI

/// Headless flags give the app's actions a command line form, so scripts need not click.
@main
enum Entry {
    static let usage = """
    reaper-af                                     open the window and menu bar item
    reaper-af --tab responsible|chrome            open the window on that tab
    reaper-af --responsible [--json]              processes grouped by responsible app
    reaper-af --responsible-kill PID:START [...] [--force]
    reaper-af --chrome                            Chrome's Task Manager, ranked by memory
    reaper-af --chrome-kill PID                   press Chrome's "End task" for that process
    reaper-af --render-preview DIR                draw the window with made-up processes to PNG files
    reaper-af --selftest                          check the pure rules; kills nothing
    reaper-af --help
    """

    static let knownFlags: Set<String> = ["--tab", "--responsible", "--json", "--responsible-kill",
                                          "--force", "--chrome", "--chrome-kill", "--render-preview", "--selftest", "--help"]

    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        // A mistyped --flag must not fall through to opening a window.
        if let bad = args.first(where: { $0.hasPrefix("--") && !knownFlags.contains($0) }) {
            fail("unknown option \(bad). Try --help")
        }
        if args.contains("--help") { print(usage); exit(0) }
        if args.contains("--selftest") { exit(SelfTest.run()) }
        if args.contains("--responsible") {
            emit(RespSampler.run([args.contains("--json") ? "sample" : "table"]))
        }
        if let i = args.firstIndex(of: "--responsible-kill") {
            // One bad argument refuses the lot, so nothing is skipped without saying so.
            let specs = args[(i + 1)...].filter { $0 != "--force" }
            if specs.isEmpty || !specs.allSatisfy({ $0.range(of: #"^\d+:\d+$"#, options: .regularExpression) != nil }) {
                fail("--responsible-kill needs PID:START pairs")
            }
            emit(RespSampler.kill(specs, force: args.contains("--force")))
        }
        if args.contains("--chrome") { exit(chromeList()) }
        if let i = args.firstIndex(of: "--chrome-kill") {
            guard i + 1 < args.count, let pid = Int(args[i + 1]) else { fail("--chrome-kill needs a PID") }
            exit(chromeKill(pid))
        }
        if let i = args.firstIndex(of: "--render-preview") {
            guard i + 1 < args.count else { fail("--render-preview needs a folder") }
            do {
                print(try Preview.write(to: URL(fileURLWithPath: args[i + 1])).joined(separator: "\n"))
                exit(0)
            } catch { fail("\(error)") }
        }
        ReaperApp.main()
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("[ERROR] \(message)\n".utf8))
        exit(2)
    }

    private static func emit(_ r: RunResult) -> Never {
        print(r.output, terminator: "")
        exit(r.exitCode)
    }

    private static func chromeList() -> Int32 {
        do {
            print("KIND        MEM      CPU   PID      TASK")
            for t in try ChromeTasks.read() {
                let mem = t.memoryMB.map { "\($0) MB" } ?? "--"
                let cpu = t.cpu.map { String(format: "%.1f", $0) } ?? "--"
                let mark = t.isProtected ? " [may hold unsaved work]" : ""
                print("\(t.kind.padding(toLength: 11, withPad: " ", startingAt: 0)) "
                      + "\(mem.padding(toLength: 8, withPad: " ", startingAt: 0)) "
                      + "\(cpu.padding(toLength: 5, withPad: " ", startingAt: 0)) "
                      + "\(String(t.pid).padding(toLength: 8, withPad: " ", startingAt: 0)) "
                      + "\(t.name.prefix(60))\(mark)")
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("[ERROR] \(error)\n".utf8))
            return 2
        }
    }

    private static func chromeKill(_ pid: Int) -> Int32 {
        do {
            print("[OK] " + (try ChromeTasks.endTask(pid: pid)))
            return 0
        } catch {
            FileHandle.standardError.write(Data("[ERROR] \(error)\n".utf8))
            return 1
        }
    }
}
