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
    private static let _includeWords = [Array("include".utf8), Array("include_next".utf8)]

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .c)
    }

    override var lineCommentPrefix: String? { "//" }

    override func noteEdit(oldRange: Range<Int>, newCount: Int) {
        super.noteEdit(oldRange: oldRange, newCount: newCount)

        // 編集行以降の状態のみ破棄し、必要に応じて再解析する。
        let skeleton = storage.skeletonString
        let line = skeleton.lineIndex(at: min(oldRange.lowerBound, skeleton.count))
        if line < _lineStates.count {
            _lineStates.removeSubrange(line..<_lineStates.count)
        }
    }

    override func ensureUpToDate(for range: Range<Int>) {
        let skeleton = storage.skeletonString
        _ = consumeRescanPlan(for: range)

        let index = min(range.isEmpty ? range.lowerBound : range.upperBound - 1,
                        skeleton.count)
        let lastLine = skeleton.lineIndex(at: index)
        guard lastLine >= _lineStates.count else { return }

        var state = _lineStates.last ?? .neutral
        for line in _lineStates.count...lastLine {
            state = parseLine(skeleton.lineRange(at: line), startState: state, emit: nil)
            _lineStates.append(state)
        }
    }

    override func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] {
        guard !range.isEmpty else { return [] }
        ensureUpToDate(for: range)

        let skeleton = storage.skeletonString
        let line = skeleton.lineIndex(at: range.lowerBound)
        let state: KEndState = line == 0 ? .neutral : _lineStates[line - 1]
        var spans: [KAttributedSpan] = []

        // ワードラップした行でも、物理行の先頭から解析する。
        _ = parseLine(skeleton.lineRange(at: line), startState: state) { tokenRange, role in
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
        let skeleton = storage.skeletonString
        let end = lineRange.upperBound
        var i = lineRange.lowerBound
        var state = startState
        var atLineHead = true
        var expectsHeader = false

        // コメントはエスケープなし・入れ子なしで終端を探す。
        func scanBlockComment(from index: Int) -> Int {
            if let close = skeleton.firstIndex(ofSequence: [FC.asterisk, FC.slash],
                                               in: index..<end) {
                state = .neutral
                return close + 2
            }
            state = .blockComment
            return end
        }

        // 通常の文字列と文字定数は物理行末で打ち切る。
        func scanQuoted(at index: Int) -> Int {
            if case .found(let next) = skeleton.skipQuotedInLine(for: skeleton[index],
                                                                in: index..<end) {
                return next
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

            let byte = skeleton[i]
            if byte == FC.space || byte == FC.tab || byte == FC.cr
                || byte == 0x0B || byte == 0x0C {
                i += 1
                continue
            }

            if byte == FC.slash, i + 1 < end {
                if skeleton[i + 1] == FC.slash {
                    emit?(i..<end, .comment)
                    return .neutral
                }
                if skeleton[i + 1] == FC.asterisk {
                    i = scanBlockComment(from: i + 2)
                    emit?(start..<i, .comment)
                    continue
                }
            }

            // 行頭のプリプロセッサ指令。コメントは空白と同様に扱う。
            if atLineHead, byte == FC.numeric {
                let wordStart = skeleton.skipSpaces(from: i + 1, to: end)
                i = wordStart
                while i < end, skeleton[i].isIdentPartAZ09_ { i += 1 }
                let wordRange = wordStart..<i
                expectsHeader = skeleton.matches(words: Self._includeWords, in: wordRange)
                emit?(start..<i, .keyword)
                atLineHead = false
                continue
            }

            atLineHead = false

            // #include <...> は文字列として扱う。
            if expectsHeader, byte == FC.lt {
                i = skeleton.firstIndex(of: FC.gt, in: (i + 1)..<end).map { $0 + 1 } ?? end
                emit?(start..<i, .string)
                expectsHeader = false
                continue
            }
            expectsHeader = false

            if byte == FC.doubleQuote || byte == FC.singleQuote {
                i = scanQuoted(at: i)
                emit?(start..<i, .string)
                continue
            }

            if byte.isAsciiDigit
                || (byte == FC.period && i + 1 < end && skeleton[i + 1].isAsciiDigit) {
                i = scanNumber(from: i, to: end)
                emit?(start..<i, .number)
                continue
            }

            if byte.isIdentStartAZ_ {
                i += 1
                while i < end, skeleton[i].isIdentPartAZ09_ { i += 1 }

                // L"...", u"...", U"...", u8"..." 等の接頭辞も着色する。
                if i < end, (skeleton[i] == FC.doubleQuote || skeleton[i] == FC.singleQuote) {
                    let isLiteralPrefix = (i == start + 1 && (byte == 0x4C || byte == 0x75 || byte == 0x55))
                        || (i == start + 2 && byte == 0x75 && skeleton[start + 1] == 0x38)
                    if isLiteralPrefix {
                        i = scanQuoted(at: i)
                        emit?(start..<i, .string)
                        continue
                    }
                }

                let wordRange = start..<i
                // Skeletonの非ASCII代替文字による予約語への誤一致を避ける。
                if let emit, skeleton.matches(words: keywords, in: wordRange),
                   let original = storage[wordRange],
                   original.allSatisfy({ character in
                       character.unicodeScalars.count == 1
                           && (character.unicodeScalars.first?.value ?? 128) < 128
                   }) {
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
        let skeleton = storage.skeletonString
        var i = start + 1

        while i < end {
            let byte = skeleton[i]
            if byte.isIdentPartAZ09_ || byte == FC.period {
                // 非ASCIIの代替値 'a' を数値の一部として取り込まない。
                if byte == 0x61, storage[i] != "a" { break }
                i += 1
                continue
            }
            // C23の桁区切り。
            if byte == FC.singleQuote, i + 1 < end, skeleton[i + 1].isIdentPartAZ09_ {
                i += 1
                continue
            }
            if byte == FC.plus || byte == FC.minus {
                let previous = skeleton[i - 1]
                if previous == 0x65 || previous == 0x45 || previous == 0x70 || previous == 0x50 {
                    i += 1
                    continue
                }
            }
            break
        }

        return i
    }
}
