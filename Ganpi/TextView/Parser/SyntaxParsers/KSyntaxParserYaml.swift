//
//  KSyntaxParserYaml.swift
//
//  Ganpi - macOS Text Editor
//
//  Created by KARINO Masatsugu for Ganpi Project on 2026/03/04,
//  with architectural assistance by Sebastian, his loyal AI butler.
//  All rights reserved.
//

import AppKit

/// YAML 向けの軽量カラーリング。
///
/// 方針
/// - フルパースは行わない。
/// - endState はブロックスカラー（| / >）のみ追跡。
/// - それ以外は 1行オンデマンドで判定。
final class KSyntaxParserYaml: KSyntaxParser {

    // MARK: - Types

    private enum KEndState: Equatable {
        case neutral
        case inBlockScalar(baseIndent: Int, contentIndent: Int) // contentIndent: -1 means unknown
    }

    private struct KLineInfo {
        var endState: KEndState
    }

    // MARK: - Properties

    private var _lines: [KLineInfo] = []
    private static let _spaceBytes = [FC.space, FC.tab]
    private static let _outlineTargets = [FC.numeric, FC.colon, FC.doubleQuote, FC.singleQuote]
    private static let _tokenTargets = _outlineTargets + [FC.ampersand, FC.asterisk, FC.exclamation]
    private static let _nameBytes = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-./!".utf8)

    // MARK: - Init

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .yaml)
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
            let clipped = tokenRange.clamped(to: paintRange)
            if clipped.isEmpty { return }
            spans.append(makeSpan(range: clipped, role: role))
        }

        let _ = parseLine(lineRange: lineRange,
                          startState: startState,
                          emit: emitSpan)

        return spans
    }
    
    override func outline(in range: Range<Int>?) -> [KOutlineItem] {
        // 軽量仕様：
        // - Doc boundary: '---'
        // - Top-level key: indent == 0 の 'key:' のみ
        // - ブロックスカラー本文中は拾わない（| / > のみ endState 相当で追跡）
        var items: [KOutlineItem] = []
        items.reserveCapacity(64)

        // block scalar 状態（最小）
        var inBlockScalar = false
        var blockScalarBaseIndent = 0
        var blockScalarContentIndent = -1 // -1 means unknown

        let lineCount = storage.hardLineCount
        if lineCount <= 0 { return [] }

        for line in 0..<lineCount {
            let lineRange = storage.lineRange(atLineIndex: line)
            let start = lineRange.lowerBound
            let end = lineRange.upperBound
            if start >= end { continue }

            let (indent, firstNonWS) = computeIndent(in: lineRange)

            // ---- block scalar 本文中の扱い
            if inBlockScalar {
                if firstNonWS >= end {
                    // 空行は本文扱いで継続
                    continue
                }

                let required = (blockScalarContentIndent >= 0) ? blockScalarContentIndent : (blockScalarBaseIndent + 1)

                if indent < required {
                    // ここで block scalar 終了。通常解析へ。
                    inBlockScalar = false
                    blockScalarBaseIndent = 0
                    blockScalarContentIndent = -1
                } else {
                    // contentIndent 未確定なら最初の非空行で確定
                    if blockScalarContentIndent < 0 { blockScalarContentIndent = indent }
                    continue
                }
            }

            if firstNonWS >= end { continue }

            // ---- Doc boundary（--- のみ）
            if end - firstNonWS >= 3 {
                let after = firstNonWS + 3
                if storage.compare(firstNonWS..<after, with: "---") == 0 {
                    if after == end || isSpaceOrTab(at: after) {
                        items.append(KOutlineItem(kind: .heading,
                                                  nameRange: firstNonWS..<after,
                                                  level: 0,
                                                  isSingleton: false))
                        continue
                    }
                }
            }

            // ---- Top-level key（indent==0 の 'key:' だけ）
            if indent != 0 { continue }

            // "- key:" は拾わない（軽量仕様）
            if storage.ascii(at: firstNonWS) == FC.minus {
                continue
            }

            // 行内スキャン（クォート/コメントを避けて ':' を探す）
            let keyStart = firstNonWS
            let headByte = storage.ascii(at: keyStart)
            if headByte == FC.doubleQuote || headByte == FC.singleQuote || headByte == FC.question {
                continue
            }

            var i = firstNonWS
            var commentStart: Int? = nil
            var keySep: Int? = nil

            while i < end, let hit = storage.scan(in: i..<end, targets: Self._outlineTargets, escape: nil) {
                i = hit.index
                let b = hit.ascii

                // comment start（直前が空白/行頭のみ）
                if b == FC.numeric, i == start || isSpaceOrTab(at: i - 1) {
                    commentStart = i
                    break
                }

                if b == FC.doubleQuote || b == FC.singleQuote {
                    i = quotedEnd(from: i, to: end, quote: b) ?? end
                    continue
                }

                if b == FC.colon {
                    let after = i + 1
                    if after == end || isSpaceOrTab(at: after) {
                        keySep = i
                        break
                    }
                }

                i += 1
            }

            guard let sep = keySep else { continue }

            // key の末尾空白を落とす
            let keyEnd = trimTrailingSpaces(in: keyStart..<sep)
            if keyStart >= keyEnd { continue }

            items.append(KOutlineItem(kind: .heading,
                                      nameRange: keyStart..<keyEnd,
                                      level: 0,
                                      isSingleton: false))

            // block scalar 開始（| / >）だけ追跡
            let scanEnd = commentStart ?? end
            let j = skipSpaces(in: (sep + 1)..<scanEnd)
            if j < scanEnd {
                let c = storage.ascii(at: j)
                if c == FC.pipe || c == FC.gt {
                    inBlockScalar = true
                    blockScalarBaseIndent = indent
                    blockScalarContentIndent = -1
                }
            }
        }

        return items
    }

    // MARK: - Private

    private func scanFrom(line startLine: Int, minLine: Int) {
        if _lines.isEmpty { return }

        var state: KEndState = (startLine > 0) ? _lines[startLine - 1].endState : .neutral

        var line = startLine
        while line < _lines.count {
            let lineRange = storage.lineRange(atLineIndex: line)

            let old = _lines[line].endState
            let new = parseLine(lineRange: lineRange,
                                startState: state,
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

    /// 1行（LFを含まない）を走査して span 生成＋行末状態を返す。
    private func parseLine(lineRange: Range<Int>,
                           startState: KEndState,
                           emit: (Range<Int>, KFunctionalColor) -> Void) -> KEndState {
        let start = lineRange.lowerBound
        let end = lineRange.upperBound
        if start >= end {
            // 空行（LFのみ）の場合も状態は維持する。
            return startState
        }

        let (indent, firstNonWS) = computeIndent(in: lineRange)

        // ------------------------------------------------------------
        // 1) ブロックスカラー本文（| / >）
        // ------------------------------------------------------------
        if case .inBlockScalar(let baseIndent, let contentIndent0) = startState {
            // 空白だけの行は本文扱い（インデント確定を邪魔しない）
            if firstNonWS >= end {
                emit(lineRange, .string)
                return startState
            }

            let required = (contentIndent0 >= 0) ? contentIndent0 : (baseIndent + 1)

            // contentIndent が確定した後は、そこより浅いインデントで終了。
            if indent < required {
                // ここでブロックスカラー終了。現在行は通常解析へ。
                // fallthrough
            } else {
                let contentIndent = (contentIndent0 >= 0) ? contentIndent0 : indent
                emit(lineRange, .string)
                return .inBlockScalar(baseIndent: baseIndent, contentIndent: contentIndent)
            }
        }

        // ------------------------------------------------------------
        // 2) 通常行の軽量解析
        // ------------------------------------------------------------
        if firstNonWS >= end { return .neutral }

        var state: KEndState = .neutral

        // 先頭トークン解析用
        var head = firstNonWS

        // ドキュメント境界（--- / ...）
        var isDocBoundary = false
        if end - head >= 3 {
            let after = head + 3
            let markerRange = head..<after
            if after == end || isSpaceOrTab(at: after) {
                if storage.compare(markerRange, with: "---") == 0 ||
                    storage.compare(markerRange, with: "...") == 0 {
                    emit(markerRange, .tag)
                    isDocBoundary = true
                    head = after
                }
            }
        }

        // リストマーカー（- ）
        var hasListMarker = false
        var valueStartAfterDash: Int? = nil
        if !isDocBoundary {
            if storage.ascii(at: head) == FC.minus {
                let afterDash = head + 1
                if afterDash == end || isSpaceOrTab(at: afterDash) {
                    emit(head..<afterDash, .keyword)
                    hasListMarker = true
                    valueStartAfterDash = afterDash
                    head = afterDash
                }
            }
        }

        // key 検出の起点
        // - "- key: value" の場合は "-" の後ろから
        // - それ以外は行頭（インデント後）
        var keyStart = firstNonWS
        if hasListMarker, let v = valueStartAfterDash {
            keyStart = skipSpaces(in: v..<end)
        }

        // 行内スキャン状態
        var commentStart: Int? = nil
        var keySep: Int? = nil
        var i = firstNonWS

        while i < end, let hit = storage.scan(in: i..<end, targets: Self._tokenTargets, escape: nil) {
            i = hit.index
            let b = hit.ascii

            // コメント開始（クォート外、直前が空白/行頭の場合）。
            if b == FC.numeric, i == start || isSpaceOrTab(at: i - 1) {
                commentStart = i
                break
            }

            // 行末までに閉じなければ行末までを文字列扱いとする。
            if b == FC.doubleQuote || b == FC.singleQuote {
                let next = quotedEnd(from: i, to: end, quote: b) ?? end
                emit(i..<next, .string)
                i = next
                continue
            }

            // key separator（最初の ':' だけ。直後が空白/行末のときだけ採用）。
            if keySep == nil && !isDocBoundary && i >= keyStart && b == FC.colon {
                let after = i + 1
                if after == end || isSpaceOrTab(at: after) {
                    keySep = i
                }
            }

            // anchor / alias / tag
            if b == FC.ampersand || b == FC.asterisk || b == FC.exclamation {
                let tokenStart = i
                let role: KFunctionalColor = (b == FC.exclamation) ? .tag : .variable

                // 従来どおり非ASCII文字も名前の一部として許容する。
                i += 1
                i = storage.skip(in: i..<end, allowed: Self._nameBytes, includeNonASCII: true,
                                 direction: .forward)?.upperBound ?? i
                if i > tokenStart + 1 {
                    emit(tokenStart..<i, role)
                }
                continue
            }

            i += 1
        }

        let scanEnd = commentStart ?? end

        // key span
        if let sep = keySep {
            if keyStart < sep {
                // 先頭がクォートの key は、文字列色に任せて key 色は付けない（重なり事故回避）
                let headByte = storage.ascii(at: keyStart)
                if headByte != FC.doubleQuote && headByte != FC.singleQuote && headByte != FC.question {
                    let keyEnd = trimTrailingSpaces(in: keyStart..<sep)
                    if keyStart < keyEnd {
                        emit(keyStart..<keyEnd, .keyword)
                    }
                }
            }
        }

        // ブロックスカラー開始判定（| / >）
        if !isDocBoundary {
            var valueStart: Int? = nil
            if let sep = keySep {
                valueStart = sep + 1
            } else if hasListMarker, let v = valueStartAfterDash {
                valueStart = v
            }

            if let v0 = valueStart {
                let j = skipSpaces(in: v0..<scanEnd)
                if j < scanEnd {
                    let c = storage.ascii(at: j)
                    if c == FC.pipe || c == FC.gt {
                        // indicator 自体を強調
                        emit(j..<(j + 1), .string)
                        state = .inBlockScalar(baseIndent: indent, contentIndent: -1)
                    }
                }
            }
        }

        // comment span
        if let cs = commentStart {
            emit(cs..<end, .comment)
        }

        return state
    }

    // MARK: - 走査ヘルパー

    private func isSpaceOrTab(at index: Int) -> Bool {
        let byte = storage.ascii(at: index)
        return byte == FC.space || byte == FC.tab
    }

    private func computeIndent(in range: Range<Int>) -> (indent: Int, firstNonWS: Int) {
        var col = 0
        var i = range.lowerBound
        while i < range.upperBound {
            let byte = storage.ascii(at: i)
            if byte == FC.space {
                col += 1
            } else if byte == FC.tab {
                // YAMLはTABインデント非推奨だが、従来どおり表示上4で近似する。
                col += 4
            } else {
                break
            }
            i += 1
        }
        return (col, i)
    }

    private func skipSpaces(in range: Range<Int>) -> Int {
        storage.skip(in: range, allowed: Self._spaceBytes, includeNonASCII: false,
                     direction: .forward)?.upperBound ?? range.lowerBound
    }

    private func trimTrailingSpaces(in range: Range<Int>) -> Int {
        storage.skip(in: range, allowed: Self._spaceBytes, includeNonASCII: false,
                     direction: .backward)?.lowerBound ?? range.upperBound
    }

    // 二重引用符ではバックスラッシュ、単一引用符では連続する単一引用符をエスケープとする。
    private func quotedEnd(from index: Int, to end: Int, quote: UInt8) -> Int? {
        var i = index + 1
        if quote == FC.doubleQuote {
            return storage.scan(in: i..<end, targets: [quote], escape: FC.backSlash)
                .map { $0.index + 1 }
        }

        while i < end, let hit = storage.scan(in: i..<end, targets: [quote], escape: nil) {
            let next = hit.index + 1
            if next < end, storage.ascii(at: next) == quote {
                i = next + 1
            } else {
                return next
            }
        }
        return nil
    }
}
