//
//  KSyntaxParserJson.swift
//
//  Ganpi - macOS Text Editor
//
//  Created by KARINO Masatsugu for Ganpi Project on 2026/03/07,
//  with architectural assistance by Sebastian, his loyal AI butler.
//  All rights reserved.
//

import AppKit

/// JSON 向けの軽量シンタックスハイライト。
///
/// 方針
/// - フルパースは行わない。
/// - 文字列（\"...\"）だけは endState として追跡し、行を跨いだ未閉鎖状態でも表示が破綻しないようにする。
/// - キー（\"key\":）は .variable、値の文字列は .string。
/// - 数値は .number、キーワード（true/false/null）は .keyword。
///
/// 注意
/// - JSON は本来 multi-line string を許容しないが、編集途中の未閉鎖を考慮して行を跨いで追跡する。
final class KSyntaxParserJson: KSyntaxParser {

    // MARK: - Types

    private enum KEndState: Equatable {
        case neutral
        case inString
    }

    private struct KLineInfo {
        var endState: KEndState
    }

    private enum KContainerKind {
        case object
        case array
    }

    // MARK: - Properties

    private var _lines: [KLineInfo] = []

    private let _maxBackCharsForContext: Int = 200_000
    private let _maxScanCharsForStringBounds: Int = 200_000
    private let _maxOutlineItems: Int = 5_000

    private let _whitespace: [UInt8] = [FC.space, FC.tab, FC.lf, FC.cr]
    private let _identifierBytes: [UInt8] = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_".utf8)
    private let _numberBytes: [UInt8] = Array("0123456789.-+eE".utf8)
    private let _digits: [UInt8] = Array("0123456789".utf8)
    private lazy var _keywordTexts: [Int: [String]] =
        Dictionary(grouping: keywords.map { String(decoding: $0, as: UTF8.self) }, by: { $0.count })

    // MARK: - Init

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .json)
    }

    // MARK: - Override

    override func ensureUpToDate(for range: Range<Int>) {
        if _lines.isEmpty {
            let _ = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .neutral) }
            if _lines.isEmpty { return }
        }

        let plan = consumeRescanPlan(for: range)

        // 行数差分（改行追加/削除）を反映
        if plan.lineDelta != 0 {
            applyLineDelta(lines: &_lines,
                           spliceIndex: plan.spliceIndex,
                           lineDelta: plan.lineDelta) { KLineInfo(endState: .neutral) }
        }

        // 安全弁：それでも合わなければ全再構築
        let rebuilt = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .neutral) }
        if rebuilt { log("Line counts do not match.", from: self) }
        if _lines.isEmpty { return }

        var startLine = plan.startLine
        if plan.lineDelta != 0 {
            startLine = min(startLine, max(0, plan.spliceIndex - 1))
        }

        let maxLine = max(0, _lines.count - 1)
        startLine = max(0, min(startLine, maxLine))

        var minLine = plan.minLine
        minLine = max(0, min(minLine, maxLine))

        scanFrom(line: rebuilt ? 0 : startLine, minLine: minLine)
    }

    override func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] {
        ensureUpToDate(for: range)
        if range.isEmpty { return [] }

        let lineIndex = storage.lineIndex(at: range.lowerBound)
        if lineIndex < 0 || lineIndex >= _lines.count { return [] }

        let lineRange = storage.lineRange(atLineIndex: lineIndex)
        let paintRange = range.clamped(to: lineRange)
        if paintRange.isEmpty { return [] }

        let startState: KEndState = (lineIndex > 0) ? _lines[lineIndex - 1].endState : .neutral

        var spans: [KAttributedSpan] = []
        spans.reserveCapacity(16)

        @inline(__always)
        func emitSpan(_ tokenRange: Range<Int>, role: KFunctionalColor) {
            let clipped = tokenRange.clamped(to: paintRange)
            if clipped.isEmpty { return }
            spans.append(makeSpan(range: clipped, role: role))
        }

        let _ = parseLine(lineRange: lineRange, startState: startState, emit: emitSpan)

        return spans
    }

    override func wordRange(at index: Int) -> Range<Int>? {
        let n = storage.count

        if index < 0 || index > n { return nil }
        if n == 0 { return nil }

        // caret は「文字と文字の間」なので、基本は直前を優先する
        var pos = index
        if pos == n { pos = n - 1 }
        if pos > 0 {
            // index が単語境界のことが多いので、直前を優先
            let b = storage.ascii(at: pos)
            if !isIdentifierPart(at: pos) && b != FC.minus && b != FC.doubleQuote {
                pos = pos - 1
            }
        }
        if pos < 0 || pos >= n { return nil }

        // 文字列判定は行 state に依存するため、最低限 caret 付近を up-to-date にする
        ensureUpToDate(for: pos..<(min(pos + 1, n)))

        // 1) 文字列内なら（"..." の中）を返す
        if let bounds = findStringBounds(containing: pos) {
            let content = (bounds.startQuote + 1)..<bounds.endQuote
            if !content.isEmpty { return content }
            // 空文字列は nil（選択が増えないため）
            return nil
        }

        // 2) keyword / identifier
        if let r = asciiIdentifierRange(at: pos) {
            return r
        }

        // 3) number
        if let r = numberRange(at: pos) {
            return r
        }

        return nil
    }

    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        let n = storage.count
        if n == 0 { return (nil, nil) }

        let clamped = max(0, min(index, n))
        let safePos: Int = {
            if clamped == 0 { return 0 }
            if clamped >= n { return max(0, n - 1) }
            return max(0, clamped - 1)
        }()

        // endState を使うため、少なくとも caret 付近を up-to-date にする
        if n > 0 {
            ensureUpToDate(for: safePos..<(min(safePos + 1, n)))
        }

        // 1) caret が「キー文字列」内にある場合を優先
        if let str = findStringBounds(containing: safePos) {
            if isKeyString(endingQuoteAt: str.endQuote) {
                let keyRange = (str.startQuote + 1)..<str.endQuote
                let parentKeyRange = findParentKeyRange(forContainerStart: findEnclosingContainerStart(before: str.startQuote, preferred: .object)?.index)

                let keyText = storage.string(in: keyRange)
                if let parentKeyRange {
                    let parentText = storage.string(in: parentKeyRange)
                    return (outer: parentText, inner: "." + keyText)
                }
                return (outer: keyText, inner: nil)
            }
        }

        // 2) 値側にいる場合：直近の "key": を探す
        if let hit = findNearestKeyForValue(before: safePos) {
            let keyText = storage.string(in: hit.keyRange)
            let parentKeyRange = findParentKeyRange(forContainerStart: hit.containerStart)

            if let parentKeyRange {
                let parentText = storage.string(in: parentKeyRange)
                return (outer: parentText, inner: "." + keyText)
            }
            return (outer: keyText, inner: nil)
        }

        // 3) それでも見つからない場合：所属コンテナ（object/array）が key の値ならそれを返す
        if let container = findEnclosingContainerStart(before: safePos, preferred: nil) {
            if let parentKeyRange = findParentKeyRange(forContainerStart: container.index) {
                let parentText = storage.string(in: parentKeyRange)
                return (outer: parentText, inner: nil)
            }
        }

        return (nil, nil)
    }

    override func outline(in range: Range<Int>?) -> [KOutlineItem] {
        let n = storage.count
        if n == 0 { return [] }

        let target: Range<Int> = {
            if let r = range {
                let lower = max(0, min(r.lowerBound, n))
                let upper = max(0, min(r.upperBound, n))
                if lower >= upper { return 0..<0 }
                return lower..<upper
            }
            return 0..<n
        }()
        if target.isEmpty { return [] }

        var items: [KOutlineItem] = []
        items.reserveCapacity(min(256, _maxOutlineItems))

        // JSON 全体を一度走査して、object の key だけを拾う。
        // - root が array の場合も、array 内の object key は拾う（ユーティリティ目的）。

        struct ContainerState {
            var kind: KContainerKind
            var expectKey: Bool
        }

        var stack: [ContainerState] = []
        stack.reserveCapacity(64)

        var objectDepth = 0

        @inline(__always)
        func objectLevel() -> Int {
            // root object の key を level 0 に揃える
            return max(0, objectDepth - 1)
        }

        var i = target.lowerBound
        let end = target.upperBound

        let targets = [FC.doubleQuote, FC.leftBrace, FC.rightBrace, FC.leftBracket, FC.rightBracket, FC.comma]
        while let hit = storage.scan(in: i..<end, targets: targets, escape: nil) {
            i = hit.index
            let b = hit.ascii
            if b == FC.doubleQuote {
                let stringStart = i
                // 引用符内の構造文字は無視する。
                guard let close = storage.scan(in: (i + 1)..<end, targets: [FC.doubleQuote],
                                               escape: FC.backSlash) else { break }
                i = close.index

                if let top = stack.last, top.kind == .object, top.expectKey {
                    let p = skipWhitespaceForward(from: i + 1, to: end)
                    if p < end, storage.ascii(at: p) == FC.colon {
                        let nameRange = (stringStart + 1)..<i
                        items.append(KOutlineItem(kind: .module, nameRange: nameRange,
                                                  level: objectLevel(), isSingleton: false))
                        if items.count >= _maxOutlineItems { break }
                        stack[stack.count - 1].expectKey = false
                    }
                }
                i += 1
                continue
            }

            switch b {
            case FC.leftBrace:
                stack.append(ContainerState(kind: .object, expectKey: true))
                objectDepth += 1

            case FC.rightBrace:
                if let last = stack.last, last.kind == .object {
                    stack.removeLast()
                    objectDepth = max(0, objectDepth - 1)
                } else {
                    // 壊れた入力：後方に object があればそこまで縮める
                    if let idx = stack.lastIndex(where: { $0.kind == .object }) {
                        stack.removeSubrange(idx..<stack.count)
                        objectDepth = max(0, objectDepth - 1)
                    }
                }

            case FC.leftBracket:
                stack.append(ContainerState(kind: .array, expectKey: false))

            case FC.rightBracket:
                if let last = stack.last, last.kind == .array {
                    stack.removeLast()
                } else {
                    if let idx = stack.lastIndex(where: { $0.kind == .array }) {
                        stack.removeSubrange(idx..<stack.count)
                    }
                }

            case FC.comma:
                // object の場合は次の key
                if !stack.isEmpty, stack[stack.count - 1].kind == .object {
                    stack[stack.count - 1].expectKey = true
                }

            default:
                break
            }

            i += 1
        }

        return items
    }

    // MARK: - Line scan

    private func scanFrom(line startLine: Int, minLine: Int) {
        var state: KEndState = (startLine > 0) ? _lines[startLine - 1].endState : .neutral

        for line in startLine..<_lines.count {
            let lineRange = storage.lineRange(atLineIndex: line)

            let oldEnd = _lines[line].endState
            let newEnd = scanOneLine(lineRange: lineRange, startState: state)

            _lines[line].endState = newEnd
            state = newEnd

            // 連鎖が止まっても、minLine までは必ず走査する
            if oldEnd == newEnd && line >= minLine {
                break
            }
        }
    }

    private func scanOneLine(lineRange: Range<Int>, startState: KEndState) -> KEndState {
        var inString = (startState == .inString)
        var i = lineRange.lowerBound
        let end = lineRange.upperBound

        while let quote = storage.scan(in: i..<end, targets: [FC.doubleQuote],
                                       escape: inString ? FC.backSlash : nil) {
            inString.toggle()
            i = quote.index + 1
        }
        return inString ? .inString : .neutral
    }

    // MARK: - Parse (per line)

    @discardableResult
    private func parseLine(lineRange: Range<Int>,
                           startState: KEndState,
                           emit: (Range<Int>, KFunctionalColor) -> Void) -> KEndState {
        let n = storage.count
        if lineRange.isEmpty { return startState }

        @inline(__always)
        func keyRoleForString(endingQuoteAt endQuote: Int) -> KFunctionalColor {
            let limit = min(n, endQuote + 1 + 64)
            let p = skipWhitespaceForward(from: endQuote + 1, to: limit)
            return p < limit && storage.ascii(at: p) == FC.colon ? .variable : .string
        }

        var i = lineRange.lowerBound
        let end = lineRange.upperBound

        if startState == .inString {
            if let close = storage.scan(in: i..<end, targets: [FC.doubleQuote], escape: FC.backSlash) {
                emit(i..<(close.index + 1), .string)
                i = close.index + 1
            } else {
                emit(i..<end, .string)
                return .inString
            }
        }

        while i < end {
            let b = storage.ascii(at: i)

            // 文字列
            if b == FC.doubleQuote {
                guard let close = storage.scan(in: (i + 1)..<end,
                                               targets: [FC.doubleQuote], escape: FC.backSlash) else {
                    emit(i..<end, .string)
                    return .inString
                }
                emit(i..<(close.index + 1), keyRoleForString(endingQuoteAt: close.index))
                i = close.index + 1
                continue
            }

            // 数値
            if b?.isAsciiDigit == true || (b == FC.minus && i + 1 < end &&
                                          storage.ascii(at: i + 1)?.isAsciiDigit == true) {
                let numberEnd = storage.skip(in: (i + 1)..<end, allowed: _numberBytes,
                                             includeNonASCII: false, direction: .forward)?.upperBound ?? (i + 1)
                emit(i..<numberEnd, .number)
                i = numberEnd
                continue
            }

            // 識別子は非ASCIIも含めて一続きに扱う。照合はUTF-8実体を用いる。
            if b?.isIdentStartAZ_ == true || b == nil {
                let token = storage.skip(in: i..<end, allowed: _identifierBytes,
                                         includeNonASCII: true, direction: .forward) ?? (i..<i)
                if !token.isEmpty {
                    if let candidates = _keywordTexts[token.count],
                       candidates.contains(where: { storage.compare(token, with: $0) == 0 }) {
                        emit(token, .keyword)
                    }
                    i = token.upperBound
                    continue
                }
            }

            i += 1
        }

        return .neutral
    }

    // MARK: - Context helpers

    private func findNearestKeyForValue(before index: Int) -> (keyRange: Range<Int>, containerStart: Int)? {
        let n = storage.count
        if n == 0 { return nil }

        let startPos = max(0, min(index, n - 1))

        // 現在位置が文字列中か（line state ベース）
        let initialInString = isInString(at: startPos)

        var inString = initialInString
        var braceNeed = 0
        var bracketNeed = 0

        var scanned = 0
        var i = startPos

        while i >= 0 && scanned < _maxBackCharsForContext {
            guard let b = storage.ascii(at: i) else {
                i -= 1
                scanned += 1
                continue
            }

            if b == FC.doubleQuote {
                if !isEscapedQuote(at: i) {
                    inString.toggle()
                }
                i -= 1
                scanned += 1
                continue
            }

            if inString {
                i -= 1
                scanned += 1
                continue
            }

            switch b {
            case FC.rightBrace:
                braceNeed += 1
            case FC.leftBrace:
                if braceNeed > 0 { braceNeed -= 1 }
            case FC.rightBracket:
                bracketNeed += 1
            case FC.leftBracket:
                if bracketNeed > 0 { bracketNeed -= 1 }
            case FC.colon:
                if braceNeed == 0 && bracketNeed == 0 {
                    // key は直前の "..." を想定（空白/改行は許容）
                    let p = skipWhitespaceBackward(before: i) - 1

                    if p >= 0, storage.ascii(at: p) == FC.doubleQuote, !isEscapedQuote(at: p) {
                        let endQuote = p
                        if let startQuote = findMatchingQuoteStart(endingAt: endQuote) {
                            let keyRange = (startQuote + 1)..<endQuote
                            if let objStart = findEnclosingContainerStart(before: startQuote, preferred: .object)?.index {
                                return (keyRange: keyRange, containerStart: objStart)
                            }
                            return (keyRange: keyRange, containerStart: -1)
                        }
                    }
                }
            default:
                break
            }

            i -= 1
            scanned += 1
        }

        return nil
    }

    private func findParentKeyRange(forContainerStart containerStart: Int?) -> Range<Int>? {
        guard let containerStart, containerStart >= 0 else { return nil }

        let n = storage.count
        if n == 0 { return nil }

        // "parent" : { ... }
        var p = skipWhitespaceBackward(before: containerStart) - 1
        if p < 0 || storage.ascii(at: p) != FC.colon { return nil }

        p = skipWhitespaceBackward(before: p) - 1
        if p < 0 || storage.ascii(at: p) != FC.doubleQuote { return nil }
        if isEscapedQuote(at: p) { return nil }

        let endQuote = p
        guard let startQuote = findMatchingQuoteStart(endingAt: endQuote) else { return nil }
        return (startQuote + 1)..<endQuote
    }

    private func isKeyString(endingQuoteAt endQuote: Int) -> Bool {
        let n = storage.count
        if endQuote < 0 || endQuote >= n { return false }

        let limit = min(n, endQuote + 1 + 256)
        let p = skipWhitespaceForward(from: endQuote + 1, to: limit)
        return p < limit && storage.ascii(at: p) == FC.colon
    }

    private func findStringBounds(containing index: Int) -> (startQuote: Int, endQuote: Int)? {
        let n = storage.count
        guard index >= 0, index < n, isInString(at: index) else { return nil }

        let lower = max(0, index - _maxScanCharsForStringBounds + 1)
        let startQuote: Int
        if let quote = findUnescapedQuote(in: lower..<(index + 1)) {
            startQuote = quote
        } else if lower > 0, storage.ascii(at: lower - 1) == FC.doubleQuote {
            // 従来の探索上限位置での引用符判定を維持する。
            startQuote = lower - 1
        } else {
            return nil
        }

        let start = index == startQuote ? index + 1 : index
        let end = min(n, index + _maxScanCharsForStringBounds)
        guard let close = storage.scan(in: start..<end, targets: [FC.doubleQuote],
                                       escape: FC.backSlash) else { return nil }

        return (startQuote: startQuote, endQuote: close.index)
    }

    private func findEnclosingContainerStart(before index: Int, preferred: KContainerKind?) -> (kind: KContainerKind, index: Int)? {
        let n = storage.count
        if n == 0 { return nil }

        let startPos = max(0, min(index, n - 1))

        var inString = isInString(at: startPos)
        var braceNeed = 0
        var bracketNeed = 0

        var scanned = 0
        var i = startPos

        while i >= 0 && scanned < _maxBackCharsForContext {
            guard let b = storage.ascii(at: i) else {
                i -= 1
                scanned += 1
                continue
            }

            if b == FC.doubleQuote {
                if !isEscapedQuote(at: i) {
                    inString.toggle()
                }
                i -= 1
                scanned += 1
                continue
            }

            if inString {
                i -= 1
                scanned += 1
                continue
            }

            switch b {
            case FC.rightBrace:
                braceNeed += 1
            case FC.leftBrace:
                if braceNeed > 0 {
                    braceNeed -= 1
                } else {
                    // object start
                    if preferred == nil || preferred == .object {
                        return (kind: .object, index: i)
                    }
                }
            case FC.rightBracket:
                bracketNeed += 1
            case FC.leftBracket:
                if bracketNeed > 0 {
                    bracketNeed -= 1
                } else {
                    if preferred == nil || preferred == .array {
                        return (kind: .array, index: i)
                    }
                }
            default:
                break
            }

            i -= 1
            scanned += 1
        }

        return nil
    }

    private func isInString(at index: Int) -> Bool {
        let n = storage.count
        if n == 0 { return false }
        if index < 0 || index >= n { return false }

        let line = storage.lineIndex(at: index)
        if line < 0 { return false }

        // endState を使う
        let startState: KEndState = {
            if line == 0 { return .neutral }
            let prev = line - 1
            if prev >= 0 && prev < _lines.count {
                return _lines[prev].endState
            }
            return .neutral
        }()

        let lr = storage.lineRange(atLineIndex: line)
        if lr.isEmpty { return startState == .inString }

        let end = min(lr.upperBound, index + 1)
        return scanOneLine(lineRange: lr.lowerBound..<end, startState: startState) == .inString
    }

    // MARK: - Low-level helpers

    private func skipWhitespaceForward(from start: Int, to end: Int) -> Int {
        storage.skip(in: start..<end, allowed: _whitespace, includeNonASCII: false,
                     direction: .forward)?.upperBound ?? start
    }

    private func skipWhitespaceBackward(before end: Int) -> Int {
        storage.skip(in: 0..<end, allowed: _whitespace, includeNonASCII: false,
                     direction: .backward)?.lowerBound ?? end
    }

    @inline(__always)
    private func isEscapedQuote(at quoteIndex: Int) -> Bool {
        if quoteIndex <= 0 { return false }
        let escapes = storage.skip(in: 0..<quoteIndex, allowed: [FC.backSlash],
                                   includeNonASCII: false, direction: .backward)
        return ((escapes?.count ?? 0) & 1) == 1
    }

    private func findUnescapedQuote(in range: Range<Int>) -> Int? {
        var end = range.upperBound
        while let quote = storage.find("\"", in: range.lowerBound..<end, direction: .backward) {
            if !isEscapedQuote(at: quote.lowerBound) { return quote.lowerBound }
            end = quote.lowerBound
        }
        return nil
    }

    private func findMatchingQuoteStart(endingAt endQuote: Int) -> Int? {
        if endQuote <= 0 { return nil }
        return findUnescapedQuote(in: 0..<endQuote)
    }

    private func isIdentifierPart(at index: Int) -> Bool {
        if let b = storage.ascii(at: index) { return b.isIdentPartAZ09_ }
        return storage.skip(in: index..<(index + 1), allowed: _identifierBytes,
                            includeNonASCII: true, direction: .forward)?.isEmpty == false
    }

    private func isIdentifierStart(at index: Int) -> Bool {
        if let b = storage.ascii(at: index) { return b.isIdentStartAZ_ }
        return isIdentifierPart(at: index)
    }

    private func asciiIdentifierRange(at index: Int) -> Range<Int>? {
        let n = storage.count
        guard index >= 0, index < n else { return nil }

        let left = storage.skip(in: 0..<index, allowed: _identifierBytes, includeNonASCII: true,
                                direction: .backward)?.lowerBound ?? index
        let right = storage.skip(in: index..<n, allowed: _identifierBytes, includeNonASCII: true,
                                 direction: .forward)?.upperBound ?? index
        guard left < right, isIdentifierStart(at: left) else { return nil }
        return left..<right
    }

    private func numberRange(at index: Int) -> Range<Int>? {
        let n = storage.count
        guard index >= 0, index < n else { return nil }

        func startsNumber(_ b: UInt8?) -> Bool {
            b?.isAsciiDigit == true || b == FC.minus || b == FC.period
        }

        if !startsNumber(storage.ascii(at: index)) {
            guard index > 0, startsNumber(storage.ascii(at: index - 1)) else { return nil }
        }

        let left = storage.skip(in: 0..<index, allowed: _numberBytes, includeNonASCII: false,
                                direction: .backward)?.lowerBound ?? index
        let right = storage.skip(in: (index + 1)..<n, allowed: _numberBytes, includeNonASCII: false,
                                 direction: .forward)?.upperBound ?? (index + 1)

        // 従来通り、少なくとも数字を含むこと。
        guard storage.scan(in: left..<right, targets: _digits, escape: nil) != nil else { return nil }
        return left..<right
    }
}
