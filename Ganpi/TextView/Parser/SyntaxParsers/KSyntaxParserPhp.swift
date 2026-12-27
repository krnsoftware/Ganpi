//
//  KSyntaxParserPhp.swift
//
//  Ganpi - macOS Text Editor
//
//  Created by KARINO Masatsugu for Ganpi Project,
//  with architectural assistance by Sebastian, his loyal AI butler.
//  All rights reserved.
//

import AppKit

/// PHP（テンプレート混在）向け
/// - `<?php ... ?>` / `<?= ... ?>` / `<? ... ?>` を PHP として解釈
/// - PHP 以外（HTML 部分）は comment color でグレーアウト
/// - PHP 内は `//` `#` `/* */` と `'` `"` `` ` ``、heredoc/nowdoc を基本サポート
///
/// 注:
/// - `<?xml ... ?>` は XML の PI として扱い、PHP open と誤認しない。
final class KSyntaxParserPhp: KSyntaxParser {

    // MARK: - Types

    private enum KEndState: Equatable {
        case html
        case phpNeutral
        case phpBlockComment
        case phpSingleQuote
        case phpDoubleQuote
        case phpBacktick
        case phpHeredoc(label: [UInt8], length: Int, isNowdoc: Bool)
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
    private let _binaryDigits = Array("01_".utf8)
    private let _octalDigits = Array("01234567_".utf8)
    private lazy var _keywordTexts = keywords.map { String(decoding: $0, as: UTF8.self) }

    // MARK: - Init

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .php)
    }

    // MARK: - Override

    override var lineCommentPrefix: String? { "//" }

    override func ensureUpToDate(for range: Range<Int>) {
        if _lines.isEmpty {
            let _ = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .html) }
            if _lines.isEmpty { return }
        }

        let plan = consumeRescanPlan(for: range)

        if plan.lineDelta != 0 {
            applyLineDelta(lines: &_lines,
                           spliceIndex: plan.spliceIndex,
                           lineDelta: plan.lineDelta) { KLineInfo(endState: .html) }
        }

        let rebuilt = syncLineBuffer(lines: &_lines) { KLineInfo(endState: .html) }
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
        guard !range.isEmpty else { return [] }

        let lineIndex = storage.lineIndex(at: range.lowerBound)
        if lineIndex < 0 || lineIndex >= _lines.count { return [] }

        let lineRange = storage.lineRange(atLineIndex: lineIndex)
        let paintRange = range.clamped(to: lineRange)
        if paintRange.isEmpty { return [] }

        let startState: KEndState = (lineIndex > 0) ? _lines[lineIndex - 1].endState : .html
        let keywordCatalog = _keywordTexts

        var spans: [KAttributedSpan] = []
        spans.reserveCapacity(24)

        @inline(__always)
        func emitSpan(_ tokenRange: Range<Int>, _ role: KFunctionalColor) {
            let clipped = tokenRange.clamped(to: paintRange)
            if clipped.isEmpty { return }
            spans.append(makeSpan(range: clipped, role: role))
        }

        let _ = parseLine(lineRange: lineRange,
                          startState: startState,
                          keywords: keywordCatalog,
                          emit: emitSpan)

        return spans
    }

    override func wordRange(at index: Int) -> Range<Int>? {
        // completion の単語はASCII識別子文字と非ASCII文字から成る。
        // `$foo` の場合は '$' を除いた foo を返す。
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

    override func outline(in range: Range<Int>?) -> [KOutlineItem] {
        let count = storage.count
        if count == 0 { return [] }

        let scanRange: Range<Int> = {
            if let r = range {
                let lower = max(0, min(r.lowerBound, count))
                let upper = max(0, min(r.upperBound, count))
                return (lower < upper) ? (lower..<upper) : (0..<0)
            }
            return 0..<count
        }()
        if scanRange.isEmpty { return [] }

        ensureUpToDate(for: scanRange)

        // ローカル関数は最小限
        func lowerAscii(_ b: UInt8?) -> UInt8? {
            guard let b else { return nil }
            if b >= 0x41 && b <= 0x5A { return b + 0x20 }
            return b
        }

        func matchWordCI(_ word: [UInt8], at index: Int, end: Int) -> Bool {
            if index + word.count > end { return false }
            if index > scanRange.lowerBound, isIdentifierPart(at: index - 1) { return false }
            for i in 0..<word.count {
                if lowerAscii(storage.ascii(at: index + i)) != word[i] { return false }
            }
            let right = index + word.count
            if right < end, isIdentifierPart(at: right) { return false }
            return true
        }

        let wNamespace = Array("namespace".utf8)
        let wClass = Array("class".utf8)
        let wInterface = Array("interface".utf8)
        let wTrait = Array("trait".utf8)
        let wEnum = Array("enum".utf8)
        let wFunction = Array("function".utf8)

        enum Mode { case html, php, lineComment, blockComment, sQuote, dQuote, backtick }
        var mode: Mode = .html
        var braceDepth = 0

        var items: [KOutlineItem] = []
        items.reserveCapacity(128)

        var i = scanRange.lowerBound
        let end = scanRange.upperBound

        while i < end {
            let b = storage.ascii(at: i)

            switch mode {
            case .html:
                guard let open = storage.find("<?", in: i..<end, direction: .forward)?.lowerBound else {
                    return items
                }
                // <?xml は除外（短縮タグ誤認回避）
                if open + 4 < end,
                   lowerAscii(storage.ascii(at: open + 2)) == 0x78,
                   lowerAscii(storage.ascii(at: open + 3)) == 0x6D,
                   lowerAscii(storage.ascii(at: open + 4)) == 0x6C {
                    i = open + 2
                    continue
                }
                mode = .php
                i = open + 2

            case .lineComment:
                guard let lf = storage.scan(in: i..<end, targets: [FC.lf], escape: nil)?.index else {
                    return items
                }
                mode = .php
                i = lf + 1

            case .blockComment:
                guard let close = storage.find("*/", in: i..<end, direction: .forward) else {
                    return items
                }
                mode = .php
                i = close.upperBound

            case .sQuote, .dQuote, .backtick:
                let quote: UInt8
                switch mode {
                case .sQuote: quote = FC.singleQuote
                case .dQuote: quote = FC.doubleQuote
                default: quote = FC.backtick
                }
                guard let close = storage.scan(in: i..<end, targets: [quote], escape: FC.backSlash)?.index else {
                    return items
                }
                mode = .php
                i = close + 1

            case .php:
                // ?> で HTMLへ
                if b == FC.question, i + 1 < end, storage.ascii(at: i + 1) == FC.gt {
                    mode = .html
                    i += 2
                    continue
                }

                // コメント/文字列（軽量版）
                if b == FC.numeric { mode = .lineComment; i += 1; continue } // '#'
                if b == FC.slash, i + 1 < end {
                    let b1 = storage.ascii(at: i + 1)
                    if b1 == FC.slash { mode = .lineComment; i += 2; continue }
                    if b1 == FC.asterisk { mode = .blockComment; i += 2; continue }
                }
                if b == FC.singleQuote { mode = .sQuote; i += 1; continue }
                if b == FC.doubleQuote { mode = .dQuote; i += 1; continue }
                if b == FC.backtick { mode = .backtick; i += 1; continue }

                // ネスト概算（neutral 中のみ）
                if b == FC.leftBrace { braceDepth += 1; i += 1; continue }
                if b == FC.rightBrace { braceDepth = max(0, braceDepth - 1); i += 1; continue }

                // キーワード検出
                if isIdentifierStart(at: i) {
                    // namespace Foo\Bar;
                    if matchWordCI(wNamespace, at: i, end: end) {
                        var p = i + wNamespace.count
                        p = skipSpaces(from: p, to: end)
                        if p < end, storage.ascii(at: p) == FC.backSlash { p += 1 }
                        if p < end, isIdentifierStart(at: p) {
                            var q = skipIdentifier(from: p + 1, to: end)
                            while q + 1 < end, storage.ascii(at: q) == FC.backSlash,
                                  isIdentifierStart(at: q + 1) {
                                q = skipIdentifier(from: q + 2, to: end)
                            }
                            items.append(KOutlineItem(kind: .module, nameRange: p..<q, level: braceDepth, isSingleton: false))
                        }
                        i += wNamespace.count
                        continue
                    }

                    // class/interface/trait/enum Name
                    let kindWordLen: (KOutlineItem.Kind, Int)? = {
                        if matchWordCI(wClass, at: i, end: end) { return (.class, wClass.count) }
                        if matchWordCI(wInterface, at: i, end: end) { return (.class, wInterface.count) }
                        if matchWordCI(wTrait, at: i, end: end) { return (.class, wTrait.count) }
                        if matchWordCI(wEnum, at: i, end: end) { return (.class, wEnum.count) }
                        return nil
                    }()

                    if let (kind, len) = kindWordLen {
                        var p = i + len
                        p = skipSpaces(from: p, to: end)
                        if p < end, isIdentifierStart(at: p) {
                            let q = skipIdentifier(from: p + 1, to: end)
                            items.append(KOutlineItem(kind: kind, nameRange: p..<q, level: braceDepth, isSingleton: false))
                        }
                        i += len
                        continue
                    }

                    // function name(...) （無名 function(...) は除外）
                    if matchWordCI(wFunction, at: i, end: end) {
                        var p = i + wFunction.count
                        p = skipSpaces(from: p, to: end)
                        if p < end, storage.ascii(at: p) == FC.ampersand {
                            p += 1
                            p = skipSpaces(from: p, to: end)
                        }
                        if p < end, storage.ascii(at: p) == FC.leftParen {
                            i += wFunction.count
                            continue
                        }
                        if p < end, isIdentifierStart(at: p) {
                            let q = skipIdentifier(from: p + 1, to: end)
                            items.append(KOutlineItem(kind: .method, nameRange: p..<q, level: braceDepth, isSingleton: false))
                        }
                        i += wFunction.count
                        continue
                    }

                    // 識別子を飛ばす
                    i = skipIdentifier(from: i + 1, to: end)
                    continue
                }

                i += 1
            }
        }

        return items
    }

    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        let count = storage.count
        if count == 0 { return (nil, nil) }

        let pos = max(0, min(index, count))
        if count >= 1 {
            let ensureLower = max(0, min(pos, count - 1))
            ensureUpToDate(for: ensureLower..<(ensureLower + 1))
        }

        let items = outline(in: nil)
        if items.isEmpty { return (nil, nil) }

        var outer: String? = nil
        var inner: String? = nil

        for item in items {
            if item.nameRange.lowerBound > pos { break }
            switch item.kind {
            case .module, .class:
                outer = storage.string(in: item.nameRange)
            case .method:
                inner = storage.string(in: item.nameRange)
            case .heading:
                break
            }
        }
        if let o = outer, let i = inner {
            return ("\(o) :: ", i)
        }
        return (outer, inner)
    }

    // MARK: - Private (scanning utilities)

    // PHPの従来の非ASCII識別子の扱いを維持する（CRLFは含めない）。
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

    private func skipSpaces(from start: Int, to end: Int) -> Int {
        return storage.skip(in: start..<end, allowed: _spaceBytes,
                            includeNonASCII: false, direction: .forward)?.upperBound ?? start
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

        var state: KEndState = (startLine > 0) ? _lines[startLine - 1].endState : .html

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

    private func emitNothing(_ range: Range<Int>, _ role: KFunctionalColor) {
        // no-op
    }

    // MARK: - Private (lexer)

    /// 1行（LFを含まない）を走査して span 生成＋行末状態を返す
    /// - keywords=nil の場合は keyword 判定を行わない（scan用途）
    private func parseLine(
        lineRange: Range<Int>,
        startState: KEndState,
        keywords: [String]?,
        emit: (Range<Int>, KFunctionalColor) -> Void
    ) -> KEndState {

        if lineRange.isEmpty { return startState }

        let end = lineRange.upperBound
        var i = lineRange.lowerBound
        var state = startState

        @inline(__always)
        func isSpaceOrTab(_ b: UInt8?) -> Bool { b == FC.space || b == FC.tab }

        @inline(__always)
        func skipIndent(_ from: Int) -> Int {
            return skipSpaces(from: from, to: end)
        }

        @inline(__always)
        func scanToUnescapedQuote(_ quote: UInt8, from start: Int) -> Int? {
            if start >= end { return nil }
            return storage.scan(in: start..<end, targets: [quote], escape: FC.backSlash)?.index
        }

        @inline(__always)
        func scanToBlockCommentEnd(from start: Int) -> Int? {
            return storage.find("*/", in: start..<end, direction: .forward)?.lowerBound
        }

        @inline(__always)
        func findPhpOpen(from start: Int) -> Int? {
            return storage.find("<?", in: start..<end, direction: .forward)?.lowerBound
        }

        @inline(__always)
        func isPhpCloseTag(at index: Int) -> Bool {
            if index + 1 >= end { return false }
            return storage.ascii(at: index) == FC.question && storage.ascii(at: index + 1) == FC.gt
        }

        @inline(__always)
        func isXmlProcessingInstruction(at openIndex: Int) -> Bool {
            if openIndex + 4 >= end { return false }
            let b2 = storage.ascii(at: openIndex + 2)
            let b3 = storage.ascii(at: openIndex + 3)
            let b4 = storage.ascii(at: openIndex + 4)
            let x = (b2 == 0x78 || b2 == 0x58) // x/X
            let m = (b3 == 0x6D || b3 == 0x4D) // m/M
            let l = (b4 == 0x6C || b4 == 0x4C) // l/L
            return x && m && l
        }

        @inline(__always)
        func scanNumber(from start: Int) -> Int {
            func skipDigits(from index: Int, allowed: [UInt8]) -> Int {
                return storage.skip(in: index..<end, allowed: allowed,
                                    includeNonASCII: false, direction: .forward)?.upperBound ?? index
            }

            if storage.ascii(at: start) == 0x30, start + 1 < end,
               let prefix = storage.ascii(at: start + 1) {
                switch prefix {
                case 0x78, 0x58: return skipDigits(from: start + 2, allowed: _hexDigits)
                case 0x62, 0x42: return skipDigits(from: start + 2, allowed: _binaryDigits)
                case 0x6F, 0x4F: return skipDigits(from: start + 2, allowed: _octalDigits)
                default: break
                }
            }

            var j = skipDigits(from: start, allowed: _decimalDigits)
            if j + 1 < end, storage.ascii(at: j) == FC.period,
               storage.ascii(at: j + 1)?.isAsciiDigit == true {
                j = skipDigits(from: j + 1, allowed: _decimalDigits)
            }

            if j < end {
                let b = storage.ascii(at: j)
                if b == 0x65 || b == 0x45 {
                    var k = j + 1
                    if k < end, storage.ascii(at: k) == FC.plus || storage.ascii(at: k) == FC.minus {
                        k += 1
                    }
                    let last = skipDigits(from: k, allowed: _decimalDigits)
                    if last > k { j = last }
                }
            }
            return j
        }

        while i < end {
            switch state {
            case .html:
                guard let open = findPhpOpen(from: i) else {
                    emit(i..<end, .tag)
                    return .html
                }

                if isXmlProcessingInstruction(at: open) {
                    // "<?" だけ消費して次を探す（XHTML前提でも安全側に寄せる）
                    let next = min(open + 2, end)
                    if next > i { emit(i..<next, .tag) }
                    i = next
                    continue
                }

                if open > i {
                    emit(i..<open, .tag)
                }

                // open tag length
                var openLen = 2 // "<?"
                if open + 2 < end, storage.ascii(at: open + 2) == FC.equals {
                    openLen = 3 // "<?="
                } else if open + 4 < end {
                    // <?php (case-insensitive)
                    let b2 = storage.ascii(at: open + 2)
                    let b3 = storage.ascii(at: open + 3)
                    let b4 = storage.ascii(at: open + 4)
                    let p = (b2 == 0x70 || b2 == 0x50) // p/P
                    let h = (b3 == 0x68 || b3 == 0x48) // h/H
                    let p2 = (b4 == 0x70 || b4 == 0x50)
                    if p && h && p2 { openLen = 5 }
                }

                let tagEnd = min(open + openLen, end)
                emit(open..<tagEnd, .keyword)
                i = tagEnd
                state = .phpNeutral
                continue

            case .phpBlockComment:
                if let close = scanToBlockCommentEnd(from: i) {
                    let endIndex = min(close + 2, end)
                    emit(i..<endIndex, .comment)
                    i = endIndex
                    state = .phpNeutral
                    continue
                }
                emit(i..<end, .comment)
                return .phpBlockComment

            case .phpSingleQuote:
                if let q = scanToUnescapedQuote(FC.singleQuote, from: i) {
                    let endIndex = min(q + 1, end)
                    emit(i..<endIndex, .string)
                    i = endIndex
                    state = .phpNeutral
                    continue
                }
                emit(i..<end, .string)
                return .phpSingleQuote

            case .phpDoubleQuote:
                if let q = scanToUnescapedQuote(FC.doubleQuote, from: i) {
                    let endIndex = min(q + 1, end)
                    emit(i..<endIndex, .string)
                    i = endIndex
                    state = .phpNeutral
                    continue
                }
                emit(i..<end, .string)
                return .phpDoubleQuote

            case .phpBacktick:
                if let q = scanToUnescapedQuote(FC.backtick, from: i) {
                    let endIndex = min(q + 1, end)
                    emit(i..<endIndex, .string)
                    i = endIndex
                    state = .phpNeutral
                    continue
                }
                emit(i..<end, .string)
                return .phpBacktick

            case .phpHeredoc(let label, let length, _):
                let head = skipIndent(i)
                if head + length <= end,
                   storage.compare(head..<(head + length), with: String(decoding: label, as: UTF8.self)) == 0 {
                    let after = head + length
                    if after == end || storage.ascii(at: after) == FC.semicolon || isSpaceOrTab(storage.ascii(at: after)) {
                        emit(i..<after, .string)
                        i = after
                        state = .phpNeutral
                        continue
                    }
                }
                emit(i..<end, .string)
                return state

            case .phpNeutral:
                let b = storage.ascii(at: i)

                if isPhpCloseTag(at: i) {
                    emit(i..<(i + 2), .keyword)
                    i += 2
                    state = .html
                    continue
                }

                if isSpaceOrTab(b) {
                    i = skipSpaces(from: i, to: end)
                    continue
                }

                if b == FC.numeric { // '#'
                    emit(i..<end, .comment)
                    return .phpNeutral
                }

                if b == FC.slash {
                    if i + 1 < end {
                        let b1 = storage.ascii(at: i + 1)
                        if b1 == FC.slash {
                            emit(i..<end, .comment)
                            return .phpNeutral
                        }
                        if b1 == FC.asterisk {
                            let bodyStart = i + 2
                            if bodyStart < end, let close = scanToBlockCommentEnd(from: bodyStart) {
                                let endIndex = min(close + 2, end)
                                emit(i..<endIndex, .comment)
                                i = endIndex
                                continue
                            }
                            emit(i..<end, .comment)
                            return .phpBlockComment
                        }
                    }
                    i += 1
                    continue
                }

                if b == FC.singleQuote {
                    let start = i
                    let bodyStart = i + 1
                    if let q = scanToUnescapedQuote(FC.singleQuote, from: bodyStart) {
                        let endIndex = min(q + 1, end)
                        emit(start..<endIndex, .string)
                        i = endIndex
                        continue
                    }
                    emit(start..<end, .string)
                    return .phpSingleQuote
                }

                if b == FC.doubleQuote {
                    let start = i
                    let bodyStart = i + 1
                    if let q = scanToUnescapedQuote(FC.doubleQuote, from: bodyStart) {
                        let endIndex = min(q + 1, end)
                        emit(start..<endIndex, .string)
                        i = endIndex
                        continue
                    }
                    emit(start..<end, .string)
                    return .phpDoubleQuote
                }

                if b == FC.backtick {
                    let start = i
                    let bodyStart = i + 1
                    if let q = scanToUnescapedQuote(FC.backtick, from: bodyStart) {
                        let endIndex = min(q + 1, end)
                        emit(start..<endIndex, .string)
                        i = endIndex
                        continue
                    }
                    emit(start..<end, .string)
                    return .phpBacktick
                }

                // heredoc / nowdoc: <<<LABEL / <<<'LABEL' / <<<"LABEL"
                if b == FC.lt, (i + 2) < end, storage.ascii(at: i + 1) == FC.lt, storage.ascii(at: i + 2) == FC.lt {
                    let j = skipSpaces(from: i + 3, to: end)
                    if j < end {
                        var isNowdoc = false
                        var labelStart = j
                        var labelEnd = j

                        if storage.ascii(at: j) == FC.singleQuote || storage.ascii(at: j) == FC.doubleQuote {
                            // 上の条件で引用符であることを確認済み。
                            let q = storage.ascii(at: j) == FC.singleQuote ? FC.singleQuote : FC.doubleQuote
                            let bodyStart = j + 1
                            if bodyStart < end, let qpos = storage.scan(in: bodyStart..<end, targets: [q], escape: nil)?.index {
                                labelStart = bodyStart
                                labelEnd = qpos
                                isNowdoc = (q == FC.singleQuote)
                            } else {
                                i += 3
                                continue
                            }
                        } else {
                            if !isIdentifierStart(at: j) {
                                i += 3
                                continue
                            }
                            labelStart = j
                            labelEnd = skipIdentifier(from: j + 1, to: end)
                        }

                        if labelEnd > labelStart {
                            let labelBytes = Array(storage.string(in: labelStart..<labelEnd).utf8)
                            emit(i..<end, .string)
                            return .phpHeredoc(label: labelBytes, length: labelEnd - labelStart, isNowdoc: isNowdoc)
                        }
                    }
                }

                if b == FC.dollar {
                    let start = i
                    var j = i + 1
                    if j < end, isIdentifierStart(at: j) {
                        j = skipIdentifier(from: j + 1, to: end)
                        emit(start..<j, .variable)
                        i = j
                        continue
                    }
                    emit(start..<(start + 1), .variable)
                    i += 1
                    continue
                }

                if b?.isAsciiDigit == true {
                    let start = i
                    let j = scanNumber(from: i)
                    if j > start {
                        emit(start..<j, .number)
                        i = j
                        continue
                    }
                }

                if isIdentifierStart(at: i) {
                    let start = i
                    let j = skipIdentifier(from: i + 1, to: end)
                    let wordRange = start..<j
                    if let keywords, matchesKeyword(in: wordRange, keywords: keywords) {
                        emit(wordRange, .keyword)
                    }
                    i = j
                    continue
                }

                i += 1
                continue
            }
        }

        return state
    }
}
