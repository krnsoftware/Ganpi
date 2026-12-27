//
//  KSyntaxParserSh.swift
//
//  Ganpi - macOS Text Editor
//
//  Created by KARINO Masatsugu for Ganpi Project,
//  with architectural assistance by Sebastian, his loyal AI butler.
//  All rights reserved.
//

import AppKit

final class KSyntaxParserSh: KSyntaxParser {
    
    // MARK: - Properties

    private let _tokenCase = "case"
    private let _tokenIn = "in"
    private let _identifierBytes = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_".utf8)
    private let _spaceBytes = [FC.space, FC.tab]
    private lazy var _keywordTexts = keywords.map { String(decoding: $0, as: UTF8.self) }

    // MARK: - Types

    private struct KHeredocEntry: Equatable {
        let label: [UInt8]
        let length: Int
        let allowLeadingTabs: Bool   // <<- の場合 true（行頭TABを許容）
    }

    private enum KCommandQuoteState: Equatable {
        case none
        case single
        case double
    }

    private enum KEndState: Equatable {
        case neutral
        case inCasePattern
        case inSingleQuote
        case inDoubleQuote
        case inHeredoc(queue: [KHeredocEntry], active: KHeredocEntry?)

        // $(...) が行を跨ぐための状態
        // depth はネスト数。quote は $(...) の中で継続している quote 状態（sed "..." など）を保持する。
        case inCommandSubstitution(depth: Int, quote: KCommandQuoteState)
    }

    private struct KLineInfo {
        var endState: KEndState
    }

    // MARK: - Properties

    private var _lines: [KLineInfo] = []

    // MARK: - Init

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .sh)
    }

    // MARK: - Override

    override func ensureUpToDate(for range: Range<Int>) {
        if _lines.isEmpty {
            let _ = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .neutral) }
            if _lines.isEmpty { return }
        }

        let plan = consumeRescanPlan(for: range)

        // 行数差分を反映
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
        guard range.count > 0 else { return [] }

        ensureUpToDate(for: range)

        let lineRange = storage.lineRange(contains: range)
        guard !lineRange.isEmpty else { return [] }

        let lineIndex = storage.lineIndex(at: lineRange.lowerBound)

        // ★重要：case/quote/$(...) は「数十行前の状態」に依存し得る。
        // 直前1行だけだと startState が neutral のままになり、対策が発火しない。
        if !_lines.isEmpty {
            let lookback = 200  // まずは安全側（重ければ 50/100 に落として可）
            let start = max(0, min(lineIndex - lookback, _lines.count - 1))
            let minLine = max(0, min(lineIndex, _lines.count - 1))
            scanFrom(line: start, minLine: minLine)
        }

        let startState: KEndState =
            (lineIndex > 0 && lineIndex - 1 < _lines.count) ? _lines[lineIndex - 1].endState : .neutral

        var spans: [KAttributedSpan] = []
        spans.reserveCapacity(8)

        _ = parseLine(lineRange: lineRange,
                      clampTo: range,
                      startState: startState,
                      collectSpans: true,
                      spans: &spans)

        return spans
    }
    
    override func wordRange(at index: Int) -> Range<Int>? {
        let n = storage.count
        guard index >= 0, index <= n, n > 0 else { return nil }

        var p: Int? = nil
        if index < n, isIdentifierPart(at: index) { p = index }
        if p == nil, index > 0, isIdentifierPart(at: index - 1) { p = index - 1 }
        guard let pos = p else { return nil }

        let left = storage.skip(in: 0..<pos, allowed: _identifierBytes,
                                includeNonASCII: true, direction: .backward)?.lowerBound ?? pos
        guard isIdentifierStart(at: left) else { return nil }
        let right = skipIdentifier(from: pos + 1, to: n)
        return left..<right
    }
    
    override func outline(in range: Range<Int>?) -> [KOutlineItem] {     // range is ignored for now.
        let n = storage.count
        if n == 0 { return [] }

        // endState を参照するため、全文を一度 up-to-date にしておく
        ensureUpToDate(for: 0..<n)

        let newlineIndices = storage.newlineIndices

        let functionToken = "function"

        var items: [KOutlineItem] = []
        items.reserveCapacity(128)

        func isKeywordBoundary(_ index: Int, end: Int) -> Bool {
            if index >= end { return true }
            return isSpaceOrTab(storage.ascii(at: index))
        }

        func parseIdentName(start: Int, end: Int) -> Range<Int>? {
            guard start < end, isIdentifierStart(at: start) else { return nil }
            return start..<skipIdentifier(from: start + 1, to: end)
        }

        func matchParenPair(_ i: inout Int, _ end: Int) -> Bool {
            // allow: "()" or "(   )" or " ( ) " etc
            skipSpaces(&i, end)
            if i >= end || storage.ascii(at: i) != FC.leftParen { return false }
            i += 1
            skipSpaces(&i, end)
            if i >= end || storage.ascii(at: i) != FC.rightParen { return false }
            i += 1
            return true
        }

        func hasBraceHereOrNextLine(after index0: Int, lineIndex: Int, lineEnd: Int) -> Bool {
            var i = index0
            skipSpaces(&i, lineEnd)
            if i < lineEnd && storage.ascii(at: i) == FC.leftBrace { return true }
            if i < lineEnd { return false } // other tokens exist on same line

            // next line: "{" alone (allow spaces + optional trailing comment)
            let nextLine = lineIndex + 1
            let lineCount = newlineIndices.count + 1
            if nextLine >= lineCount { return false }

            let nextStart = (nextLine == 0) ? 0 : (newlineIndices[nextLine - 1] + 1)
            let nextEnd = (nextLine < newlineIndices.count) ? newlineIndices[nextLine] : n

            var p = nextStart
            skipSpaces(&p, nextEnd)
            if p >= nextEnd || storage.ascii(at: p) != FC.leftBrace { return false }
            p += 1
            skipSpaces(&p, nextEnd)
            if p >= nextEnd { return true }
            // allow "{   # comment"
            if storage.ascii(at: p) == FC.numeric { return true }   // '#' is FC.numeric
            return false
        }

        let lineCount = newlineIndices.count + 1

        for lineIndex in 0..<lineCount {
            let lineStart = (lineIndex == 0) ? 0 : (newlineIndices[lineIndex - 1] + 1)
            let lineEnd = (lineIndex < newlineIndices.count) ? newlineIndices[lineIndex] : n
            if lineStart >= lineEnd { continue }

            let startState: KEndState = (lineIndex == 0) ? .neutral : _lines[lineIndex - 1].endState
            if startState != .neutral { continue }

            var i = lineStart
            skipSpaces(&i, lineEnd)
            if i >= lineEnd { continue }

            // comment line
            if storage.ascii(at: i) == FC.numeric { continue } // '#'

            // ---- pattern A: function NAME [()] [{ or nextline {] ----
            if matchesToken(functionToken, at: i, end: lineEnd),
               isKeywordBoundary(i + functionToken.count, end: lineEnd) {

                i += functionToken.count
                skipSpaces(&i, lineEnd)

                guard let nameRange = parseIdentName(start: i, end: lineEnd) else { continue }
                i = nameRange.upperBound

                var p = i
                _ = matchParenPair(&p, lineEnd) // optional "()"
                if hasBraceHereOrNextLine(after: p, lineIndex: lineIndex, lineEnd: lineEnd) {
                    items.append(KOutlineItem(kind: .method, nameRange: nameRange, level: 0, isSingleton: false))
                }
                continue
            }

            // ---- pattern B: NAME () [{ or nextline {] ----
            guard let nameRange = parseIdentName(start: i, end: lineEnd) else { continue }
            var p = nameRange.upperBound
            if !matchParenPair(&p, lineEnd) { continue }

            if hasBraceHereOrNextLine(after: p, lineIndex: lineIndex, lineEnd: lineEnd) {
                items.append(KOutlineItem(kind: .method, nameRange: nameRange, level: 0, isSingleton: false))
            }
        }

        return items
    }

    // MARK: - Scanning utilities

    private func isSpaceOrTab(_ byte: UInt8?) -> Bool {
        return byte == FC.space || byte == FC.tab
    }

    private func isNonASCII(at index: Int) -> Bool {
        guard index >= 0, index < storage.count else { return false }
        return storage.skip(in: index..<(index + 1), allowed: [],
                            includeNonASCII: true, direction: .forward)?.isEmpty == false
    }

    private func isIdentifierStart(at index: Int) -> Bool {
        if let byte = storage.ascii(at: index) { return byte.isIdentStartAZ_ }
        return isNonASCII(at: index)
    }

    private func isIdentifierPart(at index: Int) -> Bool {
        if let byte = storage.ascii(at: index) { return byte.isIdentPartAZ09_ }
        return isNonASCII(at: index)
    }

    private func skipIdentifier(from start: Int, to end: Int) -> Int {
        return storage.skip(in: start..<end, allowed: _identifierBytes,
                            includeNonASCII: true, direction: .forward)?.upperBound ?? start
    }

    private func skipSpaces(_ index: inout Int, _ end: Int) {
        index = storage.skip(in: index..<end, allowed: _spaceBytes,
                             includeNonASCII: false, direction: .forward)?.upperBound ?? index
    }

    private func matchesToken(_ token: String, at index: Int, end: Int) -> Bool {
        guard index >= 0, index + token.count <= end else { return false }
        return storage.compare(index..<(index + token.count), with: token) == 0
    }

    private func matchesKeyword(in range: Range<Int>) -> Bool {
        let catalog = _keywordTexts
        var lo = 0
        var hi = catalog.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            guard let cmp = storage.compare(range, with: catalog[mid]) else { return false }
            if cmp == 0 { return true }
            if cmp < 0 { hi = mid } else { lo = mid + 1 }
        }
        return false
    }

    // 既存の単行quoteスキップと同じくLFで停止する。
    private func quotedEnd(quote: UInt8, in range: Range<Int>, escape: UInt8?) -> Int? {
        guard !range.isEmpty, storage.ascii(at: range.lowerBound) == quote,
              let hit = storage.scan(in: (range.lowerBound + 1)..<range.upperBound,
                                     targets: [quote, FC.lf], escape: escape),
              hit.ascii == quote else { return nil }
        return hit.index + 1
    }

    // case pattern を最初のクォート外の ')' までスキップする。
    private func casePatternEndIndex(from start: Int, to end: Int) -> Int? {
        var i = start
        while i < end, let hit = storage.scan(in: i..<end,
                                             targets: [FC.numeric, FC.singleQuote, FC.doubleQuote, FC.rightParen],
                                             escape: FC.backSlash) {
            if hit.ascii == FC.numeric { return nil }
            if hit.ascii == FC.rightParen { return hit.index + 1 }

            let quote = hit.ascii
            guard let close = storage.scan(in: (hit.index + 1)..<end, targets: [quote],
                                           escape: quote == FC.singleQuote ? nil : FC.backSlash)?.index else { return nil }
            i = close + 1
        }
        return nil
    }

    // MARK: - Scanning

    private func scanFrom(line startLine: Int, minLine: Int) {
        if _lines.isEmpty { return }

        var state: KEndState = (startLine > 0) ? _lines[startLine - 1].endState : .neutral

        var line = startLine
        while line < _lines.count {
            let lineRange = storage.lineRange(atLineIndex: line)

            let old = _lines[line].endState
            let new = scanOneLine(lineRange: lineRange, startState: state)

            _lines[line].endState = new
            state = new

            if line >= minLine && new == old {
                break
            }

            line += 1
        }
    }

    private func scanOneLine(lineRange: Range<Int>, startState: KEndState) -> KEndState {
        if lineRange.isEmpty { return startState }

        switch startState {
        case .inHeredoc(let queue0, let active0):
            var queue = queue0
            var active = active0

            if active == nil, !queue.isEmpty {
                active = queue[0]
            }

            if let a = active {
                if isHeredocTerminatorLine(lineRange: lineRange, entry: a) {
                    if !queue.isEmpty { queue.removeFirst() }
                    active = nil

                    if queue.isEmpty {
                        return .neutral
                    } else {
                        return .inHeredoc(queue: queue, active: nil)
                    }
                }
                return .inHeredoc(queue: queue, active: active)
            }

            if queue.isEmpty { return .neutral }
            return .inHeredoc(queue: queue, active: nil)

        case .inCommandSubstitution(let depth, let quote):
            return scanLineForMultiLineState(lineRange: lineRange,
                                             startInSingleQuote: false,
                                             startInDoubleQuote: false,
                                             startInCommandSubstitution: (depth: depth, quote: quote),
                                             startInCasePattern: false)

        case .inSingleQuote:
            return scanLineForMultiLineState(lineRange: lineRange,
                                             startInSingleQuote: true,
                                             startInDoubleQuote: false,
                                             startInCommandSubstitution: nil,
                                             startInCasePattern: false)

        case .inDoubleQuote:
            return scanLineForMultiLineState(lineRange: lineRange,
                                             startInSingleQuote: false,
                                             startInDoubleQuote: true,
                                             startInCommandSubstitution: nil,
                                             startInCasePattern: false)

        case .inCasePattern:
            return scanLineForMultiLineState(lineRange: lineRange,
                                             startInSingleQuote: false,
                                             startInDoubleQuote: false,
                                             startInCommandSubstitution: nil,
                                             startInCasePattern: true)

        case .neutral:
            return scanLineForMultiLineState(lineRange: lineRange,
                                             startInSingleQuote: false,
                                             startInDoubleQuote: false,
                                             startInCommandSubstitution: nil,
                                             startInCasePattern: false)
        }
    }

    private func scanLineForMultiLineState(lineRange: Range<Int>,
                                           startInSingleQuote: Bool,
                                           startInDoubleQuote: Bool,
                                           startInCommandSubstitution: (depth: Int, quote: KCommandQuoteState)?,
                                           startInCasePattern: Bool) -> KEndState {
        let end = lineRange.upperBound

        var i = lineRange.lowerBound

        // case pattern 継続中：pattern は最初の ')' まで（esac まで維持しない）
        if startInCasePattern {
            return casePatternEndIndex(from: i, to: end) == nil ? .inCasePattern : .neutral
        }

        // $(...) 継続（行全体が command substitution の途中として扱う）
        if let cs = startInCommandSubstitution {
            let result = scanCommandSubstitutionStateInLine(startIndex: i, end: end, depth: cs.depth, quote: cs.quote)
            if result.depth == 0 {
                return .neutral
            } else {
                return .inCommandSubstitution(depth: result.depth, quote: result.quote)
            }
        }

        // 行頭がすでに quote 継続なら、この行で閉じを探す
        if startInSingleQuote {
            guard let close = storage.scan(in: i..<end, targets: [FC.singleQuote], escape: FC.backSlash)?.index else {
                return .inSingleQuote
            }
            i = close + 1
        } else if startInDoubleQuote {
            if let next = findClosingDoubleQuoteInContinuation(startIndex: i, end: end) {
                i = next
            } else {
                return .inDoubleQuote
            }
        }

        var sawCase = false
        var sawInAfterCase = false
        var sawRightParenAfterIn = false

        // case ... in を検出する（クォート・コメントを避ける）
        var j = i
        while j < end {
            let b = storage.ascii(at: j)
            if b == FC.numeric { break }

            // この走査では single quote 内はescape無し、double quote 内はescape有り。
            if let quote = b, quote == FC.singleQuote || quote == FC.doubleQuote {
                guard let close = storage.scan(in: (j + 1)..<end, targets: [quote],
                                               escape: quote == FC.singleQuote ? nil : FC.backSlash)?.index else { break }
                j = close + 1
                continue
            }

            if b == FC.backSlash {
                j = min(j + 2, end)
                continue
            }

            if isSpaceOrTab(b) {
                skipSpaces(&j, end)
                continue
            }

            // pattern の ')'（case ... in の同一行に来た場合）
            if b == FC.rightParen, sawInAfterCase {
                sawRightParenAfterIn = true
                j += 1
                continue
            }

            // 識別子
            if b?.isIdentStartAZ_ ?? isNonASCII(at: j) {
                let k = skipIdentifier(from: j + 1, to: end)

                // "case"
                if (k - j) == _tokenCase.count,
                   storage.compare(j..<k, with: _tokenCase) == 0 {
                    sawCase = true
                    j = k
                    continue
                }

                // "in"（case の後だけ）
                if sawCase, (k - j) == _tokenIn.count,
                   storage.compare(j..<k, with: _tokenIn) == 0 {
                    sawInAfterCase = true
                    j = k
                    continue
                }

                j = k
                continue
            }

            j += 1
        }

        // case ... in を検出したら pattern 状態に入る（ただし同一行で ')' まで出たなら入らない）
        if sawCase, sawInAfterCase, !sawRightParenAfterIn {
            return .inCasePattern
        }

        return .neutral
    }

    // MARK: - Coloring + endState (single pass for one visual line)

    @discardableResult
    private func parseLine(lineRange: Range<Int>,
                           clampTo requested: Range<Int>,
                           startState: KEndState,
                           collectSpans: Bool,
                           spans: inout [KAttributedSpan]) -> KEndState {

        let end = min(lineRange.upperBound, storage.count)
        var i = max(lineRange.lowerBound, 0)

        var pendingHeredocs: [KHeredocEntry] = []
        var nextStateFromCase: KEndState? = nil

        @inline(__always)
        func addSpan(_ r: Range<Int>, _ role: KFunctionalColor) {
            if !collectSpans { return }
            if r.isEmpty { return }

            let lower = max(r.lowerBound, requested.lowerBound)
            let upper = min(r.upperBound, requested.upperBound)
            if lower >= upper { return }

            spans.append(makeSpan(range: lower..<upper, role: role))
        }

        // heredoc 本文
        if case .inHeredoc(let queue0, let active0) = startState {
            var queue = queue0
            var active = active0

            if active == nil, !queue.isEmpty {
                active = queue[0]
            }

            addSpan(i..<end, .string)

            if let a = active {
                if isHeredocTerminatorLine(lineRange: i..<end, entry: a) {
                    if !queue.isEmpty { queue.removeFirst() }
                    active = nil
                    if queue.isEmpty {
                        return .neutral
                    } else {
                        return .inHeredoc(queue: queue, active: nil)
                    }
                }
                return .inHeredoc(queue: queue, active: active)
            }

            if queue.isEmpty { return .neutral }
            return .inHeredoc(queue: queue, active: nil)
        }
        
        // case pattern 中：パターン部は解析しない。
        // pattern は最初の ')' まで。')' を踏んだら以降を通常解析に戻す。
        if startState == .inCasePattern {
            let startIndex = i
            guard let next = casePatternEndIndex(from: i, to: end) else {
                addSpan(startIndex..<end, .base)
                return .inCasePattern
            }
            addSpan(startIndex..<next, .base)
            i = next
            if i >= end { return .neutral }
        }

        // $(...) 継続：parse 側は中身を深追いしないが、quote 継続は反映する
        if case .inCommandSubstitution(let depth, let quote) = startState {
            // sed " ... のように $(...) 内で quote が継続している場合は string 扱いにする
            if quote == .none {
                addSpan(i..<end, .variable)
            } else {
                addSpan(i..<end, .string)
            }

            // endState は scan 側のロジックで更新
            return scanLineForMultiLineState(lineRange: i..<end,
                                             startInSingleQuote: false,
                                             startInDoubleQuote: false,
                                             startInCommandSubstitution: (depth: depth, quote: quote),
                                             startInCasePattern: false)
        }

        // quote 継続：まず閉じまでを string として塗る
        if startState == .inSingleQuote {
            guard let close = storage.scan(in: i..<end, targets: [FC.singleQuote], escape: FC.backSlash)?.index else {
                addSpan(i..<end, .string)
                return .inSingleQuote
            }
            addSpan(i..<(close + 1), .string)
            i = close + 1
        } else if startState == .inDoubleQuote {
            if let next = findClosingDoubleQuoteInContinuation(startIndex: i, end: end) {
                addSpan(i..<next, .string)
                i = next
            } else {
                addSpan(i..<end, .string)
                return .inDoubleQuote
            }
        }

        // 残り走査
        while i < end {
            let b = storage.ascii(at: i)

            if isSpaceOrTab(b) {
                skipSpaces(&i, end)
                continue
            }

            // comment（クォート外）
            if b == FC.numeric {
                addSpan(i..<end, .comment)
                break
            }

            // $() / $(( ))：中身は走査しない（中の " に引っ張られない）
            if b == FC.dollar, (i + 1) < end, storage.ascii(at: i + 1) == FC.leftParen {

                // 1) $((...)) を優先（算術展開）
                if (i + 2) < end, storage.ascii(at: i + 2) == FC.leftParen {
                    if let nextIndex = skipArithmeticExpansionInLineSh(startingAtDollar: i, end: end) {
                        addSpan(i..<nextIndex, .variable)
                        i = nextIndex
                        continue
                    } else {
                        addSpan(i..<end, .variable)
                        // 多行は追わない（state も持たない）
                        return .neutral
                    }
                }

                // 2) $(...)（コマンド置換）
                if let nextIndex = skipCommandSubstitutionInLineSh(startingAtDollar: i, end: end) {
                    addSpan(i..<nextIndex, .variable)
                    i = nextIndex
                    continue
                } else {
                    // ★ここが重要：neutral に落とさず、inCommandSubstitution に入る
                    addSpan(i..<end, .variable)
                    if let st = startCommandSubstitutionStateInLine(dollarIndex: i, end: end) {
                        return .inCommandSubstitution(depth: st.depth, quote: st.quote)
                    } else {
                        return .inCommandSubstitution(depth: 1, quote: .none)
                    }
                }
            }
            
            // $'...'（ANSI-C quoting）を文字列として扱う
            if b == FC.dollar, (i + 1) < end, storage.ascii(at: i + 1) == FC.singleQuote {
                guard let next = quotedEnd(quote: FC.singleQuote, in: (i + 1)..<end,
                                           escape: FC.backSlash) else {
                    addSpan(i..<end, .string)
                    return .neutral
                }
                addSpan(i..<next, .string)   // $'...' 全体
                i = next
                continue
            }

            // single quote
            if b == FC.singleQuote {
                guard let next = quotedEnd(quote: FC.singleQuote, in: i..<end,
                                           escape: FC.backSlash) else {
                    addSpan(i..<end, .string)
                    return .inSingleQuote
                }
                addSpan(i..<next, .string)
                i = next
                continue
            }

            // double quote (Shell)
            if b == FC.doubleQuote {
                if let next = skipDoubleQuotedInLineSh(in: i..<end) {
                    addSpan(i..<next, .string)
                    i = next
                    continue
                } else {
                    addSpan(i..<end, .string)
                    return .inDoubleQuote
                }
            }

            // heredoc start
            if b == FC.lt, (i + 1) < end, storage.ascii(at: i + 1) == FC.lt {
                let (entry, nextIndex) = parseHeredocStart(lineRange: i..<end, at: i)
                if let e = entry { pendingHeredocs.append(e) }
                i = max(nextIndex, i + 2)
                continue
            }

            // variable（${...}, $NAME など）
            if b == FC.dollar {
                if let rr = scanVariableOrSubstitution(lineRange: i..<end, at: i) {
                    addSpan(rr, .variable)
                    i = rr.upperBound
                    continue
                }
            }

            // keyword
            if b?.isIdentStartAZ_ ?? isNonASCII(at: i) {
                let j = skipIdentifier(from: i + 1, to: end)
                let wordRange = i..<j
                if matchesKeyword(in: wordRange) {
                    addSpan(wordRange, .keyword)
                }
                // "case" を見たら、この行内に "in" があるか探す（簡易）
                if (j - i) == _tokenCase.count,
                   storage.compare(i..<j, with: _tokenCase) == 0 {

                    var p = j
                    while p < end {
                        if isIdentifierStart(at: p) {
                            let q = skipIdentifier(from: p + 1, to: end)

                            if (q - p) == _tokenIn.count,
                               storage.compare(p..<q, with: _tokenIn) == 0 {
                                nextStateFromCase = .inCasePattern
                                break
                            }

                            p = q
                            continue
                        }
                        p += 1
                    }
                }
                i = j
                continue
            }

            i += 1
        }

        if !pendingHeredocs.isEmpty {
            return .inHeredoc(queue: pendingHeredocs, active: nil)
        }
        
        if let s = nextStateFromCase {
            return s
        }
        
        return .neutral
    }
    
    // MARK: - Helpers (quote, sh)

    // ダブルクォート内を走査し、対応する " を見つけたらその次の index を返す。
    // Shell の $(...) を考慮し、$(...) 内の " では閉じない。
    // 見つからなければ nil（= 行内に閉じが無い）
    private func skipDoubleQuotedInLineSh(in range: Range<Int>) -> Int? {
        guard !range.isEmpty, storage.ascii(at: range.lowerBound) == FC.doubleQuote else { return nil }
        return closingDoubleQuote(from: range.lowerBound + 1, to: range.upperBound, skipBraceExpansion: false)
    }

    // ダブルクォート継続中は従来通り ${...} もスキップする。
    private func findClosingDoubleQuoteInContinuation(startIndex: Int, end: Int) -> Int? {
        return closingDoubleQuote(from: startIndex, to: end, skipBraceExpansion: true)
    }

    private func closingDoubleQuote(from start: Int, to end: Int, skipBraceExpansion: Bool) -> Int? {
        var i = start

        while i < end, let hit = storage.scan(in: i..<end, targets: [FC.doubleQuote, FC.dollar], escape: FC.backSlash) {
            i = hit.index
            if hit.ascii == FC.doubleQuote { return i + 1 }

            if skipBraceExpansion, i + 1 < end, storage.ascii(at: i + 1) == FC.leftBrace {
                guard let rr = scanVariableOrSubstitution(lineRange: i..<end, at: i) else { return nil }
                i = rr.upperBound
                continue
            }

            // $(...) / $((...)) の中のquoteは外側のquoteを閉じない。
            if i + 1 < end, storage.ascii(at: i + 1) == FC.leftParen {
                let next: Int?
                if i + 2 < end, storage.ascii(at: i + 2) == FC.leftParen {
                    next = skipArithmeticExpansionInLineSh(startingAtDollar: i, end: end)
                } else {
                    next = skipCommandSubstitutionInLineSh(startingAtDollar: i, end: end)
                }
                guard let next else { return nil }
                i = next
                continue
            }
            i += 1
        }
        return nil
    }

    // "$(" から始まる command substitution を、対応する ")" までスキップして次 index を返す。
    // 行内で閉じなければ nil。
    private func skipCommandSubstitutionInLineSh(startingAtDollar dollarIndex: Int, end: Int) -> Int? {

        // "$(" の前提
        if dollarIndex + 1 >= end { return nil }
        if storage.ascii(at: dollarIndex) != FC.dollar { return nil }
        if storage.ascii(at: dollarIndex + 1) != FC.leftParen { return nil }

        var depth = 1
        var i = dollarIndex + 2

        while i < end, let hit = storage.scan(in: i..<end,
                                             targets: [FC.singleQuote, FC.doubleQuote, FC.dollar, FC.rightParen],
                                             escape: FC.backSlash) {
            i = hit.index
            let b = hit.ascii

            // single quote: 次の ' まで（エスケープなし）
            if b == FC.singleQuote {
                guard let next = quotedEnd(quote: FC.singleQuote, in: i..<end, escape: nil) else { return nil }
                i = next
                continue
            }

            // double quote: Shell 仕様で " を探す（$(...) を考慮）
            if b == FC.doubleQuote {
                if let next = skipDoubleQuotedInLineSh(in: i..<end) {
                    i = next
                    continue
                } else {
                    return nil
                }
            }

            // ネストする $(...)
            if b == FC.dollar, i + 1 < end, storage.ascii(at: i + 1) == FC.leftParen {
                depth += 1
                i += 2
                continue
            }

            // 対応する ")"
            if b == FC.rightParen {
                depth -= 1
                i += 1
                if depth == 0 {
                    return i
                }
                continue
            }

            i += 1
        }

        return nil
    }
    
    // "$(( ... ))" を行内で閉じる範囲までスキップして次 index を返す。閉じなければ nil。
    private func skipArithmeticExpansionInLineSh(startingAtDollar dollarIndex: Int, end: Int) -> Int? {
        if dollarIndex + 2 >= end { return nil }
        if storage.ascii(at: dollarIndex) != FC.dollar { return nil }
        if storage.ascii(at: dollarIndex + 1) != FC.leftParen { return nil }
        if storage.ascii(at: dollarIndex + 2) != FC.leftParen { return nil }   // "$(("

        var depth = 1
        var i = dollarIndex + 3

        while i < end, let hit = storage.scan(in: i..<end,
                                             targets: [FC.singleQuote, FC.doubleQuote, FC.leftParen, FC.rightParen],
                                             escape: FC.backSlash) {
            i = hit.index
            let b = hit.ascii

            // 中の '...' / "..." は飛ばす（"..." では $(...) も考慮）
            if b == FC.singleQuote {
                guard let next = quotedEnd(quote: FC.singleQuote, in: i..<end, escape: FC.backSlash) else { return nil }
                i = next
                continue
            }
            if b == FC.doubleQuote {
                if let next = skipDoubleQuotedInLineSh(in: i..<end) { i = next; continue }
                return nil
            }

            // ネストする "((" は深さ+1
            if b == FC.leftParen, (i + 1) < end, storage.ascii(at: i + 1) == FC.leftParen {
                depth += 1
                i += 2
                continue
            }

            // 閉じる "))" は深さ-1、0になったら終了
            if b == FC.rightParen, (i + 1) < end, storage.ascii(at: i + 1) == FC.rightParen {
                depth -= 1
                i += 2
                if depth == 0 { return i }
                continue
            }

            i += 1
        }

        return nil
    }
    
    // command substitution 内を 1 行分走査し、(depth, quote) を更新して返す。
    // startIndex はこの行内の開始位置。
    // end に到達した時点の状態を返す（閉じ切っていれば depth == 0）。
    private func scanCommandSubstitutionStateInLine(startIndex: Int, end: Int, depth: Int, quote: KCommandQuoteState) -> (depth: Int, quote: KCommandQuoteState) {

        var d = depth
        var q = quote
        var i = startIndex

        while i < end {
            // quote 継続中
            if q == .single {
                guard let close = storage.scan(in: i..<end, targets: [FC.singleQuote], escape: nil)?.index else {
                    return (d, .single)
                }
                i = close + 1
                q = .none
                continue
            } else if q == .double {
                // " の中身位置(i)から閉じ " を探す（$(), $(( )), ${} も安全にスキップ）
                if let next = findClosingDoubleQuoteInContinuation(startIndex: i, end: end) {
                    i = next          // next は閉じ " の次
                    q = .none
                    continue
                } else {
                    return (d, .double)
                }
            }

            // コメント（command substitution 中でも # はここではコメント扱いにしない。必要なら後で検討）
            // ここでは何もしない。

            guard let hit = storage.scan(in: i..<end,
                                         targets: [FC.singleQuote, FC.doubleQuote, FC.dollar, FC.rightParen],
                                         escape: FC.backSlash) else { break }
            i = hit.index
            let b = hit.ascii

            // 新規 quote 開始
            if b == FC.singleQuote {
                q = .single
                i += 1
                continue
            }
            if b == FC.doubleQuote {
                q = .double
                i += 1
                continue
            }

            // ネストする $(...)
            if b == FC.dollar, (i + 1) < end, storage.ascii(at: i + 1) == FC.leftParen {
                d += 1
                i += 2
                continue
            }

            // 閉じ )
            if b == FC.rightParen {
                d -= 1
                i += 1
                if d <= 0 {
                    return (0, .none)
                }
                continue
            }

            i += 1
        }

        return (d, q)
    }

    // neutral の行内で "$(" を見つけたら開始し、この行末までの state を返す（depth>=1）。
    private func startCommandSubstitutionStateInLine(dollarIndex: Int, end: Int) -> (depth: Int, quote: KCommandQuoteState)? {
        if dollarIndex + 1 >= end { return nil }
        if storage.ascii(at: dollarIndex) != FC.dollar { return nil }
        if storage.ascii(at: dollarIndex + 1) != FC.leftParen { return nil }

        return scanCommandSubstitutionStateInLine(startIndex: dollarIndex + 2, end: end, depth: 1, quote: .none)
    }
    
    

    // MARK: - Helpers (heredoc)

    private func isHeredocTerminatorLine(lineRange: Range<Int>, entry: KHeredocEntry) -> Bool {
        let end = lineRange.upperBound
        var start = lineRange.lowerBound
        if entry.allowLeadingTabs {
            start = storage.skip(in: start..<end, allowed: [FC.tab],
                                 includeNonASCII: false, direction: .forward)?.upperBound ?? start
        }
        guard entry.length > 0, end - start == entry.length else { return false }
        return storage.compare(start..<end, with: String(decoding: entry.label, as: UTF8.self)) == 0
    }

    private func parseHeredocStart(lineRange: Range<Int>, at index: Int) -> (KHeredocEntry?, Int) {
        let end = lineRange.upperBound
        var i = index + 2
        var allowTabs = false

        if i < end, storage.ascii(at: i) == FC.minus {
            allowTabs = true
            i += 1
        }

        skipSpaces(&i, end)
        if i >= end { return (nil, i) }

        func entry(in range: Range<Int>) -> KHeredocEntry? {
            guard !range.isEmpty else { return nil }
            return KHeredocEntry(label: Array(storage.string(in: range).utf8),
                                 length: range.count, allowLeadingTabs: allowTabs)
        }

        // quoted delimiter（既存通りエスケープの解釈はしない）
        if let quote = storage.ascii(at: i), quote == FC.singleQuote || quote == FC.doubleQuote {
            let start = i + 1
            guard let hit = storage.scan(in: start..<end, targets: [quote], escape: nil) else {
                return (nil, end)
            }
            return (entry(in: start..<hit.index), hit.index + 1)
        }

        // unquoted delimiter：従来の区切り文字で停止。
        let stop = storage.scan(in: i..<end, targets: [FC.space, FC.tab, FC.semicolon, FC.pipe,
                                                       FC.ampersand, FC.lt, FC.gt, FC.leftParen, FC.rightParen],
                                escape: nil)?.index ?? end
        return (entry(in: i..<stop), stop)
    }

    // MARK: - Helpers (variable)

    func scanVariableOrSubstitution(lineRange: Range<Int>, at index: Int) -> Range<Int>? {
        let end = lineRange.upperBound

        if index >= end { return nil }
        if storage.ascii(at: index) != FC.dollar { return nil }

        let next = index + 1
        if next >= end { return index..<(index + 1) }

        let b = storage.ascii(at: next)

        // ${...}（Shell寄り：中の "..." / '...' / $() / $(( )) を飛ばしつつ最初の対応 } まで）
        if b == FC.leftBrace {
            var i = next + 1
            var braceDepth = 1

            while i < end, let hit = storage.scan(in: i..<end,
                                                  targets: [FC.singleQuote, FC.doubleQuote, FC.dollar, FC.rightBrace],
                                                  escape: FC.backSlash) {
                i = hit.index
                let c = hit.ascii

                // quote を飛ばす
                if c == FC.singleQuote {
                    guard let nextIndex = quotedEnd(quote: FC.singleQuote, in: i..<end,
                                                    escape: FC.backSlash) else { return index..<end }
                    i = nextIndex
                    continue
                }

                if c == FC.doubleQuote {
                    if let nextIndex = skipDoubleQuotedInLineSh(in: i..<end) {
                        i = nextIndex
                        continue
                    }
                    return index..<end
                }

                // $((...)) を優先
                if c == FC.dollar, (i + 1) < end, storage.ascii(at: i + 1) == FC.leftParen {
                    if (i + 2) < end, storage.ascii(at: i + 2) == FC.leftParen {
                        if let nextIndex = skipArithmeticExpansionInLineSh(startingAtDollar: i, end: end) {
                            i = nextIndex
                            continue
                        }
                        return index..<end
                    }
                    if let nextIndex = skipCommandSubstitutionInLineSh(startingAtDollar: i, end: end) {
                        i = nextIndex
                        continue
                    }
                    return index..<end
                }

                // ネストする ${...}（最低限 depth を追う）
                if c == FC.dollar, (i + 1) < end, storage.ascii(at: i + 1) == FC.leftBrace {
                    braceDepth += 1
                    i += 2
                    continue
                }

                // 閉じ }
                if c == FC.rightBrace {
                    braceDepth -= 1
                    i += 1
                    if braceDepth == 0 {
                        return index..<i
                    }
                    continue
                }

                i += 1
            }

            return index..<end
        }

        // $(...)（Shell 仕様：中の quote / ネストを考慮して閉じる ) まで）
        if b == FC.leftParen {
            if let nextIndex = skipCommandSubstitutionInLineSh(startingAtDollar: index, end: end) {
                return index..<nextIndex
            }
            return index..<end
        }

        // $NAME
        if isIdentifierStart(at: next) {
            return index..<skipIdentifier(from: next + 1, to: end)
        }

        return index..<(index + 1)
    }
}
