//
//  KSyntaxParserLog.swift
//
//  Ganpi - macOS Text Editor
//
//  Created by KARINO Masatsugu for Ganpi Project on 2026/03/08,
//  with architectural assistance by Sebastian, his loyal AI butler.
//  All rights reserved.
//

import AppKit

/// Generic log highlighter.
///
/// Targets common patterns across:
/// - syslog-like lines
/// - network equipment logs (Cisco/Yamaha/Juniper style)
/// - key=value logs (firewall/proxy/cloud)
/// - one-line JSON logs (NDJSON)
///
/// Design:
/// - line-oriented, no endState chain
/// - avoid expensive global regex
/// - prefer text storage scanning
final class KSyntaxParserLog: KSyntaxParser {

    // MARK: - Tokens

    private let _tokenError:   [UInt8] = Array("error".utf8)
    private let _tokenWarn:    [UInt8] = Array("warn".utf8)
    private let _tokenWarning: [UInt8] = Array("warning".utf8)
    private let _tokenInfo:    [UInt8] = Array("info".utf8)
    private let _tokenDebug:   [UInt8] = Array("debug".utf8)
    private let _tokenNotice:  [UInt8] = Array("notice".utf8)
    private let _tokenCrit:    [UInt8] = Array("crit".utf8)
    private let _tokenAlert:   [UInt8] = Array("alert".utf8)
    private let _tokenEmerg:   [UInt8] = Array("emerg".utf8)
    private let _tokenFatal:   [UInt8] = Array("fatal".utf8)

    private let _tokenSrc:     [UInt8] = Array("src".utf8)
    private let _tokenDst:     [UInt8] = Array("dst".utf8)
    private let _tokenSpt:     [UInt8] = Array("spt".utf8)
    private let _tokenDpt:     [UInt8] = Array("dpt".utf8)
    private let _tokenProto:   [UInt8] = Array("proto".utf8)
    private let _tokenAction:  [UInt8] = Array("action".utf8)

    private let _spaces: [UInt8] = [FC.space, FC.tab]
    private let _digits: [UInt8] = Array("0123456789".utf8)
    private let _addressBytes: [UInt8] = Array("0123456789.".utf8)
    private let _wordBytes: [UInt8] = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-./:=".utf8)
    private let _keyBytes: [UInt8] = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.".utf8)

    // MARK: - Init

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .log)
    }

    // MARK: - Detection

    override class func detectScore(content: String) -> Int? {
        if content.isEmpty { return nil }

        let maxLines = 200
        var checked = 0

        var timestampHits = 0
        var severityHits = 0
        var keyValueHits = 0
        var ipHits = 0
        var ciscoHits = 0

        for raw in content.split(separator: "\n", omittingEmptySubsequences: false) {
            if checked >= maxLines { break }
            checked += 1

            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if looksLikeIsoTimestamp(line) || looksLikeSyslogTimestamp(line) {
                timestampHits += 1
            }

            let lower = line.lowercased()
            if lower.contains(" error") || lower.contains(" error:") || lower.contains(" fatal") {
                severityHits += 1
            } else if lower.contains(" warn") || lower.contains(" warning") || lower.contains(" crit") || lower.contains(" alert") {
                severityHits += 1
            } else if lower.contains(" info") || lower.contains(" debug") || lower.contains(" notice") {
                severityHits += 1
            }

            if lower.contains("=") {
                var eq = 0
                for ch in lower where ch == "=" { eq += 1 }
                if eq >= 2 { keyValueHits += 1 }
            }

            if lower.contains("%") && lower.contains(":") {
                ciscoHits += 1
            }

            if containsIpv4Like(lower) { ipHits += 1 }
        }

        var score = 0
        if timestampHits >= 2 { score += 20 }
        if severityHits >= 2 { score += 20 }
        if keyValueHits >= 2 { score += 20 }
        if ipHits >= 2 { score += 10 }
        if ciscoHits >= 1 { score += 10 }

        if score >= 30 { return score }
        return nil
    }

    private class func looksLikeIsoTimestamp(_ line: String) -> Bool {
        if line.count < 10 { return false }
        let p = Array(line.prefix(10))
        if p.count < 10 { return false }
        if !p[0].isNumber || !p[1].isNumber || !p[2].isNumber || !p[3].isNumber { return false }
        if p[4] != "-" && p[4] != "/" { return false }
        return true
    }

    private class func looksLikeSyslogTimestamp(_ line: String) -> Bool {
        if line.count < 15 { return false }
        let p3 = line.prefix(3).lowercased()
        let months: Set<String> = ["jan","feb","mar","apr","may","jun","jul","aug","sep","oct","nov","dec"]
        return months.contains(String(p3))
    }

    private class func containsIpv4Like(_ lower: String) -> Bool {
        var dots = 0
        var digits = 0
        for ch in lower {
            if ch == "." { dots += 1 }
            else if ch.isNumber { digits += 1 }
        }
        return dots >= 3 && digits >= 4
    }

    // MARK: - Highlighting

    override func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] {
        if range.isEmpty { return [] }

        let lineRange = storage.lineRange(contains: range)
        if lineRange.isEmpty { return [] }

        let startLine = storage.lineIndex(at: lineRange.lowerBound)
        let endLine = storage.lineIndex(at: max(lineRange.upperBound - 1, lineRange.lowerBound))

        var spans: [KAttributedSpan] = []
        spans.reserveCapacity(64)

        @inline(__always)
        func emit(_ r: Range<Int>, _ role: KFunctionalColor) {
            let clipped = r.clamped(to: range)
            if clipped.isEmpty { return }
            spans.append(makeSpan(range: clipped, role: role))
        }

        for line in startLine...endLine {
            let lr = storage.lineRange(atLineIndex: line)
            if lr.isEmpty { continue }

            let head = skipSpaces(from: lr.lowerBound, to: lr.upperBound)
            if head >= lr.upperBound { continue }

            // comment line (#...)
            if storage.ascii(at: head) == FC.numeric {
                emit(lr, .comment)
                continue
            }

            // quoted strings
            let stringRanges = findQuotedStrings(in: head..<lr.upperBound)
            for sr in stringRanges { emit(sr, .string) }

            // timestamp near head
            if let ts = findTimestampRange(in: head..<lr.upperBound) {
                emit(ts, .number)
            }

            // Cisco %FAC-SEV-MNEMONIC:
            for pr in findCiscoPercentMessage(in: head..<lr.upperBound, stringRanges: stringRanges) {
                emit(pr, .keyword)
            }

            // key=value
            let pairs = findKeyValuePairs(in: head..<lr.upperBound, stringRanges: stringRanges)
            for (k, v) in pairs {
                emit(k, .variable)
                if let vr = v {
                    if isQuoted(range: vr) {
                        emit(vr, .string)
                    } else {
                        emit(vr, .number)
                    }
                }
            }

            // token scan
            let tokens = scanTokens(in: head..<lr.upperBound, stringRanges: stringRanges)

            // severity tokens
            for tr in tokens {
                if isSeverityToken(range: tr) {
                    emit(tr, .keyword)
                }
            }

            // port numbers: "port 55234" / "dport 443" style (non key=value)
            for i in 0..<(max(0, tokens.count - 1)) {
                let t0 = tokens[i]
                if isPortKeyToken(range: t0) {
                    let t1 = tokens[i + 1]
                    if isPortNumberToken(range: t1) {
                        emit(t1, .number)
                    }
                }
            }

            // IPv4 / MAC
            for ip in findIPv4Ranges(in: head..<lr.upperBound, stringRanges: stringRanges) {
                emit(ip, .number)
            }
            for mac in findMacRanges(in: head..<lr.upperBound, stringRanges: stringRanges) {
                emit(mac, .number)
            }

            // common keys (for logs like "src 1.2.3.4")
            for tr in tokens {
                if isCommonKeyToken(range: tr) {
                    emit(tr, .keyword)
                }
            }

        }

        return spans
    }

    // MARK: - wordRange / context / outline

    override func wordRange(at index: Int) -> Range<Int>? {
        let n = storage.count
        guard index >= 0, index <= n else { return nil }

        let start = storage.skip(in: 0..<index, allowed: _wordBytes, includeNonASCII: true,
                                 direction: .backward)?.lowerBound ?? index
        let end = storage.skip(in: index..<n, allowed: _wordBytes, includeNonASCII: true,
                               direction: .forward)?.upperBound ?? index
        return start < end ? start..<end : nil
    }

    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        let n = storage.count
        if n == 0 { return (nil, nil) }

        let clamped = max(0, min(index, n))
        let lineIndex = storage.lineIndex(at: clamped)
        let lr = storage.lineRange(atLineIndex: lineIndex)
        if lr.isEmpty { return (nil, nil) }

        func trimmed(_ r: Range<Int>) -> String {
            storage.string(in: r).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let innerStr = trimmed(lr)
        let inner: String? = innerStr.isEmpty ? nil : innerStr

        let head = skipSpaces(from: lr.lowerBound, to: lr.upperBound)
        if head >= lr.upperBound { return (nil, inner) }

        // skip optional PRI (<134>)
        var p = head
        if storage.ascii(at: p) == FC.lt {
            if let gt = findByte(FC.gt, in: (p + 1)..<lr.upperBound) {
                p = gt + 1
                p = skipSpaces(from: p, to: lr.upperBound)
            }
        }

        // skip timestamp token if found
        if let ts = findTimestampRange(in: p..<lr.upperBound) {
            p = ts.upperBound
            p = skipSpaces(from: p, to: lr.upperBound)
        } else {
            // syslog month format: consume first 3 tokens (Mon dd hh:mm:ss)
            let toks = scanTokens(in: p..<lr.upperBound, stringRanges: [])
            if toks.count >= 3, isMonthToken(range: toks[0]) {
                p = toks[2].upperBound
                p = skipSpaces(from: p, to: lr.upperBound)
            }
        }

        let toks2 = scanTokens(in: p..<lr.upperBound, stringRanges: [])
        if toks2.isEmpty { return (nil, inner) }

        let host = toks2[0]
        var outerRange: Range<Int> = host

        if toks2.count >= 2 {
            let tag = toks2[1]
            if let colon = findByte(FC.colon, in: tag.lowerBound..<min(tag.upperBound + 1, lr.upperBound)) {
                outerRange = host.lowerBound..<(colon + 1)
            } else {
                outerRange = host.lowerBound..<tag.upperBound
            }
        }

        let outerStr = trimmed(outerRange)
        let outer: String? = outerStr.isEmpty ? nil : outerStr

        return (outer, inner)
    }

    override func outline(in range: Range<Int>?) -> [KOutlineItem] {
        let lineCount = storage.hardLineCount
        if lineCount <= 0 { return [] }

        let startLine: Int
        let endLine: Int
        if let r = range {
            let a = max(0, min(r.lowerBound, storage.count))
            let b = max(0, min(max(r.upperBound - 1, r.lowerBound), storage.count))
            startLine = storage.lineIndex(at: a)
            endLine = storage.lineIndex(at: b)
        } else {
            startLine = 0
            endLine = lineCount - 1
        }

        var items: [KOutlineItem] = []
        items.reserveCapacity(64)

        for line in startLine...endLine {
            let lr = storage.lineRange(atLineIndex: line)
            if lr.isEmpty { continue }

            let head = skipSpaces(from: lr.lowerBound, to: lr.upperBound)
            if head >= lr.upperBound { continue }
            if storage.ascii(at: head) == FC.numeric { continue }

            let tokens = scanTokens(in: head..<lr.upperBound, stringRanges: [])
            if tokens.isEmpty { continue }

            var rank: Int? = nil
            for tr in tokens {
                if let r = severityRank(range: tr) {
                    rank = max(rank ?? 0, r)
                }
            }

            // include WARN and above
            if let r = rank, r >= 3 {
                let name = trimmedLineRange(lr)
                if !name.isEmpty {
                    items.append(KOutlineItem(kind: .heading, nameRange: name, level: 0, isSingleton: false))
                }
            }
        }

        return items
    }

    // MARK: - Helpers

    private func skipSpaces(from start: Int, to end: Int) -> Int {
        storage.skip(in: start..<end, allowed: _spaces, includeNonASCII: false,
                     direction: .forward)?.upperBound ?? start
    }

    private func tokenEnd(from start: Int, to end: Int) -> Int {
        storage.scan(in: start..<end, targets: _spaces, escape: nil)?.index ?? end
    }

    private func trimmedLineRange(_ lr: Range<Int>) -> Range<Int> {
        let start = skipSpaces(from: lr.lowerBound, to: lr.upperBound)
        let end = storage.skip(in: start..<lr.upperBound, allowed: _spaces,
                               includeNonASCII: false, direction: .backward)?.lowerBound ?? lr.upperBound
        return start < end ? start..<end : lr.lowerBound..<lr.lowerBound
    }

    private func findQuotedStrings(in range: Range<Int>) -> [Range<Int>] {
        var res: [Range<Int>] = []
        res.reserveCapacity(4)

        var i = range.lowerBound
        // 開始引用符の前ではエスケープを解釈しない（従来と同じ）。
        while let open = storage.scan(in: i..<range.upperBound, targets: [FC.doubleQuote, FC.singleQuote], escape: nil) {
            guard let close = storage.scan(in: (open.index + 1)..<range.upperBound,
                                           targets: [open.ascii], escape: FC.backSlash) else { break }
            res.append(open.index..<(close.index + 1))
            i = close.index + 1
        }
        return res
    }

    private func scanTokens(in range: Range<Int>, stringRanges: [Range<Int>]) -> [Range<Int>] {
        var tokens: [Range<Int>] = []
        tokens.reserveCapacity(16)

        var i = range.lowerBound
        while i < range.upperBound {
            i = skipSpaces(from: i, to: range.upperBound)
            if i >= range.upperBound { break }

            // 文字列の途中から始まるtokenのみを除外する（従来と同じ）。
            if let sr = stringRanges.first(where: { $0.contains(i) }) {
                i = sr.upperBound
                continue
            }

            let end = tokenEnd(from: i, to: range.upperBound)
            if i < end { tokens.append(i..<end) }
            i = end
        }
        return tokens
    }

    private func findTimestampRange(in range: Range<Int>) -> Range<Int>? {
        if range.isEmpty { return nil }

        let limit = min(range.lowerBound + 80, range.upperBound)
        let i = range.lowerBound

        // 先頭から次の空白までをtokenとして切る。
        @inline(__always)
        func consumeToken(from start: Int) -> Range<Int>? {
            guard start < range.upperBound else { return nil }
            let end = tokenEnd(from: start, to: range.upperBound)
            return start < end ? start..<end : nil
        }

        @inline(__always)
        func looksLikeIsoDateToken(_ r: Range<Int>) -> Bool {
            // "YYYY-MM-DD" or "YYYY/MM/DD"
            if r.count < 10 { return false }
            let p = r.lowerBound
            if p + 9 >= r.upperBound { return false }

            if storage.skip(in: p..<(p + 4), allowed: _digits, includeNonASCII: false,
                            direction: .forward)?.upperBound != p + 4 { return false }
            let sep = storage.ascii(at: p + 4)
            if sep != FC.minus && sep != FC.slash { return false }

            // MM
            if storage.ascii(at: p + 5)?.isAsciiDigit != true || storage.ascii(at: p + 6)?.isAsciiDigit != true { return false }
            // sep
            if storage.ascii(at: p + 7) != sep { return false }
            // DD
            if storage.ascii(at: p + 8)?.isAsciiDigit != true || storage.ascii(at: p + 9)?.isAsciiDigit != true { return false }

            return true
        }

        @inline(__always)
        func looksLikeTimeToken(_ r: Range<Int>) -> Bool {
            // "HH:MM:SS" or "HH:MM:SS.mmm"
            let p = r.lowerBound
            if r.count < 8 { return false }
            if p + 7 >= r.upperBound { return false }

            if storage.ascii(at: p)?.isAsciiDigit != true || storage.ascii(at: p + 1)?.isAsciiDigit != true { return false }
            if storage.ascii(at: p + 2) != FC.colon { return false }
            if storage.ascii(at: p + 3)?.isAsciiDigit != true || storage.ascii(at: p + 4)?.isAsciiDigit != true { return false }
            if storage.ascii(at: p + 5) != FC.colon { return false }
            if storage.ascii(at: p + 6)?.isAsciiDigit != true || storage.ascii(at: p + 7)?.isAsciiDigit != true { return false }

            // optional ".mmm"
            if p + 8 < r.upperBound {
                if storage.ascii(at: p + 8) == FC.period {
                    // . + at least 1 digit
                    if p + 9 >= r.upperBound { return false }
                    if storage.ascii(at: p + 9)?.isAsciiDigit != true { return false }
                }
            }
            return true
        }

        @inline(__always)
        func mergeDateAndTimeIfPossible(_ dateToken: Range<Int>) -> Range<Int> {
            var p = dateToken.upperBound
            p = skipSpaces(from: p, to: range.upperBound)
            if let timeToken = consumeToken(from: p) {
                if looksLikeTimeToken(timeToken) {
                    return dateToken.lowerBound..<timeToken.upperBound
                }
            }
            return dateToken
        }

        // PRI + ISO: <134>2026-03-08...
        if storage.ascii(at: i) == FC.lt {
            if let gt = findByte(FC.gt, in: (i + 1)..<min(limit, range.upperBound)) {
                var p = gt + 1
                p = skipSpaces(from: p, to: range.upperBound)
                if let t0 = consumeToken(from: p) {
                    if looksLikeIsoDateToken(t0) {
                        return mergeDateAndTimeIfPossible(t0)
                    }
                    // <PRI>2026-03-08T10:... のように空白無しでも token 全体を返す
                    if storage.ascii(at: t0.lowerBound)?.isAsciiDigit == true, t0.count >= 10 {
                        let sep = storage.ascii(at: t0.lowerBound + 4)
                        if sep == FC.minus || sep == FC.slash {
                            return t0
                        }
                    }
                }
            }
        }

        // ISO at head: YYYY-MM-DD ...
        if let t0 = consumeToken(from: i) {
            if looksLikeIsoDateToken(t0) {
                return mergeDateAndTimeIfPossible(t0)
            }

            // ISO 8601 "YYYY-MM-DDT..." のように空白無し（token全体）
            if t0.count >= 10, storage.ascii(at: t0.lowerBound)?.isAsciiDigit == true {
                let sep = storage.ascii(at: t0.lowerBound + 4)
                if sep == FC.minus || sep == FC.slash {
                    return t0
                }
            }
        }

        // syslog month format: "Mar  8 12:34:56"
        if range.upperBound - range.lowerBound >= 15 {
            let month = i..<(i + 3)
            if isMonthToken(range: month) {
                let j = min(i + 15, range.upperBound)
                return i..<j
            }
        }

        return nil
    }

    private func isMonthToken(range: Range<Int>) -> Bool {
        guard range.count == 3 else { return false }
        let lowered = lowercasedToken(range: range)
        guard !lowered.isEmpty else { return false }
        let token = String(decoding: lowered, as: UTF8.self)
        return ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"].contains(token)
    }

    private func findCiscoPercentMessage(in range: Range<Int>, stringRanges: [Range<Int>]) -> [Range<Int>] {
        var res: [Range<Int>] = []
        res.reserveCapacity(1)

        var i = range.lowerBound
        while let percent = storage.scan(in: i..<range.upperBound, targets: [FC.percent], escape: nil) {
            i = percent.index
            if let sr = stringRanges.first(where: { $0.contains(i) }) {
                i = sr.upperBound
                continue
            }

            var j = i + 1
            var sawDashDigitDash = false
            var lastDash: Int? = nil
            while j < range.upperBound {
                guard let hit = storage.scan(in: j..<range.upperBound,
                                             targets: [FC.colon, FC.space, FC.tab, FC.minus], escape: nil) else {
                    j = range.upperBound
                    break
                }
                j = hit.index
                if hit.ascii == FC.colon {
                    if sawDashDigitDash { res.append(i..<(j + 1)) }
                    break
                }
                if hit.ascii == FC.space || hit.ascii == FC.tab { break }

                if let ld = lastDash, j - ld == 2,
                   storage.ascii(at: ld + 1)?.isAsciiDigit == true {
                    sawDashDigitDash = true
                }
                lastDash = j
                j += 1
            }
            i = j
        }
        return res
    }

    private func findKeyValuePairs(in range: Range<Int>, stringRanges: [Range<Int>]) -> [(Range<Int>, Range<Int>?)] {
        var res: [(Range<Int>, Range<Int>?)] = []
        res.reserveCapacity(16)

        var i = range.lowerBound
        while let equals = storage.scan(in: i..<range.upperBound, targets: [FC.equals], escape: nil) {
            i = equals.index
            if let sr = stringRanges.first(where: { $0.contains(i) }) {
                i = sr.upperBound
                continue
            }

            let keyRange = storage.skip(in: range.lowerBound..<i, allowed: _keyBytes,
                                        includeNonASCII: true, direction: .backward) ?? (i..<i)
            if keyRange.isEmpty { i += 1; continue }

            let vStart = skipSpaces(from: i + 1, to: range.upperBound)
            if vStart >= range.upperBound {
                res.append((keyRange, nil))
                break
            }

            if let quote = storage.ascii(at: vStart), quote == FC.doubleQuote || quote == FC.singleQuote {
                if let sr = stringRanges.first(where: { $0.lowerBound == vStart }) {
                    res.append((keyRange, sr))
                    i = sr.upperBound
                    continue
                }

                // 閉じていない引用符（末尾のエスケープも含む）は行末までとする。
                let end = storage.scan(in: (vStart + 1)..<range.upperBound,
                                       targets: [quote], escape: FC.backSlash).map { $0.index + 1 } ?? range.upperBound
                res.append((keyRange, vStart..<end))
                i = end
                continue
            }

            let end = tokenEnd(from: vStart, to: range.upperBound)
            res.append((keyRange, vStart..<end))
            i = end
        }
        return res
    }

    private func findIPv4Ranges(in range: Range<Int>, stringRanges: [Range<Int>]) -> [Range<Int>] {
        var res: [Range<Int>] = []
        res.reserveCapacity(8)

        var i = range.lowerBound
        while let digit = storage.scan(in: i..<range.upperBound, targets: _digits, escape: nil) {
            let start = digit.index
            if let sr = stringRanges.first(where: { $0.contains(start) }) {
                i = sr.upperBound
                continue
            }
            let end = storage.skip(in: start..<range.upperBound, allowed: _addressBytes,
                                   includeNonASCII: false, direction: .forward)?.upperBound ?? (start + 1)
            var dots = 0
            var j = start
            while let dot = storage.scan(in: j..<end, targets: [FC.period], escape: nil) {
                dots += 1
                if dots > 3 { break }
                j = dot.index + 1
            }
            if dots == 3, storage.ascii(at: end - 1)?.isAsciiDigit == true {
                res.append(start..<end)
            }
            i = end
        }
        return res
    }

    private func findMacRanges(in range: Range<Int>, stringRanges: [Range<Int>]) -> [Range<Int>] {
        if range.isEmpty { return [] }

        @inline(__always)
        func isHex(_ b: UInt8) -> Bool {
            if b.isAsciiDigit { return true }
            if b >= 0x41 && b <= 0x46 { return true }
            if b >= 0x61 && b <= 0x66 { return true }
            return false
        }

        var res: [Range<Int>] = []
        res.reserveCapacity(4)

        var i = range.lowerBound
        while i + 16 < range.upperBound {
            if let sr = stringRanges.first(where: { $0.contains(i) }) { i = sr.upperBound; continue }

            var ok = true
            for k in 0..<17 {
                guard let b = storage.ascii(at: i + k) else { ok = false; break }
                if k % 3 == 2 {
                    if b != FC.colon && b != FC.minus { ok = false; break }
                } else {
                    if !isHex(b) { ok = false; break }
                }
            }

            if ok {
                res.append(i..<(i + 17))
                i += 17
                continue
            }

            i += 1
        }

        return res
    }

    private func isQuoted(range: Range<Int>) -> Bool {
        if range.count < 2 { return false }
        let a = storage.ascii(at: range.lowerBound)
        let b = storage.ascii(at: range.upperBound - 1)
        return (a == FC.doubleQuote && b == FC.doubleQuote) || (a == FC.singleQuote && b == FC.singleQuote)
    }

    private func isSeverityToken(range: Range<Int>) -> Bool {
        let lowered = lowercasedToken(range: range)
        if lowered.isEmpty { return false }

        if lowered == _tokenError { return true }
        if lowered == _tokenWarn { return true }
        if lowered == _tokenWarning { return true }
        if lowered == _tokenInfo { return true }
        if lowered == _tokenDebug { return true }
        if lowered == _tokenNotice { return true }
        if lowered == _tokenCrit { return true }
        if lowered == _tokenAlert { return true }
        if lowered == _tokenEmerg { return true }
        if lowered == _tokenFatal { return true }

        if lowered == Array("err".utf8) { return true }
        if lowered == Array("wrn".utf8) { return true }
        if lowered == Array("dbg".utf8) { return true }

        return false
    }

    private func severityRank(range: Range<Int>) -> Int? {
        // 0=trace,1=debug,2=info,3=warn,4=error,5=critical
        let lowered = lowercasedToken(range: range)
        if lowered.isEmpty { return nil }

        if lowered == _tokenWarn || lowered == _tokenWarning { return 3 }
        if lowered == _tokenError || lowered == Array("err".utf8) { return 4 }
        if lowered == _tokenCrit || lowered == _tokenAlert || lowered == _tokenEmerg || lowered == _tokenFatal { return 5 }
        if lowered == _tokenInfo || lowered == _tokenNotice { return 2 }
        if lowered == _tokenDebug { return 1 }
        if lowered == Array("trace".utf8) { return 0 }

        return nil
    }

    private func isCommonKeyToken(range: Range<Int>) -> Bool {
        let lowered = lowercasedToken(range: range)
        if lowered == _tokenSrc { return true }
        if lowered == _tokenDst { return true }
        if lowered == _tokenSpt { return true }
        if lowered == _tokenDpt { return true }
        if lowered == _tokenProto { return true }
        if lowered == _tokenAction { return true }

        if lowered == Array("host".utf8) { return true }
        if lowered == Array("pid".utf8) { return true }
        if lowered == Array("tid".utf8) { return true }
        if lowered == Array("id".utf8) { return true }
        if lowered == Array("level".utf8) { return true }
        if lowered == Array("severity".utf8) { return true }
        if lowered == Array("msg".utf8) { return true }

        return false
    }

    private func lowercasedToken(range: Range<Int>) -> [UInt8] {
        // 最長の判定対象はsourceport。長いtokenや非ASCIIを含むtokenは一致しない。
        guard !range.isEmpty, range.count <= 10 else { return [] }
        var res: [UInt8] = []
        res.reserveCapacity(range.count)
        for index in range {
            guard let b = storage.ascii(at: index) else { return [] }
            res.append(b.isAsciiUpper ? b + 0x20 : b)
        }
        return res
    }

    private func findByte(_ b: UInt8, in range: Range<Int>) -> Int? {
        storage.scan(in: range, targets: [b], escape: nil)?.index
    }

    private func isPortKeyToken(range: Range<Int>) -> Bool {
        let lowered = lowercasedToken(range: range)
        if lowered == Array("port".utf8) { return true }
        if lowered == Array("sport".utf8) { return true }
        if lowered == Array("dport".utf8) { return true }
        if lowered == Array("srcport".utf8) { return true }
        if lowered == Array("dstport".utf8) { return true }
        if lowered == Array("sourceport".utf8) { return true }
        if lowered == Array("destport".utf8) { return true }
        return false
    }

    private func isPortNumberToken(range: Range<Int>) -> Bool {
        if range.isEmpty { return false }

        var value = 0
        for i in range {
            guard let b = storage.ascii(at: i), b.isAsciiDigit else { return false }
            value = value * 10 + Int(b - 0x30)
            if value > 65535 { return false }
        }

        if value <= 0 { return false }
        return true
    }
}
