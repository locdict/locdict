import Foundation
import Testing
@testable import LocDictCore

@Suite struct FileEventLogTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "log-" + UUID().uuidString)
    var file: URL { folder.appending(path: "log.txt") }

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    func lines(of url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    @Test func everyEntryIsOneLineWithTheTimeInFront() {
        defer { cleanUp() }
        let log = FileEventLog(file: file, now: { Date(timeIntervalSince1970: 0) })
        log.record(LogEvent("app.started", LogField("models", .count(2))))
        log.record(LogEvent("run.finished", LogField("audio", .seconds(3.2)), LogField("fallback", .flag(false))))
        log.flush()
        #expect(lines(of: file) == [
            "1970-01-01T00:00:00.000Z app.started models=2",
            "1970-01-01T00:00:00.000Z run.finished audio=3.200 fallback=no",
        ])
    }

    @Test func theFileIsReadableByTheUserOnly() throws {
        defer { cleanUp() }
        let log = FileEventLog(file: file)
        log.record(LogEvent("app.started"))
        log.flush()
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func aFullFileBecomesThePreviousOneAndAtMostTwoExist() throws {
        defer { cleanUp() }
        // Each line is 37 bytes; three of them do not fit into 100.
        let log = FileEventLog(file: file, maximumBytes: 100, now: { Date(timeIntervalSince1970: 0) })
        for _ in 0..<7 { log.record(LogEvent("app.started")) }
        log.flush()
        let previous = FileEventLog.previousFile(of: file)
        #expect(previous.lastPathComponent == "log.previous.txt")
        #expect(lines(of: file).count == 1)
        #expect(lines(of: previous).count == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).count == 2)
    }

    @Test func anUnwritableLogDropsEntriesWithoutFailing() {
        let log = FileEventLog(file: URL(filePath: "/dev/null/nowhere/log.txt"))
        log.record(LogEvent("app.started"))
        log.flush()
    }
}
