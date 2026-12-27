//
//  KSyntaxParserRuby.swift
//  Ganpi
//
//  Created by KARINO Masatugu,
//  with architectural assistance by Sebastian, his loyal AI butler.
//

import AppKit

final class KSyntaxParserRuby: KSyntaxParser {

    // MARK: - Types

    private struct KTextToken: Equatable {
        let bytes: [UInt8]
        let length: Int

        var text: String { String(decoding: bytes, as: UTF8.self) }
    }

    private enum KDelimiter: Equatable {
        case ascii(UInt8)
        case text(KTextToken)
    }

    private enum KSkipResult {
        case found(next: Int)
        case stopped(at: Int)
        case notFound
    }

    private enum KEndState: Equatable {
        case neutral
        case afterEnd
        case inMultiComment
        case inHeredoc(label: KTextToken, allowIndent: Bool)
        case inDoubleQuote
        case inSingleQuote
        case inRegexSlash(inClass: Int)
        case inRegexPercent(close: KDelimiter, allowNesting: Bool, depth: Int)
        case inPercentLiteral(close: KDelimiter, allowNesting: Bool, depth: Int)
    }



    private struct KLineInfo {
        var endState: KEndState
    }

    // MARK: - Properties

    private var _lines: [KLineInfo] = []
    private let _identifierBytes = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_".utf8)
    private let _constNameBytes = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_:".utf8)
    private let _alphaBytes = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)
    private let _lowercaseBytes = Array("abcdefghijklmnopqrstuvwxyz".utf8)
    private let _spaceBytes = [FC.space, FC.tab]
    private let _decimalDigits = Array("0123456789".utf8)
    private let _numberBytes = Array("0123456789_".utf8)
    private let _heredocLabelBytes = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_".utf8)
    private let _syntaxMarkers = [FC.numeric, FC.percent, FC.doubleQuote, FC.singleQuote, FC.slash, FC.lt]
    private lazy var _keywordTexts = keywords.map { String(decoding: $0, as: UTF8.self) }

    private let _commentBegin = "=begin"
    private let _commentEnd = "=end"
    private let _endDirective = "__END__"
    
    private let _regexStartKeywords: [String] = [
        "and",
        "case",
        "do",
        "elsif",
        "if",
        "in",
        "not",
        "or",
        "raise",
        "return",
        "then",
        "unless",
        "until",
        "when",
        "while",
    ]
    
    // percent literal type bytes
    // - string系: %q %Q %w %W %i %I %s %S %x %X
    // - regex系:  %r %R（こちらは既存の regex ルートで処理）
    private let _percentStringTypeBytes: [UInt8] = Array("qQwWiIsSxX".utf8)
    private let _percentRegexTypeBytes: [UInt8] = Array("rR".utf8)

    // “percent literal 全般”をスキップするための集合（誤検出防止に使う）
    private let _percentAllTypeBytes: [UInt8] = Array("qQwWiIsSxXrR".utf8)
    
    
    override var lineCommentPrefix: String? { return "#" }




    // MARK: - Init

    override init(storage: KTextStorageReadable, type: KSyntaxType = .ruby) {
        super.init(storage: storage, type: type)
    }

    // MARK: - Override

    override func ensureUpToDate(for range: Range<Int>) {
        if _lines.isEmpty {
            let _ = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .neutral) }
            if _lines.isEmpty { return }
        }

        let plan = consumeRescanPlan(for: range)

        // まず差分（改行増減）を splice で反映
        if plan.lineDelta != 0 {
            applyLineDelta(lines: &_lines,
                           spliceIndex: plan.spliceIndex,
                           lineDelta: plan.lineDelta) { KLineInfo(endState: .neutral) }
        }

        // 安全弁：それでも行数が合わなければ全再構築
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

    override func wordRange(at index: Int) -> Range<Int>? {
        let n = storage.count
        guard index >= 0, index <= n, n > 0 else { return nil }

        var p: Int? = nil
        if index < n, isIdentifierPart(at: index) || isSuffix(storage.ascii(at: index)) {
            p = index
        }
        if p == nil, index > 0,
           isIdentifierPart(at: index - 1) || isSuffix(storage.ascii(at: index - 1)) {
            p = index - 1
        }
        guard let pos = p else { return nil }

        var corePos = pos
        if isSuffix(storage.ascii(at: pos)) {
            guard pos > 0, isIdentifierPart(at: pos - 1) else { return nil }
            corePos = pos - 1
        }

        let left = storage.skip(in: 0..<corePos, allowed: _identifierBytes,
                                includeNonASCII: true, direction: .backward)?.lowerBound ?? corePos
        guard isIdentifierStart(at: left) else { return nil }
        var right = skipIdentifier(from: corePos + 1, to: n)
        if right < n, isSuffix(storage.ascii(at: right)) { right += 1 }
        return left..<right
    }


    override func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] {
        ensureUpToDate(for: range)
        if range.isEmpty { return [] }

        let lineIndex = storage.lineIndex(at: range.lowerBound)

        if lineIndex < 0 || lineIndex >= _lines.count { return [] }

        let lineRange = storage.lineRange(atLineIndex: lineIndex)
        let paintRange = range.clamped(to: lineRange)
        if paintRange.isEmpty { return [] }

        // 行頭状態（＝前行の endState）
        let startState: KEndState = (lineIndex > 0) ? _lines[lineIndex - 1].endState : .neutral

        // ディレクティブ行はそれ自体もコメント色にする
        // - "=begin" は neutral のときだけコメント色（文字列/正規表現/heredoc 内では無視）
        // - "=end"   は multi comment 中（前行 endState が inMultiComment）のときだけコメント色
        if startState == .neutral {
            if isLineHeadDirective(lineRange: lineRange, directive: _commentBegin) {
                return [makeSpan(range: paintRange, role: .comment)]
            }
            if isLineHeadDirective(lineRange: lineRange, directive: _endDirective) {
                return [makeSpan(range: paintRange, role: .comment)]
            }
        }
        if isLineHeadDirective(lineRange: lineRange, directive: _commentEnd) {
            if startState == .inMultiComment {
                return [makeSpan(range: paintRange, role: .comment)]
            }
        }

        switch startState {
        case .afterEnd:
            return [makeSpan(range: paintRange, role: .comment)]
            
        case .inMultiComment:
            return [makeSpan(range: paintRange, role: .comment)]
            
        case .inHeredoc:
            return [makeSpan(range: paintRange, role: .string)]
            
            
        case .inDoubleQuote:
            // 行頭から閉じ " まで（無ければ行末まで）
            if let closeIndex = storage.scan(in: lineRange, targets: [FC.doubleQuote], escape: FC.backSlash)?.index {
                var spans: [KAttributedSpan] = []

                // 行頭〜閉じ"（閉じ自身を含む）
                let firstStringRange = lineRange.lowerBound..<(closeIndex + 1)
                let paint1 = paintRange.clamped(to: firstStringRange)
                if !paint1.isEmpty {
                    spans.append(makeSpan(range: paint1, role: .string))
                }

                // 閉じた後の残り（コメントを追加し、comment手前までを次走査範囲にする）
                let restAll = (closeIndex + 1)..<lineRange.upperBound
                let rest = appendTrailingComment(spans: &spans,
                                                 rest: restAll,
                                                 paintRange: paintRange,
                                                 lineEnd: lineRange.upperBound)

                // この行の残りに、さらに複数行 " の開始があるならそこから行末まで
                if _lines[lineIndex].endState == .inDoubleQuote {
                    if let start = multiLineDoubleQuoteStartIndex(lineRange: rest) {
                        let secondStringRange = start..<lineRange.upperBound
                        let paint2 = paintRange.clamped(to: secondStringRange)
                        if !paint2.isEmpty {
                            spans.append(makeSpan(range: paint2, role: .string))
                        }
                    }
                }

                return spans
            }
            return [makeSpan(range: paintRange, role: .string)]

        case .inSingleQuote:
            // 行頭から閉じ ' まで（無ければ行末まで）
            if let closeIndex = storage.scan(in: lineRange, targets: [FC.singleQuote], escape: FC.backSlash)?.index {
                var spans: [KAttributedSpan] = []

                // 行頭〜閉じ'（閉じ自身を含む）
                let firstStringRange = lineRange.lowerBound..<(closeIndex + 1)
                let paint1 = paintRange.clamped(to: firstStringRange)
                if !paint1.isEmpty {
                    spans.append(makeSpan(range: paint1, role: .string))
                }

                // 閉じた後の残り
                let restAll = (closeIndex + 1)..<lineRange.upperBound
                let rest = appendTrailingComment(spans: &spans,
                                                 rest: restAll,
                                                 paintRange: paintRange,
                                                 lineEnd: lineRange.upperBound)

                // この行の残りに、さらに複数行 ' の開始があるならそこから行末まで
                if _lines[lineIndex].endState == .inSingleQuote {
                    if let start = multiLineSingleQuoteStartIndex(lineRange: rest) {
                        let secondStringRange = start..<lineRange.upperBound
                        let paint2 = paintRange.clamped(to: secondStringRange)
                        if !paint2.isEmpty {
                            spans.append(makeSpan(range: paint2, role: .string))
                        }
                    }
                }

                return spans
            }
            return [makeSpan(range: paintRange, role: .string)]
            
        case .inRegexSlash(let inClass):
            let r = scanRegexBodyInLine(startIndex: lineRange.lowerBound, in: lineRange, inClass: inClass)
            if !r.closed {
                return [makeSpan(range: paintRange, role: .string)]
            }

            var spans: [KAttributedSpan] = []

            let closeIndex = r.closeIndex ?? (r.nextIndex - 1)
            let firstRegexRange = lineRange.lowerBound..<(closeIndex + 1)
            let paint1 = paintRange.clamped(to: firstRegexRange)
            if !paint1.isEmpty {
                spans.append(makeSpan(range: paint1, role: .string))
            }

            let restAll = r.nextIndex..<lineRange.upperBound
            let rest = appendTrailingComment(spans: &spans,
                                             rest: restAll,
                                             paintRange: paintRange,
                                             lineEnd: lineRange.upperBound)

            // 同一行の残りに、さらに multi-line regex の開始があるならそこから行末まで
            if isInRegex(_lines[lineIndex].endState) {
                if let start = multiLineRegexSlashStartIndex(lineRange: rest) {
                    let secondRegexRange = start..<lineRange.upperBound
                    let paint2 = paintRange.clamped(to: secondRegexRange)
                    if !paint2.isEmpty {
                        spans.append(makeSpan(range: paint2, role: .string))
                    }
                }
            }

            return spans

        case .inRegexPercent(let close, let allowNesting, let depth):
            let r = scanPercentRegexBodyInLine(
                startIndex: lineRange.lowerBound,
                in: lineRange,
                close: close,
                allowNesting: allowNesting,
                depth: depth
            )
            if !r.closed {
                return [makeSpan(range: paintRange, role: .string)]
            }

            var spans: [KAttributedSpan] = []
            let closeIndex = r.closeIndex ?? (r.nextIndex - 1)
            let firstRange = lineRange.lowerBound..<(closeIndex + 1)
            let paint1 = paintRange.clamped(to: firstRange)
            if !paint1.isEmpty {
                spans.append(makeSpan(range: paint1, role: .string))
            }

            let restAll = r.nextIndex..<lineRange.upperBound
            let rest = appendTrailingComment(spans: &spans,
                                             rest: restAll,
                                             paintRange: paintRange,
                                             lineEnd: lineRange.upperBound)

            if isInRegex(_lines[lineIndex].endState) {
                if let start = multiLineRegexPercentStartIndex(lineRange: rest) {
                    let paint2 = paintRange.clamped(to: start..<lineRange.upperBound)
                    if !paint2.isEmpty {
                        spans.append(makeSpan(range: paint2, role: .string))
                    }
                }
            }

            return spans
            
        case .inPercentLiteral(let close, let allowNesting, let depth):
            let r = scanPercentLiteralBodyInLine(
                startIndex: lineRange.lowerBound,
                in: lineRange,
                close: close,
                allowNesting: allowNesting,
                depth: depth
            )
            if !r.closed {
                return [makeSpan(range: paintRange, role: .string)]
            }

            var spans: [KAttributedSpan] = []

            let closeIndex = r.closeIndex ?? (r.nextIndex - 1)
            let firstRange = lineRange.lowerBound..<(closeIndex + 1)
            let paint1 = paintRange.clamped(to: firstRange)
            if !paint1.isEmpty {
                spans.append(makeSpan(range: paint1, role: .string))
            }

            let restAll = r.nextIndex..<lineRange.upperBound
            let rest = appendTrailingComment(spans: &spans,
                                             rest: restAll,
                                             paintRange: paintRange,
                                             lineEnd: lineRange.upperBound)

            // 同一行の残りに、さらに multi-line percent literal の開始があるならそこから行末まで
            if case .inPercentLiteral = _lines[lineIndex].endState {
                if let start = multiLinePercentLiteralStartIndex(lineRange: rest) {
                    let paint2 = paintRange.clamped(to: start..<lineRange.upperBound)
                    if !paint2.isEmpty {
                        spans.append(makeSpan(range: paint2, role: .string))
                    }
                }
            }

            return spans
            
        case .neutral:
            // まず neutral 行の中の "..." / '...' / /.../ / %... / #comment を span 化
            var spans = neutralLineSpans(lineRange: lineRange, paintRange: paintRange)

            // heredoc の開始行なら、「<<...LABEL」部分だけ string 色で追加
            if case .inHeredoc = _lines[lineIndex].endState {
                if let introducerRange = heredocIntroducerRangeInLine(lineRange: lineRange) {
                    let paint = paintRange.clamped(to: introducerRange)
                    if !paint.isEmpty {
                        spans.append(makeSpan(range: paint, role: .string))
                    }
                }
            }

            return spans

        }
    }

    override func outline(in range: Range<Int>?) -> [KOutlineItem] {     // range is ignored for now.
        let n = storage.count
        if n == 0 { return [] }

        let newlineIndices = storage.newlineIndices

        let classToken = "class"
        let moduleToken = "module"
        let defToken = "def"

        var items: [KOutlineItem] = []
        items.reserveCapacity(128)

        func isKeywordBoundary(_ index: Int, end: Int) -> Bool {
            if index >= end { return true }
            let b = storage.ascii(at: index)
            return isSpaceOrTab(b)
        }

        func parseConstLikeName(start: Int, end: Int) -> Range<Int>? {
            let range = storage.skip(in: start..<end, allowed: _constNameBytes,
                                     includeNonASCII: true, direction: .forward)
            guard let range, !range.isEmpty else { return nil }
            return range
        }

        func parseMethodName(start: Int, end: Int) -> Range<Int>? {
            var i = start
            if i >= end { return nil }

            // special: [] / []=
            if storage.ascii(at: i) == FC.leftBracket {
                i += 1
                if i < end && storage.ascii(at: i) == FC.rightBracket {
                    i += 1
                    if i < end && storage.ascii(at: i) == FC.equals { i += 1 }
                    return start..<i
                }
                return nil
            }

            // regular: [A-Za-z_][A-Za-z0-9_]*[?!=]?
            if !isIdentifierStart(at: i) { return nil }
            i = skipIdentifier(from: i + 1, to: end)
            if i < end {
                let b = storage.ascii(at: i)
                if b == FC.question || b == FC.exclamation || b == FC.equals { i += 1 }
            }
            return start..<i
        }

        func parseDefNameRange(from i0: Int, end: Int) -> (Range<Int>?, Bool) {
            var i = i0
            skipSpaces(&i, end)
            if i >= end { return (nil, false) }

            // def self.foo / def self::foo
            let selfToken = "self"
            if matchesToken(selfToken, at: i, end: end) {
                var p = i + selfToken.count
                if p < end && storage.ascii(at: p) == FC.period {
                    p += 1
                    let r = parseMethodName(start: p, end: end)
                    return (r, true)
                }
                if p + 1 < end && storage.ascii(at: p) == FC.colon && storage.ascii(at: p + 1) == FC.colon {
                    p += 2
                    let r = parseMethodName(start: p, end: end)
                    return (r, true)
                }
                // "def self" only: treat as instance-ish (ignore)
                return (nil, true)
            }

            // def Klass.foo / def Klass::foo (rough detection)
            if storage.ascii(at: i)?.isAsciiUpper == true {
                if let ownerRange = parseConstLikeName(start: i, end: end) {
                    var p = ownerRange.upperBound
                    if p < end && storage.ascii(at: p) == FC.period {
                        p += 1
                        let r = parseMethodName(start: p, end: end)
                        return (r, true)
                    }
                    if p + 1 < end && storage.ascii(at: p) == FC.colon && storage.ascii(at: p + 1) == FC.colon {
                        p += 2
                        let r = parseMethodName(start: p, end: end)
                        return (r, true)
                    }
                }
            }

            // def foo
            let r = parseMethodName(start: i, end: end)
            return (r, false)
        }

        var lineStart = 0
        var lineIndex = 0

        func processLine(_ start: Int, _ end: Int) -> Bool {
            var i = start
            skipSpaces(&i, end)
            if i >= end { return true }

            // comment line
            if storage.ascii(at: i) == FC.numeric { return true }

            // __END__ directive (line-head)
            if matchesToken(_endDirective, at: i, end: end), isKeywordBoundary(i + _endDirective.count, end: end) {
                return false
            }

            // class
            if matchesToken(classToken, at: i, end: end), isKeywordBoundary(i + classToken.count, end: end) {
                var p = i + classToken.count
                skipSpaces(&p, end)

                if let nameRange = parseConstLikeName(start: p, end: end) {
                    items.append(KOutlineItem(kind: .class, nameRange: nameRange, level: 0, isSingleton: false))
                }
                return true
            }

            // module
            if matchesToken(moduleToken, at: i, end: end), isKeywordBoundary(i + moduleToken.count, end: end) {
                var p = i + moduleToken.count
                skipSpaces(&p, end)

                if let nameRange = parseConstLikeName(start: p, end: end) {
                    items.append(KOutlineItem(kind: .module, nameRange: nameRange, level: 0, isSingleton: false))
                }
                return true
            }

            // def
            if matchesToken(defToken, at: i, end: end), isKeywordBoundary(i + defToken.count, end: end) {
                let p = i + defToken.count
                let (nameRange, isSingleton) = parseDefNameRange(from: p, end: end)
                if let nameRange {
                    items.append(KOutlineItem(kind: .method, nameRange: nameRange, level: 1, isSingleton: isSingleton))
                }
                return true
            }

            return true
        }

        for lfIndex in newlineIndices {
            if !processLine(lineStart, lfIndex) { break }
            lineStart = lfIndex + 1
            lineIndex += 1
        }

        if lineStart < n {
            _ = processLine(lineStart, n)
        }

        return items
    }
    
    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        let n = storage.count
        if n == 0 { return (nil, nil) }

        let clamped = max(0, min(index, n))
        let ensureUpper = min(clamped + 1, n)
        if clamped < ensureUpper {
            ensureUpToDate(for: clamped..<ensureUpper)
        } else {
            // index == n の場合は末尾行として扱う
            ensureUpToDate(for: max(0, n - 1)..<n)
        }

        // caret が __END__ より後ろなら「範囲外」扱い
        let caretLine = storage.lineIndex(at: clamped)
        if caretLine > 0, caretLine - 1 < _lines.count {
            if _lines[caretLine - 1].endState == .afterEnd { return (nil, nil) }
        }

        let maxBackLines = 1000

        var outer: String? = nil   // class / module
        var inner: String? = nil   // method (#foo / .bar)

        func startsWithDef(at p: Int, end: Int) -> Bool {
            return matchesToken("def", at: p, end: end)
                && (p + 3 == end || isSpaceOrTab(storage.ascii(at: p + 3)))
        }

        func startsWithClass(at p: Int, end: Int) -> Bool {
            return matchesToken("class", at: p, end: end)
                && (p + 5 == end || isSpaceOrTab(storage.ascii(at: p + 5)))
        }

        func startsWithModule(at p: Int, end: Int) -> Bool {
            return matchesToken("module", at: p, end: end)
                && (p + 6 == end || isSpaceOrTab(storage.ascii(at: p + 6)))
        }

        func parseMethodName(afterDefAt p: Int, end: Int) -> String? {
            var q = p + 3
            skipSpaces(&q, end)
            if q >= end { return nil }

            // トークン末尾（空白 or '(' まで）
            let tokenStart = q
            let tokenEnd = storage.scan(in: q..<end, targets: [FC.space, FC.tab, FC.leftParen],
                                        escape: nil)?.index ?? end
            let lastPeriod = storage.find(".", in: tokenStart..<tokenEnd, direction: .backward)?.lowerBound
            if tokenStart >= tokenEnd { return nil }

            let nameStart: Int
            let isSingleton: Bool
            if let dot = lastPeriod, dot + 1 < tokenEnd {
                isSingleton = true
                nameStart = dot + 1
            } else {
                isSingleton = false
                nameStart = tokenStart
            }

            if nameStart >= tokenEnd { return nil }
            let name = storage.string(in: nameStart..<tokenEnd)
            return (isSingleton ? "." : "#") + name
        }

        func parseContainerName(afterKeywordAt p: Int, kwLen: Int, end: Int) -> String? {
            var q = p + kwLen
            skipSpaces(&q, end)
            if q >= end { return nil }

            let start = q
            q = storage.scan(in: q..<end, targets: [FC.space, FC.tab, FC.lt], escape: nil)?.index ?? end
            if start >= q { return nil }
            return storage.string(in: start..<q)
        }

        // 行単位で最大 1000 行だけ遡る
        var line = caretLine
        var scanned = 0
        while line >= 0 && scanned < maxBackLines && (outer == nil || inner == nil) {
            let startState: KEndState = {
                if line == 0 { return .neutral }
                let prev = line - 1
                if prev >= 0 && prev < _lines.count { return _lines[prev].endState }
                return .neutral
            }()

            if startState == .afterEnd {
                // __END__ 以降は Ruby としてはソースではない
                return (nil, nil)
            }

            if startState == .neutral {
                let lr = storage.lineRange(atLineIndex: line)
                let start = lr.lowerBound
                let end = lr.upperBound

                // 行頭の空白を飛ばしてから判定
                var p = start
                skipSpaces(&p, end)

                if p < end, storage.ascii(at: p) != FC.numeric {
                    if inner == nil, startsWithDef(at: p, end: end) {
                        inner = parseMethodName(afterDefAt: p, end: end)
                    } else if outer == nil {
                        if startsWithClass(at: p, end: end) {
                            outer = parseContainerName(afterKeywordAt: p, kwLen: 5, end: end)
                        } else if startsWithModule(at: p, end: end) {
                            outer = parseContainerName(afterKeywordAt: p, kwLen: 6, end: end)
                        }
                    }
                }
            }

            line -= 1
            scanned += 1
        }

        return (outer: outer, inner: inner)
    }

    

    
    // MARK: - Scanning utilities

    private func isSpaceOrTab(_ byte: UInt8?) -> Bool {
        return byte == FC.space || byte == FC.tab
    }

    private func isSuffix(_ byte: UInt8?) -> Bool {
        return byte == FC.question || byte == FC.exclamation || byte == FC.equals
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

    private func skipASCII(from start: Int, to end: Int, allowed: [UInt8]) -> Int {
        return storage.skip(in: start..<end, allowed: allowed,
                            includeNonASCII: false, direction: .forward)?.upperBound ?? start
    }

    private func skipSpaces(_ index: inout Int, _ end: Int) {
        index = skipASCII(from: index, to: end, allowed: _spaceBytes)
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

    private func textToken(in range: Range<Int>) -> KTextToken {
        return KTextToken(bytes: Array(storage.string(in: range).utf8), length: range.count)
    }

    private func delimiter(at index: Int) -> KDelimiter {
        if let byte = storage.ascii(at: index) { return .ascii(byte) }
        return .text(textToken(in: index..<(index + 1)))
    }

    private func findUnescapedText(_ token: KTextToken, from start: Int, to end: Int, lineStart: Int) -> Range<Int>? {
        var i = start
        while i < end, let hit = storage.find(token.text, in: i..<end, direction: .forward) {
            if !isEscaped(at: hit.lowerBound, from: lineStart) { return hit }
            i = hit.lowerBound + 1
        }
        return nil
    }

    private func skipQuotedInLine(for quote: UInt8, in range: Range<Int>) -> KSkipResult {
        guard !range.isEmpty, storage.ascii(at: range.lowerBound) == quote else { return .notFound }
        guard let hit = storage.scan(in: (range.lowerBound + 1)..<range.upperBound,
                                     targets: [quote, FC.lf], escape: FC.backSlash) else { return .notFound }
        return hit.ascii == FC.lf ? .stopped(at: hit.index) : .found(next: hit.index + 1)
    }

    private func skipDelimitedInLine(in range: Range<Int>, allowNesting: Bool, escape: UInt8?) -> KSkipResult {
        guard range.count > 1 else { return .notFound }
        let start = range.lowerBound + 1
        let end = range.upperBound
        switch delimiter(at: range.lowerBound) {
        case .text(let token):
            if let hit = findUnescapedText(token, from: start, to: end, lineStart: start) {
                return .found(next: hit.upperBound)
            }
            return .notFound

        case .ascii(let opener):
            let closer = FC.paired(of: opener) ?? opener
            let canNest = allowNesting && opener != closer
            let targets = canNest ? [closer, opener, FC.lf] : [closer, FC.lf]
            var i = start
            var depth = 1
            while i < end, let hit = storage.scan(in: i..<end, targets: targets, escape: escape) {
                if hit.ascii == FC.lf { return .stopped(at: hit.index) }
                if canNest && hit.ascii == opener {
                    depth += 1
                } else if hit.ascii == closer {
                    depth -= 1
                    if depth == 0 { return .found(next: hit.index + 1) }
                }
                i = hit.index + 1
            }
            return .notFound
        }
    }


    // MARK: - Line scan

    private func scanFrom(line startLine: Int, minLine: Int) {
        var state: KEndState = (startLine > 0) ? _lines[startLine - 1].endState : .neutral

        for line in startLine..<_lines.count {
            let lineRange = storage.lineRange(atLineIndex: line)

            let oldEndState = _lines[line].endState
            let newEndState = scanOneLine(lineRange: lineRange, startState: state)

            _lines[line].endState = newEndState
            state = newEndState

            // 連鎖が止まっても、minLine までは必ず走査する
            if oldEndState == newEndState && line >= minLine {
                break
            }
        }
    }


    private func scanOneLine(lineRange: Range<Int>, startState: KEndState) -> KEndState {
        switch startState {
        case .afterEnd:
            return .afterEnd

        case .inMultiComment:
            if isLineHeadDirective(lineRange: lineRange, directive: _commentEnd) {
                return .neutral
            }
            return .inMultiComment

        case .inHeredoc(let label, let allowIndent):
            if isHeredocTerminatorLine(lineRange: lineRange, label: label, allowIndent: allowIndent) {
                return .neutral
            }
            return .inHeredoc(label: label, allowIndent: allowIndent)

        case .inDoubleQuote:
            // 文字列継続中：この行で閉じた後も、同一行の残りに multi-line 開始がある可能性がある
            return scanLineForMultiLineState(lineRange: lineRange, startInDoubleQuote: true, startInSingleQuote: false)

        case .inSingleQuote:
            return scanLineForMultiLineState(lineRange: lineRange, startInDoubleQuote: false, startInSingleQuote: true)

        case .inRegexSlash(let inClass):
            return scanLineStartingInRegex(lineRange: lineRange, inClass: inClass)

        case .inRegexPercent(let close, let allowNesting, let depth):
            return scanLineStartingInPercentRegex(lineRange: lineRange, close: close, allowNesting: allowNesting, depth: depth)

        case .inPercentLiteral(let close, let allowNesting, let depth):
            return scanLineStartingInPercentLiteral(lineRange: lineRange, close: close, allowNesting: allowNesting, depth: depth)

        case .neutral:
            if isLineHeadDirective(lineRange: lineRange, directive: _endDirective) {
                return .afterEnd
            }
            if isLineHeadDirective(lineRange: lineRange, directive: _commentBegin) {
                return .inMultiComment
            }
            return scanLineForMultiLineState(lineRange: lineRange, startInDoubleQuote: false, startInSingleQuote: false)
        }
    }



    // MARK: - Multi comment helpers

    private func isLineHeadDirective(lineRange: Range<Int>, directive: String) -> Bool {
        if lineRange.isEmpty { return false }

        let head = lineRange.lowerBound
        let end = lineRange.upperBound

        // Ruby の =begin/=end は行頭（カラム0）前提：空白スキップ等はしない
        if !matchesToken(directive, at: head, end: end) { return false }

        let next = head + directive.count
        if next >= end { return true }

        let b = storage.ascii(at: next)
        return b == FC.space || b == FC.tab
    }


    // MARK: - Multi-line state scan (double-quote / heredoc)

    private func scanLineForMultiLineState(lineRange: Range<Int>, startInDoubleQuote: Bool, startInSingleQuote: Bool) -> KEndState {
        if lineRange.isEmpty {
            if startInSingleQuote { return .inSingleQuote }
            return startInDoubleQuote ? .inDoubleQuote : .neutral
        }


        let end = lineRange.upperBound

        var i = lineRange.lowerBound

        // 行頭が「すでに quote の中」なら、この行で閉じを探す
        if startInDoubleQuote || startInSingleQuote {
            let quote = startInDoubleQuote ? FC.doubleQuote : FC.singleQuote

            guard let close = storage.scan(in: i..<end, targets: [quote], escape: FC.backSlash)?.index else {
                return endState(for: quote)
            }
            i = close + 1
        }

        while i < end {
            guard let marker = storage.scan(in: i..<end, targets: _syntaxMarkers, escape: nil) else { break }
            i = marker.index
            let b = marker.ascii

            // # comment: 以降は無視
            if b == FC.numeric { // '#'
                break
            }
            
            // quote: 単行で閉じるなら飛ばす、閉じないなら複数行へ
            if b == FC.doubleQuote || b == FC.singleQuote {
                switch skipQuotedInLine(for: b, in: i..<end) {
                case .found(let next):
                    i = next
                    continue
                case .stopped(_):
                    return endState(for: b)
                case .notFound:
                    return endState(for: b)
                }
            }

            // %q/%Q/%w/%W/%i/%I/%s/%S/%x/%X/%r/%R
            // - 単行で閉じれば読み飛ばす
            // - 閉じなければ endState
            if b == FC.percent, i + 1 < end, let type = storage.ascii(at: i + 1) {

                // %r/%R : 正規表現（既存ルート）
                if _percentRegexTypeBytes.contains(type) {
                    let delimIndex = i + 2
                    if delimIndex >= end {
                        return .inRegexPercent(close: .ascii(FC.percent), allowNesting: false, depth: 1)
                    }

                    let info = percentDelimiterInfo(at: delimIndex)
                    let bodyStart = delimIndex + 1

                    let rr = scanPercentRegexBodyInLine(
                        startIndex: bodyStart,
                        in: bodyStart..<end,
                        close: info.close,
                        allowNesting: info.allowNesting,
                        depth: info.initialDepth
                    )

                    if rr.closed {
                        i = rr.nextIndex
                        continue
                    }
                    return .inRegexPercent(close: info.close, allowNesting: info.allowNesting, depth: rr.endDepth)
                }

                // %q/%Q/%w/%W/%i/%I/%s/%S/%x/%X : 文字列系（新ルート）
                if _percentStringTypeBytes.contains(type) {
                    let delimIndex = i + 2
                    if delimIndex >= end {
                        return .inPercentLiteral(close: .ascii(FC.percent), allowNesting: false, depth: 1)
                    }

                    let info = percentDelimiterInfo(at: delimIndex)
                    let bodyStart = delimIndex + 1

                    let rr = scanPercentLiteralBodyInLine(
                        startIndex: bodyStart,
                        in: bodyStart..<end,
                        close: info.close,
                        allowNesting: info.allowNesting,
                        depth: info.initialDepth
                    )

                    if rr.closed {
                        i = rr.nextIndex
                        continue
                    }
                    return .inPercentLiteral(close: info.close, allowNesting: info.allowNesting, depth: rr.endDepth)
                }
            }

            
            // /regex/ : 除算と区別できる場合のみ開始扱いする
            if b == FC.slash {
                if isRegexLikelyAfterSlash(slashIndex: i, in: lineRange) {
                    let rx = scanRegexLiteralInLine(slashIndex: i, in: lineRange)
                    if rx.closed {
                        i = rx.nextIndex
                        continue
                    } else {
                        return .inRegexSlash(inClass: rx.endInClass)
                    }
                }
            }

            // heredoc start candidate（クォート/正規表現/コメント外のみ）
            if b == FC.lt, i + 1 < end, storage.ascii(at: i + 1) == FC.lt {
                if let hd = parseHeredocAtIntroducer(introducerStart: i, in: lineRange) {
                    return .inHeredoc(label: hd.label, allowIndent: hd.allowIndent)
                }
            }

            i += 1
        }

        return .neutral
    }
    
    private func scanLineStartingInRegex(lineRange: Range<Int>, inClass: Int) -> KEndState {
        if lineRange.isEmpty { return .inRegexSlash(inClass: inClass) }

        let r = scanRegexBodyInLine(startIndex: lineRange.lowerBound, in: lineRange, inClass: inClass)

        if !r.closed {
            return .inRegexSlash(inClass: r.endInClass)
        }

        let rest = r.nextIndex..<lineRange.upperBound
        if rest.isEmpty { return .neutral }

        // 同一行の残りに、さらに複数行要素が始まる可能性があるので通常スキャンへ
        return scanLineForMultiLineState(lineRange: rest, startInDoubleQuote: false, startInSingleQuote: false)
    }
    
    private func scanLineStartingInPercentRegex(lineRange: Range<Int>, close: KDelimiter, allowNesting: Bool, depth: Int) -> KEndState {
        if lineRange.isEmpty { return .inRegexPercent(close: close, allowNesting: allowNesting, depth: depth) }

        let r = scanPercentRegexBodyInLine(startIndex: lineRange.lowerBound, in: lineRange, close: close, allowNesting: allowNesting, depth: depth)

        if !r.closed {
            return .inRegexPercent(close: close, allowNesting: allowNesting, depth: r.endDepth)
        }

        let rest = r.nextIndex..<lineRange.upperBound
        if rest.isEmpty { return .neutral }

        return scanLineForMultiLineState(lineRange: rest, startInDoubleQuote: false, startInSingleQuote: false)
    }
    
    private func scanLineStartingInPercentLiteral(lineRange: Range<Int>, close: KDelimiter, allowNesting: Bool, depth: Int) -> KEndState {
        if lineRange.isEmpty { return .inPercentLiteral(close: close, allowNesting: allowNesting, depth: depth) }

        let r = scanPercentLiteralBodyInLine(startIndex: lineRange.lowerBound, in: lineRange, close: close, allowNesting: allowNesting, depth: depth)

        if !r.closed {
            return .inPercentLiteral(close: close, allowNesting: allowNesting, depth: r.endDepth)
        }

        let rest = r.nextIndex..<lineRange.upperBound
        if rest.isEmpty { return .neutral }

        return scanLineForMultiLineState(lineRange: rest, startInDoubleQuote: false, startInSingleQuote: false)
    }


    
    // MARK: - Quote helpers

    private func endState(for quote: UInt8) -> KEndState {
        quote == FC.doubleQuote ? .inDoubleQuote : .inSingleQuote
    }

    

    // neutral 行内で「閉じない quote の開始位置」を探す（見つかったらその index を返す）
    // - # 以降は無視
    // - 反対側 quote が「閉じない」場合は、この行の状態が矛盾するので nil
    private func multiLineQuoteStartIndex(lineRange: Range<Int>, quote: UInt8) -> Int? {
        if lineRange.isEmpty { return nil }

        let end = lineRange.upperBound

        var i = lineRange.lowerBound
        while i < end {
            guard let marker = storage.scan(in: i..<end, targets: _syntaxMarkers, escape: nil) else { break }
            i = marker.index
            let b = marker.ascii

            if b == FC.numeric { // '#'
                break
            }

            // %q/%Q/%w/%W/%i/%I/%s/%S/%x/%X/%r/%R は飛ばす（中の quote を拾わない）
            if b == FC.percent, i + 1 < end, let type = storage.ascii(at: i + 1) {
                if _percentAllTypeBytes.contains(type) {
                    let openerIndex = i + 2
                    if openerIndex < end {
                        switch skipDelimitedInLine(in: openerIndex..<end, allowNesting: true, escape: FC.backSlash) {
                        case .found(let next):
                            i = next
                            continue
                        case .stopped, .notFound:
                            return nil
                        }
                    }
                    return nil
                }
            }


            // quote
            if b == FC.doubleQuote || b == FC.singleQuote {
                if b == quote {
                    // 対象 quote：閉じないなら開始位置
                    switch skipQuotedInLine(for: quote, in: i..<end) {
                    case .found(let next):
                        i = next
                        continue
                    case .stopped(_), .notFound:
                        return i
                    }
                } else {
                    // 反対 quote：閉じないなら矛盾なので nil
                    switch skipQuotedInLine(for: b, in: i..<end) {
                    case .found(let next):
                        i = next
                        continue
                    case .stopped(_), .notFound:
                        return nil
                    }
                }
            }

            i += 1
        }

        return nil
    }

    private func multiLineDoubleQuoteStartIndex(lineRange: Range<Int>) -> Int? {
        multiLineQuoteStartIndex(lineRange: lineRange, quote: FC.doubleQuote)
    }

    private func multiLineSingleQuoteStartIndex(lineRange: Range<Int>) -> Int? {
        multiLineQuoteStartIndex(lineRange: lineRange, quote: FC.singleQuote)
    }
    
    private func commentStartIndexInLine(lineRange: Range<Int>) -> Int? {
        if lineRange.isEmpty { return nil }

        let end = lineRange.upperBound
        var i = lineRange.lowerBound

        while i < end {
            guard let marker = storage.scan(in: i..<end, targets: _syntaxMarkers, escape: nil) else { break }
            i = marker.index
            let b = marker.ascii

            // '#' 以降はコメント
            if b == FC.numeric { // '#'
                return i
            }

            // %... は飛ばす（中の # を拾わない）
            if b == FC.percent, i + 1 < end, let type = storage.ascii(at: i + 1) {
                if _percentAllTypeBytes.contains(type) {
                    let delimIndex = i + 2
                    if delimIndex >= end { return nil }

                    switch skipDelimitedInLine(in: delimIndex..<end, allowNesting: true, escape: FC.backSlash) {
                    case .found(let next):
                        i = next
                        continue
                    case .stopped, .notFound:
                        return nil
                    }
                }
            }

            // quote は飛ばす（中の # を拾わない）
            if b == FC.doubleQuote || b == FC.singleQuote {
                switch skipQuotedInLine(for: b, in: i..<end) {
                case .found(let next):
                    i = next
                    continue
                case .stopped, .notFound:
                    return nil
                }
            }

            // /regex/ は飛ばす（中の # を拾わない）
            if b == FC.slash, isRegexLikelyAfterSlash(slashIndex: i, in: lineRange) {
                let rx = scanRegexLiteralInLine(slashIndex: i, in: lineRange)
                if rx.closed {
                    i = rx.nextIndex
                    continue
                }
                return nil
            }

            i += 1
        }

        return nil
    }
    
    private func appendTrailingComment(spans: inout [KAttributedSpan],
                                       rest: Range<Int>,
                                       paintRange: Range<Int>,
                                       lineEnd: Int) -> Range<Int> {
        if rest.isEmpty { return rest }

        if let commentStart = commentStartIndexInLine(lineRange: rest) {
            let commentRange = commentStart..<lineEnd
            let paintC = paintRange.clamped(to: commentRange)
            if !paintC.isEmpty {
                spans.append(makeSpan(range: paintC, role: .comment))
            }
            return rest.lowerBound..<commentStart
        }
        return rest
    }



    // MARK: - Regex helpers
    
    private func isInRegex(_ state: KEndState) -> Bool {
        switch state {
        case .inRegexSlash: return true
        case .inRegexPercent: return true
        default: return false
        }
    }
    
    private func percentDelimiterInfo(at index: Int) -> (close: KDelimiter, allowNesting: Bool, initialDepth: Int) {
        let opener = delimiter(at: index)
        guard case .ascii(let byte) = opener else { return (opener, false, 1) }
        switch byte {
        case FC.leftParen:   return (.ascii(FC.rightParen), true, 1)
        case FC.leftBracket: return (.ascii(FC.rightBracket), true, 1)
        case FC.leftBrace:   return (.ascii(FC.rightBrace), true, 1)
        case FC.lt:          return (.ascii(FC.gt), true, 1)
        default:             return (opener, false, 1)
        }
    }

    private func isRegexLikelyAfterSlash(slashIndex: Int, in lineRange: Range<Int>) -> Bool {
        let left = storage.skip(in: lineRange.lowerBound..<slashIndex, allowed: _spaceBytes,
                                includeNonASCII: false, direction: .backward)?.lowerBound ?? slashIndex
        if left == lineRange.lowerBound { return true }
        let j = left - 1
        let prev = storage.ascii(at: j)

        // 従来の英小文字の連続範囲。非ASCIIは境界判定に含めるがkeyword照合は実体で行う。
        if prev?.isAsciiLower == true || isNonASCII(at: j) {
            let wordRange = storage.skip(in: lineRange.lowerBound..<(j + 1), allowed: _lowercaseBytes,
                                         includeNonASCII: true, direction: .backward) ?? (j..<(j + 1))
            if matchesKeyword(in: wordRange, keywords: _regexStartKeywords) { return true }
        }

        if prev == FC.period { return false }
        if isIdentifierPart(at: j) { return false }
        if prev == FC.rightParen || prev == FC.rightBracket || prev == FC.rightBrace { return false }

        // その他の記号は従来通りregex寄り。
        return true
    }

    private func isEscaped(at index: Int, from lineStart: Int) -> Bool {
        guard index > lineStart, storage.ascii(at: index - 1) == FC.backSlash else { return false }
        let range = storage.skip(in: lineStart..<index, allowed: [FC.backSlash],
                                 includeNonASCII: false, direction: .backward)
        return ((range?.count ?? 0) & 1) == 1
    }

    // opener '/' を含む（/.../flags）
    private func scanRegexLiteralInLine(slashIndex: Int, in lineRange: Range<Int>) -> (closed: Bool, nextIndex: Int, endInClass: Int) {
        let result = scanRegexBodyInLine(startIndex: slashIndex + 1, in: lineRange, inClass: 0)
        return (result.closed, result.nextIndex, result.endInClass)
    }

    // opener を含まない（前行から継続している regex 本体）
    private func scanRegexBodyInLine(startIndex: Int, in lineRange: Range<Int>, inClass: Int) -> (closed: Bool, closeIndex: Int?, nextIndex: Int, endInClass: Int) {
        let end = lineRange.upperBound
        var i = startIndex
        var cls = inClass

        while i < end, let hit = storage.scan(in: i..<end,
                                             targets: [FC.leftBracket, FC.rightBracket, FC.slash],
                                             escape: FC.backSlash) {
            i = hit.index + 1
            if hit.ascii == FC.leftBracket {
                cls += 1
            } else if hit.ascii == FC.rightBracket {
                if cls > 0 { cls -= 1 }
            } else if cls == 0 {
                i = skipASCII(from: i, to: end, allowed: _alphaBytes)
                return (true, hit.index, i, 0)
            }
        }
        return (false, nil, end, cls)
    }

    private func scanPercentLiteralBodyInLine(
        startIndex: Int,
        in lineRange: Range<Int>,
        close: KDelimiter,
        allowNesting: Bool,
        depth: Int
    ) -> (closed: Bool, closeIndex: Int?, nextIndex: Int, endDepth: Int) {
        return scanPercentBodyInLine(startIndex: startIndex, in: lineRange, close: close,
                                     allowNesting: allowNesting, depth: depth, regex: false)
    }

    private func scanPercentRegexBodyInLine(
        startIndex: Int,
        in lineRange: Range<Int>,
        close: KDelimiter,
        allowNesting: Bool,
        depth: Int
    ) -> (closed: Bool, closeIndex: Int?, nextIndex: Int, endDepth: Int) {
        return scanPercentBodyInLine(startIndex: startIndex, in: lineRange, close: close,
                                     allowNesting: allowNesting, depth: depth, regex: true)
    }

    private func scanPercentBodyInLine(
        startIndex: Int,
        in lineRange: Range<Int>,
        close: KDelimiter,
        allowNesting: Bool,
        depth: Int,
        regex: Bool
    ) -> (closed: Bool, closeIndex: Int?, nextIndex: Int, endDepth: Int) {
        let end = lineRange.upperBound
        switch close {
        case .text(let token):
            if let hit = findUnescapedText(token, from: startIndex, to: end, lineStart: lineRange.lowerBound) {
                let next = regex ? skipASCII(from: hit.upperBound, to: end, allowed: _alphaBytes) : hit.upperBound
                return (true, hit.lowerBound, next, 0)
            }
            return (false, nil, end, depth)

        case .ascii(let closer):
            var targets = [closer]
            if allowNesting, let opener = FC.paired(of: closer), opener != closer {
                targets.append(opener)
            }
            var i = startIndex
            var d = depth
            while i < end, let hit = storage.scan(in: i..<end, targets: targets, escape: nil) {
                i = hit.index + 1
                if isEscaped(at: hit.index, from: lineRange.lowerBound) { continue }
                if hit.ascii == closer {
                    d -= 1
                    if d == 0 {
                        if regex { i = skipASCII(from: i, to: end, allowed: _alphaBytes) }
                        return (true, hit.index, i, 0)
                    }
                } else {
                    d += 1
                }
            }
            return (false, nil, end, d)
        }
    }

    // neutral 行内で「閉じない /regex/ の開始位置」を探す（見つかったら slash の index を返す）
    private func multiLineRegexSlashStartIndex(lineRange: Range<Int>) -> Int? {
        if lineRange.isEmpty { return nil }

        let end = lineRange.upperBound
        var i = lineRange.lowerBound

        while i < end {
            guard let marker = storage.scan(in: i..<end, targets: _syntaxMarkers, escape: nil) else { break }
            i = marker.index
            let b = marker.ascii

            if b == FC.numeric { // '#'
                break
            }

            // %q/%Q/%w/%W/%i/%I/%s/%S/%x/%X/%r/%R は飛ばす（中の / を拾わない）
            if b == FC.percent, i + 1 < end, let type = storage.ascii(at: i + 1) {
                if _percentAllTypeBytes.contains(type) {
                    let openerIndex = i + 2
                    if openerIndex < end {
                        switch skipDelimitedInLine(in: openerIndex..<end, allowNesting: true, escape: FC.backSlash) {
                        case .found(let next):
                            i = next
                            continue
                        case .stopped, .notFound:
                            return nil
                        }
                    }
                    return nil
                }
            }


            // quote は飛ばす（中の / を拾わない）
            if b == FC.doubleQuote || b == FC.singleQuote {
                switch skipQuotedInLine(for: b, in: i..<end) {
                case .found(let next):
                    i = next
                    continue
                case .stopped, .notFound:
                    return nil
                }
            }

            if b == FC.slash, isRegexLikelyAfterSlash(slashIndex: i, in: lineRange) {
                let rx = scanRegexLiteralInLine(slashIndex: i, in: lineRange)
                if rx.closed {
                    i = rx.nextIndex
                    continue
                }
                return i
            }

            i += 1
        }

        return nil
    }

    private func multiLineRegexPercentStartIndex(lineRange: Range<Int>) -> Int? {
        if lineRange.isEmpty { return nil }

        let end = lineRange.upperBound
        var i = lineRange.lowerBound

        while i < end {
            guard let marker = storage.scan(in: i..<end, targets: _syntaxMarkers, escape: nil) else { break }
            i = marker.index
            let b = marker.ascii
            if b == FC.numeric { break } // '#'

            // quote は飛ばす
            if b == FC.doubleQuote || b == FC.singleQuote {
                switch skipQuotedInLine(for: b, in: i..<end) {
                case .found(let next):
                    i = next
                    continue
                case .stopped, .notFound:
                    return nil
                }
            }

            // %q... 等は “誤検出防止として” 単行で飛ばすが、閉じない場合は nil（この関数の担当外）
            if b == FC.percent, i + 1 < end, let type = storage.ascii(at: i + 1) {

                // %r/%R だけが対象
                if _percentRegexTypeBytes.contains(type) {
                    let delimIndex = i + 2
                    if delimIndex >= end { return i }

                    let info = percentDelimiterInfo(at: delimIndex)
                    let bodyStart = delimIndex + 1

                    let rr = scanPercentRegexBodyInLine(
                        startIndex: bodyStart,
                        in: bodyStart..<end,
                        close: info.close,
                        allowNesting: info.allowNesting,
                        depth: info.initialDepth
                    )

                    if rr.closed {
                        i = rr.nextIndex
                        continue
                    }
                    return i
                }

                // 他の %q... は単行で閉じるなら飛ばす
                if _percentStringTypeBytes.contains(type) {
                    let delimIndex = i + 2
                    if delimIndex >= end { return nil }

                    switch skipDelimitedInLine(in: delimIndex..<end, allowNesting: true, escape: FC.backSlash) {
                    case .found(let next):
                        i = next
                        continue
                    case .stopped, .notFound:
                        return nil
                    }
                }
            }

            i += 1
        }

        return nil
    }


    private func multiLinePercentLiteralStartIndex(lineRange: Range<Int>) -> Int? {
        if lineRange.isEmpty { return nil }

        let end = lineRange.upperBound
        var i = lineRange.lowerBound

        while i < end {
            guard let marker = storage.scan(in: i..<end, targets: _syntaxMarkers, escape: nil) else { break }
            i = marker.index
            let b = marker.ascii

            // '#' comment 以降は無視
            if b == FC.numeric { break }

            // quote は飛ばす（中の % を拾わない）
            if b == FC.doubleQuote || b == FC.singleQuote {
                switch skipQuotedInLine(for: b, in: i..<end) {
                case .found(let next):
                    i = next
                    continue
                case .stopped(_), .notFound:
                    return nil
                }
            }

            // /regex/ は飛ばす（閉じないならこの行は regex 継続で、percent literal 開始ではない）
            if b == FC.slash {
                if isRegexLikelyAfterSlash(slashIndex: i, in: lineRange) {
                    let rx = scanRegexLiteralInLine(slashIndex: i, in: lineRange)
                    if rx.closed {
                        i = rx.nextIndex
                        continue
                    }
                    return nil
                }
            }

            // %q/%Q/%w/%W/%i/%I/%s/%S/%x/%X を探す
            if b == FC.percent, i + 1 < end, let type = storage.ascii(at: i + 1) {

                // %r/%R を含む “percent 全般” は中身を飛ばす（誤検出防止）
                if _percentAllTypeBytes.contains(type) {
                    let delimIndex = i + 2
                    if delimIndex >= end {
                        // 行末で途切れている：ここが開始位置になり得るのは string 系のみ
                        return _percentStringTypeBytes.contains(type) ? i : nil
                    }

                    // delimiter から閉じまでを「単行で」スキップできるなら飛ばす
                    switch skipDelimitedInLine(in: delimIndex..<end, allowNesting: true, escape: FC.backSlash) {
                    case .found(let next):
                        i = next
                        continue
                    case .stopped(_), .notFound:
                        // 単行で閉じなかった：string 系なら開始位置
                        return _percentStringTypeBytes.contains(type) ? i : nil
                    }
                }
            }

            i += 1
        }

        return nil
    }




    // MARK: - Heredoc parsing
    
    private func heredocIntroducerRangeInLine(lineRange: Range<Int>) -> Range<Int>? {
        if lineRange.isEmpty { return nil }

        let end = lineRange.upperBound

        var i = lineRange.lowerBound
        while i < end {
            guard let marker = storage.scan(in: i..<end, targets: _syntaxMarkers, escape: nil) else { break }
            i = marker.index
            let b = marker.ascii

            // # comment: 以降は無視
            if b == FC.numeric { // '#'
                break
            }

            // %... は飛ばす（中の << を拾わない）
            if b == FC.percent, i + 1 < end, let type = storage.ascii(at: i + 1) {
                if _percentAllTypeBytes.contains(type) {
                    let openerIndex = i + 2
                    if openerIndex < end {
                        switch skipDelimitedInLine(in: openerIndex..<end, allowNesting: true, escape: FC.backSlash) {
                        case .found(let next):
                            i = next
                            continue
                        case .stopped(_), .notFound:
                            return nil
                        }
                    }
                    return nil
                }
            }

            // quote は飛ばす（中の << を拾わない）
            if b == FC.doubleQuote || b == FC.singleQuote {
                switch skipQuotedInLine(for: b, in: i..<end) {
                case .found(let next):
                    i = next
                    continue
                case .stopped(_), .notFound:
                    return nil
                }
            }

            // /regex/ は飛ばす（中の << を拾わない）
            if b == FC.slash {
                if isRegexLikelyAfterSlash(slashIndex: i, in: lineRange) {
                    let rx = scanRegexLiteralInLine(slashIndex: i, in: lineRange)
                    if rx.closed {
                        i = rx.nextIndex
                        continue
                    }
                    return nil
                }
            }

            // heredoc introducer
            if b == FC.lt, i + 1 < end, storage.ascii(at: i + 1) == FC.lt {
                if let hd = parseHeredocAtIntroducer(introducerStart: i, in: lineRange) {
                    return hd.introducerRange
                }
            }

            i += 1
        }

        return nil
    }


    private func parseHeredocAtIntroducer(
        introducerStart: Int,
        in lineRange: Range<Int>
    ) -> (label: KTextToken, allowIndent: Bool, introducerRange: Range<Int>)? {
        let end = lineRange.upperBound

        var j = introducerStart + 2
        if j >= end { return nil }

        // `<<=` は除外
        if storage.ascii(at: j) == FC.equals { return nil }

        var allowIndent = false
        if storage.ascii(at: j) == FC.minus || storage.ascii(at: j) == FC.tilde {
            allowIndent = true
            j += 1
            if j >= end { return nil }
        }

        let c = storage.ascii(at: j)

        // quoted label: <<'EOF' / <<"EOF"
        if c == FC.singleQuote || c == FC.doubleQuote {
            if let info = readQuotedLabel(from: j, in: lineRange) {
                return (label: info.label, allowIndent: allowIndent, introducerRange: introducerStart..<info.endExclusive)
            }
            return nil
        }

        // unquoted label: <<EOF
        if !(c?.isAsciiUpper == true || c == FC.underscore) { return nil }

        if let info = readUnquotedLabel(from: j, in: lineRange) {
            return (label: info.label, allowIndent: allowIndent, introducerRange: introducerStart..<info.endExclusive)
        }

        return nil
    }

    private func readQuotedLabel(from quoteIndex: Int, in lineRange: Range<Int>) -> (label: KTextToken, endExclusive: Int)? {
        guard let quote = storage.ascii(at: quoteIndex) else { return nil }
        let start = quoteIndex + 1
        let end = lineRange.upperBound
        guard start < end,
              let hit = storage.scan(in: start..<end, targets: [quote], escape: nil),
              hit.index > start else { return nil }
        return (textToken(in: start..<hit.index), hit.index + 1)
    }

    private func readUnquotedLabel(from startIndex: Int, in lineRange: Range<Int>) -> (label: KTextToken, endExclusive: Int)? {
        let end = skipASCII(from: startIndex, to: lineRange.upperBound, allowed: _heredocLabelBytes)
        guard end > startIndex else { return nil }
        return (textToken(in: startIndex..<end), end)
    }

    private func isHeredocTerminatorLine(lineRange: Range<Int>, label: KTextToken, allowIndent: Bool) -> Bool {
        if lineRange.isEmpty { return false }
        var head = lineRange.lowerBound
        let end = lineRange.upperBound
        if allowIndent { skipSpaces(&head, end) }

        guard label.length > 0, head + label.length <= end,
              storage.compare(head..<(head + label.length), with: label.text) == 0 else { return false }
        let next = head + label.length
        return next >= end || isSpaceOrTab(storage.ascii(at: next))
    }


    private func neutralLineSpans(lineRange: Range<Int>, paintRange: Range<Int>) -> [KAttributedSpan] {
        if lineRange.isEmpty || paintRange.isEmpty { return [] }

        let end = lineRange.upperBound

        var spans: [KAttributedSpan] = []
        spans.reserveCapacity(8)

        var i = lineRange.lowerBound
        while i < end {
            let b = storage.ascii(at: i)

            if isSpaceOrTab(b) {
                skipSpaces(&i, end)
                continue
            }

            // コメント開始
            if b == FC.numeric { // '#'
                let r = i..<end
                let p = paintRange.clamped(to: r)
                if !p.isEmpty {
                    spans.append(makeSpan(range: p, role: .comment))
                }
                break
            }

            // "..." / '...'
            if let quote = b, quote == FC.doubleQuote || quote == FC.singleQuote {
                let start = i
                if let close = storage.scan(in: (i + 1)..<end, targets: [quote], escape: FC.backSlash)?.index {
                    i = close + 1
                    let p = paintRange.clamped(to: start..<i)
                    if !p.isEmpty { spans.append(makeSpan(range: p, role: .string)) }
                } else {
                    i = end
                }
                // 従来通り、行末で終了した場合のspanを維持する。
                if i >= end {
                    let p = paintRange.clamped(to: start..<end)
                    if !p.isEmpty { spans.append(makeSpan(range: p, role: .string)) }
                    break
                }
                continue
            }

            // /.../（割り算との誤爆は isRegexLikelyAfterSlash で抑える）
            if b == FC.slash {
                if isRegexLikelyAfterSlash(slashIndex: i, in: lineRange) {
                    let start = i
                    let rx = scanRegexLiteralInLine(slashIndex: i, in: lineRange)
                    let r = start..<(rx.closed ? rx.nextIndex : end)
                    let p = paintRange.clamped(to: r)
                    if !p.isEmpty { spans.append(makeSpan(range: p, role: .string)) }
                    i = rx.closed ? rx.nextIndex : end
                    continue
                }
            }

            // %q/%Q/%w/%W/%i/%I/%s/%S/%x/%X/%r/%R（単行で閉じるものは丸ごと塗る）
            if b == FC.percent, i + 1 < end, let type = storage.ascii(at: i + 1) {
                if _percentAllTypeBytes.contains(type) {
                    let openerIndex = i + 2
                    if openerIndex < end {
                        switch skipDelimitedInLine(in: openerIndex..<end, allowNesting: true, escape: FC.backSlash) {
                        case .found(let next):
                            let r = i..<next
                            let p = paintRange.clamped(to: r)
                            if !p.isEmpty {
                                spans.append(makeSpan(range: p, role: .string))
                            }
                            i = next
                            continue
                        case .stopped(_), .notFound:
                            let r = i..<end
                            let p = paintRange.clamped(to: r)
                            if !p.isEmpty { spans.append(makeSpan(range: p, role: .string)) }
                            i = end
                            break
                        }
                    } else {
                        i = end
                    }
                    continue
                }
            }

            // 数値（簡易）：digits/underscore、少数は ".<digit>" を含める
            if b?.isAsciiDigit == true {
                let start = i
                i = skipASCII(from: i + 1, to: end, allowed: _numberBytes)

                // 小数部（"." の次が数字なら採用）
                if i + 1 < end, storage.ascii(at: i) == FC.period, storage.ascii(at: i + 1)?.isAsciiDigit == true {
                    i = skipASCII(from: i + 2, to: end, allowed: _numberBytes)
                }

                let numberRange = start..<i
                let p = paintRange.clamped(to: numberRange)
                if !p.isEmpty {
                    spans.append(makeSpan(range: p, role: .number))
                }
                continue
            }
            
            // "::"（定数/名前空間参照）の後半 ':' はシンボル開始ではない
            if b == FC.colon, i > lineRange.lowerBound, storage.ascii(at: i - 1) == FC.colon {
                i += 1
                continue
            }

            // シンボル :foo / :foo? など（簡易）→ variable 色に合わせる
            if b == FC.colon, i + 1 < end {
                let next = storage.ascii(at: i + 1)

                // :"..."/:'...'
                if next == FC.doubleQuote || next == FC.singleQuote {
                    let start = i
                    // 直後の quote を通常の quote スキャンで処理させるため、ここでは ':' だけ進める
                    i += 1
                    let p = paintRange.clamped(to: start..<(start + 1))
                    if !p.isEmpty {
                        spans.append(makeSpan(range: p, role: .variable))
                    }
                    continue
                }

                // :ident
                if isIdentifierStart(at: i + 1) {
                    let start = i
                    i = skipIdentifier(from: i + 2, to: end)
                    if i < end, isSuffix(storage.ascii(at: i)) { i += 1 }

                    let symRange = start..<i
                    let p = paintRange.clamped(to: symRange)
                    if !p.isEmpty {
                        spans.append(makeSpan(range: p, role: .variable))
                    }
                    continue
                }
            }

            // 変数：@foo / @@foo
            if b == FC.at {
                let start = i
                if i + 1 < end, storage.ascii(at: i + 1) == FC.at {
                    i += 2
                } else {
                    i += 1
                }

                if i < end, isIdentifierStart(at: i) {
                    i = skipIdentifier(from: i + 1, to: end)

                    let varRange = start..<i
                    let p = paintRange.clamped(to: varRange)
                    if !p.isEmpty {
                        spans.append(makeSpan(range: p, role: .variable))
                    }
                    continue
                } else {
                    // '@' 単体などは戻して通常処理
                    i = start + 1
                    continue
                }
            }

            // 変数：$foo / $1 / $! など（簡易）
            if b == FC.dollar, i + 1 < end {
                let start = i
                i += 1
                let c = storage.ascii(at: i)

                if c?.isAsciiDigit == true {
                    i = skipASCII(from: i + 1, to: end, allowed: _decimalDigits)
                } else if isIdentifierStart(at: i) {
                    i = skipIdentifier(from: i + 1, to: end)
                } else {
                    // $! $@ $? など：次の1文字を含める
                    i += 1
                }

                let varRange = start..<i
                let p = paintRange.clamped(to: varRange)
                if !p.isEmpty {
                    spans.append(makeSpan(range: p, role: .variable))
                }
                continue
            }

            // keyword（識別子）: [A-Za-z_][A-Za-z0-9_]*[?!＝]?（末尾は 0〜1 個）
            if b?.isIdentStartAZ_ ?? isNonASCII(at: i) {
                let start = i
                i = skipIdentifier(from: i + 1, to: end)
                if i < end, isSuffix(storage.ascii(at: i)) {
                    i += 1
                }

                let wordRange = start..<i
                if matchesKeyword(in: wordRange, keywords: _keywordTexts) {
                    let p = paintRange.clamped(to: wordRange)
                    if !p.isEmpty {
                        spans.append(makeSpan(range: p, role: .keyword))
                    }
                }
                continue
            }

            // 通常文字
            i += 1
        }

        return spans
    }

}
