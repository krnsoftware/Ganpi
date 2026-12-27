//
//  KSyntaxParserGo.swift
//  Ganpi
//

import Foundation

final class KSyntaxParserGo: KSyntaxParser {

    // MARK: - 行末状態

    private enum KEndState: Equatable {
        case code, blockComment, rawString
    }

    // nil は未確定の行。解析済みの行だけをキャッシュする。
    private var _lineStates: [KEndState?] = []
    private var _knownLineCount: Int? = nil
    private var _dirtyRange: Range<Int>? = nil

    private let _identifierBytes: [UInt8] = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_".utf8)
    private let _binaryDigits: [UInt8] = Array("01_".utf8)
    private let _octalDigits: [UInt8] = Array("01234567_".utf8)
    private let _decimalDigits: [UInt8] = Array("0123456789_".utf8)
    private let _hexDigits: [UInt8] = Array("0123456789abcdefABCDEF_".utf8)

    // Goの着色キーワードは従来通りASCIIに限定する。基底のUTF-8順を維持する。
    private lazy var _keywordTexts: [String] = keywords.filter { $0.allSatisfy { $0 < 0x80 } }
        .map { String(decoding: $0, as: UTF8.self) }

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .go)
    }

    override var lineCommentPrefix: String? { "//" }

    // MARK: - 差分解析

    override func noteEdit(oldRange: Range<Int>, newCount: Int) {
        super.noteEdit(oldRange: oldRange, newCount: newCount)

        let editedLine = storage.lineIndex(at: min(oldRange.lowerBound, storage.count))
        let editedBlock = editedLine / _structureBlockSize
        if editedBlock < _structureBlocks.count {
            _structureBlocks.removeSubrange(editedBlock..<_structureBlocks.count)
        }
        let newLineCount = storage.hardLineCount
        let oldLineCount = _knownLineCount ?? newLineCount
        _knownLineCount = newLineCount
        guard !_lineStates.isEmpty else { return }

        // 置換後の行範囲と行数差分から、置換前の行範囲を求める。
        let start = min(oldRange.lowerBound, storage.count)
        let end = min(start + newCount, storage.count)
        let firstLine = storage.lineIndex(at: start)
        let newLastLine = storage.lineIndex(at: end)
        let delta = newLineCount - oldLineCount
        let oldLastLine = newLastLine - delta

        guard firstLine < _lineStates.count else { return }
        guard oldLastLine >= firstLine, oldLastLine < oldLineCount else {
            _lineStates.removeAll(keepingCapacity: true)
            _dirtyRange = nil
            return
        }

        let previousDirty = _dirtyRange
        let oldEnd = oldLastLine + 1
        let newEnd = newLastLine + 1

        if oldEnd >= _lineStates.count {
            // キャッシュ末尾に及ぶ変更は、必要になった時点で再解析する。
            _lineStates.removeSubrange(firstLine..<_lineStates.count)
            if let dirty = previousDirty, dirty.lowerBound < firstLine {
                _dirtyRange = dirty.lowerBound..<min(dirty.upperBound, firstLine)
            } else {
                _dirtyRange = nil
            }
            return
        }

        // 変更されていない後続行のキャッシュを残し、行番号だけ調整する。
        _lineStates.replaceSubrange(firstLine..<oldEnd,
                                    with: Array<KEndState?>(repeating: nil,
                                                           count: newEnd - firstLine))
        var dirtyStart = firstLine
        var dirtyEnd = newEnd
        if let dirty = previousDirty {
            dirtyStart = min(dirtyStart, dirty.lowerBound)
            let adjustedEnd = dirty.upperBound > oldEnd
                ? dirty.upperBound + delta : dirty.upperBound
            dirtyEnd = max(dirtyEnd, min(adjustedEnd, _lineStates.count))
        }
        _dirtyRange = dirtyStart..<dirtyEnd
    }

    override func ensureUpToDate(for range: Range<Int>) {
        let lineCount = storage.hardLineCount
        // 基底クラスの編集通知は補完にも使われる。行キャッシュは独立して管理する。
        _ = consumeRescanPlan(for: range)

        if let known = _knownLineCount, known != lineCount {
            _lineStates.removeAll(keepingCapacity: true)
            _dirtyRange = nil
        }
        _knownLineCount = lineCount

        let requestedIndex = min(range.isEmpty ? range.lowerBound : range.upperBound - 1,
                                 storage.count)
        let requestedLine = storage.lineIndex(at: requestedIndex)

        if let dirty = _dirtyRange {
            var state: KEndState = dirty.lowerBound == 0
                ? .code : (_lineStates[dirty.lowerBound - 1] ?? .code)
            for line in dirty.lowerBound..<_lineStates.count {
                let oldState = _lineStates[line]
                state = parseLine(lineRange: storage.lineRange(atLineIndex: line),
                                  startState: state, emit: nil)
                _lineStates[line] = state
                // 変更範囲を通過して行末状態が収束したら終了する。
                if line >= dirty.upperBound - 1, oldState == state { break }
            }
            _dirtyRange = nil
        }

        // 未解析の範囲への移動時は必要な行まで解析する。
        if requestedLine >= _lineStates.count {
            var state: KEndState = _lineStates.last.flatMap { $0 } ?? .code
            for line in _lineStates.count...requestedLine {
                state = parseLine(lineRange: storage.lineRange(atLineIndex: line),
                                  startState: state, emit: nil)
                _lineStates.append(state)
            }
        }
    }

    // MARK: - 着色

    override func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] {
        guard !range.isEmpty else { return [] }
        ensureUpToDate(for: range)

        let line = storage.lineIndex(at: range.lowerBound)
        let state: KEndState = line == 0 ? .code : (_lineStates[line - 1] ?? .code)
        var spans: [KAttributedSpan] = []

        // ワードラップした行でも、物理行の先頭から字句解析する。
        _ = parseLine(lineRange: storage.lineRange(atLineIndex: line),
                      startState: state) { tokenRange, role in
            let lower = max(range.lowerBound, tokenRange.lowerBound)
            let upper = min(range.upperBound, tokenRange.upperBound)
            if lower < upper {
                spans.append(self.makeSpan(range: lower..<upper, role: role))
            }
        }
        return spans
    }

    // MARK: - 単語範囲と補完

    // Go の識別子は Unicode の文字・10進数字・アンダースコアからなる。
    private static func isIdentifierCharacter(_ original: Character, atStart: Bool) -> Bool {
        var requiresLetter = atStart
        for scalar in original.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter,
                 .modifierLetter, .otherLetter:
                break
            case .decimalNumber where !requiresLetter:
                break
            default:
                guard scalar.value == 0x5F else { return false }
            }
            requiresLetter = false
        }
        return true
    }

    // 補完用の既存スナップショットはStage 2eで移行する。
    private static func isIdentifierCharacter(_ byte: UInt8, original: Character,
                                              atStart: Bool) -> Bool {
        if byte != 0x61 {
            return atStart ? byte.isIdentStartAZ_ : byte.isIdentPartAZ09_
        }
        return isIdentifierCharacter(original, atStart: atStart)
    }

    override func wordRange(at index: Int) -> Range<Int>? {
        let count = storage.count
        let characters = storage.characterSlice
        let base = characters.startIndex
        guard index >= 0, index <= count else { return nil }

        func isIdentifier(at position: Int, atStart: Bool) -> Bool {
            if let byte = storage.ascii(at: position) {
                return atStart ? byte.isIdentStartAZ_ : byte.isIdentPartAZ09_
            }
            return Self.isIdentifierCharacter(characters[base + position], atStart: atStart)
        }

        func containing(_ position: Int) -> Range<Int>? {
            guard position >= 0, position < count, isIdentifier(at: position, atStart: false) else { return nil }
            var left = position
            var right = position + 1
            while left > 0, isIdentifier(at: left - 1, atStart: false) { left -= 1 }
            guard isIdentifier(at: left, atStart: true) else { return nil }
            while right < count, isIdentifier(at: right, atStart: false) { right += 1 }
            return left..<right
        }

        // 文字位置を優先し、単語の直後（文書末尾を含む）では直前を参照する。
        return containing(index) ?? containing(index - 1)
    }

    override var completionNeedsOriginalCharacters: Bool { true }

    // Swift と同様、補完は当面 ASCII に限定する。
    private static func isASCII(_ characters: ArraySlice<Character>) -> Bool {
        characters.allSatisfy { character in
            character.unicodeScalars.count == 1
                && (character.unicodeScalars.first?.value ?? 128) < 128
        }
    }

    override func completionPrefixBytes(in range: Range<Int>) -> [UInt8]? {
        guard let original = storage[range], Self.isASCII(original) else { return nil }
        return super.completionPrefixBytes(in: range)
    }

    // バックグラウンドで実行されるため storage には触れない。
    // 不変のスナップショットだけから補完候補を作る。
    override func buildCompletionCatalog(bytes: [UInt8],
                                         minWordLength: Int,
                                         maxWordLength: Int,
                                         originalCharacters: ArraySlice<Character>?) -> [[UInt8]] {
        guard let originalCharacters, originalCharacters.count == bytes.count else { return [] }
        let base = originalCharacters.startIndex
        var catalog: Set<[UInt8]> = []
        var i = 0

        func isPart(at position: Int) -> Bool {
            Self.isIdentifierCharacter(bytes[position], original: originalCharacters[base + position],
                                       atStart: false)
        }

        while i < bytes.count {
            let start = i
            let byte = bytes[i]

            // 数値リテラルの16進小数部や指数部を補完語にしない。
            if byte.isAsciiDigit || (byte == FC.period && i + 1 < bytes.count && bytes[i + 1].isAsciiDigit) {
                i = scanNumber(bytes: bytes, from: i, end: bytes.count)
                // 編集途中の不完全な数値についても後続の識別子部分を飛ばす。
                while i < bytes.count, isPart(at: i) { i += 1 }
                continue
            }

            guard isPart(at: i) else {
                i += 1
                continue
            }
            i += 1
            while i < bytes.count, isPart(at: i) { i += 1 }
            let length = i - start
            guard byte.isIdentStartAZ_, length >= minWordLength, length <= maxWordLength,
                  Self.isASCII(originalCharacters[(base + start)..<(base + i)]) else { continue }
            catalog.insert(Array(bytes[start..<i]))
        }

        return catalog.sorted { $0.lexicographicallyPrecedes($1) }
    }

    // MARK: - アウトライン・コンテキスト

    private enum KStructureToken {
        case word, symbol, literal
    }

    private enum KDeclarationPhase {
        case none, typeName, functionStart, receiver, methodName, active
    }

    private struct KContext: Equatable {
        var outer: Range<Int>? = nil
        var inner: Range<Int>? = nil
    }

    private struct KStructureState {
        var lexical: KEndState = .code
        var phase: KDeclarationPhase = .none
        var delimiters: [UInt8] = []
        var typeGroup = false
        var statementStart = true
        var canInsertSemicolon = false
        var receiver: Range<Int>? = nil
        var context = KContext()

        var atBoundary: Bool {
            typeGroup ? delimiters.count == 1 : delimiters.isEmpty
        }
    }

    private struct KContextChange {
        let index: Int
        let context: KContext
    }

    private struct KStructureBlock {
        let initialContext: KContext
        let endState: KStructureState
        let items: [KOutlineItem]
        let changes: [KContextChange]
    }

    // Swift と同様に区画単位で構造を保持する。カーソル移動時に全文を再走査しない。
    private let _structureBlockSize = 128
    private var _structureBlocks: [KStructureBlock] = []

    // ユーザー定義の着色辞書には依存しない。
    private let _reservedWords: Set<String> = [
        "break", "case", "chan", "const", "continue", "default", "defer", "else",
        "fallthrough", "for", "func", "go", "goto", "if", "import", "interface",
        "map", "package", "range", "return", "select", "struct", "switch", "type", "var"
    ]
    private let _semicolonWords: Set<String> = ["break", "continue", "fallthrough", "return"]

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

        // 直前のコンテキスト変更を二分探索する。
        var lo = 0
        var hi = block.changes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if block.changes[mid].index <= index { lo = mid + 1 }
            else { hi = mid }
        }
        let context = lo == 0 ? block.initialContext : block.changes[lo - 1].context
        let outer = context.outer.flatMap { storage[$0].map { String($0) } }
        let inner = context.inner.flatMap { storage[$0].map { String($0) } }
        return (outer, inner.map { (outer == nil ? "" : ".") + $0 + "()" })
    }

    private func ensureStructure(through line: Int) {
        let targetBlock = line / _structureBlockSize
        guard targetBlock >= _structureBlocks.count else { return }
        let lineCount = storage.hardLineCount
        var state = _structureBlocks.last?.endState ?? KStructureState()

        while _structureBlocks.count <= targetBlock {
            let firstLine = _structureBlocks.count * _structureBlockSize
            let lastLine = min(firstLine + _structureBlockSize, lineCount)
            let initialContext = state.context
            var items: [KOutlineItem] = []
            var changes: [KContextChange] = []
            for lineIndex in firstLine..<lastLine {
                scanStructureLine(lineRange: storage.lineRange(atLineIndex: lineIndex),
                                  state: &state, items: &items, changes: &changes)
            }
            _structureBlocks.append(KStructureBlock(initialContext: initialContext, endState: state,
                                                     items: items, changes: changes))
        }
    }

    private func scanStructureLine(lineRange: Range<Int>,
                                   state: inout KStructureState, items: inout [KOutlineItem],
                                   changes: inout [KContextChange]) {
        func show(_ context: KContext, at index: Int) {
            guard state.context != context else { return }
            state.context = context
            if changes.last?.index == index {
                changes[changes.count - 1] = KContextChange(index: index, context: context)
            } else {
                changes.append(KContextChange(index: index, context: context))
            }
        }

        func finishStatement(at index: Int) {
            show(KContext(), at: index)
            state.phase = state.typeGroup ? .typeName : .none
            state.statementStart = !state.typeGroup
            state.receiver = nil
            state.canInsertSemicolon = false
        }

        func declare(_ range: Range<Int>, isType: Bool) {
            // Go のメソッドは型宣言の外側に置かれるため、全項目をソース順に並べる。
            items.append(KOutlineItem(kind: isType ? .class : .method, nameRange: range,
                                      level: 0, isSingleton: false))
            let context = isType ? KContext(outer: range)
                : KContext(outer: state.receiver, inner: range)
            show(context, at: range.lowerBound)
            state.phase = .active
        }

        func consume(_ range: Range<Int>, token: KStructureToken) {
            let symbol: UInt8? = token == .symbol ? storage.ascii(at: range.lowerBound) : nil
            let atBoundary = state.atBoundary
            let inReceiver = state.phase == .receiver && state.delimiters.count == 1
            // 関数本体・型本体の内部では名前の文字列化を省く。
            let word: String? = token == .word && (atBoundary || inReceiver)
                ? storage[range].map { String($0) } : nil
            let isName = word.map { !_reservedWords.contains($0) } ?? false

            if symbol == FC.semicolon, atBoundary {
                finishStatement(at: range.lowerBound)
                return
            }

            // type (...) の閉じ括弧。括弧内の各型を独立した宣言として扱う。
            if state.typeGroup, atBoundary, symbol == FC.rightParen {
                state.delimiters.removeLast()
                state.typeGroup = false
                finishStatement(at: range.lowerBound)
                state.statementStart = false
                state.canInsertSemicolon = true
                return
            }

            if !state.typeGroup, atBoundary, state.statementStart {
                state.statementStart = false
                if word == "type" { state.phase = .typeName }
                else if word == "func" { state.phase = .functionStart }
            } else {
                switch state.phase {
                case .typeName where atBoundary:
                    if !state.typeGroup, symbol == FC.leftParen {
                        state.typeGroup = true
                    } else if isName {
                        declare(range, isType: true)
                    } else {
                        state.phase = .none
                    }
                case .functionStart where atBoundary:
                    if symbol == FC.leftParen {
                        state.phase = .receiver
                        state.receiver = nil
                    } else if isName {
                        declare(range, isType: false)
                    } else {
                        state.phase = .none
                    }
                case .receiver where inReceiver:
                    // (r *T[P,Q]) / (T) の最後の識別子がレシーバ型。
                    // 型引数の中は括弧の深さが違うため拾わない。
                    if isName { state.receiver = range }
                    if symbol == FC.rightParen { state.phase = .methodName }
                case .methodName where atBoundary:
                    if isName { declare(range, isType: false) }
                    else { state.phase = .none; state.receiver = nil }
                default:
                    break
                }
            }

            // シグネチャの匿名 struct/interface、関数リテラル等も通常の括弧として扱う。
            // 宣言の開始をトップレベルと type グループ直下に限定する。
            if let symbol {
                switch symbol {
                case FC.leftParen: state.delimiters.append(FC.rightParen)
                case FC.leftBracket: state.delimiters.append(FC.rightBracket)
                case FC.leftBrace: state.delimiters.append(FC.rightBrace)
                case FC.rightParen, FC.rightBracket, FC.rightBrace:
                    if state.delimiters.last == symbol { state.delimiters.removeLast() }
                default: break
                }
            }

            // Go の改行によるセミコロン挿入を、宣言境界の判定に利用する。
            // 宣言内部（括弧・本体の中）の改行はコンテキストを終了させない。
            if state.atBoundary {
                switch token {
                case .word:
                    state.canInsertSemicolon = isName || (word.map { _semicolonWords.contains($0) } ?? false)
                case .literal:
                    state.canInsertSemicolon = true
                case .symbol:
                    state.canInsertSemicolon = symbol == FC.rightParen || symbol == FC.rightBracket
                        || symbol == FC.rightBrace
                }
            } else {
                state.canInsertSemicolon = false
            }
        }

        // 着色と同じ字句走査を利用して、コメント・文字列の中を構造解析しない。
        let lexical = state.lexical
        let endState = parseLine(lineRange: lineRange, startState: lexical,
                                 structureEmit: consume, emit: nil)
        state.lexical = endState
        if endState != .rawString, state.atBoundary, state.canInsertSemicolon {
            finishStatement(at: lineRange.upperBound)
        }
    }

    // MARK: - 数値リテラル

    // Go の数値リテラルを走査する。編集中の不完全な表記も許容する。
    private func scanNumber(bytes: [UInt8], from start: Int, end: Int) -> Int {
        func isDigit(_ byte: UInt8, radix: Int) -> Bool {
            if byte.isAsciiDigit { return Int(byte - 0x30) < radix }
            return radix == 16 && ((0x41...0x46).contains(byte) || (0x61...0x66).contains(byte))
        }

        func scanDigits(from index: Int, radix: Int) -> Int {
            var j = index
            while j < end, isDigit(bytes[j], radix: radix) || bytes[j] == FC.underscore {
                j += 1
            }
            return j
        }

        return scanNumber(from: start, end: end, asciiAt: { bytes[$0] },
                          scanDigits: { scanDigits(from: $0, radix: $1) })
    }

    private func scanNumber(in range: Range<Int>) -> Int {
        scanNumber(from: range.lowerBound, end: range.upperBound,
                   asciiAt: { storage.ascii(at: $0) },
                   scanDigits: { index, radix in
            let allowed: [UInt8]
            switch radix {
            case 2: allowed = _binaryDigits
            case 8: allowed = _octalDigits
            case 16: allowed = _hexDigits
            default: allowed = _decimalDigits
            }
            return storage.skip(in: index..<range.upperBound, allowed: allowed,
                                includeNonASCII: false, direction: .forward)?.upperBound ?? index
        })
    }

    private func scanNumber(from start: Int, end: Int,
                            asciiAt: (Int) -> UInt8?,
                            scanDigits: (Int, Int) -> Int) -> Int {
        var radix = 10
        var i = start
        if asciiAt(start) == 0x30, start + 1 < end {
            switch asciiAt(start + 1) ?? 0 {
            case 0x62, 0x42: radix = 2  // b/B
            case 0x6F, 0x4F: radix = 8  // o/O
            case 0x78, 0x58: radix = 16 // x/X
            default: break
            }
            if radix != 10 { i += 2 }
        }

        // 旧形式の8進整数も10進数字列として走査する（小数・虚数との区別）。
        i = scanDigits(i, radix)
        if (radix == 10 || radix == 16), i < end, asciiAt(i) == FC.period {
            i = scanDigits(i + 1, radix)
        }

        if i < end {
            let exponent = asciiAt(i)
            let hasExponent = (radix == 10 && (exponent == 0x65 || exponent == 0x45))
                || (radix == 16 && (exponent == 0x70 || exponent == 0x50))
            if hasExponent {
                var j = i + 1
                if j < end, asciiAt(j) == FC.plus || asciiAt(j) == FC.minus { j += 1 }
                let exponentEnd = scanDigits(j, 10)
                if exponentEnd > j { i = exponentEnd }
            }
        }
        // 虚数の接尾辞 i。
        if i < end, asciiAt(i) == 0x69 { i += 1 }
        return i
    }

    private func matchesKeyword(in range: Range<Int>) -> Bool {
        var lo = 0
        var hi = _keywordTexts.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            guard let comparison = storage.compare(range, with: _keywordTexts[mid]) else { return false }
            if comparison == 0 { return true }
            if comparison < 0 { hi = mid }
            else { lo = mid + 1 }
        }
        return false
    }

    // MARK: - 字句解析

    // ブロックコメントと raw string だけが次の物理行に継続する。
    private func parseLine(lineRange: Range<Int>, startState: KEndState,
                           structureEmit: (Range<Int>, KStructureToken) -> Void = { _, _ in },
                           emit: ((Range<Int>, KFunctionalColor) -> Void)?) -> KEndState {
        var state = startState
        var i = lineRange.lowerBound
        let end = lineRange.upperBound

        // Go のブロックコメントは入れ子にならない。
        func scanBlockComment(from index: Int) -> Int {
            if let close = storage.find("*/", in: index..<end, direction: .forward) {
                state = .code
                return close.upperBound
            }
            state = .blockComment
            return end
        }

        // raw string 内ではバックスラッシュに特別な意味はない。
        func scanRawString(from index: Int) -> Int {
            if let close = storage.scan(in: index..<end, targets: [FC.backtick], escape: nil) {
                state = .code
                return close.index + 1
            }
            state = .rawString
            return end
        }

        // 通常の文字列・rune は行末で打ち切り、次行の着色を復旧する。
        func scanQuoted(from index: Int, quote: UInt8) -> Int {
            storage.scan(in: (index + 1)..<end, targets: [quote],
                         escape: FC.backSlash).map { $0.index + 1 } ?? end
        }

        while i < end {
            let start = i
            switch state {
            case .blockComment:
                i = scanBlockComment(from: i)
                emit?(start..<i, .comment)
                continue
            case .rawString:
                i = scanRawString(from: i)
                if state == .code { structureEmit(start..<i, .literal) }
                emit?(start..<i, .string)
                continue
            case .code:
                break
            }

            let byte = storage.ascii(at: i)
            if byte == FC.slash, i + 1 < end {
                if storage.ascii(at: i + 1) == FC.slash {
                    emit?(i..<end, .comment)
                    return .code
                }
                if storage.ascii(at: i + 1) == FC.asterisk {
                    i = scanBlockComment(from: i + 2)
                    emit?(start..<i, .comment)
                    continue
                }
            }

            if byte == FC.backtick {
                i = scanRawString(from: i + 1)
                if state == .code { structureEmit(start..<i, .literal) }
                emit?(start..<i, .string)
                continue
            }

            if let quote = byte, quote == FC.doubleQuote || quote == FC.singleQuote {
                i = scanQuoted(from: i, quote: quote)
                structureEmit(start..<i, .literal)
                emit?(start..<i, .string)
                continue
            }

            if byte?.isAsciiDigit == true || (byte == FC.period && i + 1 < end &&
                                              storage.ascii(at: i + 1)?.isAsciiDigit == true) {
                i = scanNumber(in: i..<end)
                structureEmit(start..<i, .literal)
                emit?(start..<i, .number)
                continue
            }

            // 構造解析用の識別子走査は従来の範囲を維持し、非ASCIIも連続させる。
            // 単語選択・補完では別途、Unicodeの文字種を確認する。
            if byte?.isIdentStartAZ_ == true || byte == nil {
                let wordRange = storage.skip(in: i..<end, allowed: _identifierBytes,
                                             includeNonASCII: true, direction: .forward) ?? (i..<i)
                if !wordRange.isEmpty {
                    structureEmit(wordRange, .word)
                    if emit != nil, matchesKeyword(in: wordRange) {
                        emit?(wordRange, .keyword)
                    }
                    i = wordRange.upperBound
                    continue
                }
            }

            if let byte, byte != FC.space, byte != FC.tab, byte != FC.cr {
                structureEmit(i..<(i + 1), .symbol)
            }
            i += 1
        }
        return state
    }
}
