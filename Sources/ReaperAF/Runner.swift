import Foundation

struct RunResult {
    var exitCode: Int32
    var output: String
}

enum Runner {
    /// Run an executable by absolute path and collect stdout and stderr together.
    static func run(_ executable: String, _ args: [String], timeout: TimeInterval = 30) -> RunResult {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return RunResult(exitCode: 2, output: "[ERROR] not found: \(executable). "
                             + "Install the Xcode Command Line Tools: xcode-select --install\n")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch {
            return RunResult(exitCode: 2, output: "[ERROR] \(error.localizedDescription)\n")
        }

        // Read while waiting: a child blocks for ever once a full pipe is left undrained.
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        let timedOut = done.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            p.terminate()
            if done.wait(timeout: .now() + 5) == .timedOut {
                return RunResult(exitCode: 3, output: "[TIMEOUT] exceeded \(Int(timeout))s\n")
            }
        }
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        if timedOut { return RunResult(exitCode: 3, output: "[TIMEOUT] exceeded \(Int(timeout))s\n" + text) }
        return RunResult(exitCode: p.terminationStatus, output: text)
    }
}
