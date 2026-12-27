//
//  KSyntaxParserIni.swift
//
//  Ganpi - macOS Text Editor
//
//  Created by KARINO Masatsugu for Ganpi Project on 2025/10/11,
//  with architectural assistance by Sebastian, his loyal AI butler.
//  All rights reserved.
//


import AppKit

final class KSyntaxParserIni: KSyntaxParser {

    private static let _spaceBytes = [FC.space, FC.tab]

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .ini)
    }

    override func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] {
        guard range.count > 0 else { return [] }

        let lineRange = storage.lineRange(contains: range)
        var spans: [KAttributedSpan] = []

        // 行頭の空白/タブをスキップ
        let i = skipSpaces(in: lineRange)
        let end = lineRange.upperBound

        // 空行
        if i >= end { return spans }

        let head = storage.ascii(at: i)

        // コメント行
        if head == FC.numeric || head == FC.semicolon {
            spans.append(makeSpan(range: lineRange.clamped(to: range), role: .comment))
            return spans
        }

        // セクション行: [ ... ]
        if head == FC.leftBracket {
            if let close = storage.scan(in: (i + 1)..<end, targets: [FC.rightBracket], escape: nil) {
                spans.append(makeSpan(range: (i..<(close.index + 1)).clamped(to: range), role: .variable))
            }
            return spans
        }

        // 通常行：キー（左辺）だけ色を当てる
        let dominant = determineDominantSeparatorInFirst100Lines()

        // この行にある最初の '=' と ':' を探す
        let firstEquals = storage.scan(in: i..<end, targets: [FC.equals], escape: nil)?.index
        let firstColon = storage.scan(in: i..<end, targets: [FC.colon], escape: nil)?.index

        // どちらも無いなら何もしない
        if firstEquals == nil && firstColon == nil { return spans }

        // セパレータ位置を決める
        var sepPos: Int? = nil
        if let eq = firstEquals, firstColon == nil {
            sepPos = eq
        } else if let co = firstColon, firstEquals == nil {
            sepPos = co
        } else if let eq = firstEquals, let co = firstColon {
            if dominant == FC.colon {
                sepPos = co
            } else if dominant == FC.equals {
                sepPos = eq
            } else {
                // 優勢が決められない場合は、より左のものを採用（最後の保険）
                sepPos = min(eq, co)
            }
        }

        guard let sep = sepPos else { return spans }

        // 左辺（キー）範囲：行頭(i)〜セパレータ直前（末尾空白/タブは除く）
        let keyEnd = trimTrailingSpaces(in: i..<sep)

        // 空キーは無視
        if i >= keyEnd { return spans }

        spans.append(makeSpan(range: (i..<keyEnd).clamped(to: range), role: .keyword))
        return spans
    }

    // 先頭100行だけ見て、このファイルの優勢セパレータを決める（= / : / 0）
    private func determineDominantSeparatorInFirst100Lines() -> UInt8 {
        if storage.count == 0 { return 0 }

        let scanLines = min(100, storage.hardLineCount)
        var equalsCount = 0
        var colonCount = 0

        for lineIndex in 0..<scanLines {
            let lr = storage.lineRange(atLineIndex: lineIndex)
            let i = skipSpaces(in: lr)
            let end = lr.upperBound
            if i >= end { continue }

            // コメント / セクション行は除外
            let head = storage.ascii(at: i)
            if head == FC.numeric || head == FC.semicolon || head == FC.leftBracket { continue }

            // その行で最初に現れるセパレータをカウントする（従来の判定を維持）。
            if let hit = storage.scan(in: i..<end, targets: [FC.equals, FC.colon], escape: nil) {
                if hit.ascii == FC.equals {
                    equalsCount += 1
                } else {
                    colonCount += 1
                }
            }
        }

        if equalsCount > colonCount { return FC.equals }
        if colonCount > equalsCount { return FC.colon }
        return 0
    }

    // INIのアウトライン： [section] だけを拾う
    override func outline(in range: Range<Int>?) -> [KOutlineItem] {     // range is ignored for now.
        if storage.count == 0 { return [] }

        var items: [KOutlineItem] = []
        items.reserveCapacity(64)

        for lineIndex in 0..<storage.hardLineCount {
            if let nameRange = sectionNameRange(in: storage.lineRange(atLineIndex: lineIndex)) {
                items.append(KOutlineItem(kind: .heading, nameRange: nameRange, level: 0, isSingleton: false))
            }
        }

        return items
    }

    // 直近の [section] を outer として返す（innerは常にnil）
    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        let n = storage.count
        if n == 0 { return (nil, nil) }

        let clamped = max(0, min(index, n))
        let caretLine = storage.lineIndex(at: clamped)
        let maxBackLines = 1000

        var scanned = 0
        var line = min(caretLine, storage.hardLineCount - 1)

        while line >= 0 && scanned < maxBackLines {
            if let nameRange = sectionNameRange(in: storage.lineRange(atLineIndex: line)) {
                return (storage.string(in: nameRange), nil)
            }

            line -= 1
            scanned += 1
        }

        return (nil, nil)
    }

    // セクション名の文字範囲。空白だけの名前や閉じ括弧のない行は無視する。
    private func sectionNameRange(in lineRange: Range<Int>) -> Range<Int>? {
        let head = skipSpaces(in: lineRange)
        let end = lineRange.upperBound
        guard head < end, storage.ascii(at: head) == FC.leftBracket else { return nil }
        guard let close = storage.scan(in: (head + 1)..<end,
                                       targets: [FC.rightBracket], escape: nil) else { return nil }

        let nameStart = skipSpaces(in: (head + 1)..<close.index)
        let nameEnd = trimTrailingSpaces(in: nameStart..<close.index)
        guard nameStart < nameEnd else { return nil }
        return nameStart..<nameEnd
    }

    private func skipSpaces(in range: Range<Int>) -> Int {
        storage.skip(in: range, allowed: Self._spaceBytes, includeNonASCII: false,
                     direction: .forward)?.upperBound ?? range.lowerBound
    }

    private func trimTrailingSpaces(in range: Range<Int>) -> Int {
        storage.skip(in: range, allowed: Self._spaceBytes, includeNonASCII: false,
                     direction: .backward)?.lowerBound ?? range.upperBound
    }
}
