// Cisco・Yamahaパーサーの走査API移行試験。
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

enum KSyntaxType { case cisco, yamaha }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, number }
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
struct KCiscoYamahaScanningTests {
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
        let cisco = KSyntaxParserCisco(storage: KTextStorage(
            "interface GigabitEthernet0/1\n description \"test\" 1\n ip access-list extended x\n! comment\n"))
        check(labels(cisco) == ["keyword:interface", "string:\"test\"", "number:1",
                               "keyword:ip access-list", "comment:! comment"], "Cisco spans")
        check(outlineNames(cisco) == ["interface GigabitEthernet0/1", "ip access-list extended x"], "Cisco outline")
        let line = cisco.storage.lineRange(atLineIndex: 1)
        let context = cisco.currentContext(at: line.lowerBound + 2)
        check(context.outer == "interface GigabitEthernet0/1" && context.inner == "description \"test\" 1", "Cisco context")
        let banner = KSyntaxParserCisco(storage: KTextStorage("banner motd ^\n hello\n^ end\ninterface x"))
        check(labels(banner) == ["string:^", "string:hello", "string:^", "keyword:interface"], "Cisco multiline banner")
        let unicodeBanner = KSyntaxParserCisco(storage: KTextStorage("banner motd 日abc日"))
        check(labels(unicodeBanner) == ["string:日abc日"], "Cisco genuine Unicode delimiter")
        let fakeCiscoKeyword = KSyntaxParserCisco(storage: KTextStorage("cl日ss-map x"))
        check(labels(fakeCiscoKeyword).isEmpty && outlineNames(fakeCiscoKeyword).isEmpty, "Cisco fake keyword")
        let word = KSyntaxParserCisco(storage: KTextStorage("if-日本/10 | x"))
        check(word.wordRange(at: 3) == 0..<8, "Cisco Unicode word")

        let yamaha = KSyntaxParserYamaha(storage: KTextStorage(
            "pp select 1\n ip route 192.0.2.0/24 192.0.2.1\n tunnel select 2\n nat descriptor type 3 masquerade\n"))
        check(labels(yamaha) == ["number:1", "number:192.0.2.0/24", "number:192.0.2.1",
                               "number:2", "number:3"], "Yamaha numeric spans")
        check(outlineNames(yamaha) == ["pp select 1", "tunnel select 2", "nat descriptor type 3"], "Yamaha outline")
        check(yamaha.currentContext(at: yamaha.storage.count).outer == "tunnel select 2", "Yamaha context")
        let values = KSyntaxParserYamaha(storage: KTextStorage(
            "dns=192.0.2.1 192.0.2.1-192.0.2.2/24 00:11:22:33:44:5f -1 1-5 */2 0,15,30"))
        check(labels(values) == ["number:192.0.2.1", "number:192.0.2.1", "number:192.0.2.2/24",
                                 "number:00:11:22:33:44:5f", "number:-1", "number:1-5",
                                 "number:*/2", "number:0,15,30"], "Yamaha address and value tokens")
        let comment = KSyntaxParserYamaha(storage: KTextStorage("desc \"a#b\" 12 # tail"))
        check(labels(comment) == ["string:\"a#b\"", "number:12", "comment:# tail"], "Yamaha quoted comment")
        let escaped = KSyntaxParserYamaha(storage: KTextStorage("x \\# escaped 3 ; final"))
        check(labels(escaped) == ["number:3", "comment:; final"], "Yamaha escaped comment")
        let open = KSyntaxParserYamaha(storage: KTextStorage("x 'open # tail"))
        check(labels(open) == ["string:'open # tail"], "Yamaha open quote")
        let fakeMac = KSyntaxParserYamaha(storage: KTextStorage("00:11:22:33:44:日a"))
        check(labels(fakeMac).isEmpty, "Yamaha fake MAC")
        let fakeYamahaKeyword = KSyntaxParserYamaha(storage: KTextStorage("n日t descriptor type 1"))
        check(outlineNames(fakeYamahaKeyword).isEmpty, "Yamaha fake keyword")
        let wordYamaha = KSyntaxParserYamaha(storage: KTextStorage("if-日本/10 | x"))
        check(wordYamaha.wordRange(at: 3) == 0..<8, "Yamaha Unicode word")

        // CRLFは単独ASCIIでも非ASCIIでもないので、wordRangeをまたがない。
        let crlf = KTextStorage("ab\r\ncd")
        check(KSyntaxParserCisco(storage: crlf).wordRange(at: 2) == 0..<2, "Cisco CRLF word boundary")
        check(KSyntaxParserYamaha(storage: crlf).wordRange(at: 3) == 3..<5, "Yamaha CRLF word boundary")
    }

    static func compareParsers(_ old: KSyntaxParser, _ new: KSyntaxParser, source: String) {
        check(spans(old) == spans(new), "Coloring mismatch: \(String(reflecting: source))")
        check(old.outline(in: nil) == new.outline(in: nil), "Outline mismatch: \(String(reflecting: source))")

        for index in 0...new.storage.count {
            check(old.wordRange(at: index) == new.wordRange(at: index), "Word range mismatch: \(String(reflecting: source)), \(index)")
            let previous = old.currentContext(at: index)
            let current = new.currentContext(at: index)
            check(previous.outer == current.outer && previous.inner == current.inner, "Context mismatch: \(String(reflecting: source))")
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
    }

    static func differentialTests() -> (cisco: Int, yamaha: Int) {
        var ciscoCount = 0
        var yamahaCount = 0
        func verifyCisco(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserCiscoLegacy(storage: storage), KSyntaxParserCisco(storage: storage), source: source)
            check(KSyntaxParserCiscoLegacy.detectScore(content: source) == KSyntaxParserCisco.detectScore(content: source), "Cisco detection")
            ciscoCount += 1
        }
        func verifyYamaha(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserYamahaLegacy(storage: storage), KSyntaxParserYamaha(storage: storage), source: source)
            check(KSyntaxParserYamahaLegacy.detectScore(content: source) == KSyntaxParserYamaha.detectScore(content: source), "Yamaha detection")
            yamahaCount += 1
        }
        func visit(_ prefix: String, alphabet: [String], remaining: Int, verify: (String) -> Void) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet {
                visit(prefix + token, alphabet: alphabet, remaining: remaining - 1, verify: verify)
            }
        }

        // 意図的に修正した代替値との誤一致・CRLFは新旧同値の比較対象外。
        visit("", alphabet: ["a", "1", "/", "!", "\"", "'", "\\", " ", "\n", "日", "interface", "banner", "^"],
              remaining: 3, verify: verifyCisco)
        visit("", alphabet: ["a", "1", "0", "/", "-", "*", ";", "#", "\"", "'", "\\", " ", "\n", "日"],
              remaining: 3, verify: verifyYamaha)

        for sample in [
            "interface GigabitEthernet0/1\n description \"test\" 1\n ip access-list extended x\n! comment\n",
            "banner motd ^\n hello\n^ end\ninterface x", "banner motd ^日本^", "banner motd axyzabc",
            "router ospf 1\n network 192.0.2.0/24", "no shutdown\nline vty 0 4\n",
            "class-map test\npolicy-map test\nroute-map test", "description \"a\\\" b\" 42",
            "description a\"b c\" 3", "description 'open"
        ] {
            verifyCisco(sample)
        }
        for sample in [
            "pp select 1\n ip route 192.0.2.0/24 192.0.2.1\n tunnel select 2\n nat descriptor type 3 masquerade\n",
            "dns=192.0.2.1 192.0.2.1-192.0.2.2/24 00:11:22:33:44:5f -1 1-5 */2 0,15,30",
            "desc \"a#b\" 12 # tail", "x \\# escaped 3 ; final", "x 'open # tail",
            "# comment\n; comment\n! comment", "pp select 日本\nname 日本語", "x \"a\\\"b\" 42",
            "x a\"b c\" 3", "x \\" + "\"1\" # escaped quote"
        ] {
            verifyYamaha(sample)
        }
        return (ciscoCount, yamahaCount)
    }

    static func main() {
        explicitTests()
        let cases = differentialTests()
        print("All Stage 2d-2 Cisco/Yamaha parser tests passed. (\(cases.cisco) Cisco, \(cases.yamaha) Yamaha differential documents)")
    }
}
