//
//  KLine.swift
//  Ganpi
//
//  Created by KARINO Masatugu,
//  with architectural assistance by Sebastian, his loyal AI butler.
//
// 表示される行1行を表すクラス。ソフトラップの場合はハードラップの行が複数に分割されて見た目のままの行配列になる。

import Cocoa

class KLine: CustomStringConvertible {
    fileprivate weak var _layoutManager: KLayoutManager?
    fileprivate weak var _textStorageRef: KTextStorageReadable?
    fileprivate var _cachedOffsets: [CGFloat] = [0.0]
    private var _widthAndOffsetsFixed: Bool = false
    
    var range: Range<Int>
    var hardLineIndex: Int
    let softLineIndex: Int
    let wordWrapOffset: CGFloat
    
    // CTLineを返す。
    var ctLine: CTLine? {
        return makeCTLine()
    }
    
    // 行の幅をCGFloatで返す。
    var width: CGFloat {
        return characterOffsets.last ?? 0.0
    }
    
    
    var description: String {
        return "KLine - range:\(range), HLI:\(hardLineIndex), SLI:\(softLineIndex)"
    }
    
    
    init(range: Range<Int>, hardLineIndex: Int, softLineIndex: Int, wordWrapOffset: CGFloat, layoutManager: KLayoutManager, textStorageRef: KTextStorageReadable){
        self.range = range
        self.hardLineIndex = hardLineIndex
        self.softLineIndex = softLineIndex
        self.wordWrapOffset = wordWrapOffset
        self._layoutManager = layoutManager
        self._textStorageRef = textStorageRef
        
    }
    
    @inline(__always)
    func shiftRange(by delta:Int){
        range = (range.lowerBound + delta)..<(range.upperBound + delta)
    }
    
    @inline(__always)
    func shiftHardLineIndex(by delta:Int){
        hardLineIndex += delta
    }
    
    @inline(__always)
    var characterOffsets:[CGFloat] {
        if !_widthAndOffsetsFixed {
            
            _ = makeCTLine(withoutColors: true)
        }
        return _cachedOffsets
    }
    
    @inline(__always)
    func characterOffset(at index:Int) -> CGFloat {
        if index < 0 || index >= characterOffsets.count {
            log("index(\(index)) out of range.",from:self)
            return wordWrapOffset
        }
        return characterOffsets[index] + wordWrapOffset
    }
    
    
    // この行における左端を0.0としたx座標がpositionである文字のインデックス(左端0)を返す。
    // relativeX: 行左端=0基準のクリックX
    @inline(__always)
    func characterIndex(for relativeX: CGFloat) -> Int {
        // offetが0未満であれば先頭の文字。
        let relativeX = relativeX - wordWrapOffset
        if relativeX < 0 { return 0 }
        
        // 空行（edges==[0] 想定）
        guard characterOffsets.count >= 2 else { return 0 }

        let n = characterOffsets.count - 1 // 文字数
        let x = max(0, relativeX)

        // 端点ケア
        if x <= characterOffsets[0] { return 0 }
        if x >= characterOffsets[n] { return n }

        // 区間 [lo, lo+1) を二分探索で特定（edges[lo] <= x < edges[lo+1]）
        var lower = 0, upper = n
        while lower + 1 < upper {
            let mid = (lower + upper) >> 1
            if x < characterOffsets[mid] { upper = mid } else { lower = mid }
        }

        // 左75%なら lo、その右25%なら lo+1
        let left = characterOffsets[lower], right = characterOffsets[lower + 1]
        let threshold = left + (right - left) * 0.67
        return (x < threshold) ? lower : (lower + 1)
    }
    
    // KTextView.draw()から利用される描画メソッド
    
    func draw(at point: CGPoint, in bounds: CGRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        guard let ctLine = self.ctLine else { return }
        guard let textStorageRef = _textStorageRef else {
            log("_textStorageRef is nil.", from: self)
            return
        }
        guard let layoutManager = _layoutManager else {
            log("_layoutManager is nil.", from: self)
            return
        }

        context.saveGState()
        defer { context.restoreGState() }

        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)

        // 基本フォントのアセントからベースラインを決定。
        let lineOriginY = bounds.height - point.y - textStorageRef.baseFont.ascender

        context.textPosition = CGPoint(
            x: point.x + wordWrapOffset,
            y: lineOriginY
        )

        CTLineDraw(ctLine, context)

        // 不可視文字を表示。
        if layoutManager.showInvisibleCharacters {
            let newlineChar: Character = "\n"
            var index = 0

            for i in range.lowerBound..<range.upperBound {
                if let char = textStorageRef[i],
                   let placeholderLine = layoutManager.invisibleCharacterLine(for: char) {
                    let x0 = _cachedOffsets[index]
                    let x1 = (index + 1 < _cachedOffsets.count)
                        ? _cachedOffsets[index + 1] : x0
                    let advance = max(x1 - x0, 0)

                    let placeholderWidth = CGFloat(
                        CTLineGetTypographicBounds(placeholderLine, nil, nil, nil)
                    )

                    let dx = max((advance - placeholderWidth) * 0.5, 0)

                    context.textPosition = CGPoint(
                        x: point.x + x0 + dx + wordWrapOffset,
                        y: lineOriginY
                    )

                    CTLineDraw(placeholderLine, context)
                }

                index += 1
            }

            // 改行文字を表示。
            if range.upperBound < textStorageRef.count,
               textStorageRef[range.upperBound] == newlineChar {
                if let newlineLine = layoutManager.invisibleCharacterLine(for: newlineChar) {
                    context.textPosition = CGPoint(
                        x: point.x + _cachedOffsets.last! + wordWrapOffset,
                        y: lineOriginY
                    )

                    CTLineDraw(newlineLine, context)
                }
            }
        }
    }

    
    // 長大行は全文字の位置を計算せず、折返し境界だけを二分探索する。
    // 各境界はストレージの書記素単位とし、Core Text で位置を求める。
    // 左から右への横書きを前提とする。
    func wrapBreakIndices(firstWidth: CGFloat, followingWidth: CGFloat) -> [Int]? {
        guard let textStorageRef = _textStorageRef, let layoutManager = _layoutManager else { return nil }

        guard let attrString = textStorageRef.attributedString(for: range, tabWidth: layoutManager.tabWidth, withoutColors: true) else {
            return nil
        }

        let ctLine = CTLineCreateWithAttributedString(attrString)

        // ストレージの実際の書記素境界をCore TextのUTF-16座標へ変換する。
        guard let utf16Boundaries = textStorageRef.utf16Boundaries(in: range),
              utf16Boundaries.count == range.count + 1,
              utf16Boundaries.last == attrString.length else { return nil }

        let lastBoundaryIndex = utf16Boundaries.count - 1
        var nextSearchIndex = 0
        var lastOffset: CGFloat = 0.0
        var isFirstLine = true
        var breakIndices: [Int] = []

        // 前の折返しで得た文字数を、次の境界の推定に使う。
        // 推定位置から両方向に探索し、必ず最初の幅超過境界を特定する。
        let initialEstimate = firstWidth / max(textStorageRef.spaceAdvance, 1.0)
        var estimatedSpan = max(1, Int(min(CGFloat(lastBoundaryIndex), initialEstimate)))

        while nextSearchIndex <= lastBoundaryIndex {
            let availableWidth = isFirstLine ? firstWidth : followingWidth
            let startIndex = nextSearchIndex
            let candidate = min(lastBoundaryIndex, nextSearchIndex + estimatedSpan)
            let candidateOffset = CTLineGetOffsetForStringIndex(ctLine, utf16Boundaries[candidate], nil)

            // lower: 必ず収まる最後の境界（-1 の場合は範囲外）。
            // upper: 必ず幅を超過する最初の候補（末尾+1 は未発見）。
            var lower = nextSearchIndex - 1
            var upper = lastBoundaryIndex + 1
            var foundOffset: CGFloat = 0.0

            if candidateOffset - lastOffset > availableWidth {
                upper = candidate
                foundOffset = candidateOffset

                // 推定が行末を越えていたら左方向へ指数探索する。
                var step = 1
                while upper > nextSearchIndex {
                    let probe = max(nextSearchIndex, upper - step)
                    let probeOffset = CTLineGetOffsetForStringIndex(ctLine, utf16Boundaries[probe], nil)
                    if probeOffset - lastOffset > availableWidth {
                        upper = probe
                        foundOffset = probeOffset
                        step = min(lastBoundaryIndex, step * 2)
                    } else {
                        lower = probe
                        break
                    }
                }
            } else {
                lower = candidate

                // 推定が短過ぎた場合は右方向へ指数探索する。
                var probe = candidate + 1
                var step = 1
                while probe <= lastBoundaryIndex {
                    let probeOffset = CTLineGetOffsetForStringIndex(ctLine, utf16Boundaries[probe], nil)
                    if probeOffset - lastOffset > availableWidth {
                        upper = probe
                        foundOffset = probeOffset
                        break
                    }
                    lower = probe
                    if probe == lastBoundaryIndex { break }
                    probe = min(lastBoundaryIndex, probe + step)
                    step = min(lastBoundaryIndex, step * 2)
                }
            }

            if upper > lastBoundaryIndex { break }

            // 推定と異なる位置でも、境界を正確に二分探索する。
            while lower + 1 < upper {
                let middle = lower + (upper - lower) / 2
                let currentOffset = CTLineGetOffsetForStringIndex(ctLine, utf16Boundaries[middle], nil)
                if currentOffset - lastOffset > availableWidth {
                    upper = middle
                    foundOffset = currentOffset
                } else {
                    lower = middle
                }
            }

            breakIndices.append(upper)
            lastOffset = foundOffset
            estimatedSpan = max(1, upper - startIndex)
            nextSearchIndex = upper + 1
            isFirstLine = false
        }

        return breakIndices
    }

    // この行のCTLineを作成する。
    // 作成時にCTLineから文字のoffsetを取得して格納する。
    private func makeCTLine(withoutColors:Bool = false) -> CTLine? {
        
        //guard !range.isEmpty else { return }
        guard let textStorageRef = _textStorageRef else {
            log("textStorageRef is nil.", from: self)
            return nil
        }
        
        guard let layoutManager = _layoutManager else {
            log("layoutManager is nil.", from: self)
            return nil
        }

        guard let attrString = textStorageRef.attributedString(for: range, tabWidth: layoutManager.tabWidth, withoutColors:withoutColors) else {
            log("attrString is nil.", from: self)
            return nil
        }

        let ctLine = CTLineCreateWithAttributedString(attrString)
        
        // CTLineから文字のoffsetを算出してcacheを入れ替える。
        if !_widthAndOffsetsFixed {

            guard let utf16Boundaries = textStorageRef.utf16Boundaries(in: range),
                  utf16Boundaries.count == range.count + 1,
                  utf16Boundaries.last == attrString.length else { return nil }
            _cachedOffsets = utf16Boundaries.map {
                CTLineGetOffsetForStringIndex(ctLine, $0, nil)
            }
            _widthAndOffsetsFixed = true
        }
        
        return ctLine
    }
    
   
    
    
    
}

// MARK: - KFakeLine

final class KFakeLine : KLine {
    // IMEの下線。値は細線ならtrue、太線ならfalse。通常の下線属性とは分離する。
    fileprivate static let _imeUnderlineAttribute = NSAttributedString.Key("GanpiIMEUnderline")

    private let _ctLine: CTLine
    private let _attributedString: NSAttributedString
    
    override var ctLine: CTLine? { _ctLine }

    var utf16Length: Int { _attributedString.length }

    // FakeLine内のUTF-16座標。描画と同じCTLine・折り返しオフセットを使う。
    func offset(atUTF16 index: Int) -> CGFloat {
        CTLineGetOffsetForStringIndex(_ctLine, index, nil) + wordWrapOffset
    }
    
    override var width: CGFloat {
        return _cachedOffsets.last ?? 0
    }
    
    // KFakeLine は TextStorage 上の range を持たないため、
    // 自前の文字列と offsets で不可視文字を描画する。
    
    override func draw(at point: CGPoint, in bounds: CGRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        guard let ctLine = self.ctLine else { return }
        guard let textStorageRef = _textStorageRef else {
            log("_textStorageRef is nil.", from: self)
            return
        }
        guard let layoutManager = _layoutManager else {
            log("_layoutManager is nil.", from: self)
            return
        }

        context.saveGState()
        defer { context.restoreGState() }

        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)

        // 基本フォントのアセントからベースラインを決定。
        let lineOriginY = bounds.height - point.y - textStorageRef.baseFont.ascender

        context.textPosition = CGPoint(
            x: point.x + wordWrapOffset,
            y: lineOriginY
        )

        CTLineDraw(ctLine, context)

        // 不可視文字を表示。
        if layoutManager.showInvisibleCharacters {
            let s = _attributedString.string
            let maxIndex = min(s.count, max(0, _cachedOffsets.count - 1))

            var i = 0

            for ch in s {
                if i >= maxIndex { break }

                if let placeholderLine = layoutManager.invisibleCharacterLine(for: ch) {
                    let x0 = _cachedOffsets[i]
                    let x1 = _cachedOffsets[i + 1]
                    let advance = max(x1 - x0, 0)

                    let placeholderWidth = CGFloat(
                        CTLineGetTypographicBounds(placeholderLine, nil, nil, nil)
                    )

                    let dx = max((advance - placeholderWidth) * 0.5, 0)

                    context.textPosition = CGPoint(
                        x: point.x + x0 + dx + wordWrapOffset,
                        y: lineOriginY
                    )

                    CTLineDraw(placeholderLine, context)
                }

                i += 1
            }
        }

        drawIMEUnderlines(in: context, originX: point.x, baselineY: lineOriginY,
                          font: textStorageRef.baseFont)
    }

    // 下線の位置・厚さは実際の字形や代替フォントではなく基本フォントに揃える。
    private func drawIMEUnderlines(in context: CGContext, originX: CGFloat,
                                   baselineY: CGFloat, font: NSFont) {
        let fullRange = NSRange(location: 0, length: _attributedString.length)
        guard fullRange.length > 0 else { return }

        let thinHeight = max(1.0, font.underlineThickness)
        let top = baselineY + min(-1.0, font.underlinePosition)
        let strongColor = NSColor.controlAccentColor
        let normalColor = strongColor.withAlphaComponent(0.65)

        _attributedString.enumerateAttribute(Self._imeUnderlineAttribute, in: fullRange, options: []) { value, range, _ in
            guard let number = value as? NSNumber else { return }
            let isThin = number.boolValue
            let x0 = originX + self.offset(atUTF16: range.location)
            let x1 = originX + self.offset(atUTF16: NSMaxRange(range))
            let height = isThin ? thinHeight : thinHeight * 2
            context.setFillColor((isThin ? normalColor : strongColor).cgColor)
            // 太さが変わっても上辺は移動させない。
            context.fill(CGRect(x: min(x0, x1), y: top - height,
                                width: abs(x1 - x0), height: height))
        }
    }

    
    init(attributedString: NSAttributedString, hardLineIndex: Int, softLineIndex: Int, wordWrapOffset: CGFloat, layoutManager: KLayoutManager, textStorageRef: KTextStorageReadable) {
        _ctLine = CTLineCreateWithAttributedString(attributedString)
        _attributedString = attributedString
        
        super.init(range: 0..<0, hardLineIndex: hardLineIndex, softLineIndex: softLineIndex, wordWrapOffset: wordWrapOffset, layoutManager: layoutManager, textStorageRef: textStorageRef)
        
        var offsets: [CGFloat] = [CTLineGetOffsetForStringIndex(_ctLine, 0, nil)]
        var utf16Index = 0
        for character in _attributedString.string {
            utf16Index += character.utf16.count
            offsets.append(CTLineGetOffsetForStringIndex(_ctLine, utf16Index, nil))
        }
        _cachedOffsets = offsets
    }
}


// MARK: - KLines
// KLineを保持するクラス。
// 格納された行は見た目の行構成をそのまま表している。つまりソフトラップを1行として上から順に並んでいる。
// KTextView.draw()内で、Text Inputによる変換中の文字列を扱うために仮の文字列を挿入する機能を持つ。
// 仮文字列はdraw()の最初に設定(addFakeLine)し、最後に削除(removeFakeLine)すること。

final class KLines: CustomStringConvertible {
    private var _lines: [KLine] = []
    
    // cache.
    //private var _hardLineIndexMap: [Int:Int] = [:]
    private var _hardLineIndexMap:[Int] = []
    private var _replaceLineIndex: Int? // index of first line of replaced lines (soft-lines)
    private var _replaceLineCount: Int? // count of replaced lines (soft-lines)
    
    private var _fakeLines: [KFakeLine] = []
    private var _replaceLineNumber: Int = 0 // hard-line number.
    
    private weak var _layoutManager: KLayoutManager?
    private weak var _textStorageRef: KTextStorageReadable?
    
    var hasFakeLine: Bool { _fakeLines.isEmpty == false }
    var fakeLines: [KFakeLine] { _fakeLines }
    var replaceLineNumber: Int { _replaceLineNumber }
    
    // 格納するKLineの数を返す。
    // fakeLinesがある場合、fakeLinesの行数からオリジナルの行数を引いたものを追加する。
    var count: Int {
        guard !_fakeLines.isEmpty else { return _lines.count }
        guard let originalLineCount = countSoftLinesOf(hardLineIndex: _replaceLineNumber) else {
            log("originalLineCount is nil",from:self)
            return -1
        }

        return _lines.count + _fakeLines.count - originalLineCount
    }
    
    var maxLineWidth: CGFloat {
        _lines.map{ $0.width }.max() ?? 0.0
    }
    
    // _linesのデータが正しいかチェックする。
    var isValid: Bool {
        guard !_lines.isEmpty else {
            log("_lines.isEmpty", from: self)
            return false
        }

        var expectedHardLineIndex = _lines[0].hardLineIndex
        var expectedSoftLineIndex = 0
        var currentRange = _lines[0].range

        for i in 1..<_lines.count {
            let line = _lines[i]

            if line.hardLineIndex == expectedHardLineIndex {
                // 同一ハードライン内のソフトライン継続
                expectedSoftLineIndex += 1
                if line.softLineIndex != expectedSoftLineIndex {
                    log("error: unexpected softLineIndex at index \(i)", from: self)
                    return false
                }
                if line.range.lowerBound != currentRange.upperBound {
                    log("error: range discontinuity within hardLine at index \(i)", from: self)
                    return false
                }
            } else if line.hardLineIndex == expectedHardLineIndex + 1 {
                // 新しいハードラインの開始
                expectedHardLineIndex += 1
                expectedSoftLineIndex = 0
                if line.softLineIndex != expectedSoftLineIndex {
                    log("error: expected softLineIndex 0 at new hardLine \(i)", from: self)
                    return false
                }
                if line.range.lowerBound != currentRange.upperBound + 1 {
                    log("error: range gap between hardLines at index \(i)", from: self)
                    return false
                }
            } else {
                log("error: unexpected hardLineIndex at index \(i)", from: self)
                return false
            }

            currentRange = line.range
        }

        return true
    }
    
    // 文字列に変換される際の文字列を返す。
    var description: String {
        return "KLines - count: \(_lines.count), valid?: \(isValid)"
    }
    
    
    init(layoutManager: KLayoutManager?, textStorageRef: KTextStorageReadable?) {
        _layoutManager = layoutManager
        _textStorageRef = textStorageRef
        
        setLinesEmpty()
        
        //rebuildLines() <- これのせいで循環してた。
        
    }
    
    enum KFakeLineKind {
        case im
        case completion
        case temporary // currently no use.
    }
    
    private struct KFakeLineLayout {
        let lines: [KFakeLine]
        let hardLineIndex: Int
        let firstLineIndex: Int
        let originalLineCount: Int
        let insertedUTF16Start: Int
        let layoutRects: KLayoutRects
    }

    // 外部から特定の行について別のAttributedStringを挿入することができる。
    func addIMFakeLine(replacementRange: Range<Int>,
                       attrString: NSAttributedString,
                       selectedRangeInMarkedText: NSRange?) {
        installFakeLineLayout(makeIMFakeLineLayout(replacementRange: replacementRange,
                                                   attrString: attrString))
    }

    private func makeIMFakeLineLayout(replacementRange: Range<Int>,
                                      attrString: NSAttributedString) -> KFakeLineLayout? {

        let muAttrString = NSMutableAttributedString(attributedString: attrString)

        
        // 挿入直前の文字色を引き継ぐ（従来の挙動）
        let inheritedColor = inheritedForegroundColorBeforeInsertion(replacementRange: replacementRange)
        muAttrString.addAttribute(.foregroundColor, value: inheritedColor, range: NSRange(location: 0, length: muAttrString.length))

        let fullRange = NSRange(location: 0, length: muAttrString.length)
        
        guard let textStorageRef = _textStorageRef else {
            log("_textStorageRef is nil.", from: self)
            return nil
        }

        // 本文と同じ計測条件へ揃える
        muAttrString.addAttributes([
            .font: textStorageRef.baseFont,
            .kern: 0.0,
            .ligature: 0
        ], range: fullRange)

        muAttrString.removeAttribute(.paragraphStyle, range: fullRange)

        // 文節の強調方法は従来と同じ。Core Textの下線は使わず、
        // FakeLineで描画するための属性に変換する。
        var hasStyle2 = false
        attrString.enumerateAttribute(.underlineStyle, in: fullRange, options: []) { value, _, stop in
            if (value as? NSNumber)?.intValue == 2 {
                hasStyle2 = true
                stop.pointee = true
            }
        }

        attrString.enumerateAttribute(.underlineStyle, in: fullRange, options: []) { value, range, _ in
            let isThin = hasStyle2 && (value as? NSNumber)?.intValue == 1
            muAttrString.addAttribute(KFakeLine._imeUnderlineAttribute,
                                      value: NSNumber(value: isThin), range: range)
        }
        muAttrString.removeAttribute(.underlineStyle, range: fullRange)
        muAttrString.removeAttribute(.underlineColor, range: fullRange)

        return makeFakeLineLayout(replacementRange: replacementRange, insertedAttrString: muAttrString)
    }

    // completion 用：選択範囲等は不要
    func addCompletionFakeLine(replacementRange: Range<Int>, attrString: NSAttributedString) {
        let muAttrString = NSMutableAttributedString(attributedString: attrString)

        // completion も本文と同じフォントで描画する（他の属性は保持）
        if let textStorageRef = _textStorageRef {
            muAttrString.addAttribute(.font,
                                      value: textStorageRef.baseFont,
                                      range: NSRange(location: 0, length: muAttrString.length))
        }

        muAttrString.addAttributes([
            .foregroundColor: NSColor.secondaryLabelColor
        ], range: NSRange(location: 0, length: muAttrString.length))

        installFakeLineLayout(makeFakeLineLayout(replacementRange: replacementRange,
                                                  insertedAttrString: muAttrString))
    }

    // FakeLineの構築と_linesへの反映を分け、描画前でも同じレイアウトを取得できるようにする。
    private func makeFakeLineLayout(replacementRange: Range<Int>,
                                    insertedAttrString: NSAttributedString) -> KFakeLineLayout? {
        guard let textStorageRef = _textStorageRef, let layoutManager = _layoutManager,
              let hardLineIndex = lineAt(characterIndex: replacementRange.lowerBound)?.hardLineIndex,
              let hardRange = hardLineRange(hardLineIndex: hardLineIndex),
              let firstLineIndex = lineArrayIndex(for: hardLineIndex),
              let originalLineCount = countSoftLinesOf(hardLineIndex: hardLineIndex),
              let layoutRects = layoutManager.makeLayoutRects() else { return nil }

        // replacementRange は編集中に行境界とズレることがあるため、hardRange にクランプしてから分割する
        let repLo = max(hardRange.lowerBound, min(replacementRange.lowerBound, hardRange.upperBound))
        let repHi = max(repLo, min(replacementRange.upperBound, hardRange.upperBound))
        let rep = repLo..<repHi

        guard let lineA = textStorageRef.attributedString(for: hardRange.lowerBound..<rep.lowerBound,
                                                           tabWidth: nil,
                                                           withoutColors: false),
              let lineB = textStorageRef.attributedString(for: rep.upperBound..<hardRange.upperBound,
                                                           tabWidth: nil,
                                                           withoutColors: false) else { return nil }

        let fullLine = NSMutableAttributedString()
        fullLine.append(lineA)
        fullLine.append(insertedAttrString)
        fullLine.append(lineB)

        let width: CGFloat? = layoutManager.wordWrap
            ? layoutRects.textRegionWidth - layoutRects.textEdgeInsets.right
            : nil

        let fakeLines = layoutManager.makeFakeLines(from: fullLine, hardLineIndex: hardLineIndex, width: width)
        guard !fakeLines.isEmpty else { return nil }
        return KFakeLineLayout(lines: fakeLines, hardLineIndex: hardLineIndex,
                               firstLineIndex: firstLineIndex, originalLineCount: originalLineCount,
                               insertedUTF16Start: lineA.length, layoutRects: layoutRects)
    }

    private func installFakeLineLayout(_ layout: KFakeLineLayout?) {
        removeFakeLines()
        guard let layout else { return }
        _fakeLines = layout.lines
        _replaceLineNumber = layout.hardLineIndex
        _replaceLineIndex = layout.firstLineIndex
        _replaceLineCount = layout.originalLineCount
    }

    // 未確定文字列内のUTF-16範囲をView座標の矩形へ変換する。
    // FakeLineの配列には反映せず、問い合わせ時点のレイアウトだけを使用する。
    // 複数のソフト行に跨る場合は最初の行の範囲を返す。
    func firstRectForMarkedText(replacementRange: Range<Int>,
                                attrString: NSAttributedString,
                                range: Range<Int>) -> (rect: CGRect, actualRange: Range<Int>)? {
        guard range.lowerBound >= 0, range.upperBound <= attrString.length,
              let layoutManager = _layoutManager,
              let layout = makeIMFakeLineLayout(replacementRange: replacementRange, attrString: attrString) else {
            return nil
        }

        let insertedStart = layout.insertedUTF16Start
        let lower = insertedStart + range.lowerBound
        let upper = insertedStart + range.upperBound
        var fragmentStart = 0
        for (index, line) in layout.lines.enumerated() {
            let fragmentEnd = fragmentStart + line.utf16Length
            // 折り返しの境界では通常のKLinesと同様に次の行を選ぶ。
            if lower < fragmentEnd || (index == layout.lines.count - 1 && lower == fragmentEnd) {
                let end = min(upper, fragmentEnd)
                let x0 = line.offset(atUTF16: lower - fragmentStart)
                let x1 = line.offset(atUTF16: end - fragmentStart)
                let origin = layout.layoutRects.linePosition(at: layout.firstLineIndex + index)
                let rect = CGRect(x: origin.x + min(x0, x1), y: origin.y,
                                  width: abs(x1 - x0), height: layoutManager.lineHeight)
                return (rect, range.lowerBound..<(end - insertedStart))
            }
            fragmentStart = fragmentEnd
        }
        return nil
    }

    // 挿入された文字列の直前の文字の .foregroundColor を取得する
    private func inheritedForegroundColorBeforeInsertion(replacementRange: Range<Int>) -> NSColor {
        guard let textStorageRef = _textStorageRef else { log("01",from:self); return NSColor.black }
        
        let baseTextColor = textStorageRef.parser.baseTextColor
        if replacementRange.lowerBound == 0 { return baseTextColor }
        let lastCharRange = replacementRange.lowerBound - 1..<replacementRange.lowerBound
        guard let charA = textStorageRef.attributedString(for: lastCharRange, tabWidth: nil, withoutColors: false) else {
            log("textStorage.attributedString(): nil.",from:self)
            return baseTextColor
        }
        return charA.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor ?? baseTextColor
    }
    
    func removeFakeLines() {
        _fakeLines.removeAll()
        _replaceLineIndex = nil
        _replaceLineCount = nil
        
    }
    
    func removeAllLines() {
        _lines.removeAll()
        _fakeLines.removeAll()
    }
    
    subscript(i: Int) -> KLine? {
        //guard  i >= 0, i < _lines.count else { log("i(\(i)) is out of range.", from:self); return nil }
        if !hasFakeLine { return _lines[i] }
        
        guard let lineArrayIndex = _replaceLineIndex else { log("_fakeLineIndex = nil.", from:self); return nil}
        guard let replaceLineCount = _replaceLineCount else { log("_fakeLineCount = nil.", from:self); return nil}
        
        
        guard i >= 0 && i < count else { log("i is out of range.", from: self); return nil }
        
        // IM稼働中ではないか、あるいは入力中の行より前の場合にはそのまま返す。
        if !hasFakeLine || i < lineArrayIndex  { /*log("normal.", from:self);*/ return _lines[i] }
        
             
        // 入力中の行の場合は、fake行を返す。
        if lineArrayIndex <= i, i < lineArrayIndex + _fakeLines.count {
            return _fakeLines[i - lineArrayIndex] as KLine?
        }
        
        // 入力中の行より後の場合は、入力中の行の次の行を連続して取得できるようずらす。
        let convertedCount = i - _fakeLines.count + replaceLineCount
        
        return _lines[convertedCount]
        
    }
    
    
    // for debug.
    func printLines() {
        let linesCount = count
        guard let textStorageRef = _textStorageRef else { print("\(#function) - textStorageRef is nil (\(linesCount)"); return}
        for i in 0..<linesCount {
            if let line = self[i] {
                let string = textStorageRef.string(in: line.range)
                print("KLine: No.\(i) - \(string)")
            }
            
        }
    }
    
    // 行の構成を再構築する。
    func rebuildLines(with info: KStorageModifiedInfo? = nil) {
        guard let textStorageRef = _textStorageRef else { log("#00"); return }
        guard let layoutManager = _layoutManager else { log("#01"); return }
        guard let layoutRects = layoutManager.makeLayoutRects() else { log("#02"); return }
        
        let textCount = textStorageRef.count
        
        // storageが空だった場合は空行を追加するのみ。
        if textCount == 0 { setLinesEmpty(); return }
        
        var addedCharacterRange = 0..<textCount
        var removedSoftLineRange = 0..<_lines.count
        
        if let info = info {
            let coordinates = info.coordinates
            /// 削除前の実変更範囲の先頭に属していた KLine を特定
            guard let startSoftLine = lineAt(characterIndex: coordinates.oldRange.lowerBound) else { log("#03"); return }
            
            /// その行の hardLineIndex を取得
            let startHardLineIndex = startSoftLine.hardLineIndex
            
            /// KLine 配列上の startIndex を取得
            guard let startHardLineArrayIndex = lineArrayIndex(for: startHardLineIndex) else { log("#04"); return }
            
            /// 削除対象のハード行数（改行 + 1）
            let deletedHardLineCount = info.deletedNewlineCount + 1
            
            /// 削除対象の末尾ハード行の行番号
            let lastHardLineIndex = startHardLineIndex + deletedHardLineCount - 1
            
            /// 末尾ハード行の先頭 index を取得
            guard let lastHardLineStartIndex = lineArrayIndex(for: lastHardLineIndex) else { log("#05"); return }
            
            /// 末尾ハード行のソフト行数を取得
            guard let softCount = countSoftLinesOf(hardLineIndex: lastHardLineIndex) else {
                log("softLine count not found for hardLineIndex \(lastHardLineIndex)", from: self)
                return
            }
            
            /// 削除対象の範囲
            let endIndex = lastHardLineStartIndex + softCount
            removedSoftLineRange = startHardLineArrayIndex..<endIndex
            
            let startIndex = coordinates.newRange.lowerBound
            let endIndexOfInsertion = coordinates.newRange.upperBound

            // 編集後の物理行の範囲をKTextStorageの行インデックスから取得する。
            let firstLine = textStorageRef.lineIndex(at: startIndex)
            let lastLine = textStorageRef.lineIndex(at: endIndexOfInsertion)
            let lower = textStorageRef.lineRange(atLineIndex: firstLine).lowerBound
            let lineEnd = textStorageRef.lineRange(atLineIndex: lastLine).upperBound
            let upper = lineEnd < textCount ? lineEnd + 1 : textCount
            addedCharacterRange = lower..<upper

            DispatchQueue.concurrentPerform(iterations: _lines.count - removedSoftLineRange.upperBound) { i in
                let line = _lines[removedSoftLineRange.upperBound + i]
                line.shiftRange(by: coordinates.delta)
                line.shiftHardLineIndex(by: info.insertedNewlineCount - info.deletedNewlineCount)
            }
        }
        
        
        // 改行を含まない物理行の範囲を取得する。末尾の空行は従来どおり後で追加する。
        var lineRanges: [Range<Int>] = []
        if !addedCharacterRange.isEmpty {
            let firstLine = textStorageRef.lineIndex(at: addedCharacterRange.lowerBound)
            let lastLine = textStorageRef.lineIndex(at: addedCharacterRange.upperBound - 1)
            lineRanges = (firstLine...lastLine).map { textStorageRef.lineRange(atLineIndex: $0) }
        }


        // 並列処理を導入する。15000行のデータで1200ms->460msに短縮。
        guard let newStartLine = lineAt(characterIndex: addedCharacterRange.lowerBound) else { log("#10"); return }
        
        let newStartHardLineIndex = newStartLine.hardLineIndex
        
        var newLinesBuffer = Array(repeating: [KLine](), count: lineRanges.count)
        let width = layoutRects.textRegionWidth - layoutRects.textEdgeInsets.right
        
        DispatchQueue.concurrentPerform(iterations: lineRanges.count) { i in
            let range = lineRanges[i]
            let hardLineIndex = newStartHardLineIndex + i
            if let lineArray = layoutManager.makeLines(range: range, hardLineIndex: hardLineIndex, width: width) {
                newLinesBuffer[i] = lineArray
            } else {
                log("lineArray is nil for index \(i)", from: self)
            }
        }
        
        let newLines = newLinesBuffer.flatMap { $0 }
        _lines.replaceSubrange(removedSoftLineRange, with: newLines)
        
        guard let newLastLine = _lines.last else { log("#11"); return }
        
        // 最後の文字が改行で、かつ最後のKLineが末尾に達していなければ空行を追加
        if textStorageRef.ascii(at: textCount - 1) == FC.lf && newLastLine.range.upperBound < textCount {
            let emptyLine = layoutManager.makeEmptyLine(index: textCount, hardLineIndex: newLastLine.hardLineIndex + 1)
            _lines.append(emptyLine)
        }
        
        // _hardLineIndexMapを再構築
        // 差分で構築する。
        if let info = info {
            // 1) 置換される“ハード行”の範囲（連続）
            let hardRemove = newStartHardLineIndex ..< (newStartHardLineIndex + info.deletedNewlineCount + 1)

            // 2) 置換後の _lines から、挿入ブロックに対応する “先頭ソフト行” の配列添字だけを集める
            let softInsertBase = removedSoftLineRange.lowerBound
            let insertSoftEnd  = softInsertBase + newLines.count
            var newHeads: [Int] = []
            newHeads.reserveCapacity(info.insertedNewlineCount + 1)
            var i = softInsertBase
            while i < insertSoftEnd {
                if _lines[i].softLineIndex == 0 { newHeads.append(i) }
                i += 1
            }

            // 3) ハード行テーブルを置換（キーは配列添字なので rekey 不要）
            _hardLineIndexMap.replaceSubrange(hardRemove, with: newHeads)

            // 4) 置換ブロック“より後ろ”の要素は、soft側のズレ分だけ一括シフト
            let deltaSoft = newLines.count - removedSoftLineRange.count
            if deltaSoft != 0 {
                var h = hardRemove.lowerBound + newHeads.count
                while h < _hardLineIndexMap.count {
                    _hardLineIndexMap[h] += deltaSoft
                    h += 1
                }
            }

            // 5) 末尾の空行が新規に増えたケースに対応（最後のheadを追加）
            if let last = _lines.last,
               last.softLineIndex == 0,
               last.hardLineIndex == _hardLineIndexMap.count {
                _hardLineIndexMap.append(_lines.count - 1)
            }

            // 6) 念のため過剰分を詰める（減った場合）
            while !_hardLineIndexMap.isEmpty, _hardLineIndexMap.last! >= _lines.count {
                _hardLineIndexMap.removeLast()
            }
        } else {
            // フル再構築（初回や全域再レイアウト時）
            _hardLineIndexMap = _lines.enumerated()
                .filter { $0.element.softLineIndex == 0 }
                .map { $0.offset }
        }
    }
    
    
    
    // ハード行の行番号hardLineIndexの行を取り出す。ソフトラップの場合は複数行になることがある。
    func lines(hardLineIndex: Int) -> [KLine]? {
        /*guard let startIndex = _hardLineIndexMap[hardLineIndex] else {
            log("_hardLineIndexMap[\(hardLineIndex)] not found", from: self)
            return nil
        }*/
        let startIndex = _hardLineIndexMap[hardLineIndex]

        var lines: [KLine] = []
        for i in startIndex..<_lines.count {
            let line = _lines[i]
            if line.hardLineIndex == hardLineIndex {
                lines.append(line)
            } else {
                break
            }
        }

        return lines.isEmpty ? nil : lines
    }
    
    // ハード行の行番号hardLineIndexの行に含まれるソフト行の数を返す。
    func countSoftLinesOf(hardLineIndex: Int) -> Int? {
        /*guard let startIndex = _hardLineIndexMap[hardLineIndex] else {
            log("_hardLineIndexMap[\(hardLineIndex)] not found",from:self)
            return nil
        }*/
        let startIndex = _hardLineIndexMap[hardLineIndex]
        
        var count = 0
        for i in startIndex..<_lines.count {
            let line = _lines[i]
            if line.hardLineIndex == hardLineIndex {
                count += 1
            } else {
                break
            }
        }
        if count == 0 { log("nothing...",from:self) }
        return count > 0 ? count : nil
    }
    
    
    // ハード行の番号iの行のRangeを得る。行末の改行は含まない。
    func hardLineRange(hardLineIndex: Int) -> Range<Int>? {
        guard let lines = lines(hardLineIndex: hardLineIndex) else { log("hardLineRange(\(hardLineIndex)) not found",from:self); return nil}
        if lines.isEmpty {
            return nil
        }
        
        return lines.first!.range.lowerBound..<lines.last!.range.upperBound
    }
    
    
    
    // index文字目を含む行と_lines上のindexを返す。
    func lineInfo(at characterIndex: Int) -> (line:KLine?, lineIndex:Int) {
        guard let lineIndex = lineIndex(at: characterIndex) else { log("lineIndex is nil.",from:self); return (nil, -1) }
        guard lineIndex >= 0, lineIndex < _lines.count else { log("lineIndex(\(lineIndex) is out of range.",from:self); return (nil, -1) }
        let line = _lines[lineIndex]
        return (line, lineIndex)
    }
 
    // index文字目を含む行の_lines上のindexを返す。
    // ソフト行とソフト行の界面のindexだった場合、indexをlowerBoundとするソフト行を返す。
    func lineIndex(at characterIndex: Int) -> Int? {
        return Self.lineIndex(in: _lines, at: characterIndex)
    }
    
    // index文字目がソフト行同士の界面か否か返す。
    func isBoundaryBetweenSoftwareLines(index: Int) -> Bool {
        guard let textStorage = _textStorageRef else { log("_textStorage is nil.",from:self); return false }
        guard index >= 0, index <= textStorage.count else { log("index is out of range.",from:self); return false }
        
        var low = 0
        var high = _lines.count - 1
        while low <= high {
            let mid = (low + high) >> 1
            let line = _lines[mid]
            let head = line.range.lowerBound
            if head == index, mid > 0, _lines[mid - 1].range.upperBound == index {
                return true
            } else if index < head {
                high = mid - 1
            } else {
                low = mid + 1
            }
        }
        return false
    }
    
    // index文字目の文字を含む行のKLineインスタンスを返す。
    func lineAt(characterIndex: Int) -> KLine? {
        guard let lineIndex = lineIndex(at: characterIndex) else { log("no line contains character at index \(characterIndex)"); return nil }
        //log("lineIndex:\(lineIndex)",from:self)
        return _lines[lineIndex]
    }
 
    // hardLineIndexを持つ行を返す。softLineIndexを指定することもできる。
    func lineArrayIndex(for hardLineIndex: Int, softLineIndex: Int = 0) -> Int? {
        /*guard let lineIndex = _hardLineIndexMap[hardLineIndex] else {
            log("lineIndex not found.", from: self)
            return nil
        }*/
        let lineIndex = _hardLineIndexMap[hardLineIndex]

        if softLineIndex == 0 {
            return lineIndex
        }

        for i in (lineIndex + 1)..<_lines.count {
            let line = _lines[i]
            if line.softLineIndex == 0 {
                break
            }
            if line.softLineIndex == softLineIndex {
                return i
            }
        }

        return nil
    }
    
    // Text Input ClientのfirstRect()でRectを返すためのpointを返す。
    func pointForFirstRect(for characterIndex: Int) -> CGPoint? {
        guard let layoutManager = _layoutManager else { log("layoutManager not found.", from: self); return nil }
        guard let layoutRects = layoutManager.makeLayoutRects() else { log("layoutRects not found.", from: self); return nil }
        
        guard let lineIndex = lineIndex(at: characterIndex) else { log("lineIndex not found.", from: self); return .zero}
        
        
        let line = _lines[lineIndex]
        let offset = line.characterOffset(at: characterIndex - line.range.lowerBound)
        let x = layoutRects.textRegion.rect.origin.x + layoutRects.horizontalInsets + offset
        let y = layoutRects.textEdgeInsets.top + CGFloat(lineIndex + 1) * layoutManager.lineHeight
        
        return CGPoint(x: x, y: y)
    }
    
    
    private func setLinesEmpty() {
        guard let layoutManager = _layoutManager else { log("layoutManager not found.", from: self); return }
        
        _lines.removeAll()
        _lines.append(layoutManager.makeEmptyLine(index: 0, hardLineIndex: 0))
        _hardLineIndexMap.removeAll()
        //_hardLineIndexMap[0] = 0
        _hardLineIndexMap = [0]
    }
    
    //MARK: - Static func.
    // index文字目を含む行の_lines上のindexを返す。
    // ソフト行とソフト行の界面のindexだった場合、indexをlowerBoundとするソフト行を返す。
    // rebuildLines()内でテキストが変更された後に利用されることがあるため、storageにアクセスしてはならない。
    static func lineIndex(in lines: [KLine], at characterIndex: Int) -> Int? {
        guard let characterCount = lines.last?.range.upperBound else {log("last item of _lines is nil.", from: self); return nil }
        guard characterIndex >= 0, characterIndex <= characterCount else { log("characterIndex is out of range.", from: self); return nil }
        if characterIndex == 0 { return 0 }
        if characterIndex == characterCount { return lines.count - 1 }
        if lines.isEmpty { return nil }
        
        var low = 0, high = lines.count - 1
        while low <= high {
            let mid = (low + high) >> 1
            let range = lines[mid].range
            if characterIndex >= range.lowerBound && characterIndex < range.upperBound {
                return mid
            } else if characterIndex == range.upperBound {
                if mid < lines.count - 1, lines[mid + 1].range.lowerBound == characterIndex {
                    return mid + 1
                }
                return mid
            }
            if characterIndex < range.lowerBound {
                high = mid - 1
            } else {
                low = mid + 1
            }
        }
        log("no match.",from:self)
        return nil
        
    }
}
