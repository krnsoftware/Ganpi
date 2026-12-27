//
//  KSyntaxParserC.swift
//  Ganpi
//

import Foundation

// Cの基本的な字句着色。構文解析・アウトライン生成は行わない。
final class KSyntaxParserC: KSyntaxParser {

    private enum KEndState: Equatable {
        case neutral
        case blockComment
    }

    // 先頭から解析済みの物理行の行末状態を保持する。
    private var _lineStates: [KEndState] = []
    private static let _includeWords = ["include", "include_next"]
    private static let _identifierBytes = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_".utf8)
    private static let _numberBytes = _identifierBytes + [FC.period]
    private static let _whitespaceBytes = [FC.space, FC.tab, FC.cr, 0x0B, 0x0C]
    private static let _spaceBytes = [FC.space, FC.tab]

    // 基底クラスの予約語リストはUTF-8バイト列順に整列済み。
    // 従来どおりCパーサーで着色する予約語は単独ASCII文字からなるものに限定する。
    private lazy var _keywordStrings = keywords
        .filter { $0.allSatisfy { $0 < 0x80 } }
        .map { String(decoding: $0, as: UTF8.self) }

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .c)
    }

    override var lineCommentPrefix: String? { "//" }

    override func noteEdit(oldRange: Range<Int>, newCount: Int) {
        super.noteEdit(oldRange: oldRange, newCount: newCount)

        // 編集行以降の状態のみ破棄し、必要に応じて再解析する。
        let line = storage.lineIndex(at: min(oldRange.lowerBound, storage.count))
        if line < _lineStates.count {
            _lineStates.removeSubrange(line..<_lineStates.count)
        }
    }

    override func ensureUpToDate(for range: Range<Int>) {
        _ = consumeRescanPlan(for: range)

        let index = min(range.isEmpty ? range.lowerBound : range.upperBound - 1,
                        storage.count)
        let lastLine = storage.lineIndex(at: index)
        guard lastLine >= _lineStates.count else { return }

        var state = _lineStates.last ?? .neutral
        for line in _lineStates.count...lastLine {
            state = parseLine(storage.lineRange(atLineIndex: line), startState: state, emit: nil)
            _lineStates.append(state)
        }
    }

    override func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] {
        guard !range.isEmpty else { return [] }
        ensureUpToDate(for: range)

        let line = storage.lineIndex(at: range.lowerBound)
        let state: KEndState = line == 0 ? .neutral : _lineStates[line - 1]
        var spans: [KAttributedSpan] = []

        // ワードラップした行でも、物理行の先頭から解析する。
        _ = parseLine(storage.lineRange(atLineIndex: line), startState: state) { tokenRange, role in
            let lower = max(range.lowerBound, tokenRange.lowerBound)
            let upper = min(range.upperBound, tokenRange.upperBound)
            if lower < upper {
                spans.append(self.makeSpan(range: lower..<upper, role: role))
            }
        }

        return spans
    }

    // MARK: - 字句走査

    private func parseLine(_ lineRange: Range<Int>, startState: KEndState,
                           emit: ((Range<Int>, KFunctionalColor) -> Void)?) -> KEndState {
        let end = lineRange.upperBound
        var i = lineRange.lowerBound
        var state = startState
        var atLineHead = true
        var expectsHeader = false

        // コメントはエスケープなし・入れ子なしで終端を探す。
        func scanBlockComment(from index: Int) -> Int {
            if let close = storage.find("*/", in: index..<end, direction: .forward) {
                state = .neutral
                return close.upperBound
            }
            state = .blockComment
            return end
        }

        // 通常の文字列と文字定数は物理行末で打ち切る。
        func scanQuoted(at index: Int, quote: UInt8) -> Int {
            if let result = storage.scan(in: (index + 1)..<end,
                                         targets: [quote, FC.lf], escape: FC.backSlash),
               result.ascii == quote {
                return result.index + 1
            }
            return end
        }

        while i < end {
            let start = i

            if state == .blockComment {
                i = scanBlockComment(from: i)
                emit?(start..<i, .comment)
                continue
            }

            let byte = storage.ascii(at: i)
            if let byte, Self._whitespaceBytes.contains(byte) {
                i = max(i + 1, skip(from: i, to: end, allowed: Self._whitespaceBytes))
                continue
            }

            if byte == FC.slash, i + 1 < end {
                let next = storage.ascii(at: i + 1)
                if next == FC.slash {
                    emit?(i..<end, .comment)
                    return .neutral
                }
                if next == FC.asterisk {
                    i = scanBlockComment(from: i + 2)
                    emit?(start..<i, .comment)
                    continue
                }
            }

            // 行頭のプリプロセッサ指令。コメントは空白と同様に扱う。
            if atLineHead, byte == FC.numeric {
                let wordStart = skip(from: i + 1, to: end, allowed: Self._spaceBytes)
                i = skip(from: wordStart, to: end, allowed: Self._identifierBytes, includeNonASCII: true)
                let wordRange = wordStart..<i
                expectsHeader = matches(words: Self._includeWords, in: wordRange)
                emit?(start..<i, .keyword)
                atLineHead = false
                continue
            }

            atLineHead = false

            // #include <...> は文字列として扱う。
            if expectsHeader, byte == FC.lt {
                i = storage.scan(in: (i + 1)..<end, targets: [FC.gt], escape: nil)
                    .map { $0.index + 1 } ?? end
                emit?(start..<i, .string)
                expectsHeader = false
                continue
            }
            expectsHeader = false

            if let byte, byte == FC.doubleQuote || byte == FC.singleQuote {
                i = scanQuoted(at: i, quote: byte)
                emit?(start..<i, .string)
                continue
            }

            if byte?.isAsciiDigit == true
                || (byte == FC.period && i + 1 < end && storage.ascii(at: i + 1)?.isAsciiDigit == true) {
                i = scanNumber(from: i, to: end)
                emit?(start..<i, .number)
                continue
            }

            if byte == nil || byte?.isIdentStartAZ_ == true {
                // 従来の識別子走査と同様、非ASCII文字も一続きの語として扱う。
                i = skip(from: i, to: end, allowed: Self._identifierBytes, includeNonASCII: true)
                if i == start {
                    // CRLF等、単独ASCIIでも非ASCIIでもないクラスタ。
                    i += 1
                    continue
                }

                // L"...", u"...", U"...", u8"..." 等の接頭辞も着色する。
                if i < end, let quote = storage.ascii(at: i),
                   quote == FC.doubleQuote || quote == FC.singleQuote {
                    let isLiteralPrefix = (i == start + 1 && (byte == 0x4C || byte == 0x75 || byte == 0x55))
                        || (i == start + 2 && byte == 0x75 && storage.ascii(at: start + 1) == 0x38)
                    if isLiteralPrefix {
                        i = scanQuoted(at: i, quote: quote)
                        emit?(start..<i, .string)
                        continue
                    }
                }

                let wordRange = start..<i
                if let emit, matches(words: _keywordStrings, in: wordRange) {
                    emit(wordRange, .keyword)
                }
                continue
            }

            i += 1
        }

        return state
    }

    // Cの前処理数値トークンに準じて、編集中の不完全な数値もまとめて着色する。
    // 基数、指数、接尾辞の妥当性検証は行わない。
    private func scanNumber(from start: Int, to end: Int) -> Int {
        var i = start + 1

        while i < end {
            i = skip(from: i, to: end, allowed: Self._numberBytes)
            guard i < end, let byte = storage.ascii(at: i) else { break }

            // C23の桁区切り。後続文字も真正ASCIIとして判定する。
            if byte == FC.singleQuote, i + 1 < end, storage.ascii(at: i + 1)?.isIdentPartAZ09_ == true {
                i += 1
                continue
            }
            if byte == FC.plus || byte == FC.minus {
                let previous = storage.ascii(at: i - 1)
                if previous == 0x65 || previous == 0x45 || previous == 0x70 || previous == 0x50 {
                    i += 1
                    continue
                }
            }
            break
        }

        return i
    }

    private func skip(from index: Int, to end: Int, allowed: [UInt8], includeNonASCII: Bool = false) -> Int {
        storage.skip(in: index..<end, allowed: allowed, includeNonASCII: includeNonASCII,
                     direction: .forward)?.upperBound ?? index
    }

    // UTF-8バイト列順の二分探索。実際の文字列と完全一致する場合だけtrue。
    private func matches(words: [String], in range: Range<Int>) -> Bool {
        var lo = 0
        var hi = words.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            guard let order = storage.compare(range, with: words[mid]) else { return false }
            if order == 0 { return true }
            if order < 0 {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        return false
    }
}
