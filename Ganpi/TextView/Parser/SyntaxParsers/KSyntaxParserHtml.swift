//
//  KSyntaxParserHtml.swift
//  Ganpi
//
//  Created by KARINO Masatsugu,
//  with architectural assistance by Sebastian, his loyal AI butler.
//

import AppKit

final class KSyntaxParserHtml: KSyntaxParser {

    // MARK: - Types

    private enum KTagOpenKind: Equatable {
        case normal
        case script
        case style
    }

    private enum KEndState: Equatable {
        case neutral
        case inComment
        case inScript
        case inStyle
        case inTag(kind: KTagOpenKind)
        case inTagQuote(kind: KTagOpenKind, quote: UInt8)
    }

    private struct KLineInfo {
        var endState: KEndState
    }

    // MARK: - Properties

    private var _lines: [KLineInfo] = []

    private let _commentStart = "<!--"
    private let _commentEnd = "-->"

    private let _scriptLower: [UInt8] = Array("script".utf8)
    private let _styleLower:  [UInt8] = Array("style".utf8)

    private let _spaces: [UInt8] = [FC.space, FC.tab]
    private let _headingWhitespace: [UInt8] = [FC.space, FC.tab, FC.lf, FC.cr]
    private let _nameStartBytes: [UInt8] = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_:".utf8)
    private let _namePartBytes: [UInt8] = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_:0123456789-".utf8)
    private let _entityBytes: [UInt8] = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_".utf8)

    // MARK: - Init

    override init(storage: KTextStorageReadable, type: KSyntaxType = .html) {
        super.init(storage: storage, type: type)
    }

    // MARK: - Override

    override func ensureUpToDate(for range: Range<Int>) {
        if _lines.isEmpty {
            let _ = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .neutral) }
            if _lines.isEmpty { return }
        }

        let plan = consumeRescanPlan(for: range)

        if plan.lineDelta != 0 {
            applyLineDelta(lines: &_lines,
                           spliceIndex: plan.spliceIndex,
                           lineDelta: plan.lineDelta) { KLineInfo(endState: .neutral) }
        }

        let rebuilt = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .neutral) }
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

        let lineRange = storage.lineRange(contains: range)
        guard !lineRange.isEmpty else { return [] }

        let lineIndex = storage.lineIndex(at: lineRange.lowerBound)
        let startState: KEndState = (lineIndex > 0 && lineIndex - 1 < _lines.count) ? _lines[lineIndex - 1].endState : .neutral

        var spans: [KAttributedSpan] = []
        spans.reserveCapacity(8)

        _ = parseLine(lineRange: lineRange, clampTo: range, startState: startState, collectSpans: true, spans: &spans)
        return spans
    }

    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        if storage.count == 0 { return (nil, nil) }
        if index < 0 || index > storage.count { return (nil, nil) }

        // index が末尾の場合は直前を参照（lineIndex計算のため）
        let safeIndex = min(max(0, index), max(0, storage.count - 1))
        ensureUpToDate(for: safeIndex..<(safeIndex + 1))

        let lineIndex = storage.lineIndex(at: safeIndex)

        var outerRange: Range<Int>? = nil
        var innerRange: Range<Int>? = nil

        // 後方から探す：直近の h2 を inner、直近の h1 を outer とする。
        // h1 が見つかった時点で確定（それより前の h2 は別章なので採用しない）。
        var line = min(lineIndex, max(0, _lines.count - 1))
        while line >= 0 {
            let lineRange = storage.lineRange(atLineIndex: line)

            // 1行目（caret行）だけは caret より後を見ない
            let limit = (line == lineIndex) ? safeIndex : lineRange.upperBound

            // 行頭状態（script/style/comment 等を避ける）
            let startState: KEndState = (line > 0 && line - 1 < _lines.count) ? _lines[line - 1].endState : .neutral
            if isSkippableForHeadingSearch(startState) == false {
                let headings = collectHeadingsInLine(lineRange: lineRange, limit: limit)
                if !headings.isEmpty {
                    // 同一行に複数見出しがある場合、後ろから処理
                    for h in headings.reversed() {
                        if innerRange == nil && h.level == 2 {
                            innerRange = h.titleRange
                            continue
                        }
                        if outerRange == nil && h.level == 1 {
                            outerRange = h.titleRange
                            break
                        }
                    }
                    if outerRange != nil { break }
                }
            }

            line -= 1
        }

        let outer = outerRange.map { storage.string(in: $0) }
        let inner = innerRange.map { storage.string(in: $0) }
        return (outer, inner)
    }

    override func outline(in range: Range<Int>?) -> [KOutlineItem] {
        if storage.count == 0 { return [] }

        let target: Range<Int> = {
            if let r = range {
                let lower = max(0, min(r.lowerBound, storage.count))
                let upper = max(0, min(r.upperBound, storage.count))
                if lower >= upper { return 0..<0 }
                return lower..<upper
            }
            return 0..<storage.count
        }()

        if target.isEmpty { return [] }

        ensureUpToDate(for: target)
        if _lines.isEmpty { return [] }

        let startLine = storage.lineIndex(at: target.lowerBound)
        let endLine = storage.lineIndex(at: min(max(target.lowerBound, target.upperBound - 1), storage.count - 1))

        var items: [KOutlineItem] = []
        items.reserveCapacity(64)

        let maxLine = max(0, _lines.count - 1)
        let fromLine = max(0, min(startLine, maxLine))
        let toLine = max(0, min(endLine, maxLine))
        if fromLine > toLine { return [] }

        for line in fromLine...toLine {
            let startState: KEndState = (line > 0 && line - 1 < _lines.count) ? _lines[line - 1].endState : .neutral
            if isSkippableForHeadingSearch(startState) { continue }

            let lineRange = storage.lineRange(atLineIndex: line)
            if lineRange.isEmpty { continue }

            var i = max(lineRange.lowerBound, target.lowerBound)
            let end = min(lineRange.upperBound, target.upperBound)

            while i < end, let open = storage.scan(in: i..<end, targets: [FC.lt], escape: nil) {
                i = open.index
                guard let level = headingLevelIfStart(at: i, to: end) else {
                    i += 1
                    continue
                }

                if let hit = collectHeadingUnlimited(from: i, headingLevel: level, target: target) {
                    items.append(KOutlineItem(kind: .heading,
                                              nameRange: hit.titleRange,
                                              level: level,
                                              isSingleton: false))
                    i = hit.nextIndex
                    continue
                }

                i += 1
            }
        }

        return items
    }

    // MARK: - Heading scan helpers

    private func isSkippableForHeadingSearch(_ state: KEndState) -> Bool {
        switch state {
        case .neutral:
            return false
        case .inComment, .inScript, .inStyle, .inTag, .inTagQuote:
            return true
        }
    }

    private struct HeadingHit {
        let level: Int              // 1..6
        let titleRange: Range<Int>  // 見出し本文（trim済）
        let openStart: Int          // "<hN" の位置（ソート用）
    }

    /// 1行内で完結している <h1>..</h1> ～ <h6>..</h6> を拾う（現段階は単行限定）
    /// limit は「この位置より前のみ見る」（caret行で使う）
    private func collectHeadingsInLine(lineRange: Range<Int>, limit: Int) -> [HeadingHit] {
        let end = min(lineRange.upperBound, limit)
        if end <= lineRange.lowerBound { return [] }

        var hits: [HeadingHit] = []
        hits.reserveCapacity(2)

        var i = lineRange.lowerBound
        while let open = storage.scan(in: i..<end, targets: [FC.lt], escape: nil) {
            i = open.index
            guard let level = headingLevelIfStart(at: i, to: end) else {
                i += 1
                continue
            }

            // 従来通り、開始タグの最初の '>' までを読み飛ばす。
            guard let gt = findByte(FC.gt, from: i + 3, to: end) else { break }
            let openTagEnd = gt + 1

            guard let closeStart = findHeadingCloseStart(level: level, from: openTagEnd, to: end) else {
                i = openTagEnd
                continue
            }

            // 現在位置表示では従来の見出し本文範囲を維持する。
            let titleRange = trim(openTagEnd..<closeStart, allowed: _spaces)
            hits.append(HeadingHit(level: level, titleRange: titleRange, openStart: i))
            i = closeStart + 1
        }

        return hits
    }

    // MARK: - Scanning

    private func scanFrom(line startLine: Int, minLine: Int) {
        if _lines.isEmpty { return }

        var state: KEndState = (startLine > 0) ? _lines[startLine - 1].endState : .neutral

        var line = startLine
        while line < _lines.count {
            let lineRange = storage.lineRange(atLineIndex: line)

            let old = _lines[line].endState
            var dummySpans: [KAttributedSpan] = []
            let new = parseLine(lineRange: lineRange, clampTo: lineRange, startState: state, collectSpans: false, spans: &dummySpans)


            _lines[line].endState = new
            state = new

            if line >= minLine && new == old {
                break
            }

            line += 1
        }
    }

    @discardableResult
    private func parseLine(lineRange: Range<Int>,
                           clampTo requested: Range<Int>,
                           startState: KEndState,
                           collectSpans: Bool,
                           spans: inout [KAttributedSpan]) -> KEndState {

        let end = min(lineRange.upperBound, storage.count)
        var i = max(lineRange.lowerBound, 0)

        var state = startState

        @inline(__always)
        func addSpan(_ r: Range<Int>, _ role: KFunctionalColor) {
            if !collectSpans { return }
            if r.isEmpty { return }

            let lower = max(r.lowerBound, requested.lowerBound)
            let upper = min(r.upperBound, requested.upperBound)
            if lower >= upper { return }

            spans.append(makeSpan(range: lower..<upper, role: role))
        }

        while i < end {
            switch state {
            case .inComment:
                if let close = storage.find(_commentEnd, in: i..<end, direction: .forward) {
                    addSpan(i..<close.upperBound, .comment)
                    i = close.upperBound
                    state = .neutral
                } else {
                    addSpan(i..<end, .comment)
                    i = end
                }

            case .inScript:
                if let closeTagStart = findCloseTagStart(nameLower: _scriptLower, from: i, to: end) {
                    i = closeTagStart
                    state = .neutral
                } else {
                    i = end
                }

            case .inStyle:
                if let closeTagStart = findCloseTagStart(nameLower: _styleLower, from: i, to: end) {
                    i = closeTagStart
                    state = .neutral
                } else {
                    i = end
                }

            case .inTagQuote(let kind, let quote):
                if let q = findByte(quote, from: i, to: end) {
                    addSpan(i..<(q + 1), .string)
                    i = q + 1
                    state = .inTag(kind: kind)
                } else {
                    addSpan(i..<end, .string)
                    i = end
                }

            case .inTag(let kind):
                let result = parseTagBody(from: i, to: end, kind: kind, addSpan: addSpan)
                i = result.nextIndex
                state = result.endState

            case .neutral:
                // 通常の本文は、実際の '<' または '&' までまとめて読み飛ばす。
                guard let hit = storage.scan(in: i..<end, targets: [FC.lt, FC.ampersand],
                                             escape: nil) else { return state }
                i = hit.index

                if hit.ascii == FC.ampersand {
                    if let entityEnd = parseEntity(from: i, to: end) {
                        addSpan(i..<entityEnd, .number)
                        i = entityEnd
                    } else {
                        i += 1
                    }
                    continue
                }

                // comment
                let commentStartEnd = i + _commentStart.utf8.count
                if commentStartEnd <= end,
                   storage.compare(i..<commentStartEnd, with: _commentStart) == 0 {
                    if let close = storage.find(_commentEnd, in: commentStartEnd..<end,
                                                direction: .forward) {
                        addSpan(i..<close.upperBound, .comment)
                        i = close.upperBound
                        state = .neutral
                    } else {
                        addSpan(i..<end, .comment)
                        i = end
                        state = .inComment
                    }
                    continue
                }

                // tag / declaration
                let parsed = parseTag(from: i, to: end, addSpan: addSpan)
                i = parsed.nextIndex
                state = parsed.endState
            }
        }

        return state
    }

    // MARK: - Tag parsing

    private func parseTag(from index: Int,
                          to end: Int,
                          addSpan: (Range<Int>, KFunctionalColor) -> Void) -> (nextIndex: Int, endState: KEndState) {
        var i = index + 1

        // '</' / '<!' / '<?'
        var prefix: UInt8? = nil
        if i < end, let p = storage.ascii(at: i),
           p == FC.slash || p == FC.exclamation || p == FC.question {
            prefix = p
            i += 1
        }
        addSpan(index..<i, .tag)

        let nameStart = i
        if i < end, isHtmlNameStart(at: i) {
            i = nameEnd(from: i, to: end)
        }
        if i > nameStart {
            addSpan(nameStart..<i, .keyword)
        }

        // 開きタグのみ script/style を判定（従来通り閉じタグや宣言を除外）。
        var kind: KTagOpenKind = .normal
        if prefix != FC.slash, prefix != FC.exclamation {
            if isWordIgnoreCase(_scriptLower, in: nameStart..<i) {
                kind = .script
            } else if isWordIgnoreCase(_styleLower, in: nameStart..<i) {
                kind = .style
            }
        }
        return parseTagBody(from: i, to: end, kind: kind, addSpan: addSpan)
    }

    private func parseTagBody(from index: Int,
                              to end: Int,
                              kind: KTagOpenKind,
                              addSpan: (Range<Int>, KFunctionalColor) -> Void) -> (nextIndex: Int, endState: KEndState) {
        var i = index

        while i < end {
            let b = storage.ascii(at: i)

            if b == FC.gt {
                addSpan(i..<(i + 1), .tag)
                i += 1
                switch kind {
                case .script: return (i, .inScript)
                case .style: return (i, .inStyle)
                case .normal: return (i, .neutral)
                }
            }

            // '=' を伴わないクオート文字列（DOCTYPE等）も .string 扱い。
            if let quote = b, quote == FC.doubleQuote || quote == FC.singleQuote {
                // HTMLの引用符ではバックスラッシュをエスケープとして扱わない。
                guard let close = findByte(quote, from: i + 1, to: end) else {
                    addSpan(i..<end, .string)
                    return (end, .inTagQuote(kind: kind, quote: quote))
                }
                addSpan(i..<(close + 1), .string)
                i = close + 1
                continue
            }

            if b == FC.equals {
                addSpan(i..<(i + 1), .tag)
                i = skipSpaces(from: i + 1, to: end)
                if i >= end { break }

                if let quote = storage.ascii(at: i), quote == FC.doubleQuote || quote == FC.singleQuote {
                    guard let close = findByte(quote, from: i + 1, to: end) else {
                        addSpan(i..<end, .string)
                        return (end, .inTagQuote(kind: kind, quote: quote))
                    }
                    addSpan(i..<(close + 1), .string)
                    i = close + 1
                    continue
                }

                // クオート無し属性値
                let valueEnd = storage.scan(in: i..<end, targets: [FC.space, FC.tab, FC.gt],
                                             escape: nil)?.index ?? end
                if i < valueEnd { addSpan(i..<valueEnd, .string) }
                i = valueEnd
                continue
            }

            // 属性名や宣言中の名前相当。非ASCIIの名前も従来通り扱う。
            if b?.isAsciiAlpha == true || b == FC.underscore || b == FC.colon || b == nil {
                let range = storage.skip(in: i..<end, allowed: _namePartBytes,
                                         includeNonASCII: true, direction: .forward) ?? (i..<i)
                if !range.isEmpty {
                    addSpan(range, .tag)
                    i = range.upperBound
                    continue
                }
            }

            if b == FC.slash || b == FC.exclamation || b == FC.question {
                addSpan(i..<(i + 1), .tag)
            }
            i += 1
        }

        return (end, .inTag(kind: kind))
    }

    // MARK: - Entity

    private func parseEntity(from index: Int, to end: Int) -> Int? {
        // &name; / &#123; / &#x1A2B; （従来の軽量判定、ASCII実体のみ）。
        guard storage.ascii(at: index) == FC.ampersand else { return nil }
        let first = index + 1
        guard first < end else { return nil }

        var i = first
        if storage.ascii(at: i) == FC.numeric { i += 1 }
        i = storage.skip(in: i..<end, allowed: _entityBytes, includeNonASCII: false,
                         direction: .forward)?.upperBound ?? i
        guard i > first, i < end, storage.ascii(at: i) == FC.semicolon else { return nil }
        return i + 1
    }

    // MARK: - Close tag detection (script/style)

    private func findCloseTagStart(nameLower: [UInt8], from index: Int, to end: Int) -> Int? {
        // </name> または </name   > のみを閉じタグとして認める。
        var i = index
        while let open = storage.find("</", in: i..<end, direction: .forward) {
            i = open.lowerBound + 1
            let nameStart = open.upperBound
            let nameEnd = nameStart + nameLower.count
            if nameEnd > end { return nil }

            if !isWordIgnoreCase(nameLower, in: nameStart..<nameEnd) { continue }
            if nameEnd < end, isHtmlNamePart(at: nameEnd) { continue }

            let p = skipSpaces(from: nameEnd, to: end)
            if p < end, storage.ascii(at: p) == FC.gt { return open.lowerBound }
        }
        return nil
    }

    // MARK: - Utilities

    private func skipSpaces(from start: Int, to end: Int) -> Int {
        storage.skip(in: start..<end, allowed: _spaces, includeNonASCII: false,
                     direction: .forward)?.upperBound ?? start
    }

    private func trim(_ range: Range<Int>, allowed: [UInt8]) -> Range<Int> {
        let start = storage.skip(in: range, allowed: allowed, includeNonASCII: false,
                                 direction: .forward)?.upperBound ?? range.lowerBound
        let end = storage.skip(in: start..<range.upperBound, allowed: allowed, includeNonASCII: false,
                               direction: .backward)?.lowerBound ?? range.upperBound
        return start..<end
    }

    private func isHtmlNameStart(at index: Int) -> Bool {
        if let b = storage.ascii(at: index) {
            return b.isAsciiAlpha || b == FC.underscore || b == FC.colon
        }
        return storage.skip(in: index..<(index + 1), allowed: _nameStartBytes,
                            includeNonASCII: true, direction: .forward)?.isEmpty == false
    }

    private func isHtmlNamePart(at index: Int) -> Bool {
        if let b = storage.ascii(at: index) {
            return b.isAsciiAlpha || b.isAsciiDigit || b == FC.underscore || b == FC.colon || b == FC.minus
        }
        return storage.skip(in: index..<(index + 1), allowed: _namePartBytes,
                            includeNonASCII: true, direction: .forward)?.isEmpty == false
    }

    private func nameEnd(from start: Int, to end: Int) -> Int {
        storage.skip(in: (start + 1)..<end, allowed: _namePartBytes, includeNonASCII: true,
                     direction: .forward)?.upperBound ?? (start + 1)
    }

    private func isWordIgnoreCase(_ wordLower: [UInt8], in range: Range<Int>) -> Bool {
        if range.count != wordLower.count { return false }
        for (offset, expected) in wordLower.enumerated() {
            guard let b = storage.ascii(at: range.lowerBound + offset),
                  (b.isAsciiUpper ? b + 0x20 : b) == expected else { return false }
        }
        return true
    }

    private func findByte(_ b: UInt8, from index: Int, to end: Int) -> Int? {
        storage.scan(in: index..<end, targets: [b], escape: nil)?.index
    }

    private func headingLevelIfStart(at index: Int, to end: Int) -> Int? {
        // "<h1" ～ "<h6" / "<H1" ～ "<H6"
        guard index + 2 < end else { return nil }
        let h = storage.ascii(at: index + 1)
        guard h == UInt8(ascii: "h") || h == UInt8(ascii: "H"),
              let digit = storage.ascii(at: index + 2),
              digit >= UInt8(ascii: "1"), digit <= UInt8(ascii: "6") else { return nil }
        return Int(digit - UInt8(ascii: "0"))
    }

    private func findHeadingCloseStart(level: Int, from index: Int, to end: Int) -> Int? {
        let digit = UInt8(ascii: "0") + UInt8(level)
        var i = index
        while let close = storage.find("</", in: i..<end, direction: .forward) {
            let hIndex = close.upperBound
            if hIndex + 1 >= end { return nil }
            let h = storage.ascii(at: hIndex)
            if (h == UInt8(ascii: "h") || h == UInt8(ascii: "H")),
               storage.ascii(at: hIndex + 1) == digit {
                return close.lowerBound
            }
            i = close.lowerBound + 1
        }
        return nil
    }

    private struct HeadingCollectResult {
        let titleRange: Range<Int>
        let nextIndex: Int
    }

    private func collectHeadingUnlimited(from openStart: Int,
                                         headingLevel: Int,
                                         target: Range<Int>) -> HeadingCollectResult? {
        let totalEnd = min(target.upperBound, storage.count)

        // 開始タグと閉じタグを target 内で探す（物理行を跨いでもよい）。
        guard let gt = findByte(FC.gt, from: openStart, to: totalEnd) else { return nil }
        let contentStart = gt + 1
        guard contentStart < totalEnd,
              let closeStart = findHeadingCloseStart(level: headingLevel, from: contentStart,
                                                      to: totalEnd) else { return nil }

        // タグを飛ばし、最初のテキスト塊をアウトラインのタイトルにする。
        var p = contentStart
        var title = contentStart..<contentStart
        while p < closeStart {
            p = storage.skip(in: p..<closeStart, allowed: _headingWhitespace, includeNonASCII: false,
                             direction: .forward)?.upperBound ?? p
            if p >= closeStart { break }
            if storage.ascii(at: p) == FC.lt {
                p = findByte(FC.gt, from: p + 1, to: closeStart).map { $0 + 1 } ?? closeStart
                continue
            }
            let textEnd = findByte(FC.lt, from: p, to: closeStart) ?? closeStart
            title = trim(p..<textEnd, allowed: _headingWhitespace)
            break
        }

        return HeadingCollectResult(titleRange: title, nextIndex: min(closeStart + 1, totalEnd))
    }
}
