//
//  KSyntaxParserCisco.swift
//
//  Ganpi - macOS Text Editor
//
//  Created by KARINO Masatsugu for Ganpi Project on 2026/03/08,
//  with architectural assistance by Sebastian, his loyal AI butler.
//  All rights reserved.
//
//
//  Cisco IOS / IOS XE running-config syntax coloring.
//

import AppKit

/// Cisco IOS / IOS XE (running-config) 向けの軽量カラーリング。
///
/// 方針
/// - フルパースは行わない。
/// - インデントは構造情報としては使わない（見た目の補助に過ぎないため）。
/// - 行頭の構造コマンド（interface/router/line/...）と、否定形 no を見やすくする。
/// - banner は delimiter で囲まれる複数行文字列として特別扱いする。
final class KSyntaxParserCisco: KSyntaxParser {

    // MARK: - Properties

    // ---- Detect / outline 用トークン
    private let _tokenInterface = "interface"
    private let _tokenRouter = "router"
    private let _tokenLine = "line"
    private let _tokenIp = "ip"
    private let _tokenAccessList = "access-list"
    private let _tokenRouteMap = "route-map"
    private let _tokenPolicyMap = "policy-map"
    private let _tokenClassMap = "class-map"
    private let _tokenBanner = "banner"
    private let _tokenNo = "no"

    // banner の探索で遡る最大行数（巨大ファイルでも軽快さを優先）
    private let _bannerLookbackMaxLines: Int = 200

    private static let _spaceBytes = [FC.space, FC.tab]
    private static let _quoteBytes = [FC.doubleQuote, FC.singleQuote]
    private static let _wordBytes = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-./:".utf8)
    private static let _digitBytes = Array("0123456789".utf8)
    private static let _numericBytes = _digitBytes + [FC.period, FC.slash]

    // MARK: - Init

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .cisco)
    }

    // MARK: - Overrides

    override class func detectScore(content: String) -> Int? {
        if content.isEmpty { return nil }

        let maxLines = 250

        func hasPrefix(_ tokens: [String], _ expected: [String]) -> Bool {
            if tokens.count < expected.count { return false }
            for i in expected.indices {
                if tokens[i] != expected[i] { return false }
            }
            return true
        }

        var score = 0
        var strong = 0
        var medium = 0
        var checked = 0

        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: false) {
            if checked >= maxLines { break }
            checked += 1

            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("!") { continue }

            let tokens = line.split { $0 == " " || $0 == "\t" }.map { $0.lowercased() }
            if tokens.isEmpty { continue }

            if hasPrefix(tokens, ["line", "vty"]) {
                score += 45
                strong += 1
                continue
            }

            if hasPrefix(tokens, ["enable", "secret"]) {
                score += 45
                strong += 1
                continue
            }

            if hasPrefix(tokens, ["ip", "access-list"]) {
                score += 45
                strong += 1
                continue
            }

            if hasPrefix(tokens, ["banner", "motd"]) {
                score += 45
                strong += 1
                continue
            }

            if hasPrefix(tokens, ["router", "ospf"]) || hasPrefix(tokens, ["router", "bgp"]) {
                score += 40
                strong += 1
                continue
            }

            if hasPrefix(tokens, ["interface"]) {
                score += 35
                strong += 1
                continue
            }

            if hasPrefix(tokens, ["route-map"]) || hasPrefix(tokens, ["policy-map"]) || hasPrefix(tokens, ["class-map"]) {
                score += 28
                medium += 1
                continue
            }

            if hasPrefix(tokens, ["hostname"]) {
                score += 18
                medium += 1
                continue
            }

            if hasPrefix(tokens, ["service", "password-encryption"]) {
                score += 18
                medium += 1
                continue
            }

            if hasPrefix(tokens, ["no", "shutdown"]) {
                score += 12
                medium += 1
                continue
            }
        }

        // それらしい行が少ない場合は確信できない
        if strong >= 2 { return score }
        if strong >= 1, medium >= 2 { return score }
        if medium >= 5 { return score }

        return nil
    }

    override func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] {
        if range.isEmpty { return [] }

        let lineRange = storage.lineRange(contains: range)
        if lineRange.isEmpty { return [] }

        @inline(__always)
        func emit(_ r: Range<Int>, _ role: KFunctionalColor, _ out: inout [KAttributedSpan]) {
            let clipped = r.clamped(to: range)
            if clipped.isEmpty { return }
            out.append(makeSpan(range: clipped, role: role))
        }

        // ---- 1) banner 範囲を先に抽出（複数行）
        let bannerRanges = findBannerRanges(covering: lineRange)

        // ---- 2) 行ごとの軽量着色
        var spans: [KAttributedSpan] = []
        spans.reserveCapacity(32)

        let startLine = storage.lineIndex(at: lineRange.lowerBound)
        let endLine = storage.lineIndex(at: max(lineRange.upperBound - 1, lineRange.lowerBound))

        for line in startLine...endLine {
            let lr = storage.lineRange(atLineIndex: line)
            if lr.isEmpty { continue }

            // banner 内部は string として扱う
            for br in bannerRanges {
                let inter = lr.clamped(to: br)
                if !inter.isEmpty {
                    emit(inter, .string, &spans)
                }
            }

            // banner 内の行はそれ以上の解析をしない（banner の方が優先）
            if bannerRanges.contains(where: { !$0.clamped(to: lr).isEmpty }) {
                continue
            }

            // 行頭空白をスキップ
            let head = skipSpaces(from: lr.lowerBound, to: lr.upperBound)
            if head >= lr.upperBound { continue }

            // 行頭コメント（!）
            if storage.ascii(at: head) == FC.exclamation {
                emit(lr, .comment, &spans)
                continue
            }

            // ---- クォート文字列
            let stringRanges = findQuotedStrings(in: head..<lr.upperBound)
            for sr in stringRanges {
                emit(sr, .string, &spans)
            }

            // ---- 行頭キーワード / no
            let headTokens = scanTokens(in: head..<lr.upperBound, stringRanges: stringRanges)
            if let first = headTokens.first {
                // 行頭 no
                if tokenEquals(first, _tokenNo) {
                    emit(first, .keyword, &spans)
                } else {
                    // 構造語は先頭トークンだけ強調（ip access-list は 2トークン目まで）
                    if tokenEquals(first, _tokenIp) {
                        if headTokens.count >= 2 {
                            let second = headTokens[1]
                            if tokenEquals(second, _tokenAccessList) {
                                emit(first.lowerBound..<second.upperBound, .keyword, &spans)
                            } else {
                                emit(first, .keyword, &spans)
                            }
                        } else {
                            emit(first, .keyword, &spans)
                        }
                    } else if tokenEquals(first, _tokenInterface)
                                || tokenEquals(first, _tokenRouter)
                                || tokenEquals(first, _tokenLine)
                                || tokenEquals(first, _tokenRouteMap)
                                || tokenEquals(first, _tokenPolicyMap)
                                || tokenEquals(first, _tokenClassMap)
                                || tokenEquals(first, _tokenBanner) {
                        emit(first, .keyword, &spans)
                    }
                }
            }

            // ---- 数値 / IP 系
            for tr in headTokens {
                if isNumericToken(range: tr) {
                    emit(tr, .number, &spans)
                }
            }
        }

        return spans
    }

    override func wordRange(at index: Int) -> Range<Int>? {
        let n = storage.count
        guard index >= 0, index <= n else { return nil }

        // 旧Skeletonで識別子相当としていた非ASCII文字も明示的に許容する。
        let start = storage.skip(in: 0..<index, allowed: Self._wordBytes,
                                 includeNonASCII: true, direction: .backward)?.lowerBound ?? index
        let end = storage.skip(in: index..<n, allowed: Self._wordBytes,
                               includeNonASCII: true, direction: .forward)?.upperBound ?? index
        guard start < end else { return nil }
        return start..<end
    }

    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        let n = storage.count
        if n == 0 { return (nil, nil) }

        let clamped = max(0, min(index, n))
        let lineIndex = storage.lineIndex(at: clamped)
        let lineRange = storage.lineRange(atLineIndex: lineIndex)

        func trimmedLineString(_ r: Range<Int>) -> String {
            let s = storage.string(in: r)
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // inner: 現在行（コメント/空行は除外）
        var inner: String? = nil
        do {
            let head = skipSpaces(from: lineRange.lowerBound, to: lineRange.upperBound)
            if head < lineRange.upperBound, storage.ascii(at: head) != FC.exclamation {
                let t = trimmedLineString(lineRange)
                if !t.isEmpty { inner = t }
            }
        }

        // outer: 近傍のブロック開始行を後方探索
        var outer: String? = nil
        var l = lineIndex
        while l >= 0 {
            let r = storage.lineRange(atLineIndex: l)
            if r.isEmpty { l -= 1; continue }

            let head = skipSpaces(from: r.lowerBound, to: r.upperBound)
            if head >= r.upperBound { l -= 1; continue }
            if storage.ascii(at: head) == FC.exclamation { l -= 1; continue }

            let tokens = scanTokens(in: head..<r.upperBound, stringRanges: [])
            if tokens.isEmpty { l -= 1; continue }

            if tokenEquals(tokens[0], _tokenInterface)
                || tokenEquals(tokens[0], _tokenRouter)
                || tokenEquals(tokens[0], _tokenLine)
                || tokenEquals(tokens[0], _tokenRouteMap)
                || tokenEquals(tokens[0], _tokenPolicyMap)
                || tokenEquals(tokens[0], _tokenClassMap) {
                outer = trimmedLineString(r)
                break
            }

            if tokenEquals(tokens[0], _tokenIp), tokens.count >= 2 {
                if tokenEquals(tokens[1], _tokenAccessList) {
                    outer = trimmedLineString(r)
                    break
                }
            }

            l -= 1
        }

        if outer == inner { inner = nil }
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
            if storage.ascii(at: head) == FC.exclamation { continue }

            let tokens = scanTokens(in: head..<lr.upperBound, stringRanges: [])
            if tokens.isEmpty { continue }

            if tokenEquals(tokens[0], _tokenInterface)
                || tokenEquals(tokens[0], _tokenRouter)
                || tokenEquals(tokens[0], _tokenLine)
                || tokenEquals(tokens[0], _tokenRouteMap)
                || tokenEquals(tokens[0], _tokenPolicyMap)
                || tokenEquals(tokens[0], _tokenClassMap) {
                let name = lrTrimmedRange(lr)
                items.append(KOutlineItem(kind: .heading, nameRange: name, level: 0, isSingleton: false))
                continue
            }

            if tokenEquals(tokens[0], _tokenIp), tokens.count >= 2 {
                if tokenEquals(tokens[1], _tokenAccessList) {
                    let name = lrTrimmedRange(lr)
                    items.append(KOutlineItem(kind: .heading, nameRange: name, level: 0, isSingleton: false))
                    continue
                }
            }
        }

        return items
    }

    // MARK: - Helpers

    private func lrTrimmedRange(_ lr: Range<Int>) -> Range<Int> {
        let start = skipSpaces(from: lr.lowerBound, to: lr.upperBound)
        let end = storage.skip(in: start..<lr.upperBound, allowed: Self._spaceBytes,
                               includeNonASCII: false, direction: .backward)?.lowerBound ?? lr.upperBound
        if start >= end { return lr.lowerBound..<lr.lowerBound }
        return start..<end
    }

    private func skipSpaces(from index: Int, to end: Int) -> Int {
        storage.skip(in: index..<end, allowed: Self._spaceBytes,
                     includeNonASCII: false, direction: .forward)?.upperBound ?? index
    }

    private func findQuotedStrings(in range: Range<Int>) -> [Range<Int>] {
        var res: [Range<Int>] = []
        res.reserveCapacity(4)

        var i = range.lowerBound
        while i < range.upperBound,
              let opening = storage.scan(in: i..<range.upperBound, targets: Self._quoteBytes, escape: nil) {
            guard let closing = storage.scan(in: (opening.index + 1)..<range.upperBound,
                                              targets: [opening.ascii], escape: FC.backSlash) else { break }
            i = closing.index + 1
            res.append(opening.index..<i)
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

            if let sr = stringRanges.first(where: { $0.contains(i) }) {
                i = sr.upperBound
                continue
            }

            let start = i
            i = storage.scan(in: i..<range.upperBound, targets: Self._spaceBytes, escape: nil)?.index ?? range.upperBound
            if start < i {
                tokens.append(start..<i)
            }
        }

        return tokens
    }

    private func tokenEquals(_ range: Range<Int>, _ token: String) -> Bool {
        storage.compare(range, with: token) == 0
    }

    private func isNumericToken(range: Range<Int>) -> Bool {
        guard !range.isEmpty else { return false }
        guard storage.skip(in: range, allowed: Self._numericBytes,
                           includeNonASCII: false, direction: .forward) == range else { return false }
        return storage.scan(in: range, targets: Self._digitBytes, escape: nil) != nil
    }

    private func findBannerRanges(covering lineRange: Range<Int>) -> [Range<Int>] {

        let startLine = storage.lineIndex(at: lineRange.lowerBound)
        let endLine = storage.lineIndex(at: max(lineRange.upperBound - 1, lineRange.lowerBound))

        let lookbackStartLine = max(0, startLine - _bannerLookbackMaxLines)

        var res: [Range<Int>] = []
        res.reserveCapacity(1)

        var inBanner = false
        var delimiter = ""
        var bannerStart: Int = 0

        for line in lookbackStartLine...endLine {
            let lr = storage.lineRange(atLineIndex: line)
            if lr.isEmpty { continue }

            let head = skipSpaces(from: lr.lowerBound, to: lr.upperBound)
            if head >= lr.upperBound { continue }

            if storage.ascii(at: head) == FC.exclamation {
                if inBanner {
                    // banner 内の ! は文字列扱い
                } else {
                    continue
                }
            }

            if inBanner {
                if let close = storage.find(delimiter, in: head..<lr.upperBound, direction: .forward) {
                    let bannerEnd = close.upperBound
                    let block = bannerStart..<bannerEnd
                    if !block.clamped(to: lineRange).isEmpty {
                        res.append(block)
                    }
                    inBanner = false
                    delimiter = ""
                    bannerStart = 0
                } else {
                    let block = head..<lr.upperBound
                    if !block.clamped(to: lineRange).isEmpty {
                        res.append(block)
                    }
                }
                continue
            }

            let tokens = scanTokens(in: head..<lr.upperBound, stringRanges: [])
            if tokens.isEmpty { continue }

            if !tokenEquals(tokens[0], _tokenBanner) { continue }

            // banner + type token の次の1文字を、実際の区切り文字として保持する。
            if tokens.count < 2 { continue }
            let p = skipSpaces(from: tokens[1].upperBound, to: lr.upperBound)
            if p >= lr.upperBound { continue }

            delimiter = storage.string(in: p..<(p + 1))
            inBanner = true
            bannerStart = p

            if let close = storage.find(delimiter, in: (p + 1)..<lr.upperBound, direction: .forward) {
                let bannerEnd = close.upperBound
                let block = bannerStart..<bannerEnd
                if !block.clamped(to: lineRange).isEmpty {
                    res.append(block)
                }
                inBanner = false
                delimiter = ""
                bannerStart = 0
            } else {
                let block = bannerStart..<lr.upperBound
                if !block.clamped(to: lineRange).isEmpty {
                    res.append(block)
                }
            }
        }

        if res.count <= 1 { return res }

        res.sort { $0.lowerBound < $1.lowerBound }

        var merged: [Range<Int>] = []
        merged.reserveCapacity(res.count)

        var cur = res[0]
        for r in res.dropFirst() {
            if r.lowerBound <= cur.upperBound {
                cur = cur.lowerBound..<max(cur.upperBound, r.upperBound)
            } else {
                merged.append(cur)
                cur = r
            }
        }
        merged.append(cur)

        return merged
    }

}
