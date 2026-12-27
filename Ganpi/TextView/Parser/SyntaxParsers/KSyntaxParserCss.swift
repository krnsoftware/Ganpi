//
//  KSyntaxParserCss.swift
//
//  Ganpi - macOS Text Editor
//

import AppKit

final class KSyntaxParserCss: KSyntaxParser {

    private enum KEndState: Equatable {
        case neutral(braceDepth: Int)
        case inBlockComment(braceDepth: Int)
        case inSingleQuote(braceDepth: Int)
        case inDoubleQuote(braceDepth: Int)

        var braceDepth: Int {
            switch self {
            case .neutral(let d),
                 .inBlockComment(let d),
                 .inSingleQuote(let d),
                 .inDoubleQuote(let d):
                return d
            }
        }
    }

    private struct KLineInfo {
        var endState: KEndState
    }

    private var _lines: [KLineInfo] = []

    // @media / @supports / @container 判定用（定数は private let）
    private let _tokenAtMedia = "@media"
    private let _tokenAtSupports = "@supports"
    private let _tokenAtContainer = "@container"

    private let _spaces: [UInt8] = [FC.space, FC.tab]
    private let _identifierBytes: [UInt8] = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-".utf8)
    private let _declarationBytes: [UInt8] = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_- \t".utf8)
    private let _unitBytes: [UInt8] = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ%".utf8)
    private let _digits: [UInt8] = Array("0123456789".utf8)
    private let _hexDigits: [UInt8] = Array("0123456789abcdefABCDEF".utf8)
    private lazy var _keywordTexts: [String] = keywords.map { String(decoding: $0, as: UTF8.self) }

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .css)
    }

    override func ensureUpToDate(for range: Range<Int>) {
        if _lines.isEmpty {
            _ = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .neutral(braceDepth: 0)) }
            if _lines.isEmpty { return }
        }

        let plan = consumeRescanPlan(for: range)

        if plan.lineDelta != 0 {
            applyLineDelta(lines: &_lines,
                           spliceIndex: plan.spliceIndex,
                           lineDelta: plan.lineDelta) {
                KLineInfo(endState: .neutral(braceDepth: 0))
            }
        }

        let rebuilt = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .neutral(braceDepth: 0)) }
        if rebuilt { log("Line counts do not match.", from: self) }
        if _lines.isEmpty { return }

        var startLine = plan.startLine
        if plan.lineDelta != 0 {
            startLine = min(startLine, max(0, plan.spliceIndex - 1))
        }

        let maxLine = max(0, _lines.count - 1)
        startLine = max(0, min(startLine, maxLine))

        // 改行挿入/削除（lineDelta != 0）は後続の endState 連鎖が崩れるので、
        // 早期breakせず後方を必ず再スキャンする。
        var minLine = plan.minLine
        if plan.lineDelta != 0 {
            minLine = maxLine
        } else {
            minLine = max(0, min(minLine, maxLine))
        }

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

        let startState: KEndState = (lineIndex > 0) ? _lines[lineIndex - 1].endState : .neutral(braceDepth: 0)

        var spans: [KAttributedSpan] = []
        spans.reserveCapacity(16)

        @inline(__always)
        func emitSpan(_ tokenRange: Range<Int>, role: KFunctionalColor) {
            let clipped = tokenRange.clamped(to: paintRange)
            if clipped.isEmpty { return }
            spans.append(makeSpan(range: clipped, role: role))
        }

        _ = parseLine(lineRange: lineRange,
                      startState: startState,
                      paintKeywords: true,
                      emit: emitSpan)

        return spans
    }

    override func wordRange(at index: Int) -> Range<Int>? {
        let n = storage.count
        guard n > 0, index >= 0, index <= n else { return nil }

        var pos: Int? = nil
        if index < n, isCssIdentPart(at: index) || storage.ascii(at: index) == FC.at {
            pos = index
        }
        if pos == nil, index > 0,
           isCssIdentPart(at: index - 1) || storage.ascii(at: index - 1) == FC.at {
            pos = index - 1
        }
        guard let p = pos else { return nil }

        var left = storage.skip(in: 0..<p, allowed: _identifierBytes, includeNonASCII: true,
                                direction: .backward)?.lowerBound ?? p
        if left > 0, storage.ascii(at: left - 1) == FC.at {
            left -= 1
            guard left + 1 < n, isCssIdentStart(at: left + 1) else { return nil }
        } else if !isCssIdentStart(at: left) {
            return nil
        }

        let right = storage.skip(in: (p + 1)..<n, allowed: _identifierBytes,
                                 includeNonASCII: true, direction: .forward)?.upperBound ?? (p + 1)
        return left < right ? left..<right : nil
    }

    override func outline(in range: Range<Int>?) -> [KOutlineItem] {     // range is ignored for now.
        let n = storage.count
        if n == 0 { return [] }

        // endState を参照するため、全文を一度 up-to-date にしておく
        ensureUpToDate(for: 0..<n)
        if _lines.isEmpty { return [] }

        let lineCount = storage.hardLineCount
        if lineCount <= 0 { return [] }

        var items: [KOutlineItem] = []
        items.reserveCapacity(128)

        var line = 0
        while line < lineCount {
            let lineRange = storage.lineRange(atLineIndex: line)
            let startState: KEndState = (line > 0 && (line - 1) < _lines.count) ? _lines[line - 1].endState : .neutral(braceDepth: 0)
            let enteringDepth = startState.braceDepth

            // 1) 同一行に '{' があるケース
            if let braceIndex = firstOpenBraceIndex(in: lineRange, startState: startState, limit: nil) {
                if let nameRange = headerNameRangeFromSameLine(lineRange, braceIndex: braceIndex) {

                    // selector list の改行継続（末尾 ','）を拾う：
                    // 例: "body," の次行に "html {" が来るケース
                    var headerLines: [Int] = []
                    var prev = line - 1
                    while prev >= 0 {
                        let prevRange = storage.lineRange(atLineIndex: prev)
                        if let tr = trimmedRange(prevRange) {
                            // 空行でなければ対象。ただし "}" 単独行は無視。
                            if tr.count == 1, storage.ascii(at: tr.lowerBound) == FC.rightBrace {
                                prev -= 1
                                continue
                            }

                            // 末尾 ',' の行だけを selector list とみなして拾う
                            if storage.ascii(at: tr.upperBound - 1) == FC.comma {
                                headerLines.append(prev)
                                prev -= 1
                                continue
                            }
                        }
                        break
                    }

                    if !headerLines.isEmpty {
                        for h in headerLines.reversed() {
                            let hr = storage.lineRange(atLineIndex: h)
                            if let r = headerNameRangeFromWholeLine(hr) {
                                let k: KOutlineItem.Kind = isAtRule(r) ? .module : .class
                                items.append(KOutlineItem(kind: k, nameRange: r, level: enteringDepth, isSingleton: false))
                            }
                        }
                    }

                    let kind: KOutlineItem.Kind = isAtRule(nameRange) ? .module : .class
                    items.append(KOutlineItem(kind: kind, nameRange: nameRange, level: enteringDepth, isSingleton: false))

                } else {
                    // 2) '{' 単独行（前行の selector / @rule を拾う）
                    if let t = trimmedRange(lineRange),
                       t.count == 1,
                       storage.ascii(at: t.lowerBound) == FC.leftBrace {

                        var headerLines: [Int] = []
                        var prev = line - 1
                        while prev >= 0 {
                            let prevRange = storage.lineRange(atLineIndex: prev)
                            if let tr = trimmedRange(prevRange) {
                                // 空行でなければ採用（ただし閉じ brace のみ行は無視）
                                if tr.count == 1, storage.ascii(at: tr.lowerBound) == FC.rightBrace {
                                    prev -= 1
                                    continue
                                }
                                headerLines.append(prev)
                                // selector list 継続（末尾 ','）ならさらに上へ
                                if storage.ascii(at: tr.upperBound - 1) == FC.comma {
                                    prev -= 1
                                    continue
                                }
                                break
                            }
                            prev -= 1
                        }

                        if !headerLines.isEmpty {
                            // 上から順に追加（文書順）
                            for h in headerLines.reversed() {
                                let hr = storage.lineRange(atLineIndex: h)
                                if let nameRange = headerNameRangeFromWholeLine(hr) {
                                    let kind: KOutlineItem.Kind = isAtRule(nameRange) ? .module : .class
                                    items.append(KOutlineItem(kind: kind, nameRange: nameRange, level: enteringDepth, isSingleton: false))
                                }
                            }
                        }
                    }
                }
            }

            line += 1
        }

        return items
    }

    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        let n = storage.count
        if n == 0 { return (nil, nil) }

        let clamped = max(0, min(index, n))
        let safeIndex = min(clamped, max(0, n - 1))

        ensureUpToDate(for: safeIndex..<(safeIndex + 1))
        if _lines.isEmpty { return (nil, nil) }

        let lineIndex = storage.lineIndex(at: safeIndex)
        if lineIndex < 0 { return (nil, nil) }

        func nameString(_ r: Range<Int>) -> String {
            return storage.string(in: r).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // caret 行までの braceDepth を概算（行前半は _lines の endState を使う）
        let baseDepth: Int = (lineIndex > 0 && (lineIndex - 1) < _lines.count) ? _lines[lineIndex - 1].endState.braceDepth : 0

        // 行内で caret まで走査し、braceDepth を補正（文字列/コメント内の brace は無視）
        let lineRange = storage.lineRange(atLineIndex: lineIndex)
        let startState: KEndState = (lineIndex > 0 && (lineIndex - 1) < _lines.count) ? _lines[lineIndex - 1].endState : .neutral(braceDepth: 0)
        let limit = min(max(lineRange.lowerBound, safeIndex), lineRange.upperBound)

        var depthAtCaret = baseDepth

        // braceDepth のみを追い、文字列/コメントを避ける
        if let _ = firstOpenBraceIndex(in: lineRange, startState: startState, limit: limit) {
            // 同一行で '{' を跨いでいる可能性があるので、簡易スキャンで数える
            var i = lineRange.lowerBound
            var state = startState

            while i < limit {
                let b = storage.ascii(at: i)

                if case .inBlockComment = state {
                    if (i + 1) < limit, storage.ascii(at: i) == FC.asterisk, storage.ascii(at: i + 1) == FC.slash {
                        state = .neutral(braceDepth: depthAtCaret)
                        i += 2
                        continue
                    }
                    i += 1
                    continue
                }

                if b == FC.slash && (i + 1) < limit && storage.ascii(at: i + 1) == FC.asterisk {
                    state = .inBlockComment(braceDepth: depthAtCaret)
                    i += 2
                    continue
                }

                if case .inSingleQuote = state {
                    if b == FC.singleQuote && !isEscaped(at: i, lineStart: lineRange.lowerBound) {
                        state = .neutral(braceDepth: depthAtCaret)
                    }
                    i += 1
                    continue
                }

                if case .inDoubleQuote = state {
                    if b == FC.doubleQuote && !isEscaped(at: i, lineStart: lineRange.lowerBound) {
                        state = .neutral(braceDepth: depthAtCaret)
                    }
                    i += 1
                    continue
                }

                if b == FC.singleQuote {
                    state = .inSingleQuote(braceDepth: depthAtCaret)
                    i += 1
                    continue
                }
                if b == FC.doubleQuote {
                    state = .inDoubleQuote(braceDepth: depthAtCaret)
                    i += 1
                    continue
                }

                if b == FC.leftBrace { depthAtCaret += 1 }
                if b == FC.rightBrace { depthAtCaret = max(0, depthAtCaret - 1) }

                i += 1
            }
        }

        if depthAtCaret <= 0 { return (nil, nil) }

        let wantDepthForInner = depthAtCaret - 1

        var inner: String? = nil
        var outer: String? = nil

        // inner（selector）を探す：brace を開くヘッダで、@ で始まらないもの
        var foundInnerLine: Int? = nil
        var searchLine = lineIndex
        while searchLine >= 0 {
            let lr = storage.lineRange(atLineIndex: searchLine)
            let ss: KEndState = (searchLine > 0 && (searchLine - 1) < _lines.count) ? _lines[searchLine - 1].endState : .neutral(braceDepth: 0)
            let enteringDepth = ss.braceDepth

            let lim = (searchLine == lineIndex) ? limit : nil
            if enteringDepth == wantDepthForInner, let braceIndex = firstOpenBraceIndex(in: lr, startState: ss, limit: lim) {
                var nameRange: Range<Int>? = headerNameRangeFromSameLine(lr, braceIndex: braceIndex)

                if nameRange == nil {
                    if let t = trimmedRange(lr),
                       t.count == 1,
                       storage.ascii(at: t.lowerBound) == FC.leftBrace {
                        let prevLine = searchLine - 1
                        if prevLine >= 0 {
                            let pr = storage.lineRange(atLineIndex: prevLine)
                            nameRange = headerNameRangeFromWholeLine(pr)
                        }
                    }
                }

                if let nr = nameRange, !isAtRule(nr) {
                    inner = nameString(nr)
                    foundInnerLine = searchLine
                    break
                }
            }

            searchLine -= 1
        }

        // outer（@rule）を探す：inner が見つかった行（または caret 行）から上へ、最初の @ ヘッダ
        var searchOuterLine = foundInnerLine ?? lineIndex
        while searchOuterLine >= 0 {
            let lr = storage.lineRange(atLineIndex: searchOuterLine)
            let ss: KEndState = (searchOuterLine > 0 && (searchOuterLine - 1) < _lines.count) ? _lines[searchOuterLine - 1].endState : .neutral(braceDepth: 0)
            let enteringDepth = ss.braceDepth

            // inner ブロックより外側に限定
            if enteringDepth < depthAtCaret {
                let lim = (searchOuterLine == lineIndex) ? limit : nil
                if let braceIndex = firstOpenBraceIndex(in: lr, startState: ss, limit: lim) {
                    var nameRange: Range<Int>? = headerNameRangeFromSameLine(lr, braceIndex: braceIndex)

                    if nameRange == nil {
                        if let t = trimmedRange(lr),
                           t.count == 1,
                           storage.ascii(at: t.lowerBound) == FC.leftBrace {
                            let prevLine = searchOuterLine - 1
                            if prevLine >= 0 {
                                let pr = storage.lineRange(atLineIndex: prevLine)
                                nameRange = headerNameRangeFromWholeLine(pr)
                            }
                        }
                    }

                    if let nr = nameRange, isAtRule(nr) {
                        outer = nameString(nr)
                        break
                    }
                }
            }

            searchOuterLine -= 1
        }

        return (outer, inner)
    }



    // MARK: - Private

    private func scanFrom(line startLine: Int, minLine: Int) {
        let lineCount = storage.hardLineCount
        if lineCount <= 0 { return }
        if _lines.isEmpty { return }

        var line = max(0, min(startLine, lineCount - 1))

        var state: KEndState = {
            if line == 0 { return .neutral(braceDepth: 0) }
            let prev = line - 1
            if prev >= 0 && prev < _lines.count { return _lines[prev].endState }
            return .neutral(braceDepth: 0)
        }()

        while line < lineCount && line < _lines.count {
            let old = _lines[line].endState

            let lineRange = storage.lineRange(atLineIndex: line)
            let new = parseLine(lineRange: lineRange,
                                startState: state,
                                paintKeywords: false,
                                emit: emitNothing)

            _lines[line].endState = new
            state = new

            if line >= minLine && new == old {
                break
            }
            line += 1
        }
    }

    private func emitNothing(_ range: Range<Int>, _ role: KFunctionalColor) {
        // no-op（scan only）
    }

    private func skipSpaces(from start: Int, to end: Int) -> Int {
        storage.skip(in: start..<end, allowed: _spaces, includeNonASCII: false,
                     direction: .forward)?.upperBound ?? start
    }

    private func trimEnd(from start: Int, to end: Int) -> Int {
        storage.skip(in: start..<end, allowed: _spaces, includeNonASCII: false,
                     direction: .backward)?.lowerBound ?? end
    }

    private func trimmedRange(_ lineRange: Range<Int>) -> Range<Int>? {
        let start = skipSpaces(from: lineRange.lowerBound, to: lineRange.upperBound)
        let end = trimEnd(from: start, to: lineRange.upperBound)
        return start < end ? start..<end : nil
    }

    private func isEscaped(at index: Int, lineStart: Int) -> Bool {
        guard index > lineStart else { return false }
        let escapes = storage.skip(in: lineStart..<index, allowed: [FC.backSlash],
                                   includeNonASCII: false, direction: .backward)
        return ((escapes?.count ?? 0) & 1) == 1
    }

    private func blockCommentEnd(from start: Int, to end: Int) -> Int? {
        storage.find("*/", in: start..<end, direction: .forward)?.upperBound
    }

    private func quoteEnd(_ quote: UInt8, from start: Int, to end: Int) -> Int? {
        storage.scan(in: start..<end, targets: [quote], escape: FC.backSlash).map { $0.index + 1 }
    }

    private func firstOpenBraceIndex(in lineRange: Range<Int>, startState: KEndState, limit: Int?) -> Int? {
        let end = min(lineRange.upperBound, limit ?? lineRange.upperBound)
        var i = lineRange.lowerBound
        guard i < end else { return nil }

        switch startState {
        case .inBlockComment:
            guard let close = blockCommentEnd(from: i, to: end) else { return nil }
            i = close
        case .inSingleQuote:
            guard let close = quoteEnd(FC.singleQuote, from: i, to: end) else { return nil }
            i = close
        case .inDoubleQuote:
            guard let close = quoteEnd(FC.doubleQuote, from: i, to: end) else { return nil }
            i = close
        case .neutral:
            break
        }

        let targets = [FC.slash, FC.singleQuote, FC.doubleQuote, FC.leftBrace]
        while let hit = storage.scan(in: i..<end, targets: targets, escape: nil) {
            i = hit.index
            if hit.ascii == FC.leftBrace { return i }
            if hit.ascii == FC.slash {
                if i + 1 < end, storage.ascii(at: i + 1) == FC.asterisk {
                    guard let close = blockCommentEnd(from: i + 2, to: end) else { return nil }
                    i = close
                } else {
                    i += 1
                }
                continue
            }
            guard let close = quoteEnd(hit.ascii, from: i + 1, to: end) else { return nil }
            i = close
        }
        return nil
    }

    private func headerNameRangeFromSameLine(_ lineRange: Range<Int>, braceIndex: Int) -> Range<Int>? {
        guard let t = trimmedRange(lineRange) else { return nil }
        var end = min(braceIndex, t.upperBound)
        guard end > t.lowerBound else { return nil }

        end = trimEnd(from: t.lowerBound, to: end)
        if end > t.lowerBound, storage.ascii(at: end - 1) == FC.comma {
            end = trimEnd(from: t.lowerBound, to: end - 1)
        }
        return t.lowerBound < end ? t.lowerBound..<end : nil
    }

    private func headerNameRangeFromWholeLine(_ lineRange: Range<Int>) -> Range<Int>? {
        guard let t = trimmedRange(lineRange) else { return nil }
        if storage.ascii(at: t.upperBound - 1) == FC.comma {
            let end = trimEnd(from: t.lowerBound, to: t.upperBound - 1)
            return t.lowerBound < end ? t.lowerBound..<end : nil
        }
        return t
    }

    private func isAtRule(_ range: Range<Int>) -> Bool {
        storage.ascii(at: range.lowerBound) == FC.at
    }

    private func isCssIdentStart(at index: Int) -> Bool {
        if let b = storage.ascii(at: index) {
            return b.isAsciiAlpha || b == FC.underscore || b == FC.minus
        }
        return isCssIdentPart(at: index)
    }

    private func isCssIdentPart(at index: Int) -> Bool {
        if let b = storage.ascii(at: index) {
            return b.isAsciiAlpha || b.isAsciiDigit || b == FC.underscore || b == FC.minus
        }
        return storage.skip(in: index..<(index + 1), allowed: _identifierBytes,
                            includeNonASCII: true, direction: .forward)?.isEmpty == false
    }

    private func isDeclarationColon(lineStart: Int, colonIndex: Int) -> Bool {
        let range = lineStart..<colonIndex
        let semicolon = storage.find(";", in: range, direction: .backward)?.upperBound ?? lineStart
        let brace = storage.find("{", in: range, direction: .backward)?.upperBound ?? lineStart
        let segStart = max(semicolon, brace)

        // '(' 等を含む箇所は従来通り宣言としない。
        return storage.skip(in: segStart..<colonIndex, allowed: _declarationBytes,
                            includeNonASCII: true, direction: .forward)?.upperBound == colonIndex
    }

    private func propertyNameRange(lineStart: Int, colonIndex: Int) -> Range<Int>? {
        let right = trimEnd(from: lineStart, to: colonIndex)
        if right <= lineStart { return nil }

        let left = storage.skip(in: lineStart..<right, allowed: _identifierBytes,
                                includeNonASCII: true, direction: .backward)?.lowerBound ?? right
        if left >= right { return nil }
        if storage.ascii(at: left) == FC.minus && left + 1 >= right { return nil }
        return left..<right
    }

    private func detectAtRuleLineHead(lineStart: Int, lineEnd: Int) -> Int? {
        let i = skipSpaces(from: lineStart, to: lineEnd)
        return i < lineEnd && storage.ascii(at: i) == FC.at ? i : nil
    }

    private func isFeatureQueryAtRule(atIndex: Int, lineEnd: Int) -> Bool {
        for token in [_tokenAtMedia, _tokenAtSupports, _tokenAtContainer] {
            let end = atIndex + token.utf8.count
            if end <= lineEnd, storage.compare(atIndex..<end, with: token) == 0 { return true }
        }
        return false
    }

    private func paintFeatureQueryNames(lineStart: Int, lineEnd: Int,
                                       emit: (Range<Int>, KFunctionalColor) -> Void) {
        // 従来同様、括弧内の ident: を対象とする（文字列・コメントは区別しない）。
        var i = lineStart
        while let open = storage.scan(in: i..<lineEnd, targets: [FC.leftParen], escape: nil) {
            let start = open.index + 1
            i = start
            while i < lineEnd {
                guard let hit = storage.scan(in: i..<lineEnd, targets: [FC.colon, FC.rightParen],
                                             escape: nil) else {
                    i = lineEnd
                    break
                }
                i = hit.index + 1
                if hit.ascii == FC.rightParen { break }
                if let r = propertyNameRange(lineStart: start, colonIndex: hit.index) {
                    emit(r, .variable)
                }
            }
        }
    }

    private func matchesKeyword(in range: Range<Int>) -> Bool {
        // 基底クラスのキーワード表はUTF-8バイト順に整列済み。
        // 文字列実体を比較し、同じ二分探索を維持する。
        var lo = 0
        var hi = _keywordTexts.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            guard let cmp = storage.compare(range, with: _keywordTexts[mid]) else { return false }
            if cmp == 0 { return true }
            if cmp < 0 { hi = mid }
            else { lo = mid + 1 }
        }
        return false
    }

    private func parseLine(lineRange: Range<Int>,
                           startState: KEndState,
                           paintKeywords: Bool,
                           emit: (Range<Int>, KFunctionalColor) -> Void) -> KEndState {
        let start = lineRange.lowerBound
        let end = lineRange.upperBound
        if start >= end { return startState }

        @inline(__always)
        func scanIdentifier(from first: Int) -> Int {
            storage.skip(in: (first + 1)..<end, allowed: _identifierBytes, includeNonASCII: true,
                         direction: .forward)?.upperBound ?? (first + 1)
        }

        @inline(__always)
        func scanDigits(from first: Int) -> Int {
            storage.skip(in: first..<end, allowed: _digits, includeNonASCII: false,
                         direction: .forward)?.upperBound ?? first
        }

        @inline(__always)
        func scanNumberBody(from first: Int) -> Int {
            var i = first
            if storage.ascii(at: i) == FC.period {
                i += 1
            } else {
                i = scanDigits(from: i)
                if i < end, storage.ascii(at: i) == FC.period { i += 1 }
                else { return i }
            }
            return scanDigits(from: i)
        }

        @inline(__always)
        func scanUnit(from first: Int) -> Int {
            // 非ASCIIも従来の単位トークンの範囲に含める。
            storage.skip(in: first..<end, allowed: _unitBytes, includeNonASCII: true,
                         direction: .forward)?.upperBound ?? first
        }

        @inline(__always)
        func scanHex(afterSharp sharpIndex: Int) -> Int? {
            let first = sharpIndex + 1
            let limit = min(end, first + 9)
            let count = storage.skip(in: first..<limit, allowed: _hexDigits, includeNonASCII: false,
                                     direction: .forward)?.count ?? 0
            return [3, 4, 6, 8].contains(count) ? first + count : nil
        }

        var braceDepth = startState.braceDepth
        var i = start

        // 継続中の block comment / string
        switch startState {
        case .inBlockComment:
            guard let close = blockCommentEnd(from: i, to: end) else {
                emit(start..<end, .comment)
                return startState
            }
            emit(start..<close, .comment)
            i = close

        case .inSingleQuote, .inDoubleQuote:
            let quote: UInt8
            if case .inSingleQuote = startState { quote = FC.singleQuote }
            else { quote = FC.doubleQuote }
            guard let close = quoteEnd(quote, from: i, to: end) else {
                emit(start..<end, .string)
                return startState
            }
            emit(start..<close, .string)
            i = close

        case .neutral:
            break
        }

        // @media/@supports/@container の括弧内 ident: を feature として塗る。
        if let atIndex = detectAtRuleLineHead(lineStart: start, lineEnd: end),
           isFeatureQueryAtRule(atIndex: atIndex, lineEnd: end) {
            paintFeatureQueryNames(lineStart: start, lineEnd: end, emit: emit)
        }

        // 宣言ブロック内の最初のプロパティ名だけを文脈で塗る。
        if braceDepth > 0 {
            var c = i
            let targets = [FC.slash, FC.singleQuote, FC.doubleQuote, FC.colon]
            while let hit = storage.scan(in: c..<end, targets: targets, escape: nil) {
                c = hit.index
                if hit.ascii == FC.slash {
                    if c + 1 < end, storage.ascii(at: c + 1) == FC.asterisk { break }
                    c += 1
                    continue
                }
                if hit.ascii == FC.colon,
                   isDeclarationColon(lineStart: start, colonIndex: c),
                   let pr = propertyNameRange(lineStart: start, colonIndex: c) {
                    emit(pr, .variable)
                }
                break
            }
        }

        while i < end {
            let b = storage.ascii(at: i)

            if b == FC.slash && i + 1 < end && storage.ascii(at: i + 1) == FC.asterisk {
                guard let close = blockCommentEnd(from: i + 2, to: end) else {
                    emit(i..<end, .comment)
                    return .inBlockComment(braceDepth: braceDepth)
                }
                emit(i..<close, .comment)
                i = close
                continue
            }

            if let quote = b, quote == FC.singleQuote || quote == FC.doubleQuote {
                guard let close = quoteEnd(quote, from: i + 1, to: end) else {
                    emit(i..<end, .string)
                    return quote == FC.singleQuote ? .inSingleQuote(braceDepth: braceDepth) : .inDoubleQuote(braceDepth: braceDepth)
                }
                emit(i..<close, .string)
                i = close
                continue
            }

            if b == FC.leftBrace {
                braceDepth += 1
                i += 1
                continue
            }
            if b == FC.rightBrace {
                braceDepth = max(0, braceDepth - 1)
                i += 1
                continue
            }

            if b == FC.numeric, let hexEnd = scanHex(afterSharp: i) {
                emit(i..<hexEnd, .number)
                i = hexEnd
                continue
            }

            // unicode-range の "U+xxxx-xxxx" 等は数値として扱わない。
            if b == 85, i + 1 < end, storage.ascii(at: i + 1) == FC.plus {
                let targets = [FC.space, FC.tab, FC.comma, FC.semicolon, FC.rightParen]
                i = storage.scan(in: (i + 2)..<end, targets: targets, escape: nil)?.index ?? end
                continue
            }

            // -20px / -0.5rem などの先頭 '-' を数値として扱う。
            if b == FC.minus, i + 1 < end {
                let next = i + 1
                let nb = storage.ascii(at: next)
                if nb?.isAsciiDigit == true || (nb == FC.period && next + 1 < end &&
                                               storage.ascii(at: next + 1)?.isAsciiDigit == true) {
                    let numberEnd = scanUnit(from: scanNumberBody(from: next))
                    emit(i..<numberEnd, .number)
                    i = numberEnd
                    continue
                }
            }

            if b?.isAsciiDigit == true || (b == FC.period && i + 1 < end &&
                                          storage.ascii(at: i + 1)?.isAsciiDigit == true) {
                let numberEnd = scanUnit(from: scanNumberBody(from: i))
                emit(i..<numberEnd, .number)
                i = numberEnd
                continue
            }

            if b?.isAsciiAlpha == true || b == FC.underscore || b == FC.minus || b == nil {
                let r = storage.skip(in: i..<end, allowed: _identifierBytes,
                                     includeNonASCII: true, direction: .forward) ?? (i..<i)
                if !r.isEmpty {
                    if paintKeywords, matchesKeyword(in: r) { emit(r, .keyword) }
                    i = r.upperBound
                    continue
                }
            }

            if b == FC.at {
                let j = i + 1
                if j < end, isCssIdentStart(at: j) {
                    let identifierEnd = scanIdentifier(from: j)
                    let r = i..<identifierEnd
                    if paintKeywords, matchesKeyword(in: r) { emit(r, .keyword) }
                    i = identifierEnd
                    continue
                }
            }

            i += 1
        }

        return .neutral(braceDepth: braceDepth)
    }
}
