// INI・YAMLパーサーの走査API移行試験。
// 旧パーサーはそれぞれクラス名をKSyntaxParserIniLegacy、KSyntaxParserYamlLegacyに変更してコンパイルする。
import Foundation

enum KDirection: Int {
    case forward = 1
    case backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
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

enum KSyntaxType { case ini, yaml }
enum KFunctionalColor: String, Equatable { case keyword, comment, variable, tag, string }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

struct KOutlineItem: Equatable {
    enum Kind: Equatable { case heading }
    let kind: Kind
    let nameRange: Range<Int>
    let level: Int
    let isSingleton: Bool
}

// UIを持たない基底クラス。行バッファの更新規則は現行のKSyntaxParserに準ずる。
class KSyntaxParser {
    let storage: KTextStorageReadable
    private var _dirtyLineRange: Range<Int>?
    private var _lastHardLineCount = 0
    private var _pendingLineDelta = 0
    private var _pendingSpliceIndex = 0

    init(storage: KTextStorageReadable, type: KSyntaxType) { self.storage = storage }
    var lineCommentPrefix: String? { nil }
    func ensureUpToDate(for range: Range<Int>) {}
    func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] { [] }
    func outline(in range: Range<Int>?) -> [KOutlineItem] { [] }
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
struct KIniYamlScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        precondition(condition(), "\(message) (line \(line))")
    }

    static func spans(_ parser: KSyntaxParser) -> [KAttributedSpan] {
        let storage = parser.storage
        var result: [KAttributedSpan] = []
        for line in 0..<storage.hardLineCount {
            result += parser.attributes(in: storage.lineRange(atLineIndex: line), tabWidth: 4)
        }
        return result
    }

    static func labels(_ parser: KSyntaxParser) -> [String] {
        spans(parser).map { "\($0.role.rawValue):\(parser.storage.string(in: $0.range))" }
    }

    static func outlineNames(_ parser: KSyntaxParser) -> [String] {
        parser.outline(in: nil).map { parser.storage.string(in: $0.nameRange) }
    }

    static func explicitTests() {
        let ini = KSyntaxParserIni(storage: KTextStorage(" ; comment\n[ 日本語 ]\n key = value\n"))
        check(labels(ini) == ["comment: ; comment", "variable:[ 日本語 ]", "keyword:key"], "INI spans")
        check(outlineNames(ini) == ["日本語"], "INI outline")
        check(ini.currentContext(at: ini.storage.count).outer == "日本語", "INI genuine context")
        check(outlineNames(KSyntaxParserIni(storage: KTextStorage("[]\n[  ]\n[not closed"))) == [], "invalid INI sections")
        let dominant = KSyntaxParserIni(storage: KTextStorage("one: x\ntwo: y\nkey = x: y"))
        check(labels(dominant).last == "keyword:key = x", "INI dominant separator")

        let yaml = KSyntaxParserYaml(storage: KTextStorage(
            "---\nroot: |\n  text # not comment\n  foo: bar\nnext: &日本 value\nalias: *日本\nquoted: 'it''s: okay' # tail\n"))
        check(outlineNames(yaml) == ["---", "root", "next", "alias", "quoted"], "YAML outline")
        check(labels(yaml) == [
            "tag:---", "keyword:root", "string:|", "string:  text # not comment", "string:  foo: bar",
            "variable:&日本", "keyword:next", "variable:*日本", "keyword:alias",
            "string:'it''s: okay'", "keyword:quoted", "comment:# tail"
        ], "YAML block scalars, anchors, quote escapes")
        let url = KSyntaxParserYaml(storage: KTextStorage("url: http://host/path#fragment"))
        check(labels(url) == ["keyword:url"], "YAML URL")
        let double = KSyntaxParserYaml(storage: KTextStorage("name: \"a\\\"b: c\" # note"))
        check(labels(double) == ["string:\"a\\\"b: c\"", "keyword:name", "comment:# note"], "YAML double quote")
        let list = KSyntaxParserYaml(storage: KTextStorage("- key: v"))
        check(labels(list) == ["keyword:-", "keyword:key"], "YAML list")
        let unterminated = KSyntaxParserYaml(storage: KTextStorage("key: 'open"))
        check(labels(unterminated) == ["string:'open", "keyword:key"], "YAML unfinished quote")

        // 非ASCIIアンカーは維持するが、CRLFを名前の一部にしない。
        let crlf = KSyntaxParserYaml(storage: KTextStorage("key: &x\r\ny"))
        check(labels(crlf) == ["variable:&x", "keyword:key"], "CRLF outside anchor")

        // ブロックスカラーの開始・終了に関わる編集後の状態を、新規パーサーと照合する。
        let storage = KTextStorage("root: |\n  body\nnext: value\n")
        let edited = KSyntaxParserYaml(storage: storage)
        edited.noteEdit(oldRange: 0..<0, newCount: storage.count)
        _ = spans(edited)
        storage.replace(in: 6..<7, with: "x")
        edited.noteEdit(oldRange: 6..<7, newCount: 1)
        check(spans(edited) == spans(KSyntaxParserYaml(storage: storage)), "YAML state after edit")
        storage.replace(in: 6..<7, with: "|\n  more")
        edited.noteEdit(oldRange: 6..<7, newCount: 8)
        check(spans(edited) == spans(KSyntaxParserYaml(storage: storage)), "YAML state after newline insertion")
    }

    static func compareSpans(_ old: KSyntaxParser, _ new: KSyntaxParser, source: String) {
        check(spans(old) == spans(new), "Coloring mismatch: \(String(reflecting: source))")
        check(old.outline(in: nil) == new.outline(in: nil), "Outline mismatch: \(String(reflecting: source))")

        // ワードラップ等で物理行の部分範囲を要求する場合も比較する。
        for line in 0..<new.storage.hardLineCount {
            let range = new.storage.lineRange(atLineIndex: line)
            if range.count > 1 {
                let clipped = (range.lowerBound + 1)..<range.upperBound
                check(old.attributes(in: clipped, tabWidth: 4) == new.attributes(in: clipped, tabWidth: 4),
                      "Clipped color mismatch: \(String(reflecting: source))")
            }
        }
    }

    static func differentialTests() -> (ini: Int, yaml: Int) {
        var iniCount = 0
        var yamlCount = 0
        func verifyIni(_ source: String) {
            let storage = KTextStorage(source)
            let old = KSyntaxParserIniLegacy(storage: storage)
            let new = KSyntaxParserIni(storage: storage)
            compareSpans(old, new, source: source)
            for index in 0...storage.count {
                let previous = old.currentContext(at: index)
                let current = new.currentContext(at: index)
                let approximate = current.outer.map {
                    String(decoding: KSkeletonString.convertCharactersToApproximateUTF8(Array($0)), as: UTF8.self)
                }
                check(previous.outer == approximate && previous.inner == current.inner, "INI context mismatch")
            }
            iniCount += 1
        }
        func verifyYaml(_ source: String) {
            let storage = KTextStorage(source)
            let old = KSyntaxParserYamlLegacy(storage: storage)
            let new = KSyntaxParserYaml(storage: storage)
            compareSpans(old, new, source: source)
            yamlCount += 1
        }
        func visit(_ prefix: String, alphabet: [String], remaining: Int, verify: (String) -> Void) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet {
                visit(prefix + token, alphabet: alphabet, remaining: remaining - 1, verify: verify)
            }
        }

        visit("", alphabet: ["a", "日", "[", "]", " ", "\t", "#", ";", "=", ":", "\n", "a\u{301}"],
              remaining: 3, verify: verifyIni)
        visit("", alphabet: ["a", "日", "a\u{301}", " ", ":", "#", "'", "\"", "\\", "&", "*", "!", "-", "|", "\n"],
              remaining: 3, verify: verifyYaml)
        for sample in ["[ 日本語 ]\nkey = value", "[a]\n [b]\nkey: value", "one: x\ntwo: y\nkey = x: y"] {
            verifyIni(sample)
        }
        for sample in [
            "---\nroot: |\n  text # not comment\n  foo: bar\nnext: &日本 value\nalias: *日本\nquoted: 'it''s: okay' # tail\n",
            "name: \"a\\\"b: c\" # note", "- key: v", "url: http://host/path#fragment", "a: >\n\ttext\nnext: v",
            "key: !!str", "key: 'unterminated", "...\n", "a: &a!x", "'quoted': value"
        ] {
            verifyYaml(sample)
        }
        return (iniCount, yamlCount)
    }

    static func main() {
        explicitTests()
        let cases = differentialTests()
        print("All Stage 2d-1 INI/YAML parser tests passed. (\(cases.ini) INI, \(cases.yaml) YAML differential documents)")
    }
}
