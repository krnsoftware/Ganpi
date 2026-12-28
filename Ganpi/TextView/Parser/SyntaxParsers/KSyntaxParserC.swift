//
//  KSyntaxParserC.swift
//  Ganpi
//

import Foundation

// Cの字句着色・関数のアウトライン生成。
final class KSyntaxParserC: KSyntaxParser {

    private enum KLexicalState: Equatable {
        case neutral
        case blockComment(asterisk: Bool)
        case lineComment
        case quoted(quote: UInt8, escaped: Bool)
        case header
    }

    // 論理行内での現在位置。コメントは空白と同様に扱う。
    private enum KLinePosition: Equatable {
        case head, code, directiveName, directiveHeader, directiveBody
    }

    private struct KEndState {
        var lexical: KLexicalState = .neutral
        var position: KLinePosition = .head
    }

    // 先頭から解析済みの物理行の行末状態を保持する。
    private var _lineStates: [KEndState] = []
    private static let _includeWords = ["include", "include_next"]
    private static let _identifierBytes = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_".utf8)
    private static let _numberBytes = _identifierBytes + [FC.period]
    private static let _whitespaceBytes = [FC.space, FC.tab, FC.cr, 0x0B, 0x0C]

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
        let block = line / _structureBlockSize
        if block < _structureBlocks.count {
            _structureBlocks.removeSubrange(block..<_structureBlocks.count)
        }
    }

    override func ensureUpToDate(for range: Range<Int>) {
        _ = consumeRescanPlan(for: range)

        let index = min(range.isEmpty ? range.lowerBound : range.upperBound - 1,
                        storage.count)
        let lastLine = storage.lineIndex(at: index)
        guard lastLine >= _lineStates.count else { return }

        var state = _lineStates.last ?? KEndState()
        for line in _lineStates.count...lastLine {
            state = parseLine(storage.lineRange(atLineIndex: line), startState: state, emit: nil)
            _lineStates.append(state)
        }
    }

    override func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] {
        guard !range.isEmpty else { return [] }
        ensureUpToDate(for: range)

        let line = storage.lineIndex(at: range.lowerBound)
        let state = line == 0 ? KEndState() : _lineStates[line - 1]
        var spans: [KAttributedSpan] = []

        // ワードラップした行でも、物理行の先頭から解析する。
        _ = parseLine(storage.lineRange(atLineIndex: line), startState: state, emit: { tokenRange, role in
            let lower = max(range.lowerBound, tokenRange.lowerBound)
            let upper = min(range.upperBound, tokenRange.upperBound)
            if lower < upper {
                spans.append(self.makeSpan(range: lower..<upper, role: role))
            }
        })

        return spans
    }

    // MARK: - アウトライン・コンテキスト

    private enum KStructureToken: Equatable {
        case word, symbol, literal
    }

    private struct KStructureState {
        var lexical = KEndState()
        var braceDepth = 0
        var parenDepth = 0
        var bracketDepth = 0
        var inInitializer = false
        var lastWord: Range<Int>?
        var candidate: Range<Int>?
        var annotationPending = false
        var context: Range<Int>?

        var atTopLevel: Bool {
            braceDepth == 0 && parenDepth == 0 && bracketDepth == 0
        }

        mutating func resetDeclaration() {
            inInitializer = false
            lastWord = nil
            candidate = nil
            annotationPending = false
        }
    }

    private struct KContextChange {
        let index: Int
        let name: Range<Int>?
    }

    private struct KStructureBlock {
        let initialContext: Range<Int>?
        let endState: KStructureState
        let items: [KOutlineItem]
        let changes: [KContextChange]
    }

    private let _structureBlockSize = 128
    private var _structureBlocks: [KStructureBlock] = []

    // 着色用のユーザー定義キーワードには依存しない。
    private static let _reservedNames: Set<String> = [
        "_Alignas", "_Alignof", "_Atomic", "_BitInt", "_Bool", "_Complex",
        "_Decimal32", "_Decimal64", "_Decimal128", "_Generic", "_Imaginary",
        "_Noreturn", "_Static_assert", "_Thread_local",
        "alignas", "alignof", "auto", "bool", "break", "case", "char", "const",
        "constexpr", "continue", "default", "do", "double", "else", "enum",
        "extern", "false", "float", "for", "goto", "if", "inline", "int",
        "long", "nullptr", "register", "restrict", "return", "short", "signed",
        "sizeof", "static", "static_assert", "struct", "switch", "thread_local",
        "true", "typedef", "typeof", "typeof_unqual", "union", "unsigned",
        "void", "volatile", "while", "__typeof", "__typeof__", "__alignof", "__alignof__"
    ]
    private static let _annotationNames: Set<String> = [
        "__attribute__", "__attribute", "__declspec", "asm", "__asm", "__asm__"
    ]

    override func outline(in range: Range<Int>?) -> [KOutlineItem] {
        guard storage.count > 0 else { return [] }
        if let range, range.isEmpty { return [] }
        ensureStructure(through: storage.hardLineCount - 1)
        return _structureBlocks.flatMap { block in
            guard let range else { return block.items }
            return block.items.filter { $0.nameRange.overlaps(range) }
        }
    }

    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        guard index >= 0, index <= storage.count, storage.count > 0 else { return (nil, nil) }
        let line = storage.lineIndex(at: index)
        ensureStructure(through: line)
        let block = _structureBlocks[line / _structureBlockSize]

        // 現在位置以前に発生した最後のコンテキスト変更を二分探索する。
        var lo = 0
        var hi = block.changes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if block.changes[mid].index <= index { lo = mid + 1 }
            else { hi = mid }
        }
        let nameRange = lo == 0 ? block.initialContext : block.changes[lo - 1].name
        let name = nameRange.flatMap { storage.stringIfValid(in: $0) }
        return (nil, name.map { $0 + "()" })
    }

    private func ensureStructure(through line: Int) {
        let target = line / _structureBlockSize
        guard target >= _structureBlocks.count else { return }
        let lineCount = storage.hardLineCount
        var state = _structureBlocks.last?.endState ?? KStructureState()

        while _structureBlocks.count <= target {
            let firstLine = _structureBlocks.count * _structureBlockSize
            let lastLine = min(firstLine + _structureBlockSize, lineCount)
            let initialContext = state.context
            var items: [KOutlineItem] = []
            var changes: [KContextChange] = []
            for lineIndex in firstLine..<lastLine {
                scanStructureLine(storage.lineRange(atLineIndex: lineIndex), state: &state,
                                  items: &items, changes: &changes)
            }
            _structureBlocks.append(KStructureBlock(initialContext: initialContext, endState: state,
                                                    items: items, changes: changes))
        }
    }

    private func scanStructureLine(_ lineRange: Range<Int>, state: inout KStructureState,
                                   items: inout [KOutlineItem], changes: inout [KContextChange]) {
        func show(_ name: Range<Int>?, at index: Int) {
            guard state.context != name else { return }
            state.context = name
            changes.append(KContextChange(index: index, name: name))
        }

        func consume(_ range: Range<Int>, _ token: KStructureToken) {
            let symbol = token == .symbol ? storage.ascii(at: range.lowerBound) : nil

            // 関数本体・構造体・初期化子の内部では中括弧だけを追跡する。
            if state.braceDepth > 0 {
                if symbol == FC.leftBrace { state.braceDepth += 1 }
                if symbol == FC.rightBrace {
                    state.braceDepth -= 1
                    if state.braceDepth == 0, state.context != nil {
                        show(nil, at: range.upperBound)
                        state.resetDeclaration()
                    }
                }
                return
            }

            if symbol == FC.leftBrace {
                if state.atTopLevel {
                    // 引数括弧の閉じた候補があり、初期化式でなければ関数定義。
                    if !state.inInitializer, let name = state.candidate {
                        items.append(KOutlineItem(kind: .method, nameRange: name, level: 0, isSingleton: false))
                        show(name, at: range.lowerBound)
                    }
                    state.lastWord = nil
                    state.candidate = nil
                    state.annotationPending = false
                }
                state.braceDepth = 1
                return
            }

            if symbol == FC.leftParen {
                if state.atTopLevel {
                    if !state.inInitializer, !state.annotationPending {
                        state.candidate = state.lastWord
                    }
                    state.lastWord = nil
                    state.annotationPending = false
                }
                state.parenDepth += 1
                return
            }

            if symbol == FC.rightParen, state.parenDepth > 0 {
                state.parenDepth -= 1
                return
            }

            // C23の属性指定および配列の括弧。後続する属性は候補を消さない。
            if symbol == FC.leftBracket {
                if state.atTopLevel { state.lastWord = nil }
                state.bracketDepth += 1
                return
            }

            if symbol == FC.rightBracket, state.bracketDepth > 0 {
                state.bracketDepth -= 1
                return
            }

            guard state.atTopLevel else { return }

            if symbol == FC.semicolon || symbol == FC.rightBrace {
                state.resetDeclaration()
                return
            }
            if symbol == FC.equals || symbol == FC.comma {
                state.inInitializer = true
            }
            if state.inInitializer {
                state.lastWord = nil
                state.candidate = nil
                state.annotationPending = false
                return
            }

            if token == .word, let name = storage.stringIfValid(in: range) {
                if Self._annotationNames.contains(name) {
                    // GCC/Clang等の属性・asm指定の括弧は関数の引数とみなさない。
                    state.lastWord = nil
                    state.annotationPending = true
                } else {
                    state.candidate = nil
                    state.lastWord = Self._reservedNames.contains(name) ? nil : range
                    state.annotationPending = false
                }
            } else {
                state.lastWord = nil
                state.candidate = nil
                state.annotationPending = false
            }
        }

        // 着色と同じ字句走査を用いる。コメント・指令の内部は構造解析しない。
        let lexical = state.lexical
        let endState = parseLine(lineRange, startState: lexical, structureEmit: consume, emit: nil)
        state.lexical = endState
    }

    // MARK: - 字句走査

    private func parseLine(_ lineRange: Range<Int>, startState: KEndState,
                           structureEmit: (Range<Int>, KStructureToken) -> Void = { _, _ in },
                           emit: ((Range<Int>, KFunctionalColor) -> Void)?) -> KEndState {
        let physicalEnd = lineRange.upperBound
        // Cでは物理行末のバックスラッシュとLFが取り除かれる。
        let spliced = !lineRange.isEmpty && physicalEnd < storage.count
            && storage.ascii(at: physicalEnd) == FC.lf
            && storage.ascii(at: physicalEnd - 1) == FC.backSlash
        let end = spliced ? physicalEnd - 1 : physicalEnd
        var i = lineRange.lowerBound
        var state = startState

        func structure(_ range: Range<Int>, _ token: KStructureToken) {
            if state.position == .code { structureEmit(range, token) }
        }

        func finishLine() -> KEndState {
            // ブロックコメント中の改行も論理行を区切らない。
            if spliced { return state }
            if case .blockComment = state.lexical { return state }
            return KEndState()
        }

        // コメントはエスケープなし・入れ子なしで終端を探す。
        func scanBlockComment(from index: Int, asterisk: Bool = false) -> Int {
            // 行継続によって */ の2文字が別の物理行になる場合。
            if asterisk, index < end, storage.ascii(at: index) == FC.slash {
                state.lexical = .neutral
                return index + 1
            }
            if let close = storage.find("*/", in: index..<end, direction: .forward) {
                state.lexical = .neutral
                return close.upperBound
            }
            let pending = spliced && (index < end
                ? storage.ascii(at: end - 1) == FC.asterisk : asterisk)
            state.lexical = .blockComment(asterisk: pending)
            return physicalEnd
        }

        // 継続された引用符では、前の論理文字によるエスケープも引き継ぐ。
        func scanQuoted(from index: Int, quote: UInt8, escaped: Bool = false) -> Int {
            let scanStart = escaped && index < end ? index + 1 : index
            if let result = storage.scan(in: scanStart..<end, targets: [quote], escape: FC.backSlash) {
                state.lexical = .neutral
                return result.index + 1
            }

            if spliced {
                let trailing = storage.skip(in: scanStart..<end, allowed: [FC.backSlash],
                                            includeNonASCII: false, direction: .backward)?.count ?? 0
                let pending = (escaped && index == end) || trailing % 2 != 0
                state.lexical = .quoted(quote: quote, escaped: pending)
            } else {
                state.lexical = .neutral
            }
            return physicalEnd
        }

        func scanHeader(from index: Int) -> Int {
            if let result = storage.scan(in: index..<end, targets: [FC.gt], escape: nil) {
                state.lexical = .neutral
                return result.index + 1
            }
            state.lexical = spliced ? .header : .neutral
            return physicalEnd
        }

        func directivePosition(for range: Range<Int>) -> KLinePosition {
            matches(words: Self._includeWords, in: range) ? .directiveHeader : .directiveBody
        }

        // 継続中のトークンは、物理行の最初から走査する。
        // 継続記号だけの行もそのトークンの一部として着色する。
        switch state.lexical {
        case .neutral:
            break
        case .blockComment(let asterisk):
            i = scanBlockComment(from: i, asterisk: asterisk)
            emit?(lineRange.lowerBound..<i, .comment)
        case .lineComment:
            emit?(lineRange, .comment)
            return finishLine()
        case .quoted(let quote, let escaped):
            i = scanQuoted(from: i, quote: quote, escaped: escaped)
            emit?(lineRange.lowerBound..<i, .string)
        case .header:
            i = scanHeader(from: i)
            emit?(lineRange.lowerBound..<i, .string)
        }

        while i < end {
            let start = i

            let byte = storage.ascii(at: i)
            if let byte, Self._whitespaceBytes.contains(byte) {
                i = max(i + 1, skip(from: i, to: end, allowed: Self._whitespaceBytes))
                continue
            }

            if byte == FC.slash, i + 1 < end {
                let next = storage.ascii(at: i + 1)
                if next == FC.slash {
                    state.lexical = .lineComment
                    emit?(i..<physicalEnd, .comment)
                    return finishLine()
                }
                if next == FC.asterisk {
                    i = scanBlockComment(from: i + 2)
                    emit?(start..<i, .comment)
                    continue
                }
            }

            // 論理行頭のプリプロセッサ指令。
            if state.position == .head, byte == FC.numeric {
                let wordStart = skip(from: i + 1, to: end, allowed: Self._whitespaceBytes)
                i = skip(from: wordStart, to: end, allowed: Self._identifierBytes, includeNonASCII: true)
                state.position = wordStart == i ? .directiveName : directivePosition(for: wordStart..<i)
                emit?(start..<i, .keyword)
                continue
            }

            // # と指令名の間にコメントや行継続がある場合。
            if state.position == .directiveName {
                i = skip(from: i, to: end, allowed: Self._identifierBytes, includeNonASCII: true)
                if start < i {
                    state.position = directivePosition(for: start..<i)
                    emit?(start..<i, .keyword)
                    continue
                }
                state.position = .directiveBody
            }

            // #include <...> は文字列として扱う。
            if state.position == .directiveHeader {
                state.position = .directiveBody
                if byte == FC.lt {
                    i = scanHeader(from: i + 1)
                    emit?(start..<i, .string)
                    continue
                }
            }

            if state.position == .head { state.position = .code }

            if let byte, byte == FC.doubleQuote || byte == FC.singleQuote {
                i = scanQuoted(from: i + 1, quote: byte)
                emit?(start..<i, .string)
                structure(start..<i, .literal)
                continue
            }

            if byte?.isAsciiDigit == true
                || (byte == FC.period && i + 1 < end && storage.ascii(at: i + 1)?.isAsciiDigit == true) {
                i = scanNumber(from: i, to: end)
                emit?(start..<i, .number)
                structure(start..<i, .literal)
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
                        i = scanQuoted(from: i + 1, quote: quote)
                        emit?(start..<i, .string)
                        structure(start..<i, .literal)
                        continue
                    }
                }

                let wordRange = start..<i
                if let emit, matches(words: _keywordStrings, in: wordRange) {
                    emit(wordRange, .keyword)
                }
                structure(wordRange, .word)
                continue
            }

            i += 1
            structure(start..<i, .symbol)
        }

        return finishLine()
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
