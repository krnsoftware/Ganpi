//
//  KSyntaxParserYamaha.swift
//
//  Ganpi - macOS Text Editor
//
//  Yamaha Router Config (RTX series etc.) syntax coloring.
//

import AppKit

/// Yamaha ルーター設定向けの軽量カラーリング。
///
/// 方針
/// - フルパースは行わない。
/// - 1行オンデマンドで「コメント」「文字列（クォート）」「値（IP/MAC/数値）」を中心に着色する。
/// - Yamaha はほぼ全行が意味を持つため、命令語や一般語の着色はノイズになりやすい。
///   そのため、命令の判定は outline/currentContext のみに用い、通常の着色では使わない。
final class KSyntaxParserYamaha: KSyntaxParser {

    // MARK: - Properties

    // outline/context 用（頻出トークン）
    private let _tokenPp = "pp"
    private let _tokenTunnel = "tunnel"
    private let _tokenSelect = "select"
    private let _tokenNat = "nat"
    private let _tokenDescriptor = "descriptor"
    private let _tokenType = "type"

    private static let _spaceBytes = [FC.space, FC.tab]
    private static let _quoteBytes = [FC.singleQuote, FC.doubleQuote]
    private static let _commentTargets = _quoteBytes + [FC.numeric, FC.semicolon]
    private static let _tokenEndBytes = _spaceBytes + _quoteBytes
    private static let _wordBytes = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-./:".utf8)
    private static let _digitBytes = Array("0123456789".utf8)
    private static let _cronBytes = _digitBytes + [FC.asterisk, FC.slash, FC.comma, FC.minus]
    private static let _cronContentBytes = _digitBytes + [FC.asterisk]

    // MARK: - Init

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .yamaha)
    }

    // MARK: - Overrides

    override var lineCommentPrefix: String? { "#" }
    
    override class func detectScore(content: String) -> Int? {
        if content.isEmpty { return nil }

        let maxLines = 250

        func hasPrefix(_ tokens: [String], _ expected: [String]) -> Bool {
            if tokens.count < expected.count { return false }

            for index in expected.indices {
                if tokens[index] != expected[index] {
                    return false
                }
            }
            return true
        }

        var score = 0
        var matchedStrongLines = 0
        var matchedMediumLines = 0
        var checkedLines = 0

        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: false) {
            if checkedLines >= maxLines { break }
            checkedLines += 1

            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#") || line.hasPrefix(";") || line.hasPrefix("!") {
                continue
            }

            let tokens = line.split { $0 == " " || $0 == "\t" }.map { $0.lowercased() }
            if tokens.isEmpty { continue }

            if hasPrefix(tokens, ["pp", "select"]) {
                score += 40
                matchedStrongLines += 1
                continue
            }

            if hasPrefix(tokens, ["tunnel", "select"]) {
                score += 40
                matchedStrongLines += 1
                continue
            }

            if hasPrefix(tokens, ["nat", "descriptor", "type"]) {
                score += 45
                matchedStrongLines += 1
                continue
            }

            if hasPrefix(tokens, ["pp", "auth"]) {
                score += 35
                matchedStrongLines += 1
                continue
            }

            if hasPrefix(tokens, ["pppoe", "use"]) {
                score += 35
                matchedStrongLines += 1
                continue
            }

            if hasPrefix(tokens, ["ip", "lan1", "address"]) || hasPrefix(tokens, ["ip", "lan2", "address"]) {
                score += 35
                matchedStrongLines += 1
                continue
            }

            if hasPrefix(tokens, ["ip", "route"]) {
                score += 18
                matchedMediumLines += 1
                continue
            }

            if hasPrefix(tokens, ["ip", "filter"]) {
                score += 18
                matchedMediumLines += 1
                continue
            }

            if hasPrefix(tokens, ["dhcp", "scope"]) {
                score += 18
                matchedMediumLines += 1
                continue
            }

            if hasPrefix(tokens, ["dns", "server"]) {
                score += 16
                matchedMediumLines += 1
                continue
            }

            if hasPrefix(tokens, ["administrator", "password"]) {
                score += 16
                matchedMediumLines += 1
                continue
            }

            if hasPrefix(tokens, ["schedule", "at"]) {
                score += 14
                matchedMediumLines += 1
                continue
            }

            if hasPrefix(tokens, ["syslog", "notice"]) {
                score += 14
                matchedMediumLines += 1
                continue
            }
        }

        if matchedStrongLines >= 2 {
            return score
        }

        if matchedStrongLines >= 1, matchedMediumLines >= 1 {
            return score
        }

        if matchedMediumLines >= 4 {
            return score
        }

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

        // ---- 1) 行頭空白をスキップ
        let head = skipSpaces(from: lineRange.lowerBound, to: lineRange.upperBound)
        if head >= lineRange.upperBound { return [] }

        // ---- 2) 行頭コメント（# ; !）
        let headByte = storage.ascii(at: head)
        if headByte == FC.numeric || headByte == FC.semicolon || headByte == FC.exclamation {
            var spans: [KAttributedSpan] = []
            spans.reserveCapacity(1)
            emit(lineRange, .comment, &spans)
            return spans
        }

        // ---- 3) インラインコメント開始位置（クォートを避けて探索）
        let commentStart = findCommentStart(in: lineRange, head: head)
        let codeEnd = commentStart ?? lineRange.upperBound
        let codeRange = head..<codeEnd

        // ---- 4) 命令（行頭トークン）自体は着色しない
        // 値スキャンでは行頭から処理するため、commandTokenEnd は head にしてスキップ無しにする。
        let commandTokenEnd = head

        // ---- 5) 文字列（"..." / '...') を抽出（コメントより前のみ）
        let stringRanges = findQuotedStrings(in: codeRange)

        // ---- 6) spans 構築
        var spans: [KAttributedSpan] = []
        spans.reserveCapacity(16)

        // 6-1) 文字列
        for sr in stringRanges {
            emit(sr, .string, &spans)
        }

        // 6-2) token 走査（コメント手前、文字列はスキップ）
        scanTokens(in: head..<codeEnd,
                   commandTokenEnd: commandTokenEnd,
                   stringRanges: stringRanges,
                   emit: { tokenRange, role in
                       emit(tokenRange, role, &spans)
                   })

        // 6-4) コメント末尾
        if let cs = commentStart {
            emit(cs..<lineRange.upperBound, .comment, &spans)
        }

        return spans
    }
    
    

    override func wordRange(at index: Int) -> Range<Int>? {
        let n = storage.count
        guard index >= 0, index <= n else { return nil }

        // 旧Skeletonで識別子相当としていた非ASCII文字も明示的に許容する。
        let left = storage.skip(in: 0..<index, allowed: Self._wordBytes,
                                includeNonASCII: true, direction: .backward)?.lowerBound ?? index
        let right = storage.skip(in: index..<n, allowed: Self._wordBytes,
                                 includeNonASCII: true, direction: .forward)?.upperBound ?? index
        guard left < right else { return nil }
        return left..<right
    }

    override func outline(in range: Range<Int>?) -> [KOutlineItem] {
        // Yamaha は "select" による擬似ブロックがあるため、そこだけ拾う。
        // - pp select <n>
        // - tunnel select <n>
        // - nat descriptor type <n>
        if storage.count == 0 { return [] }

        let lineCount = storage.hardLineCount
        if lineCount <= 0 { return [] }

        var items: [KOutlineItem] = []
        items.reserveCapacity(64)

        for line in 0..<lineCount {
            let lr = storage.lineRange(atLineIndex: line)
            if lr.isEmpty { continue }

            let i0 = skipSpaces(from: lr.lowerBound, to: lr.upperBound)
            if i0 >= lr.upperBound { continue }

            // コメント行は無視
            let hb = storage.ascii(at: i0)
            if hb == FC.numeric || hb == FC.semicolon || hb == FC.exclamation { continue }

            // 先頭トークン列を取り出し
            let tokens = scanTokenRanges(in: i0..<lr.upperBound, maxTokens: 5)
            if tokens.isEmpty { continue }

            // pp select <n>
            if tokens.count >= 2,
               storage.compare(tokens[0], with: _tokenPp) == 0,
               storage.compare(tokens[1], with: _tokenSelect) == 0 {
                let nameEnd = (tokens.count >= 3) ? tokens[2].upperBound : tokens[1].upperBound
                items.append(KOutlineItem(kind: .heading,
                                          nameRange: tokens[0].lowerBound..<nameEnd,
                                          level: 0,
                                          isSingleton: false))
                continue
            }

            // tunnel select <n>
            if tokens.count >= 2,
               storage.compare(tokens[0], with: _tokenTunnel) == 0,
               storage.compare(tokens[1], with: _tokenSelect) == 0 {
                let nameEnd = (tokens.count >= 3) ? tokens[2].upperBound : tokens[1].upperBound
                items.append(KOutlineItem(kind: .heading,
                                          nameRange: tokens[0].lowerBound..<nameEnd,
                                          level: 0,
                                          isSingleton: false))
                continue
            }

            // nat descriptor type <n>
            if tokens.count >= 3,
               storage.compare(tokens[0], with: _tokenNat) == 0,
               storage.compare(tokens[1], with: _tokenDescriptor) == 0,
               storage.compare(tokens[2], with: _tokenType) == 0 {
                let nameEnd = (tokens.count >= 4) ? tokens[3].upperBound : tokens[2].upperBound
                items.append(KOutlineItem(kind: .heading,
                                          nameRange: tokens[0].lowerBound..<nameEnd,
                                          level: 0,
                                          isSingleton: false))
                continue
            }
        }

        return items
    }

    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        // caret の直前まで遡り、直近の select を outer として返す。
        if storage.count == 0 { return (nil, nil) }

        let n = storage.count
        let clamped = max(0, min(index, n))
        let caretLine = storage.lineIndex(at: clamped)

        let lineCount = storage.hardLineCount
        if lineCount <= 0 { return (nil, nil) }

        // 通常の設定でも十分だが、巨大ファイルの最悪ケースを避ける
        let maxBackLines = 2000

        var scanned = 0
        var line = min(caretLine, lineCount - 1)

        while line >= 0 && scanned < maxBackLines {
            let lr = storage.lineRange(atLineIndex: line)
            if lr.isEmpty { line -= 1; scanned += 1; continue }

            let i0 = skipSpaces(from: lr.lowerBound, to: lr.upperBound)
            if i0 >= lr.upperBound { line -= 1; scanned += 1; continue }

            // コメント行は無視
            let hb = storage.ascii(at: i0)
            if hb == FC.numeric || hb == FC.semicolon || hb == FC.exclamation {
                line -= 1
                scanned += 1
                continue
            }

            let tokens = scanTokenRanges(in: i0..<lr.upperBound, maxTokens: 5)
            if tokens.count >= 2 {
                // pp select <n>
                if storage.compare(tokens[0], with: _tokenPp) == 0,
                   storage.compare(tokens[1], with: _tokenSelect) == 0 {
                    let nameEnd = (tokens.count >= 3) ? tokens[2].upperBound : tokens[1].upperBound
                    let outer = storage.string(in: tokens[0].lowerBound..<nameEnd)
                    return (outer, nil)
                }
                // tunnel select <n>
                if storage.compare(tokens[0], with: _tokenTunnel) == 0,
                   storage.compare(tokens[1], with: _tokenSelect) == 0 {
                    let nameEnd = (tokens.count >= 3) ? tokens[2].upperBound : tokens[1].upperBound
                    let outer = storage.string(in: tokens[0].lowerBound..<nameEnd)
                    return (outer, nil)
                }
            }

            scanned += 1
            line -= 1
        }

        return (nil, nil)
    }
    
    

    // MARK: - Private

    private func skipSpaces(from index: Int, to end: Int) -> Int {
        storage.skip(in: index..<end, allowed: Self._spaceBytes,
                     includeNonASCII: false, direction: .forward)?.upperBound ?? index
    }

    private func findCommentStart(in lineRange: Range<Int>, head: Int) -> Int? {
        let end = lineRange.upperBound
        var i = head

        // クォート内外とも、バックスラッシュ自身と直後の文字を検出しない。
        while i < end, let hit = storage.scan(in: i..<end, targets: Self._commentTargets, escape: FC.backSlash) {
            if hit.ascii == FC.singleQuote || hit.ascii == FC.doubleQuote {
                guard let close = storage.scan(in: (hit.index + 1)..<end,
                                               targets: [hit.ascii], escape: FC.backSlash) else { return nil }
                i = close.index + 1
                continue
            }
            if hit.index == head { return hit.index }
            let prev = storage.ascii(at: hit.index - 1)
            if prev == FC.space || prev == FC.tab { return hit.index }
            i = hit.index + 1
        }
        return nil
    }

    private func findQuotedStrings(in range: Range<Int>) -> [Range<Int>] {
        var res: [Range<Int>] = []
        res.reserveCapacity(2)

        var i = range.lowerBound
        while i < range.upperBound,
              let opening = storage.scan(in: i..<range.upperBound, targets: Self._quoteBytes, escape: nil) {
            let start = opening.index
            if let hit = storage.scan(in: (start + 1)..<range.upperBound,
                                      targets: [opening.ascii, FC.lf], escape: FC.backSlash) {
                // 従来のskipQuotedInLineと同様、LFで停止した場合はLFを含めない。
                i = hit.ascii == FC.lf ? hit.index : hit.index + 1
                res.append(start..<i)
            } else {
                res.append(start..<range.upperBound)
                break
            }
        }

        return res
    }

    private func scanTokenRanges(in range: Range<Int>, maxTokens: Int) -> [Range<Int>] {
        if range.isEmpty || maxTokens <= 0 { return [] }

        var res: [Range<Int>] = []
        res.reserveCapacity(min(maxTokens, 8))

        var i = skipSpaces(from: range.lowerBound, to: range.upperBound)
        while i < range.upperBound && res.count < maxTokens {
            let start = i
            i = storage.scan(in: i..<range.upperBound, targets: Self._spaceBytes, escape: nil)?.index ?? range.upperBound
            if start < i { res.append(start..<i) }
            i = skipSpaces(from: i, to: range.upperBound)
        }

        return res
    }

    private func scanTokens(
        in range: Range<Int>,
        commandTokenEnd: Int,
        stringRanges: [Range<Int>],
        emit: (Range<Int>, KFunctionalColor) -> Void
    ) {
        if range.isEmpty { return }


        // 文字列の範囲をスキップするためのポインタ
        var sIdx = 0
        let sCount = stringRanges.count

        func advanceStringIndexIfNeeded(_ pos: Int) {
            while sIdx < sCount {
                let sr = stringRanges[sIdx]
                if pos >= sr.upperBound {
                    sIdx += 1
                    continue
                }
                break
            }
        }

        func isInsideString(_ pos: Int) -> Bool {
            if sIdx >= sCount { return false }
            let sr = stringRanges[sIdx]
            return sr.contains(pos)
        }

        // token scan
        var i = skipSpaces(from: range.lowerBound, to: range.upperBound)
        while i < range.upperBound {
            advanceStringIndexIfNeeded(i)
            if isInsideString(i) {
                // 文字列の末尾へジャンプ
                let jump = stringRanges[sIdx].upperBound
                i = skipSpaces(from: jump, to: range.upperBound)
                continue
            }

            let start = i
            // 空白・クォートの開始位置でトークンを区切る。
            i = storage.scan(in: i..<range.upperBound, targets: Self._tokenEndBytes,
                             escape: nil)?.index ?? range.upperBound
            let tokenRange = start..<i

            // 空 token はスキップ
            if tokenRange.isEmpty {
                i += 1
                i = skipSpaces(from: i, to: range.upperBound)
                continue
            }

            // command head のトークン（固定語）は既に塗っている想定。
            // ただし pp select 1 の "1" などは commandTokenEnd 以降なので対象。
            if tokenRange.upperBound <= commandTokenEnd {
                i = skipSpaces(from: i, to: range.upperBound)
                continue
            }

            // ---- IP / MAC / numbers (token 内の部分値も含む) ----
            if emitValueTokens(in: tokenRange, emit: emit) {
                i = skipSpaces(from: i, to: range.upperBound)
                continue
            }

            if isDecimalOrRangeNumber(tokenRange) || isCronLikeToken(tokenRange) {
                emit(tokenRange, .number)
                i = skipSpaces(from: i, to: range.upperBound)
                continue
            }

            i = skipSpaces(from: i, to: range.upperBound)
        }
    }

    private func emitValueTokens(
        in tokenRange: Range<Int>,
        emit: (Range<Int>, KFunctionalColor) -> Void
    ) -> Bool {
        // token の中に複数の値が含まれる場合があるため、部分範囲を抽出して塗る。
        // 対象:
        // - IPv4 / IPv4+prefix
        // - IPv4-IPv4 / IPv4-IPv4/prefix
        // - key=value 形式 (例: dns=192.168.0.1)
        // - MAC address (xx:xx:xx:xx:xx:xx)

        if isIPv4Token(tokenRange) {
            emit(tokenRange, .number)
            return true
        }

        if isMacAddressToken(tokenRange) {
            emit(tokenRange, .number)
            return true
        }

        if let eq = findByte(FC.equals, in: tokenRange) {
            let right = (eq + 1)..<tokenRange.upperBound
            if !right.isEmpty {
                if isIPv4Token(right) || isIPv4RangeToken(right) || isMacAddressToken(right) {
                    emit(right, .number)
                    return true
                }
            }
        }

        if isIPv4RangeToken(tokenRange) {
            // 左右を分割して塗る
            if let dash = findByte(FC.minus, in: tokenRange) {
                let left = tokenRange.lowerBound..<dash
                let right = (dash + 1)..<tokenRange.upperBound

                if isIPv4Token(left) {
                    emit(left, .number)
                }
                if isIPv4Token(right) {
                    emit(right, .number)
                } else if let slash = findByte(FC.slash, in: right) {
                    let ipPart = right.lowerBound..<slash
                    let prefixPart = (slash + 1)..<right.upperBound
                    if isIPv4Token(ipPart) {
                        emit(ipPart, .number)
                    }
                    if isDecimalOrRangeNumber(prefixPart) {
                        emit(prefixPart, .number)
                    }
                }
                return true
            }
        }

        return false
    }

    private func findByte(_ target: UInt8, in range: Range<Int>) -> Int? {
        storage.scan(in: range, targets: [target], escape: nil)?.index
    }

    private func isIPv4RangeToken(_ range: Range<Int>) -> Bool {
        // 例: 192.168.0.1-192.168.0.254
        //     192.168.0.100-192.168.0.199/24
        if range.isEmpty { return false }
        guard let dash = findByte(FC.minus, in: range) else { return false }
        if dash == range.lowerBound { return false }
        if dash + 1 >= range.upperBound { return false }

        let left = range.lowerBound..<dash
        let right = (dash + 1)..<range.upperBound

        // right は IPv4 または IPv4/prefix を許可
        return isIPv4Token(left) && isIPv4Token(right)
    }

    private func isMacAddressToken(_ range: Range<Int>) -> Bool {
        // 例: 00:11:22:33:44:55
        if range.count != 17 { return false }

        @inline(__always)
        func isHex(_ byte: UInt8?) -> Bool {
            guard let b = byte else { return false }
            if b.isAsciiDigit { return true }
            if b.isAsciiLower { return b >= 0x61 && b <= 0x66 } // a-f
            if b.isAsciiUpper { return b >= 0x41 && b <= 0x46 } // A-F
            return false
        }

        var i = range.lowerBound
        for seg in 0..<6 {
            if i + 1 >= range.upperBound { return false }
            if !isHex(storage.ascii(at: i)) { return false }
            if !isHex(storage.ascii(at: i + 1)) { return false }
            i += 2
            if seg < 5 {
                if i >= range.upperBound { return false }
                if storage.ascii(at: i) != FC.colon { return false }
                i += 1
            }
        }
        return i == range.upperBound
    }

    private func isIPv4Token(_ range: Range<Int>) -> Bool {
        // 例: 192.168.0.1, 192.168.0.1/24
        // 厳密な 0-255 チェックは行わず、形式のみ。
        if range.isEmpty { return false }
        if range.count < 7 { return false } // 0.0.0.0

        var i = range.lowerBound
        let end = range.upperBound

        @inline(__always)
        func readDigits(_ i: inout Int) -> Int {
            let start = i
            i = storage.skip(in: i..<end, allowed: Self._digitBytes,
                             includeNonASCII: false, direction: .forward)?.upperBound ?? i
            return i - start
        }

        // segment1
        if readDigits(&i) == 0 { return false }
        if i >= end || storage.ascii(at: i) != FC.period { return false }
        i += 1
        // segment2
        if readDigits(&i) == 0 { return false }
        if i >= end || storage.ascii(at: i) != FC.period { return false }
        i += 1
        // segment3
        if readDigits(&i) == 0 { return false }
        if i >= end || storage.ascii(at: i) != FC.period { return false }
        i += 1
        // segment4
        if readDigits(&i) == 0 { return false }

        if i == end { return true }

        // optional: /prefix
        if storage.ascii(at: i) != FC.slash { return false }
        i += 1
        if i >= end { return false }
        if readDigits(&i) == 0 { return false }
        return i == end
    }

    private func isDecimalOrRangeNumber(_ range: Range<Int>) -> Bool {
        // 例: 1, +1, -1, 100-200
        if range.isEmpty { return false }

        var i = range.lowerBound
        let end = range.upperBound

        // optional '+' / '-'
        if storage.ascii(at: i) == FC.minus || storage.ascii(at: i) == FC.plus {
            i += 1
            if i >= end { return false }
        }

        // first digits
        let firstStart = i
        i = storage.skip(in: i..<end, allowed: Self._digitBytes,
                         includeNonASCII: false, direction: .forward)?.upperBound ?? i
        if i == firstStart { return false }

        if i == end { return true }

        // range: <digits>-<digits>
        if storage.ascii(at: i) != FC.minus { return false }
        i += 1
        if i >= end { return false }

        let tailStart = i
        i = storage.skip(in: i..<end, allowed: Self._digitBytes,
                         includeNonASCII: false, direction: .forward)?.upperBound ?? i
        if i == tailStart { return false }

        return i == end
    }
    
    private func isCronLikeToken(_ range: Range<Int>) -> Bool {
        // 許可文字: [0-9 * / , -]。少なくとも数字か'*'を含む。
        guard !range.isEmpty else { return false }
        guard storage.skip(in: range, allowed: Self._cronBytes,
                           includeNonASCII: false, direction: .forward) == range else { return false }
        return storage.scan(in: range, targets: Self._cronContentBytes, escape: nil) != nil
    }
}
