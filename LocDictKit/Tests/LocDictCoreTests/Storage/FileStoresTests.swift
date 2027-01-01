import Foundation
import Testing
@testable import LocDictCore

@Suite struct FileStoresTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "stores-" + UUID().uuidString)

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    @Test func settingsSurviveARestart() async {
        defer { cleanUp() }
        let paths = AppPaths(root: folder)
        let first = FileSettingsStore(file: paths.settings, flavor: .release, systemLanguage: .german)
        var settings = await first.load()
        #expect(settings == AppSettings.defaults(for: .release, systemLanguage: .german))
        settings.mode = .toggle
        settings.engine = .cohereNano
        await first.save(settings)

        let second = FileSettingsStore(file: paths.settings, flavor: .release, systemLanguage: .german)
        #expect(await second.load() == settings)
        #expect(await second.dictationSettings().mode == .toggle)
    }

    @Test func aBrokenSettingsFileGivesTheDefaults() async throws {
        defer { cleanUp() }
        let paths = AppPaths(root: folder)
        try PrivateFile(paths.settings).write(Data("{ not json".utf8))
        let store = FileSettingsStore(file: paths.settings, flavor: .development, systemLanguage: nil)
        #expect(await store.load() == AppSettings.defaults(for: .development, systemLanguage: nil))
    }

    @Test func privateFilesAreReadableByTheUserOnly() throws {
        defer { cleanUp() }
        let file = PrivateFile(AppPaths(root: folder).accesses)
        try file.write(Data("[]".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.url.path(percentEncoded: false))
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let folderAttributes = try FileManager.default.attributesOfItem(atPath: folder.path(percentEncoded: false))
        #expect((folderAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(file.read() == Data("[]".utf8))
    }

    @Test func theWordListIsReadAgainForEveryDictation() async throws {
        defer { cleanUp() }
        let paths = AppPaths(root: folder)
        let source = FileVocabularySource(file: paths.vocabulary)
        #expect(await source.vocabulary().rules.isEmpty)
        // The user's own file, edited by hand and not ending with a line break.
        try PrivateFile(paths.vocabulary).write(Data("# my words\nexample corp => Example Corp".utf8))
        #expect(await source.vocabulary().hints == ["Example Corp"])
        #expect(try await source.merge(Vocabulary(rules: [VocabularyRule(spoken: "second entry", written: "Second Entry")])) == 1)
        #expect(await source.vocabulary().hints == ["Example Corp", "Second Entry"])
        // What the user wrote is still there, untouched.
        let contents = String(decoding: try Data(contentsOf: paths.vocabulary), as: UTF8.self)
        #expect(contents.hasPrefix("# my words\nexample corp => Example Corp\n"))
        // A rule the file format cannot hold is not written.
        #expect(try await source.merge(Vocabulary(rules: [VocabularyRule(spoken: "", written: "x")])) == 0)
    }

    @Test func anotherListAddsOnlyWhatIsMissing() async throws {
        defer { cleanUp() }
        let paths = AppPaths(root: folder)
        // The user's file: a comment, a rule, and no line break at the end.
        try PrivateFile(paths.vocabulary).write(Data("# my words\nzebra fink => Zebrafink".utf8))
        let source = FileVocabularySource(file: paths.vocabulary)

        let other = Vocabulary(parsing: "Zebra Fink => something else\nlock dikt => LocDict\nmoin => Moin\nmoin => twice")
        let added = try await source.merge(other)

        #expect(added == 2)
        let contents = String(decoding: PrivateFile(paths.vocabulary).read() ?? Data(), as: UTF8.self)
        #expect(contents.hasPrefix("# my words\nzebra fink => Zebrafink\n"), "what was there stays as it is")
        #expect(await source.vocabulary().rules == [
            VocabularyRule(spoken: "zebra fink", written: "Zebrafink"),
            VocabularyRule(spoken: "lock dikt", written: "LocDict"),
            VocabularyRule(spoken: "moin", written: "Moin"),
        ])
        // A second time adds nothing and does not touch the file.
        #expect(try await source.merge(other) == 0)
        #expect(String(decoding: PrivateFile(paths.vocabulary).read() ?? Data(), as: UTF8.self) == contents)
    }

    @Test func everythingLivesInTheAppsOwnFolder() {
        let paths = AppPaths()
        for url in [paths.settings, paths.vocabulary, paths.models, paths.accesses, paths.agent, paths.log] {
            #expect(url.path(percentEncoded: false).contains("/Application Support/\(AppPaths.folderName)/"))
        }
    }

    @Test func theFolderIsNamedAfterTheApp() {
        #expect(AppPaths.folderName(for: "org.example.dictation") == "org.example.dictation")
        // The helper tool finds the folder of its app.
        #expect(AppPaths.folderName(for: "org.example.dictation.helper") == "org.example.dictation")
        // Tests and tools are not the app.
        #expect(AppPaths.folderName(for: nil) == "de.locdict.next")
        #expect(AppPaths.folderName(for: "com.apple.dt.xctest.tool") == "de.locdict.next")
    }
}

/// What can happen to the user's word list: files that cannot be read, links, other encodings.
@Suite struct WordListFileTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "WordListFile-" + UUID().uuidString)
    var file: URL { AppPaths(root: folder).vocabulary }
    let rule = Vocabulary(rules: [VocabularyRule(spoken: "lock dikt", written: "LocDict")])

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    @Test func aListThatCannotBeReadIsNotReplaced() async throws {
        defer { cleanUp() }
        let own = "# my words\nzebra fink => Zebrafink\n"
        try PrivateFile(file).write(Data(own.utf8))
        let path = file.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        await #expect(throws: VocabularyFileError.self) { try await FileVocabularySource(file: file).merge(rule) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #expect(String(decoding: try Data(contentsOf: file), as: UTF8.self) == own)
    }

    /// The word list is a link to a file in a synchronized folder, and stays one.
    @Test func aLinkedListStaysLinked() async throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let real = folder.appending(path: "real.txt")
        try Data("zebra fink => Zebrafink\n".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: real)
        #expect(try await FileVocabularySource(file: file).merge(rule) == 1)
        let type = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.type] as? FileAttributeType
        #expect(type == .typeSymbolicLink)
        #expect(String(decoding: try Data(contentsOf: real), as: UTF8.self).contains("lock dikt => LocDict"))
    }

    /// The link leads nowhere at the moment (drive not connected).
    @Test func aListOnADriveThatIsAwayIsNotReplaced() async throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: folder.appending(path: "away/real.txt"))
        await #expect(throws: VocabularyFileError.self) { try await FileVocabularySource(file: file).merge(rule) }
        let type = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.type] as? FileAttributeType
        #expect(type == .typeSymbolicLink)
    }

    /// The list is shown for editing exactly as it is stored, comments and empty lines included.
    @Test func theListIsShownAsItIsStored() async throws {
        defer { cleanUp() }
        let source = FileVocabularySource(file: file)
        #expect(try await source.text() == "")
        let own = "# my words\n\nzebra fink => Zebrafink\nnot a rule\n"
        try PrivateFile(file).write(Data(own.utf8))
        #expect(try await source.text() == own)
    }

    @Test func anEditedListReplacesTheStoredOne() async throws {
        defer { cleanUp() }
        let source = FileVocabularySource(file: file)
        try PrivateFile(file).write(Data("zebra fink => Zebrafink\nmoin => Moin\n".utf8))
        let edited = "# birds\nzebra fink => Zebra-Fink\n"
        try await source.replace(with: edited)
        #expect(String(decoding: try Data(contentsOf: file), as: UTF8.self) == edited)
        #expect(await source.vocabulary().rules == [VocabularyRule(spoken: "zebra fink", written: "Zebra-Fink")])
        let rights = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.posixPermissions] as? Int
        #expect(rights == 0o600)
    }

    /// There is no list yet: the first edit creates it.
    @Test func theFirstEditCreatesTheList() async throws {
        defer { cleanUp() }
        let source = FileVocabularySource(file: file)
        try await source.replace(with: "lock dikt => LocDict\n")
        #expect(await source.vocabulary().rules == rule.rules)
    }

    /// The list was stored as UTF-16. It is shown correctly, and after an edit it is UTF-8 and
    /// still the user's list.
    @Test func anEditedListInAnotherEncodingStaysReadable() async throws {
        defer { cleanUp() }
        let own = "mueller strasse => Müllerstraße\n"
        try PrivateFile(file).write(try #require(own.data(using: .utf16)))
        let source = FileVocabularySource(file: file)
        #expect(try await source.text() == own)
        try await source.replace(with: own + "lock dikt => LocDict\n")
        #expect(String(data: try Data(contentsOf: file), encoding: .utf8) == own + "lock dikt => LocDict\n")
        #expect(await source.vocabulary().rules.map(\.written) == ["Müllerstraße", "LocDict"])
        #expect(try await source.merge(Vocabulary(rules: [VocabularyRule(spoken: "moin", written: "Moin")])) == 1)
        #expect(await source.vocabulary().rules.map(\.written) == ["Müllerstraße", "LocDict", "Moin"])
    }

    @Test func anEditedLinkedListStaysLinked() async throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let real = folder.appending(path: "real.txt")
        try Data("zebra fink => Zebrafink\n".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: real)
        let source = FileVocabularySource(file: file)
        #expect(try await source.text() == "zebra fink => Zebrafink\n")
        try await source.replace(with: "lock dikt => LocDict\n")
        let type = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.type] as? FileAttributeType
        #expect(type == .typeSymbolicLink)
        #expect(String(decoding: try Data(contentsOf: real), as: UTF8.self) == "lock dikt => LocDict\n")
    }

    /// A list that cannot be read is neither shown as an empty one nor written over by an edit.
    @Test func aListThatCannotBeReadIsNotReplacedByAnEdit() async throws {
        defer { cleanUp() }
        let own = "# my words\nzebra fink => Zebrafink\n"
        try PrivateFile(file).write(Data(own.utf8))
        let path = file.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        let source = FileVocabularySource(file: file)
        await #expect(throws: VocabularyFileError.self) { try await source.text() }
        await #expect(throws: VocabularyFileError.self) { try await source.replace(with: "") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #expect(String(decoding: try Data(contentsOf: file), as: UTF8.self) == own)
    }

    /// The link leads nowhere at the moment (drive not connected): no edit, and the link stays.
    @Test func aListOnADriveThatIsAwayIsNotEdited() async throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: folder.appending(path: "away/real.txt"))
        let source = FileVocabularySource(file: file)
        await #expect(throws: VocabularyFileError.self) { try await source.text() }
        await #expect(throws: VocabularyFileError.self) { try await source.replace(with: "lock dikt => LocDict\n") }
        let type = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.type] as? FileAttributeType
        #expect(type == .typeSymbolicLink)
    }

    /// A list written on Windows ("ANSI") keeps its umlauts.
    @Test func aWindowsListIsReadCorrectly() throws {
        let data = try #require("mueller strasse => Müllerstraße\n".data(using: .windowsCP1252))
        let contents = try #require(Vocabulary.text(of: data, foreign: true))
        #expect(Vocabulary(parsing: contents.text).rules == [VocabularyRule(spoken: "mueller strasse", written: "Müllerstraße")])
    }

    /// A byte order mark, as Excel and older Windows editors write it, is not part of the first entry.
    @Test func theFirstEntryOfAListWithAMarkWorks() async throws {
        defer { cleanUp() }
        try PrivateFile(file).write(Data([0xEF, 0xBB, 0xBF]) + Data("lock dikt => LocDict\n".utf8))
        #expect(await FileVocabularySource(file: file).vocabulary().apply(to: "lock dikt") == "LocDict")
    }

    /// The user's own list was stored as UTF-16 (TextEdit offers that). It is read, and an
    /// addition is written the same way.
    @Test func aListInAnotherEncodingStaysReadable() async throws {
        defer { cleanUp() }
        let own = "zebra fink => Zebrafink\n"
        try PrivateFile(file).write(try #require(own.data(using: .utf16)))
        let source = FileVocabularySource(file: file)
        #expect(await source.vocabulary().rules.count == 1)
        #expect(try await source.merge(rule) == 1)
        let contents = try #require(String(data: try Data(contentsOf: file), encoding: .utf16))
        #expect(contents.hasPrefix(own) && contents.contains("lock dikt => LocDict"))
    }

    /// One damaged byte must not turn every umlaut of a UTF-8 list into two wrong letters.
    @Test func aDamagedListKeepsItsUmlauts() throws {
        let data = Data("kaffee haus => Café\n".utf8) + Data([0xC3]) + Data("\nzebra fink => Zebrafink\n".utf8)
        let contents = try #require(Vocabulary.text(of: data))
        #expect(contents.encoding == .utf8)
        #expect(Vocabulary(parsing: contents.text).rules.first == VocabularyRule(spoken: "kaffee haus", written: "Café"))
    }

    /// In the Windows code page "ß“" is two bytes that happen to be one valid UTF-8 character.
    /// Nothing is concluded from that: a list from elsewhere that is not UTF-8 is a Windows list.
    @Test func aWindowsListIsNotTakenForDamagedText() throws {
        let data = try #require("# „groß“\nmueller => Müller\n".data(using: .windowsCP1252))
        let contents = try #require(Vocabulary.text(of: data, foreign: true))
        #expect(contents.encoding == .windowsCP1252)
        #expect(Vocabulary(parsing: contents.text).rules == [VocabularyRule(spoken: "mueller", written: "Müller")])
    }

    /// A damaged rule is not applied and not passed on, and it is named as not understood: it
    /// would write its mark into every dictation.
    @Test func aDamagedRuleIsNotUsed() throws {
        let damaged = Data("mueller => M".utf8) + Data([0xC3]) + Data("ller\nkaffee haus => Café\n".utf8)
        let contents = try #require(Vocabulary.text(of: damaged))
        let list = Vocabulary(parsing: contents.text)
        #expect(list.rules == [VocabularyRule(spoken: "kaffee haus", written: "Café")])
        #expect(list.apply(to: "mueller im kaffee haus") == "mueller im Café")
        #expect(Vocabulary.malformedLines(in: contents.text).count == 1)
    }

    @Test func aFileThatIsNoTextIsRefused() {
        // Every byte sequence is some text in the Windows code page except a few undefined bytes.
        #expect(Vocabulary.text(of: Data([0x81, 0x8D, 0x8F]), foreign: true) == nil)
    }
}

