//
//  KSyntaxParserSwift.swift
//  Ganpi
//

import AppKit

final class KSyntaxParserSwift: KSyntaxParser {

    // MARK: - 行末状態

    private enum KFrame: Equatable {
        case blockComment(depth: Int)
        case string(hashCount: Int, multiline: Bool)
        case interpolation(parenDepth: Int)
        case multilineRegex(hashCount: Int)
    }

    private typealias KEndState = [KFrame]

    // nil は未確定の行。キャッシュは解析済みの連続した範囲だけ保持する。
    private var _lineStates: [KEndState?] = []
    private var _knownLineCount: Int? = nil
    private var _dirtyRange: Range<Int>? = nil

    private let _expressionPrefixWords: [[UInt8]] = [
        "return", "throw", "yield", "case", "in", "try", "await"
    ].map { Array($0.utf8) }

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .swift)
    }

    override var lineCommentPrefix: String? { "//" }

    // MARK: - 差分解析

    override func noteEdit(oldRange: Range<Int>, newCount: Int) {
        super.noteEdit(oldRange: oldRange, newCount: newCount)

        let skeleton = storage.skeletonString
        let newLineCount = skeletonLineCount()
        let oldLineCount = _knownLineCount ?? newLineCount
        _knownLineCount = newLineCount

        guard !_lineStates.isEmpty else { return }

        // 置換後の行範囲と行数差分から、置換前の行範囲を求める。
        let start = min(oldRange.lowerBound, skeleton.count)
        let end = min(start + newCount, skeleton.count)
        let firstLine = skeleton.lineIndex(at: start)
        let newLastLine = skeleton.lineIndex(at: end)
        let delta = newLineCount - oldLineCount
        let oldLastLine = newLastLine - delta

        // 未解析の範囲だけに及ぶ変更なら、キャッシュはそのままでよい。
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
            // キャッシュ末尾に及ぶ変更。必要になった時点で再解析する。
            _lineStates.removeSubrange(firstLine..<_lineStates.count)
            if let dirty = previousDirty, dirty.lowerBound < firstLine {
                _dirtyRange = dirty.lowerBound..<min(dirty.upperBound, firstLine)
            } else {
                _dirtyRange = nil
            }
            return
        }

        // 変更されていない後続行のキャッシュを残し、行番号だけを調整する。
        _lineStates.replaceSubrange(firstLine..<oldEnd,
                                    with: Array<KEndState?>(repeating: nil,
                                                           count: newEnd - firstLine))

        var dirtyStart = firstLine
        var dirtyEnd = newEnd
        if let dirty = previousDirty {
            dirtyStart = min(dirtyStart, dirty.lowerBound)
            // 前回の未処理範囲が置換箇所より後ろなら、行番号を移動する。
            let adjustedEnd = dirty.upperBound > oldEnd
                ? dirty.upperBound + delta : dirty.upperBound
            dirtyEnd = max(dirtyEnd, min(adjustedEnd, _lineStates.count))
        }
        _dirtyRange = dirtyStart..<dirtyEnd
    }

    override func ensureUpToDate(for range: Range<Int>) {
        let skeleton = storage.skeletonString
        let lineCount = skeletonLineCount()
        // 基底クラスの編集通知は補完にも使われる。Swift の行キャッシュは独立して管理する。
        _ = consumeRescanPlan(for: range)

        if let known = _knownLineCount, known != lineCount {
            _lineStates.removeAll(keepingCapacity: true)
            _dirtyRange = nil
        }
        _knownLineCount = lineCount

        let requestedIndex = min(range.isEmpty ? range.lowerBound : range.upperBound - 1,
                                 skeleton.count)
        let requestedLine = skeleton.lineIndex(at: requestedIndex)
        let bytes = skeleton.bytes

        if let dirty = _dirtyRange {
            var state: KEndState = dirty.lowerBound == 0
                ? [] : (_lineStates[dirty.lowerBound - 1] ?? [])

            for line in dirty.lowerBound..<_lineStates.count {
                let oldState = _lineStates[line]
                state = parseLine(bytes: bytes,
                                  lineRange: skeleton.lineRange(at: line),
                                  startState: state,
                                  isFirstLine: line == 0,
                                  emit: nil)
                _lineStates[line] = state

                // 変更範囲を通過し、行末状態が収束したら終了する。
                if line >= dirty.upperBound - 1, oldState == state { break }
            }
            _dirtyRange = nil
        }

        // 初回や未解析の範囲への移動時は、必要な行まで解析する。
        if requestedLine >= _lineStates.count {
            var state: KEndState = _lineStates.last.flatMap { $0 } ?? []
            for line in _lineStates.count...requestedLine {
                state = parseLine(bytes: bytes,
                                  lineRange: skeleton.lineRange(at: line),
                                  startState: state,
                                  isFirstLine: line == 0,
                                  emit: nil)
                _lineStates.append(state)
            }
        }
    }

    // MARK: - 着色

    override func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] {
        guard !range.isEmpty else { return [] }
        ensureUpToDate(for: range)

        let skeleton = storage.skeletonString
        let line = skeleton.lineIndex(at: range.lowerBound)
        let lineRange = skeleton.lineRange(at: line)
        let state: KEndState = line == 0 ? [] : (_lineStates[line - 1] ?? [])
        var spans: [KAttributedSpan] = []

        _ = parseLine(bytes: skeleton.bytes,
                      lineRange: lineRange,
                      startState: state,
                      isFirstLine: line == 0) { tokenRange, role in
            let lower = max(range.lowerBound, tokenRange.lowerBound)
            let upper = min(range.upperBound, tokenRange.upperBound)
            if lower < upper {
                spans.append(self.makeSpan(range: lower..<upper, role: role))
            }
        }
        return spans
    }

    // MARK: - 単語範囲と補完

    // 単語範囲は skeleton の位置に合わせる。バッククォートは範囲に含めない。
    private static func isWordPrefix(_ byte: UInt8) -> Bool {
        byte == FC.at || byte == FC.numeric || byte == FC.dollar
    }

    private static func isWordStart(_ byte: UInt8, prefix: UInt8?) -> Bool {
        prefix == FC.dollar ? byte.isIdentPartAZ09_ : byte.isIdentStartAZ_
    }

    override func wordRange(at index: Int) -> Range<Int>? {
        let bytes = storage.skeletonString.bytes
        guard index >= 0, index <= bytes.count, !bytes.isEmpty else { return nil }

        func containing(_ position: Int) -> Range<Int>? {
            guard position >= 0, position < bytes.count else { return nil }
            var left = position
            var right = position

            if Self.isWordPrefix(bytes[position]) {
                // 接頭辞の位置でも、直後に識別子があれば同じ範囲を返す。
                right += 1
            } else if bytes[position].isIdentPartAZ09_ {
                while left > 0, bytes[left - 1].isIdentPartAZ09_ { left -= 1 }
                if left > 0, Self.isWordPrefix(bytes[left - 1]) { left -= 1 }
                right += 1
            } else {
                return nil
            }

            let prefix = Self.isWordPrefix(bytes[left]) ? bytes[left] : nil
            let coreStart = prefix == nil ? left : left + 1
            guard coreStart < bytes.count,
                  Self.isWordStart(bytes[coreStart], prefix: prefix) else { return nil }
            right = max(right, coreStart + 1)
            while right < bytes.count, bytes[right].isIdentPartAZ09_ { right += 1 }
            return left..<right
        }

        // 文字位置を優先し、単語の直後（文書末尾を含む）では直前を参照する。
        return containing(index) ?? containing(index - 1)
    }

    override var completionNeedsOriginalCharacters: Bool { true }

    // 非ASCII文字を a に置換した skeleton から補完語を作らない。
    // Unicode 識別子の選択範囲は近似的に扱うが、補完は当面 ASCII に限定する。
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

    // バックグラウンドで実行される。storage には触れず、不変のスナップショットだけを参照する。
    override func buildCompletionCatalog(bytes: [UInt8],
                                         minWordLength: Int,
                                         maxWordLength: Int,
                                         originalCharacters: ArraySlice<Character>?) -> [[UInt8]] {
        guard let originalCharacters, originalCharacters.count == bytes.count else { return [] }
        let base = originalCharacters.startIndex
        var catalog: Set<[UInt8]> = []
        var i = 0

        while i < bytes.count {
            let start = i
            let byte = bytes[i]
            let prefix = Self.isWordPrefix(byte) ? byte : nil
            let coreStart = prefix == nil ? i : i + 1

            // 数値から始まる英数字列もまとめて飛ばす（16進数などを単語にしない）。
            guard coreStart < bytes.count, bytes[coreStart].isIdentPartAZ09_ else {
                i += 1
                continue
            }
            i = coreStart + 1
            while i < bytes.count, bytes[i].isIdentPartAZ09_ { i += 1 }

            let length = i - start
            guard Self.isWordStart(bytes[coreStart], prefix: prefix),
                  length >= minWordLength, length <= maxWordLength,
                  Self.isASCII(originalCharacters[(base + start)..<(base + i)]) else { continue }
            catalog.insert(Array(bytes[start..<i]))
        }

        return catalog.sorted { $0.lexicographicallyPrecedes($1) }
    }

    // MARK: - 数値リテラル

    // 符号は演算子として扱う。小数点・指数部は成立する場合だけ取り込む。
    private func scanNumber(bytes: [UInt8], from start: Int, end: Int) -> Int {
        @inline(__always)
        func isDigit(_ byte: UInt8, radix: Int) -> Bool {
            if byte >= 0x30, byte <= 0x39 { return Int(byte - 0x30) < radix }
            if radix == 16 {
                return (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
            }
            return false
        }

        func scanDigits(from index: Int, radix: Int) -> Int {
            guard index < end, isDigit(bytes[index], radix: radix) else { return index }
            var j = index + 1
            while j < end, isDigit(bytes[j], radix: radix) || bytes[j] == FC.underscore {
                j += 1
            }
            return j
        }

        func scanExponent(at index: Int, lower: UInt8, upper: UInt8) -> Int? {
            guard index < end, bytes[index] == lower || bytes[index] == upper else { return nil }
            var j = index + 1
            if j < end, bytes[j] == FC.plus || bytes[j] == FC.minus { j += 1 }
            let digitEnd = scanDigits(from: j, radix: 10)
            return digitEnd > j ? digitEnd : nil
        }

        // 2/8/16進数。未入力の数字を待つ編集中の接頭辞も着色する。
        if bytes[start] == 0x30, start + 1 < end {
            let radix: Int
            switch bytes[start + 1] {
            case 0x62: radix = 2  // b
            case 0x6F: radix = 8  // o
            case 0x78: radix = 16 // x
            default: radix = 10
            }
            if radix != 10 {
                let digitStart = start + 2
                let integerEnd = scanDigits(from: digitStart, radix: radix)
                guard radix == 16, integerEnd > digitStart else { return integerEnd }

                // 16進小数は p/P の指数部が必要。メンバーアクセスのドットと区別する。
                var fractionEnd = integerEnd
                if integerEnd + 1 < end, bytes[integerEnd] == FC.period {
                    let scanned = scanDigits(from: integerEnd + 1, radix: 16)
                    if scanned > integerEnd + 1 { fractionEnd = scanned }
                }
                if let exponentEnd = scanExponent(at: fractionEnd, lower: 0x70, upper: 0x50) {
                    return exponentEnd
                }
                return integerEnd
            }
        }

        var i = scanDigits(from: start, radix: 10)
        // タプルの .0.1 のような連続メンバー参照を浮動小数点数としない。
        let followsDot = start > 0 && bytes[start - 1] == FC.period
            && (start < 2 || bytes[start - 2] != FC.period)
        if !followsDot, i + 1 < end, bytes[i] == FC.period {
            let fractionEnd = scanDigits(from: i + 1, radix: 10)
            if fractionEnd > i + 1 { i = fractionEnd }
        }
        if !followsDot, let exponentEnd = scanExponent(at: i, lower: 0x65, upper: 0x45) {
            i = exponentEnd
        }
        return i
    }

    // MARK: - 正規表現リテラル

    @inline(__always)
    private func isHorizontalSpace(_ byte: UInt8) -> Bool {
        byte == FC.space || byte == FC.tab
    }

    // 通常の /.../ は式の開始位置だけで試す。
    // 正規表現の文法そのものは検証せず、除算との識別に必要な条件に絞る。
    private func scanBareRegex(bytes: [UInt8], from start: Int, end: Int) -> Int? {
        guard start + 1 < end, !isHorizontalSpace(bytes[start + 1]),
              bytes[start + 1] != FC.slash, bytes[start + 1] != FC.asterisk else { return nil }

        var i = start + 1
        var classDepth = 0
        var parenDepth = 0
        var trailingUnescapedSpace = false
        while i < end {
            let byte = bytes[i]
            if byte == FC.backSlash {
                guard i + 1 < end else { return nil }
                i += 2
                trailingUnescapedSpace = false
                continue
            }
            // Swift では文字クラスの中でも通常形式の / はエスケープが必要。
            if byte == FC.slash {
                guard classDepth == 0, parenDepth == 0,
                      !trailingUnescapedSpace else { return nil }
                // 閉じ / に識別子が直結する場合は独自演算子の可能性を優先する。
                if i + 1 < end, bytes[i + 1].isIdentPartAZ09_ { return nil }
                return i + 1
            }
            if byte == FC.leftBracket {
                classDepth += 1
            } else if byte == FC.rightBracket, classDepth > 0 {
                classDepth -= 1
            } else if classDepth == 0 {
                if byte == FC.leftParen { parenDepth += 1 }
                if byte == FC.rightParen {
                    guard parenDepth > 0 else { return nil }
                    parenDepth -= 1
                }
            }
            trailingUnescapedSpace = isHorizontalSpace(byte)
            i += 1
        }
        return nil
    }

    // 拡張デリミタ形式では # の個数まで一致する /# が終端。
    // 文字クラス内でもデリミタの規則は変わらない。\ は通常の正規表現エスケープ。
    private func scanExtendedRegex(bytes: [UInt8], from start: Int,
                                   end: Int, hashCount: Int) -> Int? {
        var i = start
        while i < end {
            if bytes[i] == FC.backSlash {
                i = min(end, i + 2)
                continue
            }
            if bytes[i] == FC.slash, hashCount <= end - i - 1 {
                var j = i + 1
                while j < i + 1 + hashCount, bytes[j] == FC.numeric { j += 1 }
                if j == i + 1 + hashCount { return j }
            }
            i += 1
        }
        return nil
    }

    // MARK: - 字句解析

    // 状態更新と着色で同じ解析処理を使用する。
    // 現段階では補間式も文字列色とする（A案）。
    private func parseLine(bytes: [UInt8],
                           lineRange: Range<Int>,
                           startState: KEndState,
                           isFirstLine: Bool,
                           emit: ((Range<Int>, KFunctionalColor) -> Void)?) -> KEndState {
        let end = lineRange.upperBound
        var i = lineRange.lowerBound
        var state = startState
        // 物理行の先頭では式の開始を許す。直前のトークンで保守的に更新する。
        var expectsExpression = true
        var stringDepth = state.reduce(into: 0) { count, frame in
            if case .string = frame { count += 1 }
        }

        // 連続した同色の範囲をまとめ、長い文字列でも span を細分化しない。
        var pending: (range: Range<Int>, role: KFunctionalColor)? = nil
        func flush() {
            if let p = pending { emit?(p.range, p.role) }
            pending = nil
        }
        func paint(_ range: Range<Int>, role: KFunctionalColor? = nil) {
            guard emit != nil, !range.isEmpty else { return }
            // B案ではここで補間式内部の通常色を抑制しないように変更する。
            guard let effectiveRole = stringDepth > 0 ? .string : role else {
                flush()
                return
            }
            if let p = pending, p.role == effectiveRole, p.range.upperBound == range.lowerBound {
                pending = (p.range.lowerBound..<range.upperBound, effectiveRole)
            } else {
                flush()
                pending = (range, effectiveRole)
            }
        }
        defer { flush() }

        @inline(__always)
        func has(_ byte: UInt8, at index: Int) -> Bool {
            index < end && bytes[index] == byte
        }

        func matchingHashes(at index: Int, count: Int) -> Bool {
            guard count <= end - index else { return false }
            var j = index
            while j < index + count {
                if bytes[j] != FC.numeric { return false }
                j += 1
            }
            return true
        }

        func quoteCount(at index: Int) -> Int {
            guard has(FC.doubleQuote, at: index) else { return 0 }
            return has(FC.doubleQuote, at: index + 1) && has(FC.doubleQuote, at: index + 2) ? 3 : 1
        }

        while i < end {
            let start = i
            let b = bytes[i]

            switch state.last {
            case .blockComment(let initialDepth):
                var depth = initialDepth
                while i < end {
                    if has(FC.slash, at: i), has(FC.asterisk, at: i + 1) {
                        depth += 1
                        i += 2
                    } else if has(FC.asterisk, at: i), has(FC.slash, at: i + 1) {
                        depth -= 1
                        i += 2
                        if depth == 0 { break }
                    } else {
                        i += 1
                    }
                }
                paint(start..<i, role: .comment)
                if depth == 0 { state.removeLast() }
                else { state[state.count - 1] = .blockComment(depth: depth) }

            case .string(let hashCount, let multiline):
                let delimiterLength = multiline ? 3 : 1
                var emitted = false
                while i < end {
                    // エスケープと補間は、開きデリミタと同じ数の # を要求する。
                    if bytes[i] == FC.backSlash, matchingHashes(at: i + 1, count: hashCount) {
                        let escaped = i + 1 + hashCount
                        if has(FC.leftParen, at: escaped) {
                            i = escaped + 1
                            paint(start..<i, role: .string)
                            emitted = true
                            state.append(.interpolation(parenDepth: 1))
                            expectsExpression = true
                            break
                        }
                        // エスケープされた1文字を飛ばす。行末を越えない。
                        i = min(end, escaped + 1)
                        continue
                    }

                    // 複数行文字列では単独・2連続の引用符は終端ではない。
                    if bytes[i] == FC.doubleQuote,
                       (!multiline || quoteCount(at: i) == 3),
                       delimiterLength <= end - i,
                       matchingHashes(at: i + delimiterLength, count: hashCount) {
                        i += delimiterLength + hashCount
                        paint(start..<i, role: .string)
                        emitted = true
                        state.removeLast()
                        stringDepth -= 1
                        expectsExpression = false
                        break
                    }
                    i += 1
                }
                if !emitted { paint(start..<i, role: .string) }

            case .multilineRegex(let hashCount):
                // 複数行形式の終端は行頭の空白に続く /#。後続コードは通常解析に戻す。
                var delimiter = i
                while delimiter < end, isHorizontalSpace(bytes[delimiter]) { delimiter += 1 }
                if has(FC.slash, at: delimiter),
                   matchingHashes(at: delimiter + 1, count: hashCount) {
                    i = delimiter + 1 + hashCount
                    paint(start..<i, role: .string)
                    state.removeLast()
                    expectsExpression = false
                } else {
                    i = end
                    paint(start..<i, role: .string)
                }

            case .interpolation, nil:
                // 通常コードと補間式で共通の字句解析を行う。
                if b == FC.slash, has(FC.slash, at: i + 1) {
                    i = end
                    paint(start..<i, role: .comment)
                    continue
                }
                if b == FC.slash, has(FC.asterisk, at: i + 1) {
                    i += 2
                    paint(start..<i, role: .comment)
                    state.append(.blockComment(depth: 1))
                    continue
                }
                if isFirstLine, i == lineRange.lowerBound,
                   state.isEmpty, b == FC.numeric, has(FC.exclamation, at: i + 1) {
                    i = end
                    paint(start..<i, role: .comment)
                    continue
                }

                // 通常形式の正規表現。コメントの判定より後に行う。
                if b == FC.slash, expectsExpression {
                    // 演算子に直結する / は独自演算子の可能性があるので認識しない。
                    let separated = i == lineRange.lowerBound || isHorizontalSpace(bytes[i - 1])
                        || [FC.leftParen, FC.leftBracket, FC.leftBrace, FC.comma,
                            FC.colon, FC.semicolon].contains(bytes[i - 1])
                    if separated, let regexEnd = scanBareRegex(bytes: bytes, from: i, end: end) {
                        i = regexEnd
                        paint(start..<i, role: .string)
                        expectsExpression = false
                        continue
                    }
                }

                // バッククォート付き識別子内の記号は構文として扱わない。
                if b == FC.backtick {
                    i += 1
                    while i < end, bytes[i] != FC.backtick { i += 1 }
                    if i < end { i += 1 }
                    paint(start..<i)
                    expectsExpression = false
                    continue
                }

                // 通常・拡張デリミタ付きの文字列・正規表現の開始。
                if b == FC.doubleQuote || b == FC.numeric {
                    var quoteIndex = i
                    while quoteIndex < end, bytes[quoteIndex] == FC.numeric { quoteIndex += 1 }
                    // #/.../# には演算子との曖昧さがない。
                    if quoteIndex > start, has(FC.slash, at: quoteIndex) {
                        let hashCount = quoteIndex - start
                        let bodyStart = quoteIndex + 1
                        var firstNonSpace = bodyStart
                        while firstNonSpace < end, isHorizontalSpace(bytes[firstNonSpace]) {
                            firstNonSpace += 1
                        }
                        if firstNonSpace == end {
                            // 開きデリミタだけの行は複数行形式。入力途中でも状態を保持する。
                            i = end
                            state.append(.multilineRegex(hashCount: hashCount))
                        } else {
                            // 単一行形式の閉じ忘れを後続行へ持ち越さない。
                            i = scanExtendedRegex(bytes: bytes, from: bodyStart,
                                                  end: end, hashCount: hashCount) ?? end
                        }
                        paint(start..<i, role: .string)
                        expectsExpression = false
                        continue
                    }
                    let quotes = quoteCount(at: quoteIndex)
                    if quotes > 0 {
                        let hashCount = quoteIndex - i
                        i = quoteIndex + quotes
                        state.append(.string(hashCount: hashCount, multiline: quotes == 3))
                        stringDepth += 1
                        paint(start..<i, role: .string)
                        continue
                    }
                    // #identifier はディレクティブ・マクロとして扱う。
                    // # が複数続く場合は、拡張デリミタ入力途中とみなす。
                    if quoteIndex == start + 1, quoteIndex < end,
                       bytes[quoteIndex].isIdentStartAZ_ {
                        i = quoteIndex + 1
                        while i < end, bytes[i].isIdentPartAZ09_ { i += 1 }
                        paint(start..<i, role: .tag)
                    } else {
                        // # の連続を再走査しない。
                        i = max(i + 1, quoteIndex)
                        paint(start..<i)
                    }
                    expectsExpression = false
                    continue
                }

                // 属性・暗黙の引数・プロパティラッパーの射影。
                if (b == FC.at || b == FC.dollar), i + 1 < end,
                   (b == FC.at ? bytes[i + 1].isIdentStartAZ_ : bytes[i + 1].isIdentPartAZ09_) {
                    i += 2
                    while i < end, bytes[i].isIdentPartAZ09_ { i += 1 }
                    paint(start..<i, role: b == FC.at ? .keyword : .variable)
                    expectsExpression = false
                    continue
                }

                // 数値は識別子とは独立に走査する。符号・範囲演算子は通常色。
                if b.isAsciiDigit {
                    i = scanNumber(bytes: bytes, from: i, end: end)
                    paint(start..<i, role: .number)
                    expectsExpression = false
                    continue
                }

                // 予約語・文脈依存キーワードは辞書で判定する。
                if b.isIdentStartAZ_ {
                    i += 1
                    while i < end, bytes[i].isIdentPartAZ09_ { i += 1 }
                    let wordRange = start..<i
                    // これらのキーワードの直後は式の開始を許す。
                    // ASCII の照合で、辞書の有無や着色の有無には依存しない。
                    expectsExpression = (2...6).contains(wordRange.count)
                        && _expressionPrefixWords.contains { bytes[wordRange].elementsEqual($0) }
                        && (storage[wordRange]?.allSatisfy { ch in
                            ch.unicodeScalars.count == 1 && (ch.unicodeScalars.first?.value ?? 128) < 128
                        } ?? false)
                    // 状態走査時は辞書検索は不要。補間内でも同じ字句判定を行う。
                    if emit != nil,
                       storage.skeletonString.matches(words: keywords, in: wordRange),
                       let original = storage[wordRange],
                       original.allSatisfy({ ch in
                           ch.unicodeScalars.count == 1 && (ch.unicodeScalars.first?.value ?? 128) < 128
                       }) {
                        paint(wordRange, role: .keyword)
                    } else {
                        paint(wordRange)
                    }
                    continue
                }

                if case .interpolation(let depth) = state.last {
                    if b == FC.leftParen {
                        state[state.count - 1] = .interpolation(parenDepth: depth + 1)
                    } else if b == FC.rightParen {
                        if depth == 1 {
                            state.removeLast()
                            i += 1
                            paint(start..<i, role: .string)
                            continue
                        } else {
                            state[state.count - 1] = .interpolation(parenDepth: depth - 1)
                        }
                    }
                }
                // 空白では直前の字句状態を維持する。曖昧な演算子では無理に認識しない。
                if !isHorizontalSpace(b) {
                    switch b {
                    case FC.equals, FC.leftParen, FC.leftBracket, FC.leftBrace,
                         FC.comma, FC.colon, FC.semicolon:
                        expectsExpression = true
                    case FC.question:
                        // 三項演算子の ? と Optional の ? を保守的に区別する。
                        expectsExpression = i > lineRange.lowerBound && isHorizontalSpace(bytes[i - 1])
                    default:
                        expectsExpression = false
                    }
                }
                i += 1
                paint(start..<i)
            }
        }

        // 未閉鎖の単一行文字列は次の物理行へ持ち越さない。
        // その内部の未閉鎖の補間やコメントも同時に破棄する。
        if let index = state.firstIndex(where: { frame in
            if case .string(_, multiline: false) = frame { return true }
            return false
        }) {
            state.removeSubrange(index..<state.count)
        }
        return state
    }
}
