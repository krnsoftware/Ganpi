//
//  KSyntaxParserPython.swift
//
//  Ganpi - macOS Text Editor
//
//  Created by KARINO Masatsugu for Ganpi Project on 2026/02/10,
//  with architectural assistance by Sebastian, his loyal AI butler.
//  All rights reserved.
//

import AppKit

final class KSyntaxParserPython: KSyntaxParser {

    // MARK: - Types

    private enum KEndState: Equatable {
        case neutral
        case inTripleSingle(isRaw: Bool)
        case inTripleDouble(isRaw: Bool)
    }

    private struct KLineInfo {
        var endState: KEndState
    }

    // MARK: - Properties

    private var _lines: [KLineInfo] = []
    private let _identifierBytes = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_".utf8)
    private let _spaceBytes = [FC.space, FC.tab]
    private let _decimalDigits = Array("0123456789_".utf8)
    private let _hexDigits = Array("0123456789abcdefABCDEF_".utf8)
    private let _octalDigits = Array("01234567_".utf8)
    private let _binaryDigits = Array("01_".utf8)
    private lazy var _keywordTexts = keywords.map { String(decoding: $0, as: UTF8.self) }

    // 文字列プレフィックス（r/R/u/U/b/B/f/F）
    private let _stringPrefixLetters: [UInt8] = Array("rRuUbBfF".utf8)

    // outline 用
    private let _tokenAsync = "async"
    private let _tokenDef = "def"
    private let _tokenClass = "class"

    // MARK: - Init

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .python)
    }

    // MARK: - Override

    override var lineCommentPrefix: String? { "#" }

    override func ensureUpToDate(for range: Range<Int>) {
        if _lines.isEmpty {
            let _ = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .neutral) }
            if _lines.isEmpty { return }
        }

        let plan = consumeRescanPlan(for: range)

        // 行数差分を反映（改行追加/削除）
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
            // ここで paintRange にクリップして「必要最小限」だけ返す
            let clipped = tokenRange.clamped(to: paintRange)
            if clipped.isEmpty { return }
            spans.append(makeSpan(range: clipped, role: role))
        }

        let _ = parseLine(lineRange: lineRange,
                          startState: startState,
                          keywords: _keywordTexts,
                          emit: emitSpan)

        return spans
    }

    override func wordRange(at index: Int) -> Range<Int>? {
        let n = storage.count
        guard index >= 0, index <= n, n > 0 else { return nil }

        var p: Int? = nil
        if index < n, isIdentifierPart(at: index) {
            p = index
        } else if index > 0, isIdentifierPart(at: index - 1) {
            p = index - 1
        }
        guard let pos = p else { return nil }

        let left = storage.skip(in: 0..<pos, allowed: _identifierBytes,
                                includeNonASCII: true, direction: .backward)?.lowerBound ?? pos
        guard isIdentifierStart(at: left) else { return nil }
        let right = skipIdentifier(from: pos + 1, to: n)
        return left..<right
    }

    override func outline(in range: Range<Int>?) -> [KOutlineItem] {   // range is ignored for now.
        let n = storage.count
        if n == 0 { return [] }

        // startState（=前行 endState）を参照するため、全文を up-to-date にする
        ensureUpToDate(for: 0..<n)
        if _lines.isEmpty { return [] }

        var items: [KOutlineItem] = []
        items.reserveCapacity(128)

        for lineIndex in 0..<_lines.count {
            let lineRange = storage.lineRange(atLineIndex: lineIndex)
            if lineRange.isEmpty { continue }

            let startState: KEndState = (lineIndex > 0) ? _lines[lineIndex - 1].endState : .neutral
            if startState != .neutral {
                // 文字列（トリプルクォート）継続中の行はアウトライン対象外にする
                continue
            }

            let end = lineRange.upperBound
            let (column, first) = indentInfo(from: lineRange.lowerBound, to: end)
            let level = column / 4

            var i = first
            if i >= end { continue }

            // コメント行は無視
            if storage.ascii(at: i) == FC.numeric { continue }

            // async def
            var isAsyncDef = false
            if matchesToken(_tokenAsync, at: i, end: end) {
                let afterAsync = i + _tokenAsync.count
                if afterAsync < end && isSpaceOrTab(storage.ascii(at: afterAsync)) {
                    i = afterAsync
                    skipSpaces(&i, end: end)
                    isAsyncDef = true
                } else {
                    // "asyncX" などは無視
                    i = first
                }
            }

            // def
            if matchesToken(_tokenDef, at: i, end: end) {
                let afterDef = i + _tokenDef.count
                if afterDef >= end || !isSpaceOrTab(storage.ascii(at: afterDef)) { continue }

                i = afterDef
                skipSpaces(&i, end: end)
                if i >= end { continue }

                // 関数名
                if !isIdentifierStart(at: i) { continue }
                let nameStart = i
                i = skipIdentifier(from: i + 1, to: end)
                let nameRange = nameStart..<i
                if nameRange.isEmpty { continue }

                items.append(KOutlineItem(kind: .method,
                                          nameRange: nameRange,
                                          level: level,
                                          isSingleton: false))
                continue
            }

            // class
            if matchesToken(_tokenClass, at: i, end: end) {
                let afterClass = i + _tokenClass.count
                if afterClass >= end || !isSpaceOrTab(storage.ascii(at: afterClass)) { continue }

                i = afterClass
                skipSpaces(&i, end: end)
                if i >= end { continue }

                // クラス名
                if !isIdentifierStart(at: i) { continue }
                let nameStart = i
                i = skipIdentifier(from: i + 1, to: end)
                let nameRange = nameStart..<i
                if nameRange.isEmpty { continue }

                items.append(KOutlineItem(kind: .class,
                                          nameRange: nameRange,
                                          level: level,
                                          isSingleton: false))
                continue
            }

            // async だけで def じゃないものは無視
            if isAsyncDef {
                continue
            }
        }

        return items
    }
    
    
    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        let n = storage.count
        if n == 0 { return (nil, nil) }
        if index < 0 || index > n { return (nil, nil) }

        // index が末尾の場合は直前を参照（lineIndex計算のため）
        let safeIndex = min(max(0, index), max(0, n - 1))
        ensureUpToDate(for: safeIndex..<(safeIndex + 1))

        let caretLine = storage.lineIndex(at: safeIndex)
        if _lines.isEmpty { return (nil, nil) }

        let maxBackLines = 1000

        @inline(__always)
        func parseName(afterKeywordAt p: Int, kwLen: Int, end: Int) -> Range<Int>? {
            var i = p + kwLen
            skipSpaces(&i, end: end)
            if i >= end { return nil }

            // name
            if !isIdentifierStart(at: i) { return nil }
            let nameStart = i
            i = skipIdentifier(from: i + 1, to: end)
            if nameStart >= i { return nil }
            return nameStart..<i
        }

        // caret行の indent を基準に「包含」っぽいものだけ拾う
        let caretLineRange = storage.lineRange(atLineIndex: caretLine)
        let caretIndent = indentInfo(from: caretLineRange.lowerBound, to: caretLineRange.upperBound).column

        var innerRange: Range<Int>? = nil
        var outerRange: Range<Int>? = nil

        // まず inner(def) を探すための閾値
        var innerIndentLimit = caretIndent
        // outer(class) は inner が見つかったらさらに浅い indent に絞る
        var outerIndentLimit: Int? = nil

        var line = caretLine
        var scanned = 0

        while line >= 0 && scanned < maxBackLines && (innerRange == nil || outerRange == nil) {
            // 行頭状態：triple-quote 継続中の行はスキップ
            let startState: KEndState = {
                if line == 0 { return .neutral }
                let prev = line - 1
                if prev >= 0 && prev < _lines.count { return _lines[prev].endState }
                return .neutral
            }()

            if startState == .neutral {
                let lr = storage.lineRange(atLineIndex: line)
                let start = lr.lowerBound
                let end = lr.upperBound

                // caret行だけは caret より後を見ない（def/class が後ろにあっても拾わない）
                let limit = (line == caretLine) ? safeIndex : end
                if start < limit {
                    // インデントと行頭トークン
                    let (ind, p) = indentInfo(from: start, to: limit)

                    // 閾値に合わないものは候補から外す
                    let allowInner = (innerRange == nil) && (ind <= innerIndentLimit)
                    let allowOuter = (outerRange == nil) && {
                        if let lim = outerIndentLimit { return ind <= lim }
                        return ind <= innerIndentLimit
                    }()

                    if p < limit {
                        let head = storage.ascii(at: p)

                        // コメント/デコレータ行は無視
                        if head != FC.numeric && head != FC.at {
                            // async def
                            var q = p
                            var isAsync = false
                            if matchesToken(_tokenAsync, at: q, end: limit) {
                                let afterAsync = q + _tokenAsync.count
                                if afterAsync < limit && isSpaceOrTab(storage.ascii(at: afterAsync)) {
                                    q = afterAsync
                                    skipSpaces(&q, end: limit)
                                    isAsync = true
                                }
                            }

                            if allowInner && matchesToken(_tokenDef, at: q, end: limit) {
                                let afterDef = q + _tokenDef.count
                                if afterDef < limit && isSpaceOrTab(storage.ascii(at: afterDef)) {
                                    if let r = parseName(afterKeywordAt: q, kwLen: _tokenDef.count, end: limit) {
                                        innerRange = r
                                        // outer は def より浅い indent に絞る
                                        outerIndentLimit = max(0, ind - 1)
                                        // さらに外側の def を拾わないため limit を更新
                                        innerIndentLimit = max(0, ind - 1)
                                        _ = isAsync // 将来表示を変えたければここで使える
                                    }
                                }
                            } else if allowOuter && matchesToken(_tokenClass, at: p, end: limit) {
                                let afterClass = p + _tokenClass.count
                                if afterClass < limit && isSpaceOrTab(storage.ascii(at: afterClass)) {
                                    if let r = parseName(afterKeywordAt: p, kwLen: _tokenClass.count, end: limit) {
                                        outerRange = r
                                    }
                                }
                            }
                        }
                    }
                }
            }

            line -= 1
            scanned += 1
        }

        let outer = outerRange.map { storage.string(in: $0) }
        let inner = innerRange.map { storage.string(in: $0) }
        return (outer, inner)
    }

    // MARK: - Private (scanning utilities)

    // 従来の非ASCII識別子の扱いを維持する（CRLFは含めない）。
    private func isIdentifierStart(at index: Int) -> Bool {
        if let byte = storage.ascii(at: index) { return byte.isIdentStartAZ_ }
        return isNonASCII(at: index)
    }

    private func isIdentifierPart(at index: Int) -> Bool {
        if let byte = storage.ascii(at: index) { return byte.isIdentPartAZ09_ }
        return isNonASCII(at: index)
    }

    private func isNonASCII(at index: Int) -> Bool {
        guard index >= 0, index < storage.count else { return false }
        return storage.skip(in: index..<(index + 1), allowed: [],
                            includeNonASCII: true, direction: .forward)?.isEmpty == false
    }

    private func skipIdentifier(from start: Int, to end: Int) -> Int {
        return storage.skip(in: start..<end, allowed: _identifierBytes,
                            includeNonASCII: true, direction: .forward)?.upperBound ?? start
    }

    private func isSpaceOrTab(_ b: UInt8?) -> Bool {
        return b == FC.space || b == FC.tab
    }

    private func skipSpaces(_ i: inout Int, end: Int) {
        i = storage.skip(in: i..<end, allowed: _spaceBytes,
                         includeNonASCII: false, direction: .forward)?.upperBound ?? i
    }

    // 従来通りスペース4文字を1レベルとし、TABは4列として計算する。
    private func indentInfo(from start: Int, to end: Int) -> (column: Int, firstNonWS: Int) {
        var first = start
        skipSpaces(&first, end: end)
        var column = first - start
        var i = start
        while i < first, let tab = storage.scan(in: i..<first, targets: [FC.tab], escape: nil) {
            column += 3
            i = tab.index + 1
        }
        return (column, first)
    }

    private func matchesToken(_ token: String, at index: Int, end: Int) -> Bool {
        guard index >= 0, index + token.count <= end else { return false }
        return storage.compare(index..<(index + token.count), with: token) == 0
    }

    private func matchesKeyword(in range: Range<Int>, keywords: [String]) -> Bool {
        var lo = 0
        var hi = keywords.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            guard let cmp = storage.compare(range, with: keywords[mid]) else { return false }
            if cmp == 0 { return true }
            if cmp < 0 { hi = mid } else { lo = mid + 1 }
        }
        return false
    }

    // MARK: - Private (scan)

    private func scanFrom(line startLine: Int, minLine: Int) {
        if _lines.isEmpty { return }

        var state: KEndState = (startLine > 0) ? _lines[startLine - 1].endState : .neutral

        var line = startLine
        while line < _lines.count {
            let lineRange = storage.lineRange(atLineIndex: line)

            let old = _lines[line].endState
            let new = parseLine(lineRange: lineRange,
                                startState: state,
                                keywords: nil,
                                emit: emitNothing)

            _lines[line].endState = new
            state = new

            if line >= minLine && new == old {
                break
            }
            line += 1
        }
    }

    // MARK: - Private (lexer)

    private func emitNothing(_ range: Range<Int>, _ role: KFunctionalColor) {
        // no-op（scan only）
    }

    // 1行（LFを含まない）を走査して span 生成＋行末状態を返す
    // - keywords=nil の場合は keyword 判定を行わない（scan用途）
    private func parseLine(lineRange: Range<Int>,
                           startState: KEndState,
                           keywords: [String]?,
                           emit: (Range<Int>, KFunctionalColor) -> Void) -> KEndState {
        let start = lineRange.lowerBound
        let end = lineRange.upperBound
        if start >= end { return startState }

        @inline(__always)
        func isStringPrefixLetter(_ b: UInt8) -> Bool {
            // rRuUbBfF
            return _stringPrefixLetters.contains(b)
        }

        @inline(__always)
        func isRawPrefix(_ b: UInt8) -> Bool {
            return b == UInt8(ascii: "r") || b == UInt8(ascii: "R")
        }

        @inline(__always)
        func stringPrefixInfo(before quoteIndex: Int, lineStart: Int) -> (tokenStart: Int, isRaw: Bool) {
            // quote直前の最大2文字までを prefix とみなす（fr / rf / br / rb 等）
            var tokenStart = quoteIndex
            var isRaw = false

            var consumed = 0
            var j = quoteIndex
            while j > lineStart && consumed < 2 {
                guard let b = storage.ascii(at: j - 1), isStringPrefixLetter(b) else { break }

                tokenStart = j - 1
                if isRawPrefix(b) { isRaw = true }

                j -= 1
                consumed += 1
            }

            // prefix のさらに前が識別子の一部なら誤検出なので無効化
            if tokenStart > lineStart {
                if isIdentifierPart(at: tokenStart - 1) {
                    return (tokenStart: quoteIndex, isRaw: false)
                }
            }

            return (tokenStart: tokenStart, isRaw: isRaw)
        }

        @inline(__always)
        func findClosingTriple(quote: UInt8, from: Int, lineStart: Int, isRaw: Bool) -> Int? {
            let delimiter = quote == FC.singleQuote ? "'''" : "\"\"\""
            var i = from
            while i + 2 < end,
                  let hit = storage.find(delimiter, in: i..<end, direction: .forward) {
                // 非rawでは直前の連続するバックスラッシュの数が奇数なら除外する。
                if !isRaw, hit.lowerBound > lineStart,
                   storage.ascii(at: hit.lowerBound - 1) == FC.backSlash {
                    let escapeRange = storage.skip(in: lineStart..<hit.lowerBound,
                                                   allowed: [FC.backSlash], includeNonASCII: false,
                                                   direction: .backward)
                    if ((escapeRange?.count ?? 0) & 1) == 1 {
                        i = hit.lowerBound + 1
                        continue
                    }
                }
                return hit.lowerBound
            }
            return nil
        }

        @inline(__always)
        func scanDigits(from index: Int, allowed: [UInt8]) -> Int {
            return storage.skip(in: index..<end, allowed: allowed,
                                includeNonASCII: false, direction: .forward)?.upperBound ?? index
        }

        @inline(__always)
        func scanExponent(from i0: Int) -> Int {
            // e/E[+/-]?digits
            let i = i0
            if i >= end { return i0 }

            let b = storage.ascii(at: i)
            if b != UInt8(ascii: "e") && b != UInt8(ascii: "E") { return i0 }

            var j = i + 1
            if j < end && (storage.ascii(at: j) == FC.plus || storage.ascii(at: j) == FC.minus) {
                j += 1
            }

            let beforeDigits = j
            j = scanDigits(from: j, allowed: _decimalDigits)
            if j == beforeDigits {
                return i0
            }
            return j
        }

        @inline(__always)
        func scanNumber(from i0: Int) -> Int {
            var i = i0

            // .123
            if storage.ascii(at: i) == FC.period {
                i += 1
                i = scanDigits(from: i, allowed: _decimalDigits)
                let exp = scanExponent(from: i)
                if exp != i { i = exp }
                return i
            }

            // 0x / 0b / 0o
            if storage.ascii(at: i) == UInt8(ascii: "0"), i + 1 < end,
               let prefix = storage.ascii(at: i + 1) {
                switch prefix {
                case UInt8(ascii: "x"), UInt8(ascii: "X"):
                    i += 2
                    i = scanDigits(from: i, allowed: _hexDigits)
                    return i
                case UInt8(ascii: "b"), UInt8(ascii: "B"):
                    i += 2
                    i = scanDigits(from: i, allowed: _binaryDigits)
                    return i
                case UInt8(ascii: "o"), UInt8(ascii: "O"):
                    i += 2
                    i = scanDigits(from: i, allowed: _octalDigits)
                    return i
                default:
                    break
                }
            }

            // 10 / 10.2 / 10e-3
            i = scanDigits(from: i, allowed: _decimalDigits)

            if i < end && storage.ascii(at: i) == FC.period {
                i += 1
                i = scanDigits(from: i, allowed: _decimalDigits)
            }

            let exp = scanExponent(from: i)
            if exp != i { i = exp }

            // 1j / 1J
            if i < end {
                let b = storage.ascii(at: i)
                if b == UInt8(ascii: "j") || b == UInt8(ascii: "J") {
                    i += 1
                }
            }

            return i
        }

        // --- ここから本体走査 ---

        var state = startState
        var i = start

        // startState がトリプルクォート継続中なら、まずそれを処理
        switch startState {
        case .inTripleSingle(let isRaw):
            if let close = findClosingTriple(quote: FC.singleQuote, from: i, lineStart: start, isRaw: isRaw) {
                emit(start..<(close + 3), .string)
                i = close + 3
                state = .neutral
            } else {
                emit(start..<end, .string)
                return startState
            }

        case .inTripleDouble(let isRaw):
            if let close = findClosingTriple(quote: FC.doubleQuote, from: i, lineStart: start, isRaw: isRaw) {
                emit(start..<(close + 3), .string)
                i = close + 3
                state = .neutral
            } else {
                emit(start..<end, .string)
                return startState
            }

        case .neutral:
            break
        }

        // 以降は neutral の前提で走査
        while i < end {
            let b = storage.ascii(at: i)

            if isSpaceOrTab(b) {
                skipSpaces(&i, end: end)
                continue
            }

            // コメント（文字列外のみ）
            if b == FC.numeric {
                emit(i..<end, .comment)
                break
            }

            // 文字列（' / "）
            if let quote = b, quote == FC.singleQuote || quote == FC.doubleQuote {
                let quoteIndex = i

                let prefix = stringPrefixInfo(before: quoteIndex, lineStart: start)
                let tokenStart = prefix.tokenStart
                let isRaw = prefix.isRaw

                // triple?
                if quoteIndex + 2 < end && storage.ascii(at: quoteIndex + 1) == quote && storage.ascii(at: quoteIndex + 2) == quote {
                    let contentStart = quoteIndex + 3
                    if let close = findClosingTriple(quote: quote, from: contentStart, lineStart: start, isRaw: isRaw) {
                        emit(tokenStart..<(close + 3), .string)
                        i = close + 3
                        continue
                    } else {
                        emit(tokenStart..<end, .string)
                        return (quote == FC.singleQuote)
                            ? .inTripleSingle(isRaw: isRaw)
                            : .inTripleDouble(isRaw: isRaw)
                    }
                } else {
                    // single-line quote（rawでない場合のみエスケープを処理）
                    if let close = storage.scan(in: (quoteIndex + 1)..<end, targets: [quote],
                                                escape: isRaw ? nil : FC.backSlash)?.index {
                        emit(tokenStart..<(close + 1), .string)
                        i = close + 1
                    } else {
                        // 行内で閉じていない → その行末まで文字列色（次行へは継続しない）
                        emit(tokenStart..<end, .string)
                        break
                    }
                    continue
                }
            }

            // 識別子（keyword判定）
            if b?.isIdentStartAZ_ ?? isNonASCII(at: i) {
                let startWord = i
                let endWord = skipIdentifier(from: i + 1, to: end)
                let wordRange = startWord..<endWord

                if let kw = keywords {
                    if matchesKeyword(in: wordRange, keywords: kw) {
                        emit(wordRange, .keyword)
                    }
                }

                i = endWord
                continue
            }

            // 数値
            if b?.isAsciiDigit == true || (b == FC.period && (i + 1) < end && storage.ascii(at: i + 1)?.isAsciiDigit == true) {
                let startNum = i
                let endNum = scanNumber(from: i)
                if endNum > startNum {
                    emit(startNum..<endNum, .number)
                    i = endNum
                    continue
                }
            }

            i += 1
        }

        return state
    }
}
