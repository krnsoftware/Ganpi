// 段落・描画におけるSkeleton依存解消の試験。
import Foundation

enum KDirection: Int {
    case forward = 1
    case backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
    var characterSlice: ArraySlice<Character> { get }
    subscript(_ range: Range<Int>) -> ArraySlice<Character>? { get }
    var skeletonString: KSkeletonString { get } // 旧パーサーとの比較試験にのみ使用。
    var newlineIndices: [Int] { get }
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

@main
struct KLayoutScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("Layout scanning test failed")
        }
    }

    // 旧KLine.rebuildLinesの行範囲計算。
    static func legacyAddedRange(_ bytes: [UInt8], start: Int, end: Int) -> Range<Int> {
        var lower = start
        var upper = end
        while lower > 0 {
            if bytes[lower - 1] == FC.lf { break }
            lower -= 1
        }
        while upper < bytes.count {
            if bytes[upper] == FC.lf { upper += 1; break }
            upper += 1
        }
        return lower..<upper
    }

    // 新KLine.rebuildLinesの行範囲計算。UI・並列レイアウト自体はXcodeで確認する。
    static func indexedAddedRange(_ storage: KTextStorage, start: Int, end: Int) -> Range<Int> {
        let firstLine = storage.lineIndex(at: start)
        let lastLine = storage.lineIndex(at: end)
        let lower = storage.lineRange(atLineIndex: firstLine).lowerBound
        let lineEnd = storage.lineRange(atLineIndex: lastLine).upperBound
        return lower..<(lineEnd < storage.count ? lineEnd + 1 : storage.count)
    }

    static func legacyLineRanges(_ bytes: [UInt8], range: Range<Int>) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start = range.lowerBound
        for i in range {
            if bytes[i] == FC.lf {
                result.append(start..<i)
                start = i + 1
            }
        }
        if start < range.upperBound { result.append(start..<range.upperBound) }
        return result
    }

    static func indexedLineRanges(_ storage: KTextStorage, range: Range<Int>) -> [Range<Int>] {
        guard !range.isEmpty else { return [] }
        let firstLine = storage.lineIndex(at: range.lowerBound)
        let lastLine = storage.lineIndex(at: range.upperBound - 1)
        return (firstLine...lastLine).map { storage.lineRange(atLineIndex: $0) }
    }

    static func legacyIndent(_ bytes: [UInt8], range: Range<Int>, tabWidth: Int) -> (spaces: Int, tabs: Int, width: Int) {
        var spaces = 0
        var tabs = 0
        var width = 0
        for i in range {
            if bytes[i] == FC.tab {
                tabs += 1
                width += spaces == 0 ? tabWidth : 1
            } else if bytes[i] == FC.space {
                spaces += 1
                width += 1
            } else { break }
        }
        return (spaces, tabs, width)
    }

    static func legacyTabDelta(_ bytes: [UInt8], range: Range<Int>, index: Int,
                               tabWidth: Int, direction: KDirection) -> Int {
        let indent = legacyIndent(bytes, range: range, tabWidth: tabWidth)
        if index > range.lowerBound + indent.spaces + indent.tabs { return 1 }
        var columns = 0
        var leading = true
        for i in range.lowerBound..<index {
            if bytes[i] == FC.tab {
                let rem = columns % tabWidth
                columns += leading ? (rem == 0 ? tabWidth : tabWidth - rem) : 1
            } else if bytes[i] == FC.space {
                leading = false
                columns += 1
            } else { break }
        }
        let rem = columns % tabWidth
        if direction == .forward { return rem == 0 ? tabWidth : tabWidth - rem }
        return rem == 0 ? tabWidth : rem
    }

    // KTextStorage.attributedStringの描画用バッファ生成の新旧モデル。
    static func legacyDisplay(_ storage: KTextStorage, range: Range<Int>) -> [Character] {
        let bytes = storage.skeletonString.bytes
        var leading = true
        var result: [Character] = []
        for i in range {
            let ch = storage.characterSlice[i]
            if bytes[i] == FC.tab {
                result.append(leading ? ch : " ")
            } else {
                leading = false
                result.append(ch)
            }
        }
        return result
    }

    static func newDisplay(_ storage: KTextStorage, range: Range<Int>) -> [Character] {
        var leading = true
        var result: [Character] = []
        for ch in storage.characterSlice[range] {
            if ch == "\t" { result.append(leading ? ch : " ") }
            else { leading = false; result.append(ch) }
        }
        return result
    }

    static func verify(_ source: String) -> Int {
        let storage = KTextStorage(source)
        let bytes = storage.skeletonString.bytes
        let paragraphs = KTextParagraphs(storage: storage)
        check(paragraphs.count == storage.hardLineCount, "Paragraph count")
        let full = 0..<storage.count
        check(legacyLineRanges(bytes, range: full) == indexedLineRanges(storage, range: full), "Whole document line ranges")
        var checks = 0
        for start in 0...storage.count {
            for end in start...storage.count {
                let old = legacyAddedRange(bytes, start: start, end: end)
                let new = indexedAddedRange(storage, start: start, end: end)
                check(old == new, "Edit expansion: \(String(reflecting: source)), \(start)..<\(end)")
                check(legacyLineRanges(bytes, range: old) == indexedLineRanges(storage, range: new), "Edited line ranges")
                let range = start..<end
                check(legacyDisplay(storage, range: range) == newDisplay(storage, range: range), "Tab display")
                let paragraph = KTextParagraph(storage: storage, range: range)
                for width in [1, 2, 4, 8] {
                    let indent = legacyIndent(bytes, range: range, tabWidth: width)
                    let actual = paragraph.leadingSpacesAndTabs()
                    check(actual.spaces == indent.spaces && actual.tabs == indent.tabs, "Indent counts")
                    check(paragraph.leadingWhitespaceRange == start..<(start + indent.spaces + indent.tabs), "Indent range")
                    check(paragraph.leadingWhitespaceWidth(tabWidth: width) == indent.width, "Indent width")
                    for index in start...end {
                        for direction in [KDirection.forward, .backward] {
                            check(paragraph.tabStopDeltaInIndent(at: index, tabWidth: width, direction: direction) ==
                                  legacyTabDelta(bytes, range: range, index: index, tabWidth: width, direction: direction),
                                  "Indent tab stop: \(String(reflecting: source)), \(index), \(width), \(direction)")
                            checks += 1
                        }
                    }
                }
                checks += 3
            }
        }
        return checks
    }

    static func main() {
        var checks = 0
        let alphabet = ["a", "\n", "\t", " ", "日", "👩🏽‍💻"]
        func visit(_ prefix: String, remaining: Int) {
            checks += verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 4)
        for text in ["\r\n", "\t \t\t日本語\t", "\n\n\n", "a\n\n\t\n", "e\u{301}\t"] {
            checks += verify(text)
        }
        print("All Stage 2e-1 layout scanning tests passed. (\(checks) differential checks)")
    }
}
