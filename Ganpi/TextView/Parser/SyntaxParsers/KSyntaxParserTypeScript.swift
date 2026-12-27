//
//  KSyntaxParserTypeScript.swift
//
//  Ganpi - macOS Text Editor
//
//  Created by KARINO Masatsugu for Ganpi Project on 2026/02/11,
//  with architectural assistance by Sebastian, his loyal AI butler.
//  All rights reserved.
//


import AppKit

/// TypeScript / JavaScript 統合パーサ（色分け用途）
final class KSyntaxParserTypeScript: KSyntaxParser {

    // MARK: - Internal types

    private enum KEndState: Equatable {
        case neutral
        case inBlockComment
        case inSingleQuote
        case inDoubleQuote
        case inTemplateText
        case inTemplateInterpolation(braceDepth: Int, subState: KInterpolationState)
    }

    private enum KInterpolationState: Equatable {
        case normal
        case inBlockComment
        case inSingleQuote
        case inDoubleQuote
        case inBacktickString
    }

    private struct KLineInfo {
        var endState: KEndState
    }

    // MARK: - Private properties

    private var _lines: [KLineInfo] = []

    // Outline / currentContext 用（ASCII 文字列）
    private let _tokenExport = "export"
    private let _tokenDefault = "default"
    private let _tokenDeclare = "declare"
    private let _tokenAsync = "async"

    private let _tokenFunction = "function"
    private let _tokenClass = "class"
    private let _tokenInterface = "interface"
    private let _tokenType = "type"
    private let _tokenEnum = "enum"
    private let _tokenNamespace = "namespace"
    private let _tokenModule = "module"

    private let _tokenStatic = "static"
    private let _tokenGet = "get"
    private let _tokenSet = "set"
    private let _tokenConstructor = "constructor"

    private let _identifierBytes = Array(UInt8(0x41)...UInt8(0x5A))
        + Array(UInt8(0x61)...UInt8(0x7A)) + Array(UInt8(0x30)...UInt8(0x39)) + [FC.underscore]
    private let _alphaBytes = Array(UInt8(0x41)...UInt8(0x5A)) + Array(UInt8(0x61)...UInt8(0x7A))
    private let _spaceBytes = [FC.space, FC.tab]
    private let _decimalDigitBytes = Array(UInt8(0x30)...UInt8(0x39)) + [FC.underscore]
    private let _hexDigitBytes = Array(UInt8(0x30)...UInt8(0x39))
        + Array(UInt8(0x41)...UInt8(0x46)) + Array(UInt8(0x61)...UInt8(0x66)) + [FC.underscore]
    private let _binaryDigitBytes: [UInt8] = [0x30, 0x31, FC.underscore]
    private let _octalDigitBytes = Array(UInt8(0x30)...UInt8(0x37)) + [FC.underscore]
    private lazy var _keywordTexts = keywords.map { String(decoding: $0, as: UTF8.self) }

    private let _lookbackLinesForAttributes: Int = 200
    private let _maxBackLinesForContext: Int = 1000

    // MARK: - Init

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .typescript)
    }

    // MARK: - Overrides

    override var lineCommentPrefix: String? { "//" }

    override func ensureUpToDate(for range: Range<Int>) {
        if _lines.isEmpty {
            _ = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .neutral) }
            if _lines.isEmpty { return }
        }

        let plan = consumeRescanPlan(for: range)

        if plan.lineDelta != 0 {
            applyLineDelta(lines: &_lines,
                           spliceIndex: plan.spliceIndex,
                           lineDelta: plan.lineDelta) {
                KLineInfo(endState: .neutral)
            }
        }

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
        if lineRange.isEmpty { return [] }

        let lineIndex = storage.lineIndex(at: lineRange.lowerBound)

        // JS/TS はテンプレートリテラルやブロックコメントがあるので、少し遡って状態を安定させる
        if !_lines.isEmpty {
            let start = max(0, min(lineIndex - _lookbackLinesForAttributes, _lines.count - 1))
            let minLine = max(0, min(lineIndex, _lines.count - 1))
            scanFrom(line: start, minLine: minLine)
        }

        let startState: KEndState = {
            if lineIndex == 0 { return .neutral }
            let prev = lineIndex - 1
            if prev >= 0 && prev < _lines.count { return _lines[prev].endState }
            return .neutral
        }()

        var spans: [KAttributedSpan] = []
        spans.reserveCapacity(16)

        _ = parseLine(lineRange: lineRange,
                      clampTo: range,
                      startState: startState,
                      collectSpans: true,
                      spans: &spans)

        return spans
    }

    // MARK: - 走査ユーティリティ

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
        storage.skip(in: start..<end, allowed: _identifierBytes,
                     includeNonASCII: true, direction: .forward)?.upperBound ?? start
    }

    private func skipASCII(from start: Int, to end: Int, allowed: [UInt8]) -> Int {
        storage.skip(in: start..<end, allowed: allowed,
                     includeNonASCII: false, direction: .forward)?.upperBound ?? start
    }

    private func isSpaceOrTab(_ byte: UInt8?) -> Bool {
        byte == FC.space || byte == FC.tab
    }

    private func skipSpaces(_ i: inout Int, _ end: Int) {
        i = skipASCII(from: i, to: end, allowed: _spaceBytes)
    }

    private func matchWord(_ word: String, at i: Int, end: Int) -> Bool {
        let m = word.count
        guard m <= end - i, storage.compare(i..<(i + m), with: word) == 0 else { return false }
        // 後ろが identifier 続きなら単語境界ではない。
        return i + m == end || !isIdentifierPart(at: i + m)
    }

    private func parseIdentRange(after i0: Int, end: Int) -> Range<Int>? {
        var i = i0
        skipSpaces(&i, end)
        guard i < end, isIdentifierStart(at: i) else { return nil }
        return i..<skipIdentifier(from: i + 1, to: end)
    }

    private func matchesKeyword(in range: Range<Int>) -> Bool {
        var lo = 0
        var hi = _keywordTexts.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            guard let order = storage.compare(range, with: _keywordTexts[mid]) else { return false }
            if order == 0 { return true }
            if order < 0 { hi = mid } else { lo = mid + 1 }
        }
        return false
    }

    override func wordRange(at index: Int) -> Range<Int>? {
        let n = storage.count
        if n == 0 { return nil }

        let i = max(0, min(index, n - 1))
        // 非ASCII識別子は従来の近似的な単語範囲を維持する。
        guard isIdentifierPart(at: i) else { return nil }
        let left = storage.skip(in: 0..<i, allowed: _identifierBytes,
                                includeNonASCII: true, direction: .backward)?.lowerBound ?? i
        return left..<skipIdentifier(from: i + 1, to: n)
    }

    override func outline(in range: Range<Int>?) -> [KOutlineItem] {     // range is ignored for now.
        let n = storage.count
        if n == 0 { return [] }

        ensureUpToDate(for: 0..<n)

        let lineCount = storage.hardLineCount

        var items: [KOutlineItem] = []
        items.reserveCapacity(256)

        for line in 0..<lineCount {
            let startState: KEndState = {
                if line == 0 { return .neutral }
                let prev = line - 1
                if prev >= 0 && prev < _lines.count { return _lines[prev].endState }
                return .neutral
            }()

            if startState != .neutral { continue }

            let lr = storage.lineRange(atLineIndex: line)
            var i = lr.lowerBound
            let end = lr.upperBound

            skipSpaces(&i, end)
            if i >= end { continue }

            // 先頭行の shebang はコメント扱い
            if line == 0, (end - i) >= 2, storage.ascii(at: i) == FC.numeric, storage.ascii(at: i + 1) == FC.exclamation {
                continue
            }

            // 行頭コメント
            if (end - i) >= 2, storage.ascii(at: i) == FC.slash, storage.ascii(at: i + 1) == FC.slash { continue }
            if (end - i) >= 2, storage.ascii(at: i) == FC.slash, storage.ascii(at: i + 1) == FC.asterisk { continue }

            // prefix（export/default/declare/async）を飛ばす（繰り返し可）
            while true {
                if matchWord(_tokenExport, at: i, end: end) {
                    i += _tokenExport.count
                    skipSpaces(&i, end)
                    continue
                }
                if matchWord(_tokenDefault, at: i, end: end) {
                    i += _tokenDefault.count
                    skipSpaces(&i, end)
                    continue
                }
                if matchWord(_tokenDeclare, at: i, end: end) {
                    i += _tokenDeclare.count
                    skipSpaces(&i, end)
                    continue
                }
                if matchWord(_tokenAsync, at: i, end: end) {
                    i += _tokenAsync.count
                    skipSpaces(&i, end)
                    continue
                }
                break
            }

            // function
            if matchWord(_tokenFunction, at: i, end: end) {
                i += _tokenFunction.count
                skipSpaces(&i, end)
                if i < end, storage.ascii(at: i) == FC.asterisk { i += 1; skipSpaces(&i, end) } // function*
                if let nameRange = parseIdentRange(after: i, end: end) {
                    items.append(KOutlineItem(kind: .method, nameRange: nameRange, level: 0, isSingleton: false))
                }
                continue
            }

            // class / interface / enum
            if matchWord(_tokenClass, at: i, end: end) {
                i += _tokenClass.count
                if let nameRange = parseIdentRange(after: i, end: end) {
                    items.append(KOutlineItem(kind: .class, nameRange: nameRange, level: 0, isSingleton: false))
                }
                continue
            }
            if matchWord(_tokenInterface, at: i, end: end) {
                i += _tokenInterface.count
                if let nameRange = parseIdentRange(after: i, end: end) {
                    items.append(KOutlineItem(kind: .class, nameRange: nameRange, level: 0, isSingleton: false))
                }
                continue
            }
            if matchWord(_tokenEnum, at: i, end: end) {
                i += _tokenEnum.count
                if let nameRange = parseIdentRange(after: i, end: end) {
                    items.append(KOutlineItem(kind: .class, nameRange: nameRange, level: 0, isSingleton: false))
                }
                continue
            }

            // namespace / module / type
            if matchWord(_tokenNamespace, at: i, end: end) {
                i += _tokenNamespace.count
                if let nameRange = parseIdentRange(after: i, end: end) {
                    items.append(KOutlineItem(kind: .module, nameRange: nameRange, level: 0, isSingleton: false))
                }
                continue
            }
            if matchWord(_tokenModule, at: i, end: end) {
                i += _tokenModule.count
                if let nameRange = parseIdentRange(after: i, end: end) {
                    items.append(KOutlineItem(kind: .module, nameRange: nameRange, level: 0, isSingleton: false))
                }
                continue
            }
            if matchWord(_tokenType, at: i, end: end) {
                i += _tokenType.count
                if let nameRange = parseIdentRange(after: i, end: end) {
                    items.append(KOutlineItem(kind: .module, nameRange: nameRange, level: 0, isSingleton: false))
                }
                continue
            }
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
            ensureUpToDate(for: max(0, n - 1)..<n)
        }

        let caretLine = storage.lineIndex(at: clamped)

        var outerRange: Range<Int>? = nil
        var innerText: String? = nil

        func parseFunctionName(at p0: Int, end: Int) -> String? {
            var i = p0

            // prefix をスキップ（export/default/declare/async）: currentContext は軽量優先で緩めに
            while true {
                if matchWord(_tokenExport, at: i, end: end) { i += _tokenExport.count; skipSpaces(&i, end); continue }
                if matchWord(_tokenDefault, at: i, end: end) { i += _tokenDefault.count; skipSpaces(&i, end); continue }
                if matchWord(_tokenDeclare, at: i, end: end) { i += _tokenDeclare.count; skipSpaces(&i, end); continue }
                if matchWord(_tokenAsync, at: i, end: end) { i += _tokenAsync.count; skipSpaces(&i, end); continue }
                break
            }

            // function foo
            if matchWord(_tokenFunction, at: i, end: end) {
                i += _tokenFunction.count
                skipSpaces(&i, end)
                if i < end, storage.ascii(at: i) == FC.asterisk { i += 1; skipSpaces(&i, end) } // function*
                if let r = parseIdentRange(after: i, end: end) {
                    let name = storage.string(in: r)
                    return name + "()"
                }
                return nil
            }

            // class method: [static] [async] [get|set] name(
            var isStatic = false
            while true {
                if matchWord(_tokenStatic, at: i, end: end) { isStatic = true; i += _tokenStatic.count; skipSpaces(&i, end); continue }
                if matchWord(_tokenAsync, at: i, end: end) { i += _tokenAsync.count; skipSpaces(&i, end); continue }
                if matchWord(_tokenGet, at: i, end: end) { i += _tokenGet.count; skipSpaces(&i, end); continue }
                if matchWord(_tokenSet, at: i, end: end) { i += _tokenSet.count; skipSpaces(&i, end); continue }
                break
            }

            if matchWord(_tokenConstructor, at: i, end: end) {
                // constructor(
                let name = "constructor()"
                return "#" + name
            }

            guard let nameRange = parseIdentRange(after: i, end: end) else { return nil }
            var j = nameRange.upperBound
            skipSpaces(&j, end)
            if j >= end { return nil }
            if storage.ascii(at: j) != FC.leftParen { return nil }

            let name = storage.string(in: nameRange) + "()"
            return (isStatic ? "." : "#") + name
        }

        func parseOuterRange(at p0: Int, end: Int) -> Range<Int>? {
            var i = p0

            while true {
                if matchWord(_tokenExport, at: i, end: end) { i += _tokenExport.count; skipSpaces(&i, end); continue }
                if matchWord(_tokenDefault, at: i, end: end) { i += _tokenDefault.count; skipSpaces(&i, end); continue }
                if matchWord(_tokenDeclare, at: i, end: end) { i += _tokenDeclare.count; skipSpaces(&i, end); continue }
                if matchWord(_tokenAsync, at: i, end: end) { i += _tokenAsync.count; skipSpaces(&i, end); continue }
                break
            }

            if matchWord(_tokenClass, at: i, end: end) {
                i += _tokenClass.count
                return parseIdentRange(after: i, end: end)
            }
            if matchWord(_tokenInterface, at: i, end: end) {
                i += _tokenInterface.count
                return parseIdentRange(after: i, end: end)
            }
            if matchWord(_tokenEnum, at: i, end: end) {
                i += _tokenEnum.count
                return parseIdentRange(after: i, end: end)
            }
            if matchWord(_tokenNamespace, at: i, end: end) {
                i += _tokenNamespace.count
                return parseIdentRange(after: i, end: end)
            }
            if matchWord(_tokenModule, at: i, end: end) {
                i += _tokenModule.count
                return parseIdentRange(after: i, end: end)
            }
            return nil
        }

        var line = caretLine
        var scanned = 0
        while line >= 0 && scanned < _maxBackLinesForContext && (outerRange == nil || innerText == nil) {
            let startState: KEndState = {
                if line == 0 { return .neutral }
                let prev = line - 1
                if prev >= 0 && prev < _lines.count { return _lines[prev].endState }
                return .neutral
            }()

            if startState == .neutral {
                let lr = storage.lineRange(atLineIndex: line)
                var p = lr.lowerBound
                let end = lr.upperBound

                skipSpaces(&p, end)
                if p < end {
                    // 行頭コメント
                    if (end - p) >= 2, storage.ascii(at: p) == FC.slash, storage.ascii(at: p + 1) == FC.slash {
                        // skip
                    } else if (end - p) >= 2, storage.ascii(at: p) == FC.slash, storage.ascii(at: p + 1) == FC.asterisk {
                        // skip
                    } else if innerText == nil {
                        innerText = parseFunctionName(at: p, end: end)
                    }

                    if outerRange == nil {
                        outerRange = parseOuterRange(at: p, end: end)
                    }
                }
            }

            line -= 1
            scanned += 1
        }

        let outerText: String? = {
            guard let r = outerRange else { return nil }
            return storage.string(in: r)
        }()

        // outer があるのに inner が separator を持っていない場合は、表示が詰まるので補正する
        let innerAdjusted: String? = {
            guard let inner = innerText else { return nil }
            if outerText == nil { return inner }
            if inner.hasPrefix("#") || inner.hasPrefix(".") { return inner }
            return "#" + inner
        }()

        return (outer: outerText, inner: innerAdjusted)
    }

    // MARK: - Line scan

    private func scanFrom(line startLine: Int, minLine: Int) {
        var state: KEndState = (startLine > 0 && startLine - 1 < _lines.count) ? _lines[startLine - 1].endState : .neutral

        if _lines.isEmpty { return }

        for line in startLine..<_lines.count {
            let lineRange = storage.lineRange(atLineIndex: line)

            let oldEndState = _lines[line].endState
            let newEndState = scanOneLine(lineRange: lineRange, startState: state)

            _lines[line].endState = newEndState
            state = newEndState

            if oldEndState == newEndState && line >= minLine {
                break
            }
        }
    }

    private func scanOneLine(lineRange: Range<Int>, startState: KEndState) -> KEndState {
        var dummy: [KAttributedSpan] = []
        dummy.reserveCapacity(0)

        return parseLine(lineRange: lineRange,
                         clampTo: lineRange,
                         startState: startState,
                         collectSpans: false,
                         spans: &dummy)
    }

    // MARK: - Parse line

    private func parseLine(
        lineRange: Range<Int>,
        clampTo paintRange: Range<Int>,
        startState: KEndState,
        collectSpans: Bool,
        spans: inout [KAttributedSpan]
    ) -> KEndState {

        if lineRange.isEmpty { return startState }

        let end = lineRange.upperBound

        func addSpan(_ range: Range<Int>, _ role: KFunctionalColor) {
            if !collectSpans { return }
            let clipped = range.clamped(to: paintRange)
            if clipped.isEmpty { return }
            spans.append(makeSpan(range: clipped, role: role))
        }

        func trailingBackslashIsOdd(lineStart: Int) -> Bool {
            let suffix = storage.skip(in: lineStart..<end, allowed: [FC.backSlash],
                                      includeNonASCII: false, direction: .backward)
            return (suffix?.count ?? 0) % 2 == 1
        }

        func scanBlockComment(from start: Int) -> (closed: Bool, end: Int) {
            if let closing = storage.find("*/", in: start..<end, direction: .forward) {
                return (true, closing.upperBound)
            }
            return (false, end)
        }

        // 開きクォートの直後、または継続行の先頭から走査する。
        func scanQuotedBody(from start: Int, quote: UInt8) -> (closed: Bool, end: Int) {
            if let closing = storage.scan(in: start..<end, targets: [quote], escape: FC.backSlash) {
                return (true, closing.index + 1)
            }
            return (false, end)
        }

        func scanRegexInLine(from start: Int) -> (closed: Bool, end: Int) {
            var j = start + 1
            var inClass = 0

            while let hit = storage.scan(in: j..<end, targets: [FC.leftBracket, FC.rightBracket, FC.slash],
                                         escape: FC.backSlash) {
                j = hit.index + 1
                switch hit.ascii {
                case FC.leftBracket:
                    inClass += 1
                case FC.rightBracket:
                    if inClass > 0 { inClass -= 1 }
                case FC.slash:
                    if inClass == 0 {
                        return (true, skipASCII(from: j, to: end, allowed: _alphaBytes))
                    }
                default:
                    break
                }
            }

            return (false, end)
        }

        func isRegexStart(at slashIndex: Int, lineStart: Int) -> Bool {
            // コメントではないことは呼び出し側が保証
            let left = storage.skip(in: lineStart..<slashIndex, allowed: _spaceBytes,
                                    includeNonASCII: false, direction: .backward)?.lowerBound ?? slashIndex
            // 行頭は regex とみなす。
            if left == lineStart { return true }
            switch storage.ascii(at: left - 1) {
            case FC.leftParen, FC.leftBracket, FC.leftBrace,
                 FC.comma, FC.colon, FC.semicolon,
                 FC.equals,
                 FC.question, FC.exclamation,
                 FC.plus, FC.minus, FC.asterisk, FC.percent,
                 FC.caret, FC.pipe, FC.ampersand, FC.tilde,
                 FC.lt, FC.gt:
                return true
            default:
                return false
            }
        }

        func scanNumber(from start: Int) -> Int {
            var i = start

            // .5 など
            if storage.ascii(at: i) == FC.period {
                i = skipASCII(from: i + 1, to: end, allowed: _decimalDigitBytes)
                // exponent
                if i < end, storage.ascii(at: i) == 0x65 || storage.ascii(at: i) == 0x45 { // e/E
                    i += 1
                    if i < end, storage.ascii(at: i) == FC.plus || storage.ascii(at: i) == FC.minus { i += 1 }
                    i = skipASCII(from: i, to: end, allowed: _decimalDigitBytes)
                }
                return i
            }

            // 0x / 0b / 0o
            if storage.ascii(at: i) == 0x30, i + 1 < end {
                let allowed: [UInt8]?
                switch storage.ascii(at: i + 1) {
                case 0x78, 0x58: allowed = _hexDigitBytes
                case 0x62, 0x42: allowed = _binaryDigitBytes
                case 0x6F, 0x4F: allowed = _octalDigitBytes
                default: allowed = nil
                }
                if let allowed {
                    i = skipASCII(from: i + 2, to: end, allowed: allowed)
                    if i < end, storage.ascii(at: i) == 0x6E { i += 1 } // n (bigint)
                    return i
                }
            }

            // decimal
            i = skipASCII(from: i, to: end, allowed: _decimalDigitBytes)

            // fraction
            if i < end, storage.ascii(at: i) == FC.period {
                i = skipASCII(from: i + 1, to: end, allowed: _decimalDigitBytes)
            }

            // exponent
            if i < end, storage.ascii(at: i) == 0x65 || storage.ascii(at: i) == 0x45 { // e/E
                i += 1
                if i < end, storage.ascii(at: i) == FC.plus || storage.ascii(at: i) == FC.minus { i += 1 }
                i = skipASCII(from: i, to: end, allowed: _decimalDigitBytes)
            }

            // bigint suffix
            if i < end, storage.ascii(at: i) == 0x6E { i += 1 }

            return i
        }

        // shebang（先頭行のみ）はコメント扱い
        if lineRange.lowerBound == 0, lineRange.count >= 2, storage.ascii(at: 0) == FC.numeric, storage.ascii(at: 1) == FC.exclamation {
            addSpan(lineRange, .comment)
            return .neutral
        }

        var i = lineRange.lowerBound
        var state = startState

        // Template の中で、次の `${` または `` ` `` を探す
        func processTemplateText(from startIndex: Int, segmentStart: Int) -> (newState: KEndState, nextIndex: Int) {
            var i = startIndex

            while let hit = storage.scan(in: i..<end, targets: [FC.backtick, FC.dollar], escape: FC.backSlash) {
                i = hit.index

                // closing `
                if hit.ascii == FC.backtick {
                    addSpan(segmentStart..<(i + 1), .string)
                    return (.neutral, i + 1)
                }

                // interpolation ${
                if hit.ascii == FC.dollar, i + 1 < end, storage.ascii(at: i + 1) == FC.leftBrace {
                    addSpan(segmentStart..<(i + 2), .string) // include ${
                    return (.inTemplateInterpolation(braceDepth: 1, subState: .normal), i + 2)
                }

                i += 1
            }

            // 行末までテンプレート文字列
            addSpan(segmentStart..<end, .string)
            return (.inTemplateText, end)
        }

        mainLoop: while true {
            switch state {
            case .neutral:
                while i < end {
                    let b = storage.ascii(at: i)

                    if isSpaceOrTab(b) { skipSpaces(&i, end); continue }

                    // comment or regex
                    if b == FC.slash, i + 1 < end {
                        let b2 = storage.ascii(at: i + 1)
                        if b2 == FC.slash {
                            addSpan(i..<end, .comment)
                            return .neutral
                        }
                        if b2 == FC.asterisk {
                            let start = i
                            let res = scanBlockComment(from: i + 2)
                            if res.closed {
                                addSpan(start..<res.end, .comment)
                                i = res.end
                                continue
                            } else {
                                addSpan(start..<end, .comment)
                                return .inBlockComment
                            }
                        }

                        if isRegexStart(at: i, lineStart: lineRange.lowerBound) {
                            let start = i
                            let res = scanRegexInLine(from: i)
                            addSpan(start..<res.end, .string)
                            i = res.end
                            continue
                        }

                        i += 1
                        continue
                    }

                    // single/double quote
                    if let quote = b, quote == FC.singleQuote || quote == FC.doubleQuote {
                        let start = i
                        let res = scanQuotedBody(from: i + 1, quote: quote)
                        if res.closed {
                            addSpan(start..<res.end, .string)
                            i = res.end
                            continue
                        } else {
                            addSpan(start..<end, .string)
                            if trailingBackslashIsOdd(lineStart: lineRange.lowerBound) {
                                return (quote == FC.singleQuote) ? .inSingleQuote : .inDoubleQuote
                            }
                            return .neutral
                        }
                    }

                    // template literal
                    if b == FC.backtick {
                        let start = i
                        let (newState, next) = processTemplateText(from: i + 1, segmentStart: start)
                        state = newState
                        i = next

                        if state == .neutral { continue }

                        // テンプレート継続（または補間開始）。行末ならそのまま返す。
                        if i >= end { return state }
                        continue mainLoop
                    }

                    // number
                    if b?.isAsciiDigit == true || (b == FC.period && i + 1 < end && storage.ascii(at: i + 1)?.isAsciiDigit == true) {
                        let start = i
                        i = scanNumber(from: i)
                        addSpan(start..<i, .number)
                        continue
                    }

                    // identifier
                    if b?.isIdentStartAZ_ == true || (b == nil && isNonASCII(at: i)) {
                        let start = i
                        i = skipIdentifier(from: i + 1, to: end)
                        let wordRange = start..<i
                        if collectSpans, matchesKeyword(in: wordRange) {
                            addSpan(wordRange, .keyword)
                        }
                        continue
                    }

                    i += 1
                }

                return .neutral

            case .inBlockComment:
                let start = i
                let res = scanBlockComment(from: i)
                if res.closed {
                    addSpan(start..<res.end, .comment)
                    i = res.end
                    state = .neutral
                    continue
                } else {
                    addSpan(start..<end, .comment)
                    return .inBlockComment
                }

            case .inSingleQuote:
                let start = i
                let res = scanQuotedBody(from: i, quote: FC.singleQuote)
                if res.closed {
                    addSpan(start..<res.end, .string)
                    i = res.end
                    state = .neutral
                    continue
                } else {
                    addSpan(start..<end, .string)
                    if trailingBackslashIsOdd(lineStart: lineRange.lowerBound) { return .inSingleQuote }
                    return .neutral
                }

            case .inDoubleQuote:
                let start = i
                let res = scanQuotedBody(from: i, quote: FC.doubleQuote)
                if res.closed {
                    addSpan(start..<res.end, .string)
                    i = res.end
                    state = .neutral
                    continue
                } else {
                    addSpan(start..<end, .string)
                    if trailingBackslashIsOdd(lineStart: lineRange.lowerBound) { return .inDoubleQuote }
                    return .neutral
                }

            case .inTemplateText:
                let (newState, next) = processTemplateText(from: i, segmentStart: i)
                state = newState
                i = next

                if i >= end { return state }
                continue mainLoop

            case .inTemplateInterpolation(let braceDepth0, let sub0):
                var braceDepth = braceDepth0
                var subState = sub0

                while i < end {
                    switch subState {
                    case .normal:
                        let b = storage.ascii(at: i)
                        if isSpaceOrTab(b) { skipSpaces(&i, end); continue }

                        // comment
                        if b == FC.slash, i + 1 < end {
                            let b2 = storage.ascii(at: i + 1)
                            if b2 == FC.slash {
                                addSpan(i..<end, .comment)
                                i = end
                                break
                            }
                            if b2 == FC.asterisk {
                                let start = i
                                let res = scanBlockComment(from: i + 2)
                                if res.closed {
                                    addSpan(start..<res.end, .comment)
                                    i = res.end
                                    continue
                                } else {
                                    addSpan(start..<end, .comment)
                                    subState = .inBlockComment
                                    i = end
                                    break
                                }
                            }

                            if isRegexStart(at: i, lineStart: lineRange.lowerBound) {
                                let start = i
                                let res = scanRegexInLine(from: i)
                                addSpan(start..<res.end, .string)
                                i = res.end
                                continue
                            }

                            i += 1
                            continue
                        }

                        // quote
                        if let quote = b, quote == FC.singleQuote || quote == FC.doubleQuote {
                            let start = i
                            let res = scanQuotedBody(from: i + 1, quote: quote)
                            if res.closed {
                                addSpan(start..<res.end, .string)
                                i = res.end
                                continue
                            } else {
                                addSpan(start..<end, .string)
                                if trailingBackslashIsOdd(lineStart: lineRange.lowerBound) {
                                    subState = (quote == FC.singleQuote) ? .inSingleQuote : .inDoubleQuote
                                }
                                i = end
                                break
                            }
                        }

                        // backtick string in interpolation (簡易：ネストテンプレートは文字列扱いに留める)
                        if b == FC.backtick {
                            let start = i
                            let res = scanQuotedBody(from: i + 1, quote: FC.backtick)
                            if res.closed {
                                addSpan(start..<res.end, .string)
                                i = res.end
                                continue
                            } else {
                                addSpan(start..<end, .string)
                                subState = .inBacktickString
                                i = end
                                break
                            }
                        }

                        // number
                        if b?.isAsciiDigit == true || (b == FC.period && i + 1 < end && storage.ascii(at: i + 1)?.isAsciiDigit == true) {
                            let start = i
                            i = scanNumber(from: i)
                            addSpan(start..<i, .number)
                            continue
                        }

                        // identifier
                        if b?.isIdentStartAZ_ == true || (b == nil && isNonASCII(at: i)) {
                            let start = i
                            i = skipIdentifier(from: i + 1, to: end)
                            let wordRange = start..<i
                            if collectSpans, matchesKeyword(in: wordRange) {
                                addSpan(wordRange, .keyword)
                            }
                            continue
                        }

                        // braces
                        if b == FC.leftBrace {
                            braceDepth += 1
                            i += 1
                            continue
                        }

                        if b == FC.rightBrace {
                            if braceDepth == 1 {
                                // interpolation end
                                addSpan(i..<(i + 1), .string) // } をテンプレート扱いに寄せる
                                i += 1

                                // template text 再開
                                let (newState, next) = processTemplateText(from: i, segmentStart: i)
                                state = newState
                                i = next

                                if i >= end { return state }
                                continue mainLoop
                            } else {
                                braceDepth -= 1
                                i += 1
                                continue
                            }
                        }

                        i += 1

                    case .inBlockComment:
                        let start = i
                        let res = scanBlockComment(from: i)
                        if res.closed {
                            addSpan(start..<res.end, .comment)
                            i = res.end
                            subState = .normal
                            continue
                        } else {
                            addSpan(start..<end, .comment)
                            i = end
                            break
                        }

                    case .inSingleQuote:
                        let start = i
                        let res = scanQuotedBody(from: i, quote: FC.singleQuote)
                        if res.closed {
                            addSpan(start..<res.end, .string)
                            i = res.end
                            subState = .normal
                            continue
                        } else {
                            addSpan(start..<end, .string)
                            i = end
                            break
                        }

                    case .inDoubleQuote:
                        let start = i
                        let res = scanQuotedBody(from: i, quote: FC.doubleQuote)
                        if res.closed {
                            addSpan(start..<res.end, .string)
                            i = res.end
                            subState = .normal
                            continue
                        } else {
                            addSpan(start..<end, .string)
                            i = end
                            break
                        }

                    case .inBacktickString:
                        let start = i
                        let res = scanQuotedBody(from: i, quote: FC.backtick)
                        if res.closed {
                            addSpan(start..<res.end, .string)
                            i = res.end
                            subState = .normal
                            continue
                        } else {
                            addSpan(start..<end, .string)
                            i = end
                            break
                        }
                    }
                }

                // 行末。template interpolation 継続
                return .inTemplateInterpolation(braceDepth: braceDepth, subState: subState)
            }
        }
    }
}
