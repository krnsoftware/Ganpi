// Stage 2e-2の補完試験にStage 3bの読み取りAPI試験を追加。Stage 2e-1のGo/Swiftパーサーと比較する。
import Foundation

enum KDirection: Int {
    case forward = 1
    case backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
    var characterSlice: ArraySlice<Character> { get }
    subscript(_ range: Range<Int>) -> ArraySlice<Character>? { get } // 旧パーサー比較用
    subscript(_ index: Int) -> Character? { get }
    func stringIfValid(in range: Range<Int>) -> String?
    func completionSnapshot() -> KCompletionSnapshot
    var skeletonString: KSkeletonString { get } // 旧パーサーとの比較試験にのみ使用。
    var hardLineCount: Int { get }
    func string(in range: Range<Int>) -> String
    func lineIndex(at characterIndex: Int) -> Int
    func lineRange(atLineIndex lineIndex: Int) -> Range<Int>
    func lineRange(contains range: Range<Int>) -> Range<Int>
    func ascii(at index: Int) -> UInt8?
    func find(_ needle: String, in range: Range<Int>, direction: KDirection) -> Range<Int>?
    func compare(_ range: Range<Int>, with string: String) -> Int?
    func scan(in range: Range<Int>, targets: [UInt8], escape: UInt8?) -> (index: Int, ascii: UInt8)?
    func skip(in range: Range<Int>, allowed: [UInt8], includeNonASCII: Bool, direction: KDirection) -> Range<Int>?
}

final class KTextStorage: KTextStorageReadable {
    private var _characters: [Character] = []
    let skeletonString = KSkeletonString()

    var count: Int { _characters.count }
    var characterSlice: ArraySlice<Character> { _characters[...] }
    var newlineIndices: [Int] { _characters.indices.filter { _characters[$0] == "\n" } }
    var hardLineCount: Int { newlineIndices.count + 1 }

    init(_ string: String) {
        replace(in: 0..<0, with: string)
    }

    func replace(in range: Range<Int>, with string: String) {
        let characters = Array(string)
        _characters.replaceSubrange(range, with: characters)
        skeletonString.replaceCharacters(range, with: characters)
    }

    subscript(_ range: Range<Int>) -> ArraySlice<Character>? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
        return _characters[range]
    }

    subscript(_ index: Int) -> Character? {
        guard index >= 0, index < count else { return nil }
        return _characters[index]
    }

    func stringIfValid(in range: Range<Int>) -> String? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
        return string(in: range)
    }

    func completionSnapshot() -> KCompletionSnapshot {
        KCompletionSnapshot(characters: characterSlice)
    }

    func string(in range: Range<Int>) -> String {
        String(_characters[range.clamped(to: 0..<count)])
    }

    func lineIndex(at characterIndex: Int) -> Int {
        newlineIndices.filter { $0 < characterIndex }.count
    }

    func lineRange(atLineIndex lineIndex: Int) -> Range<Int> {
        let newlines = newlineIndices
        let start = lineIndex == 0 ? 0 : newlines[lineIndex - 1] + 1
        let end = lineIndex < newlines.count ? newlines[lineIndex] : count
        return start..<end
    }

    func lineRange(contains range: Range<Int>) -> Range<Int> {
        let last = range.isEmpty ? range.lowerBound : range.upperBound - 1
        let firstLine = lineIndex(at: range.lowerBound)
        let lastLine = lineIndex(at: last)
        return lineRange(atLineIndex: firstLine).lowerBound..<lineRange(atLineIndex: lastLine).upperBound
    }
}

enum KSyntaxType { case go, swift }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, number, variable, tag }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

struct KOutlineItem: Equatable {
    enum Kind: Equatable { case `class`, method, heading }
    let kind: Kind
    let nameRange: Range<Int>
    let level: Int
    let isSingleton: Bool
}

// UIを持たない基底クラス。行バッファの更新規則は現行のKSyntaxParserに準ずる。
class KSyntaxParser {
    let storage: KTextStorageReadable
    var keywords: [[UInt8]] = ["_", "any", "append", "bool", "break", "byte", "cap", "case", "chan", "clear", "close", "comparable", "complex", "complex128", "complex64", "const", "continue", "copy", "default", "defer", "delete", "else", "error", "fallthrough", "false", "float32", "float64", "for", "func", "go", "goto", "if", "imag", "import", "int", "int16", "int32", "int64", "int8", "interface", "iota", "len", "make", "map", "max", "min", "new", "nil", "package", "panic", "print", "println", "range", "real", "recover", "return", "rune", "select", "string", "struct", "switch", "true", "type", "uint", "uint16", "uint32", "uint64", "uint8", "uintptr", "var"].map { Array($0.utf8) }
    private var _dirtyLineRange: Range<Int>?
    private var _lastHardLineCount = 0
    private var _pendingLineDelta = 0
    private var _pendingSpliceIndex = 0

    init(storage: KTextStorageReadable, type: KSyntaxType) { self.storage = storage }
    var lineCommentPrefix: String? { nil }
    var completionNeedsOriginalCharacters: Bool { false }
    func completionPrefixBytes(in range: Range<Int>) -> [UInt8]? {
        guard range.lowerBound >= 0, range.upperBound <= storage.count else { return nil }
        return KCompletionSnapshot.prefixBytes(storage.string(in: range), characterCount: range.count)
    }
    // 旧パーサーとの比較にのみ旧シグネチャを残す。
    func buildCompletionCatalog(bytes: [UInt8], minWordLength: Int, maxWordLength: Int,
                                originalCharacters: ArraySlice<Character>?) -> [[UInt8]] { [] }
    func buildCompletionCatalog(snapshot: KCompletionSnapshot, minWordLength: Int, maxWordLength: Int) -> [[UInt8]] {
        snapshot.defaultCatalog(minWordLength: minWordLength, maxWordLength: maxWordLength)
    }
    func ensureUpToDate(for range: Range<Int>) {}
    func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] { [] }
    func outline(in range: Range<Int>?) -> [KOutlineItem] { [] }
    func wordRange(at index: Int) -> Range<Int>? { nil }
    func currentContext(at index: Int) -> (outer: String?, inner: String?) { (nil, nil) }
    func makeSpan(range: Range<Int>, role: KFunctionalColor) -> KAttributedSpan {
        KAttributedSpan(range: range, role: role)
    }

    func noteEdit(oldRange: Range<Int>, newCount: Int) {
        let currentLineCount = storage.hardLineCount
        if _lastHardLineCount == 0 {
            _lastHardLineCount = currentLineCount
            _dirtyLineRange = 0..<currentLineCount
            return
        }

        let oldLineCount = _lastHardLineCount
        _lastHardLineCount = currentLineCount

        let clamped = min(oldRange.lowerBound, storage.count)
        let editedLine = storage.lineIndex(at: clamped)
        if currentLineCount != oldLineCount {
            _pendingLineDelta = currentLineCount - oldLineCount
            let lineRange = storage.lineRange(atLineIndex: min(editedLine, max(0, currentLineCount - 1)))
            let spliceIndex = clamped == lineRange.lowerBound ? editedLine : editedLine + 1
            _pendingSpliceIndex = max(0, min(spliceIndex, oldLineCount))
        }
        let fromLine = max(0, min(editedLine, currentLineCount - 1))
        let toLine = min(currentLineCount, fromLine + 1)
        if let existing = _dirtyLineRange {
            _dirtyLineRange = min(existing.lowerBound, fromLine)..<max(existing.upperBound, toLine)
        } else {
            _dirtyLineRange = fromLine..<toLine
        }
    }

    func consumeRescanPlan(for range: Range<Int>) -> (startLine: Int, minLine: Int, spliceIndex: Int, lineDelta: Int) {
        let clamped = min(range.lowerBound, storage.count)
        let requestedLine = storage.lineIndex(at: clamped)
        var startLine = max(0, requestedLine - 1)
        var minLine = requestedLine
        if let dirty = _dirtyLineRange {
            startLine = min(startLine, dirty.lowerBound)
            if dirty.upperBound > 0 { minLine = max(minLine, dirty.upperBound - 1) }
        }
        let lineDelta = _pendingLineDelta
        let spliceIndex = _pendingSpliceIndex
        _dirtyLineRange = nil
        _pendingLineDelta = 0
        _pendingSpliceIndex = 0
        return (startLine, minLine, spliceIndex, lineDelta)
    }

    func applyLineDelta<T>(lines: inout [T], spliceIndex: Int, lineDelta: Int, make: () -> T) {
        if lineDelta == 0 { return }
        let index = max(0, min(spliceIndex, lines.count))
        if lineDelta > 0 {
            lines.insert(contentsOf: (0..<lineDelta).map { _ in make() }, at: index)
        } else {
            let removeCount = min(-lineDelta, lines.count - index)
            if removeCount > 0 {
                lines.removeSubrange(index..<(index + removeCount))
            }
        }
    }

    @discardableResult
    func syncLineBuffer<T>(lines: inout [T], make: () -> T) -> Bool {
        let count = storage.hardLineCount
        if lines.count == count { return false }
        lines = (0..<count).map { _ in make() }
        return true
    }
}

@main
struct KCompletionSnapshotTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("Completion snapshot test failed")
        }
    }

    static func names(_ catalog: [[UInt8]]) -> [String] {
        catalog.map { String(decoding: $0, as: UTF8.self) }
    }

    static func catalog(_ parser: KSyntaxParser, min: Int = 1, max: Int = 64) -> [[UInt8]] {
        parser.buildCompletionCatalog(snapshot: parser.storage.completionSnapshot(),
                                      minWordLength: min, maxWordLength: max)
    }

    static func legacyCatalog(_ parser: KSyntaxParser, min: Int = 1, max: Int = 64) -> [[UInt8]] {
        parser.buildCompletionCatalog(bytes: parser.storage.skeletonString.bytes,
                                      minWordLength: min, maxWordLength: max,
                                      originalCharacters: parser.storage.characterSlice)
    }

    static func legacyDefaultCatalog(_ bytes: [UInt8], min: Int, max: Int) -> [[UInt8]] {
        var result: Set<[UInt8]> = []
        var i = 0
        while i < bytes.count {
            if bytes[i].isIdentStartAZ_ {
                let start = i
                i += 1
                while i < bytes.count, bytes[i].isIdentPartAZ09_ { i += 1 }
                if i - start >= min, i - start <= max { result.insert(Array(bytes[start..<i])) }
            } else {
                i += 1
            }
        }
        return result.sorted { $0.lexicographicallyPrecedes($1) }
    }

    static func explicitTests() {
        let storage = KTextStorage("alpha beta alpha 1number αfoo foo日本bar 日語")
        let snapshot = storage.completionSnapshot()
        check(names(snapshot.defaultCatalog(minWordLength: 1, maxWordLength: 64)) == ["alpha", "beta", "number"],
              "Default ASCII catalog without fabricated words")
        check(names(snapshot.defaultCatalog(minWordLength: 5, maxWordLength: 5)) == ["alpha"],
              "Length restrictions and deduplication")
        check(KCompletionSnapshot.prefixBytes("alpha", characterCount: 5) == Array("alpha".utf8), "ASCII prefix")
        check(KCompletionSnapshot.prefixBytes("日本", characterCount: 2) == nil, "Unicode prefix")
        check(KCompletionSnapshot.prefixBytes("e\u{301}", characterCount: 1) == nil, "Combining mark prefix")
        check(KCompletionSnapshot.prefixBytes("\r\n", characterCount: 1) == nil, "CRLF is not a single ASCII byte")
        check(KCompletionSnapshot.prefixBytes("", characterCount: 0) == [], "Empty prefix")
        let chars = Array("!alpha beta?")
        let partial = KCompletionSnapshot(characters: chars[1..<(chars.count - 1)])
        check(partial.ascii(at: 0) == 0x61 && partial.ascii(at: -1) == nil && partial.ascii(at: partial.count) == nil,
              "Slice indices and bounds")
        check(partial.asciiBytes(in: 0..<5) == Array("alpha".utf8), "Relative ranges")
        check(partial.asciiBytes(in: 0..<(partial.count + 1)) == nil, "Invalid range")
        check(names(partial.defaultCatalog(minWordLength: 1, maxWordLength: 64)) == ["alpha", "beta"], "Slice catalog")

        // 編集後もバックグラウンドに渡したスナップショットが変化しないことを確認する。
        storage.replace(in: 0..<storage.count, with: "after")
        check(names(snapshot.defaultCatalog(minWordLength: 1, maxWordLength: 64)) == ["alpha", "beta", "number"],
              "Immutable pre-edit snapshot")
        let after = storage.completionSnapshot()
        check(names(after.defaultCatalog(minWordLength: 1, maxWordLength: 64)) == ["after"], "New snapshot")
        let crlf = KCompletionSnapshot(characters: Array("ab\r\ncd")[...])
        check(names(crlf.defaultCatalog(minWordLength: 1, maxWordLength: 64)) == ["ab", "cd"], "CRLF word boundary")

        let goStorage = KTextStorage("alpha 日本 beta 0x1.fp+2i _name alpha")
        let go = KSyntaxParserGo(storage: goStorage)
        check(names(catalog(go)) == ["_name", "alpha", "beta"], "Go numbers and Unicode")
        let goMixedStorage = KTextStorage("foo日本bar foo👩🏽‍💻bar 123abc αfoo 0x日")
        let goMixed = KSyntaxParserGo(storage: goMixedStorage)
        check(names(catalog(goMixed)) == ["bar", "foo"], "Go identifier semantics")
        check(go.completionPrefixBytes(in: 0..<5) == Array("alpha".utf8), "Go ASCII prefix")
        check(go.completionPrefixBytes(in: 6..<8) == nil, "Go Unicode prefix")

        let swiftStorage = KTextStorage("@MainActor $12 #if `switch` foo 123alpha @日本 foo日本bar")
        let swift = KSyntaxParserSwift(storage: swiftStorage)
        check(names(catalog(swift)) == ["#if", "$12", "@MainActor", "foo", "switch"], "Swift prefixes and Unicode")
        check(swift.completionPrefixBytes(in: 0..<10) == Array("@MainActor".utf8), "Swift prefixed word")
        let mixed = KCompletionSnapshot(characters: Array("cl日ss m日p 👩🏽‍💻foo")[...])
        check(mixed.defaultCatalog(minWordLength: 1, maxWordLength: 64).isEmpty, "No approximate candidates")
        check(mixed.asciiBytes(in: 0..<5) == nil, "No approximate bytes")
    }

    static func differentialTests() -> Int {
        var checks = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            let snapshot = storage.completionSnapshot()
            let go = KSyntaxParserGo(storage: storage)
            let goLegacy = KSyntaxParserGoLegacy(storage: storage)
            let swift = KSyntaxParserSwift(storage: storage)
            let swiftLegacy = KSyntaxParserSwiftLegacy(storage: storage)
            for (min, max) in [(1, 64), (2, 8), (3, 5)] {
                check(snapshot.defaultCatalog(minWordLength: min, maxWordLength: max) ==
                      legacyDefaultCatalog(storage.skeletonString.bytes, min: min, max: max),
                      "Default catalog mismatch: \(String(reflecting: source))")
                check(catalog(go, min: min, max: max) == legacyCatalog(goLegacy, min: min, max: max),
                      "Go catalog mismatch: \(String(reflecting: source))")
                check(catalog(swift, min: min, max: max) == legacyCatalog(swiftLegacy, min: min, max: max),
                      "Swift catalog mismatch: \(String(reflecting: source))")
                checks += 3
            }
        }
        let alphabet = ["a", "1", "_", " ", "\n", ".", "x", "e", "+", "-", "@", "#", "$", "`"]
        func visit(_ prefix: String, remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)
        let prefixes = ["", "let ", "func F(", "0x", "0b", "0o", ".", "@", "#", "$"]
        let values = ["alpha", "123abc", "0x1.fp+2i", "1e+", "0b101_0", "0o71", ".5e-2", "1_000", "_name",
                      "@MainActor", "#Preview", "$12", "a.b", "`switch`", "Foo[T]"]
        let tails = ["", " alpha", "\nreturn true", "() {}", "n", ".fp+2i"]
        for prefix in prefixes {
            for value in values {
                for tail in tails { verify(prefix + value + tail) }
            }
        }
        return checks
    }

    static func readingTests() -> Int {
        var checks = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            let snapshot = storage.completionSnapshot()
            let n = storage.count
            let go = KSyntaxParserGo(storage: storage)
            let goLegacy = KSyntaxParserGoLegacy(storage: storage)
            let swift = KSyntaxParserSwift(storage: storage)
            let swiftLegacy = KSyntaxParserSwiftLegacy(storage: storage)
            let originalBytes = storage.characterSlice.map { Array($0.utf8) }
            check(snapshot.count == n, "Snapshot count")
            checks += 1

            for i in -1...(n + 1) {
                let context = "\(String(reflecting: source)), position \(i)"
                check(storage[i].map { Array($0.utf8) } ==
                      (i >= 0 && i < n ? originalBytes[i] : nil), "Character: " + context)
                check(go.wordRange(at: i) == goLegacy.wordRange(at: i), "Go word range: " + context)
                check(swift.wordRange(at: i) == swiftLegacy.wordRange(at: i), "Swift word range: " + context)
                checks += 3

                let goContext = go.currentContext(at: i)
                let goPrevious = goLegacy.currentContext(at: i)
                check(goContext.outer == goPrevious.outer && goContext.inner == goPrevious.inner,
                      "Go context: " + context)
                let swiftContext = swift.currentContext(at: i)
                let swiftPrevious = swiftLegacy.currentContext(at: i)
                check(swiftContext.outer == swiftPrevious.outer && swiftContext.inner == swiftPrevious.inner,
                      "Swift context: " + context)
                checks += 2

                for j in i...(n + 1) {
                    let range = i..<j
                    let old = storage[range].map { Array(String($0).utf8) }
                    let actual = storage.stringIfValid(in: range).map { Array($0.utf8) }
                    check(old == actual, "Strict string reading: \(context), range \(range)")
                    checks += 1
                }

                if i >= 0 && i < n {
                    check(Array(snapshot.character(at: i)!.utf8) == originalBytes[i], "Snapshot character: " + context)
                    checks += 1
                }
            }

            check(go.outline(in: nil) == goLegacy.outline(in: nil), "Go outline")
            check(swift.outline(in: nil) == swiftLegacy.outline(in: nil), "Swift outline")
            checks += 2

            // storageへの書き込みで既に渡したスナップショットが変更されないこと。
            storage.replace(in: 0..<n, with: "after")
            check(snapshot.count == n && (0..<n).map { Array(snapshot.character(at: $0)!.utf8) } == originalBytes,
                  "Immutable snapshot after replacement")
            check(storage.completionSnapshot().count == 5, "Fresh snapshot after replacement")
            checks += 2
        }

        let alphabet = ["a", "_", "1", "日", "α", "👩🏽‍💻", "e\u{301}", "\r\n", "\n", " ", "@", "`"]
        func visit(_ prefix: String, depth: Int) {
            verify(prefix)
            if depth > 0 {
                for token in alphabet { visit(prefix + token, depth: depth - 1) }
            }
        }
        visit("", depth: 3)
        for source in [
            "type 日本 struct {\n x int\n}\nfunc (s *日本) メソッド() {}",
            "struct 日本 {\n func メソッド() {}\n}",
            "func e\u{301}() {\n let value = \"👩🏽‍💻\"\n}",
            "a\u{0}b\r\n日\tα",
            "type A struct {}\nfunc F() {\n /* comment */\n}",
            "class Sample {\n func run() { let s = \"hello\" }\n}"
        ] {
            verify(source)
        }
        return checks
    }

    static func main() {
        explicitTests()
        let checks = differentialTests() + readingTests()
        print("All Stage 3b reading API and completion tests passed. (\(checks) differential checks)")
    }
}
