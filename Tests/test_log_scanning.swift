// Logパーサーの走査API移行試験。
// 旧パーサーは各クラス名にLegacyを付けてコンパイルする。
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

enum KSyntaxType { case log }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, number, variable }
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

// UIを持たない基底クラス。着色範囲とアウトライン・単語範囲を検証する。
class KSyntaxParser {
    let storage: KTextStorageReadable

    init(storage: KTextStorageReadable, type: KSyntaxType) { self.storage = storage }
    var lineCommentPrefix: String? { nil }
    class func detectScore(content: String) -> Int? { nil }
    func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] { [] }
    func outline(in range: Range<Int>?) -> [KOutlineItem] { [] }
    func wordRange(at index: Int) -> Range<Int>? { nil }
    func currentContext(at index: Int) -> (outer: String?, inner: String?) { (nil, nil) }
    func makeSpan(range: Range<Int>, role: KFunctionalColor) -> KAttributedSpan {
        KAttributedSpan(range: range, role: role)
    }
}

@main
struct KLogScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        precondition(condition(), "\(message) (line \(line))")
    }

    static func spans(_ parser: KSyntaxParser) -> [KAttributedSpan] {
        var result: [KAttributedSpan] = []
        for line in 0..<parser.storage.hardLineCount {
            result += parser.attributes(in: parser.storage.lineRange(atLineIndex: line), tabWidth: 4)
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
        let line = "2026-12-27 12:34:56.123 host app: WARN src 192.0.2.1 dport 443"
        let p = KSyntaxParserLog(storage: KTextStorage(line))
        check(labels(p) == ["number:2026-12-27 12:34:56.123", "keyword:WARN",
                            "number:443", "number:192.0.2.1", "keyword:host", "keyword:src"], "Timestamp, severity, port and IPv4")
        check(outlineNames(p) == [line], "WARN outline")
        check(p.currentContext(at: 0).outer == "host app:", "ISO timestamp context")

        let cisco = KSyntaxParserLog(storage: KTextStorage("Dec 27 12:34:56 router %LINK-3-UPDOWN: ERROR"))
        check(labels(cisco).contains("number:Dec 27 12:34:56"), "Syslog timestamp")
        check(labels(cisco).contains("keyword:%LINK-3-UPDOWN:"), "Cisco percent message")
        check(labels(cisco).contains("keyword:ERROR"), "Uppercase severity")
        check(cisco.currentContext(at: 10).outer == "router %LINK-3-UPDOWN:", "Syslog context")

        let keys = KSyntaxParserLog(storage: KTextStorage("日本語=42 msg=\"a\\\" b\" end="))
        check(labels(keys) == ["string:\"a\\\" b\"", "variable:日本語", "number:42", "variable:msg",
                               "string:\"a\\\" b\"", "variable:end"], "Unicode key, escaped quote, empty value")
        let mac = KSyntaxParserLog(storage: KTextStorage("AA:01:23:45:67:89 aa-bb-cc-dd-ee-ff"))
        check(labels(mac) == ["number:AA:01:23:45:67:89", "number:aa-bb-cc-dd-ee-ff"], "MAC addresses")
        let comment = KSyntaxParserLog(storage: KTextStorage(" \t# WARN 1.2.3.4"))
        check(labels(comment) == ["comment: \t# WARN 1.2.3.4"], "Comment")
        check(outlineNames(comment).isEmpty, "Comment outline")

        // 旧Skeletonのa代替値で起きていた誤一致は再現しない。
        let fakeTokens = KSyntaxParserLog(storage: KTextStorage("w日rn f日tal 日lert 日ction"))
        check(labels(fakeTokens).isEmpty && outlineNames(fakeTokens).isEmpty, "False severity/key")
        let fakeMac = KSyntaxParserLog(storage: KTextStorage("00:11:22:33:44:日a"))
        check(labels(fakeMac).isEmpty, "False MAC")
        let fakeMonth = KSyntaxParserLog(storage: KTextStorage("J日n  8 12:34:56 host app: INFO"))
        check(labels(fakeMonth) == ["keyword:INFO", "keyword:host"], "False month")
        let word = KSyntaxParserLog(storage: KTextStorage("if-日本/10 | x"))
        check(word.wordRange(at: 3) == 0..<8, "Unicode word")
        let crlf = KSyntaxParserLog(storage: KTextStorage("ab\r\ncd"))
        check(crlf.wordRange(at: 2) == 0..<2 && crlf.wordRange(at: 3) == 3..<5, "CRLF word boundary")

        // 未閉鎖の引用符と末尾エスケープは行末を越えない。
        let tail = KSyntaxParserLog(storage: KTextStorage("x=\"open\\"))
        check(labels(tail) == ["variable:x", "number:\"open\\"], "Unclosed escaped value")
        check(spans(tail).allSatisfy { $0.range.upperBound <= tail.storage.count }, "Span bounds")
    }

    static func compareParsers(_ old: KSyntaxParser, _ new: KSyntaxParser, source: String) {
        check(spans(old) == spans(new), "Coloring mismatch: \(String(reflecting: source))")
        check(old.outline(in: nil) == new.outline(in: nil), "Outline mismatch: \(String(reflecting: source))")
        for index in 0...new.storage.count {
            check(old.wordRange(at: index) == new.wordRange(at: index), "Word range mismatch: \(String(reflecting: source)), \(index)")
            let previous = old.currentContext(at: index)
            let current = new.currentContext(at: index)
            check(previous.outer == current.outer && previous.inner == current.inner, "Context mismatch: \(String(reflecting: source)), \(index)")
        }
        for line in 0..<new.storage.hardLineCount {
            let range = new.storage.lineRange(atLineIndex: line)
            if range.count > 1 {
                let clipped = (range.lowerBound + 1)..<range.upperBound
                check(old.attributes(in: clipped, tabWidth: 4) == new.attributes(in: clipped, tabWidth: 4),
                      "Clipped color mismatch: \(String(reflecting: source))")
                check(old.outline(in: clipped) == new.outline(in: clipped), "Clipped outline mismatch")
            }
        }
        if new.storage.count > 0 {
            let all = 0..<new.storage.count
            check(old.attributes(in: all, tabWidth: 4) == new.attributes(in: all, tabWidth: 4), "Multiline coloring mismatch")
        }
    }

    static func differentialTests() -> Int {
        var count = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserLogLegacy(storage: storage), KSyntaxParserLog(storage: storage), source: source)
            check(KSyntaxParserLogLegacy.detectScore(content: source) == KSyntaxParserLog.detectScore(content: source), "Detection")
            count += 1
        }

        // 代替値の誤一致・CRLF・未閉鎖値の末尾エスケープは同値比較の対象外。
        let alphabet = ["a", "1", "-", "%", ":", ".", "#", "=", "\"","'", " ", "\t", "\n", "日"]
        func visit(_ prefix: String, remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)

        let prefixes = ["", "  ", "<134>", "Jan  8 12:34:56 ", "2026-12-27 12:34:56 ",
                        "2026/12/27\t12:34:56.1 ", "2026-12-27T12:34:56Z ", "日付 "]
        let tokens = ["WARN", "error", "info", "DBG", "CRIT", "fatal", "notice", "alert", "emerg",
                      "host app:", "%LINK-3-UPDOWN:", "%X-4-Y", "src 192.0.2.1", "dst 1..2.3",
                      "port 65535", "SPORT 0", "dport 65536", "sourceport 00080", "destport 9",
                      "aa:bb:cc:dd:ee:ff", "01-23-45-67-89-ab", "x=42", "msg=\"test\"",
                      "日本語='値'", "x= ", "key=\"a\\\"b\"", "a\"b c\" 1", "x='open",
                      "\"%LINK-3-X: 1.2.3.4\"", "# comment"]
        let tails = ["", " \t", "\n", "\nWARN next", " key=2", " ERROR"]
        for prefix in prefixes {
            for token in tokens {
                for tail in tails { verify(prefix + token + tail) }
            }
        }
        for source in ["%A-3-B:%C-4-D:", "%A-3-B %C-4-D:", "%A-3-5-:",
                       "key=\"quote %A-3-B:\" x=1", "x = 1", "x== y=1",
                       "x='open\\' still open", "x=\"a\\\\b\"",
                       "msg=日本語 emoji=👨‍👩‍👧‍👦", "é=1 α=2 a\u{301}=3",
                       "\n\nWARN\nINFO\n", "INFO 1.2.3.4.5 1.2.3.4 1.2.3.",
                       "  WARN \n  ERROR\n", "<134>2026-12-27T12:00:00Z host ERROR",
                       "port 00000000000000000000000000000001"] {
            verify(source)
        }
        return count
    }

    static func main() {
        explicitTests()
        let count = differentialTests()
        print("All Stage 2d-3 Log parser tests passed. (\(count) differential documents)")
    }
}
