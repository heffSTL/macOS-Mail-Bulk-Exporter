import Foundation

enum RunnerError: LocalizedError {
    case scriptMissing

    var errorDescription: String? {
        "The export engine (export_mail.py) is missing from the app bundle."
    }
}

/// Splits a stream of bytes into lines. Thread-safe.
private final class LineSplitter {
    private var data = Data()
    private let lock = NSLock()

    func feed(_ chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        var lines: [String] = []
        while let idx = data.firstIndex(of: 0x0A) {
            let lineData = data.subdata(in: data.startIndex..<idx)
            data.removeSubrange(data.startIndex...idx)
            lines.append(String(decoding: lineData, as: UTF8.self))
        }
        return lines
    }

    func rest() -> String {
        lock.lock()
        defer { lock.unlock() }
        let s = String(decoding: data, as: UTF8.self)
        data.removeAll()
        return s
    }
}

/// Collects text from a background thread. Thread-safe.
private final class TextAccumulator {
    private var text = ""
    private let lock = NSLock()

    func append(_ s: String) {
        lock.lock()
        text += s
        lock.unlock()
    }

    var value: String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }
}

/// Runs the bundled export_mail.py with the system Python and streams its output.
/// Callbacks arrive on background threads.
final class ScriptRunner {
    private var process: Process?

    func run(arguments: [String],
             onLine: @escaping (String) -> Void,
             onFinish: @escaping (Int32, String) -> Void) throws {
        guard let script = Bundle.main.url(forResource: "export_mail", withExtension: "py") else {
            throw RunnerError.scriptMissing
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-u", script.path] + arguments

        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        p.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        p.standardInput = FileHandle.nullDevice

        let outLines = LineSplitter()
        let errText = TextAccumulator()

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let d = handle.availableData
            if d.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            for line in outLines.feed(d) { onLine(line) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let d = handle.availableData
            if d.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            errText.append(String(decoding: d, as: UTF8.self))
        }

        p.terminationHandler = { proc in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let restOut = outPipe.fileHandleForReading.readDataToEndOfFile()
            for line in outLines.feed(restOut) { onLine(line) }
            let last = outLines.rest()
            if !last.isEmpty { onLine(last) }
            let restErr = errPipe.fileHandleForReading.readDataToEndOfFile()
            errText.append(String(decoding: restErr, as: UTF8.self))
            onFinish(proc.terminationStatus, errText.value)
        }

        process = p
        try p.run()
    }

    func cancel() {
        process?.terminate()
    }
}
