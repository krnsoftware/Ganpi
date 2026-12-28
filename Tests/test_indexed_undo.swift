// Stage 4a：libkindstringの実編集範囲を利用した実KUndoManagerの試験。
// AppKitの描画・ストレージ通知を除いた、KIndexedStringを保持する試験用ストレージ。
import Foundation

final class KTextStorage {
    private let _indexed: KIndexedString
    private let _blobDirectory: URL
    lazy var undoManager = KUndoManager(with: self, blobDirectory: _blobDirectory)
    private(set) var lastEdit: KIndexedString.EditResult?
    private(set) var lastOrigin: ObjectIdentifier?
    var rejectNextEdit = false

    init(_ source: String, directory: URL) throws {
        _indexed = try KIndexedString(source)
        _blobDirectory = directory
    }

    var count: Int { _indexed.count }

    func string(in range: Range<Int>) throws -> String {
        try _indexed.string(in: range)
    }

    func string() throws -> String {
        try _indexed.string()
    }

    @discardableResult
    func replaceString(in range: Range<Int>, with replacement: String, origin: ObjectIdentifier? = nil) -> Bool {
        if rejectNextEdit {
            rejectNextEdit = false
            return false
        }
        do {
            let edit = try _indexed.replace(in: range, with: replacement)
            let actualNewString = try _indexed.string(in: edit.newRange)
            undoManager.register(oldRange: edit.oldRange, newRange: edit.newRange,
                                 oldString: edit.oldString, newString: actualNewString)
            lastEdit = edit
            lastOrigin = origin
            return true
        } catch {
            return false
        }
    }
}

@main
struct KIndexedUndoTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        precondition(condition(), "\(message) (line \(line))")
    }

    static func verify(_ source: String, range: Range<Int>, with replacement: String,
                       directory: URL, expectedOld: Range<Int>? = nil,
                       expectedNew: Range<Int>? = nil) throws -> Int {
        let storage = try KTextStorage(source, directory: directory)
        let oldCount = storage.count
        let prefix = try storage.string(in: 0..<range.lowerBound)
        let suffix = try storage.string(in: range.upperBound..<oldCount)
        let expected = prefix + replacement + suffix
        let fresh = try KIndexedString(expected)
        let context = "\(String(reflecting: source)) at \(range), replacement \(String(reflecting: replacement))"

        check(storage.replaceString(in: range, with: replacement), "Edit failed: " + context)
        guard let edit = storage.lastEdit else { fatalError("Missing edit ranges") }
        if let expectedOld { check(edit.oldRange == expectedOld, "Actual old range: " + context) }
        if let expectedNew { check(edit.newRange == expectedNew, "Actual new range: " + context) }

        let edited = try storage.string()
        check(Array(edited.utf8) == Array(expected.utf8), "Edited bytes: " + context)
        check(storage.count == fresh.count, "Grapheme count: " + context)
        check(edit.oldRange.lowerBound == edit.newRange.lowerBound &&
              oldCount - edit.oldRange.count + edit.newRange.count == storage.count,
              "Actual range delta: " + context)

        storage.undoManager.flushGrouping()
        if source.utf8.elementsEqual(expected.utf8) {
            check(!storage.undoManager.canUndo() && !storage.undoManager.canRedo(), "No-op creates no history: " + context)
            storage.undoManager.resetUndoHistory()
            return 5 + (expectedOld == nil ? 0 : 1) + (expectedNew == nil ? 0 : 1)
        }
        let origin = ObjectIdentifier(storage)
        check(storage.undoManager.undo(origin: origin), "Undo failed: " + context)
        check(storage.lastOrigin == origin, "Undo origin: " + context)
        let undone = try storage.string()
        check(Array(undone.utf8) == Array(source.utf8) && storage.count == oldCount,
              "Undo did not restore exact document: " + context)
        check(!storage.undoManager.canUndo() && storage.undoManager.canRedo(), "Undo history: " + context)

        check(storage.undoManager.redo(origin: origin), "Redo failed: " + context)
        check(storage.lastOrigin == origin, "Redo origin: " + context)
        let redone = try storage.string()
        check(Array(redone.utf8) == Array(expected.utf8) && storage.count == fresh.count,
              "Redo did not restore exact document: " + context)
        check(storage.undoManager.canUndo() && !storage.undoManager.canRedo(), "Redo history: " + context)

        storage.undoManager.resetUndoHistory()
        return 12 + (expectedOld == nil ? 0 : 1) + (expectedNew == nil ? 0 : 1)
    }

    static func sequence(directory: URL) throws -> Int {
        let base = "abc 日本 👩💻\rX\n"
        let storage = try KTextStorage(base, directory: directory)
        // 同一または複数グループになっても、すべてのUndo/Redoで文書が復元されること。
        let edits = [(1..<1, "\u{301}"), (0..<1, "日"), (0..<0, "START "),
                     (2..<4, ""), (1..<2, "👩🏽‍💻"), (0..<2, "\u{0}")]
        for (range, replacement) in edits {
            check(storage.replaceString(in: range, with: replacement), "Sequence edit")
        }
        let finalText = try storage.string()
        let finalCount = storage.count
        storage.undoManager.flushGrouping()

        var undoneGroups = 0
        while storage.undoManager.canUndo() {
            check(undoneGroups < edits.count, "Undo loop")
            check(storage.undoManager.undo(), "Sequence undo")
            undoneGroups += 1
        }
        let undone = try storage.string()
        check(Array(undone.utf8) == Array(base.utf8), "Undo all")
        var redoneGroups = 0
        while storage.undoManager.canRedo() {
            check(redoneGroups < edits.count, "Redo loop")
            check(storage.undoManager.redo(), "Sequence redo")
            redoneGroups += 1
        }
        let redone = try storage.string()
        check(Array(redone.utf8) == Array(finalText.utf8) && storage.count == finalCount, "Redo all")
        check(undoneGroups == redoneGroups, "Group count")
        storage.undoManager.resetUndoHistory()
        return edits.count + undoneGroups * 2 + redoneGroups * 2 + 3
    }

    // Cの失敗と同じfalseを注入し、履歴が誤って進まないことを確認する。
    static func testFailedEdit(directory: URL) throws -> Int {
        let storage = try KTextStorage("a", directory: directory)
        check(storage.replaceString(in: 1..<1, with: "b"), "Initial edit")
        storage.undoManager.flushGrouping()
        storage.rejectNextEdit = true
        check(!storage.undoManager.undo(), "Failed undo")
        let afterFailedUndo = try storage.string()
        check(afterFailedUndo == "ab", "Failed undo preserves text")
        check(storage.undoManager.canUndo() && !storage.undoManager.canRedo(), "Failed undo preserves history")
        check(storage.undoManager.undo(), "Retry undo")
        storage.rejectNextEdit = true
        check(!storage.undoManager.redo(), "Failed redo")
        let afterFailedRedo = try storage.string()
        check(afterFailedRedo == "a", "Failed redo preserves text")
        check(!storage.undoManager.canUndo() && storage.undoManager.canRedo(), "Failed redo preserves history")
        check(storage.undoManager.redo(), "Retry redo")
        let restored = try storage.string()
        check(restored == "ab", "Retry redo restores text")
        storage.undoManager.resetUndoHistory()
        return 10
    }

    // 同一内容の置換は保留中のグループにもRedo履歴にも影響させない。
    static func testNoOp(directory: URL) throws -> Int {
        let storage = try KTextStorage("é日本", directory: directory)
        check(storage.replaceString(in: 0..<3, with: "é日本"), "Identical whole-document replacement")
        check(!storage.undoManager.canUndo(), "No undo after identical replacement")
        // SwiftのStringでは等価だが、UTF-8が違う置換は取り消せること。
        check(storage.replaceString(in: 0..<1, with: "e\u{301}"), "Canonically equivalent byte edit")
        storage.undoManager.flushGrouping()
        check(storage.undoManager.canUndo(), "Byte change is undoable")
        check(storage.undoManager.undo(), "Undo byte change")
        let undone = try storage.string()
        check(undone.utf8.elementsEqual("é日本".utf8), "Restore exact precomposed bytes")
        check(storage.replaceString(in: 1..<1, with: ""), "Empty insertion after undo")
        storage.undoManager.flushGrouping()
        check(!storage.undoManager.canUndo() && storage.undoManager.canRedo(), "No-op preserves redo")
        check(storage.undoManager.redo(), "Redo byte change")
        let redone = try storage.string()
        check(redone.utf8.elementsEqual("e\u{301}日本".utf8), "Restore exact decomposed bytes")
        check(storage.replaceString(in: 0..<1, with: "e\u{301}"), "Identical replacement after redo")
        storage.undoManager.flushGrouping()
        check(storage.undoManager.undo(), "Undo original edit directly")
        check(!storage.undoManager.canUndo() && storage.undoManager.canRedo(), "No additional undo group")
        storage.undoManager.resetUndoHistory()
        return 13
    }

    // 同じ親ディレクトリを指定しても、各文書のBlobは独立する。
    static func testBlobIsolation(directory: URL) throws -> Int {
        let fm = FileManager.default
        let parent = directory.appendingPathComponent("isolation", isDirectory: true)
        let original = String(repeating: "日", count: 4000)
        let replacement = String(repeating: "a", count: 10000)
        let first = try KTextStorage(original, directory: parent)
        check(first.replaceString(in: 0..<first.count, with: replacement), "First document edit")
        first.undoManager.flushGrouping()

        let firstDirectories = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        check(firstDirectories.count == 1, "First document has its own directory")
        let firstDirectory = firstDirectories[0]

        let secondDirectory: URL
        do {
            let second = try KTextStorage("", directory: parent)
            check(second.replaceString(in: 0..<0, with: original), "Open second document")
            let directories = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            check(directories.count == 2, "Separate document directories")
            guard let other = directories.first(where: { $0.path != firstDirectory.path }) else {
                fatalError("Missing second document directory")
            }
            secondDirectory = other

            second.undoManager.resetUndoHistory()
            let secondFiles = try fm.contentsOfDirectory(at: secondDirectory, includingPropertiesForKeys: nil)
            check(secondFiles.isEmpty, "Second document clears only its own blobs")
            let firstFiles = try fm.contentsOfDirectory(at: firstDirectory, includingPropertiesForKeys: nil)
            check(firstFiles.count == 2, "First document blobs survive second document reset")

            check(first.undoManager.undo(), "Undo first document after second document reset")
            let undone = try first.string()
            check(undone.utf8.elementsEqual(original.utf8), "First document restored")
            check(first.undoManager.redo(), "Redo first document after second document reset")
            let redone = try first.string()
            check(redone.utf8.elementsEqual(replacement.utf8), "First document redone")

            // リセットした後も同じストアを再利用できること。
            check(second.replaceString(in: 0..<second.count, with: replacement), "Second document edit after reset")
            let newFiles = try fm.contentsOfDirectory(at: secondDirectory, includingPropertiesForKeys: nil)
            check(newFiles.count == 2, "Second document can create blobs after reset")
        }

        // 文書の解放で削除されるのは自身のディレクトリだけ。
        check(!fm.fileExists(atPath: secondDirectory.path), "Released document directory removed")
        check(fm.fileExists(atPath: firstDirectory.path), "Other document directory survives release")
        check(first.undoManager.undo(), "Undo first document after second document release")
        let restored = try first.string()
        check(restored.utf8.elementsEqual(original.utf8), "Other document text restored after release")
        first.undoManager.resetUndoHistory()
        let remaining = try fm.contentsOfDirectory(at: firstDirectory, includingPropertiesForKeys: nil)
        check(remaining.isEmpty, "First document can clear its own blobs")
        return 17
    }

    // Blobの読み込み失敗は空文字列への置換ではなく、失敗として扱う。
    static func testMissingBlob(directory: URL) throws -> Int {
        let fm = FileManager.default
        let parent = directory.appendingPathComponent("missing", isDirectory: true)
        let original = String(repeating: "日", count: 4000)
        let replacement = String(repeating: "a", count: 10000)
        let oldData = Data(original.utf8)
        let newData = Data(replacement.utf8)
        let storage = try KTextStorage(original, directory: parent)
        check(storage.replaceString(in: 0..<storage.count, with: replacement), "Large replacement")
        storage.undoManager.flushGrouping()

        let directories = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        check(directories.count == 1, "Blob directory exists")
        let files = try fm.contentsOfDirectory(at: directories[0], includingPropertiesForKeys: nil)
        check(files.count == 2, "Both payloads are offloaded")
        guard let oldBlob = try files.first(where: { try Data(contentsOf: $0) == oldData }),
              let newBlob = try files.first(where: { try Data(contentsOf: $0) == newData }) else {
            fatalError("Missing expected blob payload")
        }

        try fm.removeItem(at: oldBlob)
        check(!storage.undoManager.undo(), "Undo fails if its blob is missing")
        let afterFailedUndo = try storage.string()
        check(afterFailedUndo.utf8.elementsEqual(replacement.utf8), "Missing undo blob preserves text")
        check(storage.undoManager.canUndo() && !storage.undoManager.canRedo(), "Missing undo blob preserves history")

        try oldData.write(to: oldBlob)
        check(storage.undoManager.undo(), "Undo is retryable after restoring blob")
        let undone = try storage.string()
        check(undone.utf8.elementsEqual(original.utf8), "Undo restores original bytes")

        try fm.removeItem(at: newBlob)
        check(!storage.undoManager.redo(), "Redo fails if its blob is missing")
        let afterFailedRedo = try storage.string()
        check(afterFailedRedo.utf8.elementsEqual(original.utf8), "Missing redo blob preserves text")
        check(!storage.undoManager.canUndo() && storage.undoManager.canRedo(), "Missing redo blob preserves history")

        try newData.write(to: newBlob)
        check(storage.undoManager.redo(), "Redo is retryable after restoring blob")
        let redone = try storage.string()
        check(redone.utf8.elementsEqual(replacement.utf8), "Redo restores replacement bytes")
        storage.undoManager.resetUndoHistory()
        return 13
    }

    static func main() throws {
        // 実アプリのUndoキャッシュは絶対に使用しない。
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GanpiStage4a-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var checks = 0

        // 入力範囲と実際の変更範囲が異なる代表例。
        checks += try verify("ab", range: 1..<1, with: "\u{301}", directory: directory,
                             expectedOld: 0..<1, expectedNew: 0..<1)
        checks += try verify("\rX\n", range: 1..<2, with: "", directory: directory,
                             expectedOld: 0..<3, expectedNew: 0..<1)
        checks += try verify("👩💻", range: 1..<1, with: "\u{200D}", directory: directory,
                             expectedOld: 0..<2, expectedNew: 0..<1)
        checks += try verify("👩🏽‍💻", range: 0..<1, with: "🇦🇧🇨", directory: directory)

        // 個々の書記素の取得にはC側の座標を使う。Swift String.countに依存しない。
        let alphabet = ["a", "日", "\r", "\n", "\t", "\u{0}", "\u{301}",
                        "\u{200D}", "👩", "💻", "🇦", "🇧"]
        let replacements = [""] + alphabet + ["ab", "\r\n", "👩🏽‍💻"]
        let sources = [""] + alphabet + alphabet.flatMap { a in alphabet.map { a + $0 } }
        for source in sources {
            let indexed = try KIndexedString(source)
            for i in 0...indexed.count {
                for j in i...indexed.count {
                    for replacement in replacements {
                        checks += try verify(source, range: i..<j, with: replacement, directory: directory)
                    }
                }
            }
        }

        // ファイルオフロード対象の編集も同じ範囲を復元できること。
        let large = String(repeating: "日本abc", count: 3000)
        let largeCount = try KIndexedString(large).count
        checks += try verify(large, range: 0..<largeCount, with: String(repeating: "👩🏽‍💻", count: 2000),
                             directory: directory)
        checks += try verify(large, range: 0..<largeCount, with: large, directory: directory)
        checks += try sequence(directory: directory)
        checks += try testFailedEdit(directory: directory)
        checks += try testNoOp(directory: directory)
        checks += try testBlobIsolation(directory: directory)
        checks += try testMissingBlob(directory: directory)
        print("All indexed undo tests passed. (\(checks) checks)")
    }
}
