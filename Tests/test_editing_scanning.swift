// トークン・括弧選択・編集操作の移行試験。
import Foundation

enum KDirection: Int {
    case forward = 1
    case backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
    var characterSlice: ArraySlice<Character> { get }
    subscript(_ range: Range<Int>) -> ArraySlice<Character>? { get }
    var skeletonString: KSkeletonString { get } // 旧パーサーとの比較試験にのみ使用。
    var newlineIndices: [Int] { get }
    var hardLineCount: Int { get }
    func string(in range: Range<Int>) -> String
    func lineIndex(at characterIndex: Int) -> Int
    func lineRange(atLineIndex lineIndex: Int) -> Range<Int>
    func lineRange(contains range: Range<Int>) -> Range<Int>
    func ascii(at index: Int) -> UInt8?
    func find(_ needle: String, in range: Range<Int>, direction: KDirection) -> Range<Int>?
    func compare(_ range: Range<Int>, with string: String) -> Int?
    func scan(in range: Range<Int>, targets: [UInt8], escape: UInt8?) -> (index: Int, ascii: UInt8)?
    func skip(in range: Range<Int>, allowed: [UInt8], includeNonASCII: Bool, direction: KDirection) -> Range<Int>?
}

final class KTextStorage: KTextStorageReadable {
    private var _characters: [Character] = []
    let skeletonString = KSkeletonString()

    var count: Int { _characters.count }
    var characterSlice: ArraySlice<Character> { _characters[...] }
    var newlineIndices: [Int] { _characters.indices.filter { _characters[$0] == "\n" } }
    var hardLineCount: Int { newlineIndices.count + 1 }

    init(_ string: String) {
        replace(in: 0..<0, with: string)
    }

    func replace(in range: Range<Int>, with string: String) {
        let characters = Array(string)
        _characters.replaceSubrange(range, with: characters)
        skeletonString.replaceCharacters(range, with: characters)
    }

    subscript(_ range: Range<Int>) -> ArraySlice<Character>? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
        return _characters[range]
    }

    func string(in range: Range<Int>) -> String {
        String(_characters[range.clamped(to: 0..<count)])
    }

    func lineIndex(at characterIndex: Int) -> Int {
        newlineIndices.filter { $0 < characterIndex }.count
    }

    func lineRange(atLineIndex lineIndex: Int) -> Range<Int> {
        let newlines = newlineIndices
        let start = lineIndex == 0 ? 0 : newlines[lineIndex - 1] + 1
        let end = lineIndex < newlines.count ? newlines[lineIndex] : count
        return start..<end
    }

    var paragraphs: KTextParagraphs { KTextParagraphs(storage: self) }
    var caretWordSeparators: [UInt8] { [FC.space, FC.tab, FC.lf] }

    subscript(_ index: Int) -> Character? {
        guard index >= 0, index < count else { return nil }
        return _characters[index]
    }

    @discardableResult
    func replaceString(in range: Range<Int>, with string: String) -> Bool {
        replace(in: range, with: string)
        return true
    }

    @discardableResult
    func replaceCharacters(in range: Range<Int>, with characters: [Character]) -> Bool {
        _characters.replaceSubrange(range, with: characters)
        skeletonString.replaceCharacters(range, with: characters)
        return true
    }

    func lineRange(at index: Int) -> Range<Int>? {
        guard index >= 0, index <= count else { return nil }
        return lineRange(atLineIndex: lineIndex(at: index))
    }

    func lineRange(in range: Range<Int>) -> Range<Int>? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
        return lineRange(contains: range)
    }

    func lineRange(contains range: Range<Int>) -> Range<Int> {
        let last = range.isEmpty ? range.lowerBound : range.upperBound - 1
        let firstLine = lineIndex(at: range.lowerBound)
        let lastLine = lineIndex(at: last)
        return lineRange(atLineIndex: firstLine).lowerBound..<lineRange(atLineIndex: lastLine).upperBound
    }
}

struct KTestLayoutManager { let tabWidth: Int }
enum NSSound { static func beep() {} }

// KTextViewの関連メソッドを、UIを持たない同一のストレージ試験環境で比較するモデル。
final class KLegacyEditingModel {
    let textStorage: KTextStorage
    let layoutManager: KTestLayoutManager
    var selectionRange: Range<Int>
    var caretIndex: Int

    init(_ source: String, selection: Range<Int>, tabWidth: Int = 4) {
        textStorage = KTextStorage(source)
        selectionRange = selection
        caretIndex = selection.lowerBound
        layoutManager = KTestLayoutManager(tabWidth: tabWidth)
    }

    func shiftLeft(_ sender: Any?) { shiftIndentedString(direction: .backward) }

    // for token.
    func tokenRange(at index: Int) -> Range<Int>? {
        let skeletonString = textStorage.skeletonString
        let count = textStorage.count

        guard count > 0 else {
            return nil
        }

        var tokenIndex = index

        if tokenIndex == count {
            tokenIndex -= 1
        }

        guard tokenIndex >= 0 && tokenIndex < count else {
            return nil
        }

        if isTokenDelimiter(skeletonString[tokenIndex]) {
            if tokenIndex > 0, !isTokenDelimiter(skeletonString[tokenIndex - 1]) {
                tokenIndex -= 1
            } else {
                return nil
            }
        }

        var lowerBound = tokenIndex
        while lowerBound > 0, !isTokenDelimiter(skeletonString[lowerBound - 1]) {
            lowerBound -= 1
        }

        var upperBound = tokenIndex + 1
        while upperBound < count, !isTokenDelimiter(skeletonString[upperBound]) {
            upperBound += 1
        }

        return lowerBound..<upperBound
    }

    func nextTokenRange(from selection: Range<Int>) -> Range<Int>? {
        let count = textStorage.count
        guard count > 0 else {
            return nil
        }

        let currentRange: Range<Int>?
        let startIndex: Int

        if selection.isEmpty {
            currentRange = tokenRange(at: selection.lowerBound)
            if let currentRange {
                startIndex = currentRange.upperBound
            } else {
                startIndex = selection.lowerBound
            }
        } else {
            currentRange = selection
            startIndex = selection.upperBound
        }

        guard startIndex < count else {
            return nil
        }

        let skeletonString = textStorage.skeletonString
        var index = startIndex

        while index < count {
            let byte = skeletonString[index]

            if isTokenDelimiter(byte) {
                index += 1
                continue
            }

            guard let range = tokenRange(at: index) else {
                index += 1
                continue
            }

            if let currentRange, range == currentRange {
                index = range.upperBound
                continue
            }

            return range
        }

        return nil
    }

    func previousTokenRange(from selection: Range<Int>) -> Range<Int>? {
        let count = textStorage.count
        guard count > 0 else {
            return nil
        }

        let currentRange: Range<Int>?
        let startIndex: Int

        if selection.isEmpty {
            currentRange = tokenRange(at: selection.lowerBound)
            if let currentRange {
                startIndex = currentRange.lowerBound
            } else {
                startIndex = selection.lowerBound
            }
        } else {
            currentRange = selection
            startIndex = selection.lowerBound
        }

        guard startIndex > 0 else {
            return nil
        }

        let skeletonString = textStorage.skeletonString
        var index = startIndex - 1

        while index >= 0 {
            let byte = skeletonString[index]

            if isTokenDelimiter(byte) {
                if index == 0 {
                    return nil
                }
                index -= 1
                continue
            }

            guard let range = tokenRange(at: index) else {
                if index == 0 {
                    return nil
                }
                index -= 1
                continue
            }

            if let currentRange, range == currentRange {
                if range.lowerBound == 0 {
                    return nil
                }
                index = range.lowerBound - 1
                continue
            }

            return range
        }

        return nil
    }

    func isTokenDelimiter(_ byte: UInt8) -> Bool {
        byte == FC.space || byte == FC.tab || byte == FC.lf
    }

    func firstPrintableCharacterIndexInParagraph(at index: Int) -> Int?
    {
        guard let range = textStorage.lineRange(at: index) else {
            log("lineRange is nil.", from: self)
            return nil
        }

        let skeletonString = textStorage.skeletonString
        var currentIndex = range.lowerBound

        while currentIndex < range.upperBound {
            let byte = skeletonString[currentIndex]
            if byte != FC.space && byte != FC.tab {
                break
            }
            currentIndex += 1
        }

        return currentIndex
    }

    func insertBacktab(_ sender: Any?) {
        let tabWidth = layoutManager.tabWidth
        let parags = textStorage.paragraphs

        if let idxRange = parags.paragraphIndexRange(containing: selectionRange),
           idxRange.count > 1 {
            shiftLeft(self)
            return
        }

        // 選択があれば消去（caret は自動で末尾へ）
        if !selectionRange.isEmpty {
            textStorage.replaceString(in: selectionRange, with: "")
        }

        let caret = selectionRange.lowerBound
        guard let pIndex = parags.paragraphIndex(containing: caret) else { log("paragraphIndex: nil", from: self); return }
        let paragraph = parags[pIndex]

        let head = paragraph.leadingWhitespaceRange
        let isInIndent = head.contains(caret) || caret == head.upperBound

        // インデント外：直前がスペースなら1つ削除
        guard isInIndent else {
            if caret > paragraph.range.lowerBound {
                let skel = textStorage.skeletonString
                let prev = caret - 1
                if skel[prev] == FC.space {
                    textStorage.replaceString(in: prev..<caret, with: "")
                }
            }
            return
        }

        // ★ まずタブを優先的に食う
        let skel = textStorage.skeletonString
        if caret > head.lowerBound, skel[caret - 1] == FC.tab {
            textStorage.replaceString(in: (caret - 1)..<caret, with: "")
            return
        }

        // タブでなければ、前ストップまでのスペースを削除
        let delta = paragraph.tabStopDeltaInIndent(at: caret, tabWidth: tabWidth, direction: .backward)

        var to = caret
        var remain = delta
        while remain > 0, to > head.lowerBound, skel[to - 1] == FC.space {
            to -= 1
            remain -= 1
        }
        if to < caret {
            textStorage.replaceString(in: to..<caret, with: "")
        }
    }

    func transpose(_ sender: Any?) {
        let caret = caretIndex
        if textStorage.count < 2 || caret == 0 { return }
        var replace:Range<Int>
        if caret == textStorage.count || textStorage.skeletonString[caret] == FC.lf {
            replace = caret - 2..<caret // if the caret stays end of the text, last 2 characters will transpose.
        } else {
            replace = caret - 1..<caret + 1
        }
        guard let left = textStorage[replace.lowerBound], let right = textStorage[replace.lowerBound + 1] else { log("left or right char is nil.",from:self); return }
        // if target characters contain LF, no transpose.
        if (textStorage.skeletonString[replace.lowerBound] == FC.lf || textStorage.skeletonString[replace.lowerBound + 1] == FC.lf) { return }
        textStorage.replaceCharacters(in: replace, with: [right, left])
        caretIndex = replace.lowerBound + 1
    }

    func shiftIndentedString(direction: KDirection) {
        guard let range = textStorage.lineRange(in: selectionRange) else { log("out of range.", from: self); return }
        if range.isEmpty { return }

        let skeleton = textStorage.skeletonString
        let tabWidth = layoutManager.tabWidth

        var headSpaces = 0         // 見た目幅（tabはtabWidth換算）
        var headChars  = 0         // 実際に行頭で消費した“文字数”
        var lineStart  = range.lowerBound
        var inHead     = true
        var repArray: [String] = []

        for i in range {
            let ch = skeleton[i]

            if inHead, ch == FC.tab {
                headSpaces += tabWidth
                headChars  += 1
                continue
            } else if inHead, ch == FC.space {
                headSpaces += 1
                headChars  += 1
                continue
            } else if ch == FC.lf {
                // 本文は“行頭インデントの文字数”をスキップして切り出す
                let contentStart = lineStart + headChars
                let newWidth = max(headSpaces + tabWidth * direction.rawValue, 0)
                let header = String(repeating: " ", count: newWidth)
                repArray.append(header + textStorage.string(in: contentStart..<i))

                // 次の行の初期化
                lineStart  = i + 1
                headSpaces = 0
                headChars  = 0
                inHead     = true
                continue
            }

            if inHead {
                // はじめて非インデント文字に到達
                inHead = false
            }
        }

        // 最終行（改行で終わらない行）
        let contentStart = lineStart + headChars
        let newWidth = max(headSpaces + tabWidth * direction.rawValue, 0)
        let header = String(repeating: " ", count: newWidth)
        repArray.append(header + textStorage.string(in: contentStart..<range.upperBound))

        // ドキュメントの改行コードで結合（LF固定にしない）
        let res = repArray.joined(separator: "\n")

        textStorage.replaceString(in: range, with: res)
        selectionRange = range.lowerBound ..< (range.lowerBound + res.count)
    }

    func alignOperator(_ symbol: Character) {
        let parags = textStorage.paragraphs
        guard let indexRange = parags.paragraphIndexRange(containing: selectionRange),
              !indexRange.isEmpty else { log("#01",from:self); return }

        guard let opr = symbol.singleByteValue else { log("#02",from:self); return }

        let skeleton = textStorage.skeletonString

        // 各行の left/right を保持（nil は「演算子なし行」）
        var params: [(left: Range<Int>?, right: Range<Int>?)] = []
        params.reserveCapacity(indexRange.count)

        var maxLeft = 0

        // --- 1) 各行で左部分と右部分の Range を取得 ---
        for i in indexRange {
            let paragraph = parags[i]
            var leftRange: Range<Int>? = nil
            var rightRange: Range<Int>? = nil

            // 演算子位置を探す
            var opIndex: Int? = nil
            for j in paragraph.range {
                if skeleton[j] == opr {
                    opIndex = j
                    break
                }
            }

            if let j = opIndex {
                // 左辺：そのまま
                var lR = paragraph.range.lowerBound ..< j
                var rR = (j + 1) ..< paragraph.range.upperBound  // 演算子の次から右辺

                // 左辺末尾の空白・タブは除去するが文字は消さない（範囲は縮めるのみ）
                if !lR.isEmpty {
                    var end = lR.upperBound
                    for k in lR.reversed() {
                        if skeleton[k] == FC.space || skeleton[k] == FC.tab {
                            end = k
                        } else {
                            break
                        }
                    }
                    lR = lR.lowerBound ..< end
                }

                // 右辺先頭の空白・タブも同様にスキップ
                if !rR.isEmpty {
                    var start = rR.lowerBound
                    for k in rR {
                        if skeleton[k] == FC.space || skeleton[k] == FC.tab {
                            start = k + 1
                        } else {
                            break
                        }
                    }
                    rR = start ..< rR.upperBound
                }

                leftRange = lR
                rightRange = rR

                maxLeft = max(maxLeft, lR.count)
            }

            params.append((leftRange, rightRange))
        }

        // --- 2) 行ごとの新しい文字列を構築 ---
        var out: [String] = []
        out.reserveCapacity(indexRange.count)

        for (lr, rr) in params {
            // 演算子がない行は元のテキストをそのまま出力
            guard let lr = lr, let rr = rr else {
                // snapshot から元行を復元
                let paragraph = parags[out.count + indexRange.lowerBound]
                let originalLine = String(textStorage.string(in: paragraph.range))
                out.append(originalLine)
                continue
            }

            let leftStr = textStorage.string(in: lr)
            let rightStr = textStorage.string(in: rr)

            let padCount = maxLeft - lr.count + 1
            let pads = String(repeating: " ", count: padCount)

            // symbol をそのまま返す
            let newLine = leftStr + pads + String(symbol) + " " + rightStr
            out.append(newLine)
        }

        // --- 3) テキスト全体を置換 ---
        let replaceRange = parags.paragraphRange(indexRange: indexRange)
        let newBlock = out.joined(separator: "\n")

        textStorage.replaceString(in: replaceRange, with: newBlock)

        selectionRange = replaceRange.lowerBound ..< (replaceRange.lowerBound + newBlock.count)
    }

    func escapeXmlEntityReferences(_ sender: Any?) {
        let selection = selectionRange
        guard !selection.isEmpty else {
            NSSound.beep()
            return
        }

        let skeleton = textStorage.skeletonString
        let bytes = Array(skeleton.bytes(in: selection))

        var hasTarget = false
        for byte in bytes {
            switch byte {
            case FC.ampersand, FC.lt, FC.gt, FC.doubleQuote, FC.singleQuote:
                hasTarget = true
                break
            default:
                break
            }
            if hasTarget { break }
        }

        guard hasTarget else {
            NSSound.beep()
            return
        }

        var result = ""
        result.reserveCapacity(selection.count)

        var segmentStart = selection.lowerBound
        var index = selection.lowerBound

        while index < selection.upperBound {
            let byte = skeleton[index]

            let replacement: String?
            switch byte {
            case FC.ampersand:
                replacement = "&amp;"
            case FC.lt:
                replacement = "&lt;"
            case FC.gt:
                replacement = "&gt;"
            case FC.doubleQuote:
                replacement = "&quot;"
            case FC.singleQuote:
                replacement = "&apos;"
            default:
                replacement = nil
            }

            guard let replacement else {
                index += 1
                continue
            }

            if segmentStart < index {
                result += textStorage.string(in: segmentStart..<index)
            }
            result += replacement

            index += 1
            segmentStart = index
        }

        if segmentStart < selection.upperBound {
            result += textStorage.string(in: segmentStart..<selection.upperBound)
        }

        textStorage.replaceString(in: selection, with: result)
        selectionRange = selection.lowerBound..<selection.lowerBound + result.count
    }

    func unescapeXmlEntityReferences(_ sender: Any?) {
        let selection = selectionRange
        guard !selection.isEmpty else {
            NSSound.beep()
            return
        }

        let skeleton = textStorage.skeletonString
        guard skeleton.containsSubsequence([FC.ampersand], in: selection) else {
            NSSound.beep()
            return
        }

        var result = ""
        result.reserveCapacity(selection.count)

        var segmentStart = selection.lowerBound
        var scanIndex = selection.lowerBound
        var didChange = false

        while scanIndex < selection.upperBound {
            guard let ampIndex = skeleton.firstIndex(of: FC.ampersand, in: scanIndex..<selection.upperBound) else {
                break
            }

            let semicolonSearchRange = (ampIndex + 1)..<selection.upperBound
            guard let semicolonIndex = skeleton.firstIndex(of: FC.semicolon, in: semicolonSearchRange) else {
                scanIndex = ampIndex + 1
                continue
            }

            let entityRange = ampIndex...semicolonIndex
            let entityString = textStorage.string(in: ampIndex..<(semicolonIndex + 1))

            guard let decoded = decodeXmlEntityReference(entityString) else {
                scanIndex = ampIndex + 1
                continue
            }

            if segmentStart < ampIndex {
                result += textStorage.string(in: segmentStart..<ampIndex)
            }
            result += decoded

            didChange = true
            let nextIndex = entityRange.upperBound + 1
            segmentStart = nextIndex
            scanIndex = nextIndex
        }

        guard didChange else {
            NSSound.beep()
            return
        }

        if segmentStart < selection.upperBound {
            result += textStorage.string(in: segmentStart..<selection.upperBound)
        }

        textStorage.replaceString(in: selection, with: result)
        selectionRange = selection.lowerBound..<selection.lowerBound + result.count
    }

    func decodeXmlEntityReference(_ entityString: String) -> String? {
        switch entityString {
        case "&amp;":
            return "&"
        case "&lt;":
            return "<"
        case "&gt;":
            return ">"
        case "&quot;":
            return "\""
        case "&apos;":
            return "'"
        default:
            break
        }

        guard entityString.hasPrefix("&#"), entityString.hasSuffix(";") else { return nil }

        let bodyStart = entityString.index(entityString.startIndex, offsetBy: 2)
        let bodyEnd = entityString.index(before: entityString.endIndex)
        let body = entityString[bodyStart..<bodyEnd]
        guard !body.isEmpty else { return nil }

        let scalarValue: UInt32?

        if body.count >= 2, body.first == "0", body.dropFirst().first.map({ $0 == "x" || $0 == "X" }) == true {
            scalarValue = nil
        } else if body.first == "x" || body.first == "X" {
            let hexPart = body.dropFirst()
            guard !hexPart.isEmpty else { return nil }
            scalarValue = UInt32(hexPart, radix: 16)
        } else {
            scalarValue = UInt32(body, radix: 10)
        }

        guard let scalarValue,
              let scalar = UnicodeScalar(scalarValue) else { return nil }

        return String(Character(scalar))
    }
}

// KTextViewの関連メソッドを、UIを持たない同一のストレージ試験環境で比較するモデル。
final class KScanningEditingModel {
    let textStorage: KTextStorage
    let layoutManager: KTestLayoutManager
    var selectionRange: Range<Int>
    var caretIndex: Int

    init(_ source: String, selection: Range<Int>, tabWidth: Int = 4) {
        textStorage = KTextStorage(source)
        selectionRange = selection
        caretIndex = selection.lowerBound
        layoutManager = KTestLayoutManager(tabWidth: tabWidth)
    }

    func shiftLeft(_ sender: Any?) { shiftIndentedString(direction: .backward) }

    // for token.
    private static let _tokenDelimiters = [FC.space, FC.tab, FC.lf]
    private static let _tokenBytes = (UInt8(0)..<UInt8(0x80)).filter {
        $0 != FC.space && $0 != FC.tab && $0 != FC.lf
    }

    func tokenRange(at index: Int) -> Range<Int>? {
        let count = textStorage.count

        guard count > 0 else {
            return nil
        }

        var tokenIndex = index

        if tokenIndex == count {
            tokenIndex -= 1
        }

        guard tokenIndex >= 0 && tokenIndex < count else {
            return nil
        }

        if isTokenDelimiter(textStorage.ascii(at: tokenIndex)) {
            if tokenIndex > 0, !isTokenDelimiter(textStorage.ascii(at: tokenIndex - 1)) {
                tokenIndex -= 1
            } else {
                return nil
            }
        }

        var lowerBound = tokenIndex
        while lowerBound > 0 {
            lowerBound = textStorage.skip(in: 0..<lowerBound, allowed: Self._tokenBytes,
                                          includeNonASCII: true, direction: .backward)?.lowerBound ?? lowerBound
            // CRLF等の複数バイトASCIIクラスタも、従来どおり区切り文字にしない。
            if lowerBound > 0, textStorage.ascii(at: lowerBound - 1) == nil {
                lowerBound -= 1
                continue
            }
            break
        }

        let upperBound = textStorage.scan(in: (tokenIndex + 1)..<count,
                                          targets: Self._tokenDelimiters, escape: nil)?.index ?? count

        return lowerBound..<upperBound
    }

    func nextTokenRange(from selection: Range<Int>) -> Range<Int>? {
        let count = textStorage.count
        guard count > 0 else {
            return nil
        }

        let currentRange: Range<Int>?
        let startIndex: Int

        if selection.isEmpty {
            currentRange = tokenRange(at: selection.lowerBound)
            if let currentRange {
                startIndex = currentRange.upperBound
            } else {
                startIndex = selection.lowerBound
            }
        } else {
            currentRange = selection
            startIndex = selection.upperBound
        }

        guard startIndex < count else {
            return nil
        }

        var index = startIndex

        while index < count {
            index = textStorage.skip(in: index..<count, allowed: Self._tokenDelimiters,
                                     includeNonASCII: false, direction: .forward)?.upperBound ?? index
            guard index < count else { return nil }

            guard let range = tokenRange(at: index) else {
                index += 1
                continue
            }

            if let currentRange, range == currentRange {
                index = range.upperBound
                continue
            }

            return range
        }

        return nil
    }

    func previousTokenRange(from selection: Range<Int>) -> Range<Int>? {
        let count = textStorage.count
        guard count > 0 else {
            return nil
        }

        let currentRange: Range<Int>?
        let startIndex: Int

        if selection.isEmpty {
            currentRange = tokenRange(at: selection.lowerBound)
            if let currentRange {
                startIndex = currentRange.lowerBound
            } else {
                startIndex = selection.lowerBound
            }
        } else {
            currentRange = selection
            startIndex = selection.lowerBound
        }

        guard startIndex > 0 else {
            return nil
        }

        var index = startIndex - 1

        while index >= 0 {
            let end = index + 1
            index = (textStorage.skip(in: 0..<end, allowed: Self._tokenDelimiters,
                                      includeNonASCII: false, direction: .backward)?.lowerBound ?? end) - 1
            guard index >= 0 else { return nil }

            guard let range = tokenRange(at: index) else {
                if index == 0 {
                    return nil
                }
                index -= 1
                continue
            }

            if let currentRange, range == currentRange {
                if range.lowerBound == 0 {
                    return nil
                }
                index = range.lowerBound - 1
                continue
            }

            return range
        }

        return nil
    }

    func isTokenDelimiter(_ byte: UInt8?) -> Bool {
        byte == FC.space || byte == FC.tab || byte == FC.lf
    }

    func firstPrintableCharacterIndexInParagraph(at index: Int) -> Int?
    {
        guard let range = textStorage.lineRange(at: index) else {
            log("lineRange is nil.", from: self)
            return nil
        }

        return textStorage.skip(in: range, allowed: [FC.space, FC.tab],
                                includeNonASCII: false, direction: .forward)?.upperBound ?? range.lowerBound
    }

    func insertBacktab(_ sender: Any?) {
        let tabWidth = layoutManager.tabWidth
        let parags = textStorage.paragraphs

        if let idxRange = parags.paragraphIndexRange(containing: selectionRange),
           idxRange.count > 1 {
            shiftLeft(self)
            return
        }

        // 選択があれば消去（caret は自動で末尾へ）
        if !selectionRange.isEmpty {
            textStorage.replaceString(in: selectionRange, with: "")
        }

        let caret = selectionRange.lowerBound
        guard let pIndex = parags.paragraphIndex(containing: caret) else { log("paragraphIndex: nil", from: self); return }
        let paragraph = parags[pIndex]

        let head = paragraph.leadingWhitespaceRange
        let isInIndent = head.contains(caret) || caret == head.upperBound

        // インデント外：直前がスペースなら1つ削除
        guard isInIndent else {
            if caret > paragraph.range.lowerBound {
                let prev = caret - 1
                if textStorage.ascii(at: prev) == FC.space {
                    textStorage.replaceString(in: prev..<caret, with: "")
                }
            }
            return
        }

        // ★ まずタブを優先的に食う
        if caret > head.lowerBound, textStorage.ascii(at: caret - 1) == FC.tab {
            textStorage.replaceString(in: (caret - 1)..<caret, with: "")
            return
        }

        // タブでなければ、前ストップまでのスペースを削除
        let delta = paragraph.tabStopDeltaInIndent(at: caret, tabWidth: tabWidth, direction: .backward)

        let limit = max(head.lowerBound, caret - delta)
        let to = textStorage.skip(in: limit..<caret, allowed: [FC.space],
                                  includeNonASCII: false, direction: .backward)?.lowerBound ?? caret
        if to < caret {
            textStorage.replaceString(in: to..<caret, with: "")
        }
    }

    func transpose(_ sender: Any?) {
        let caret = caretIndex
        if textStorage.count < 2 || caret == 0 { return }
        var replace:Range<Int>
        if caret == textStorage.count || textStorage.ascii(at: caret) == FC.lf {
            replace = caret - 2..<caret // if the caret stays end of the text, last 2 characters will transpose.
        } else {
            replace = caret - 1..<caret + 1
        }
        guard let left = textStorage[replace.lowerBound], let right = textStorage[replace.lowerBound + 1] else { log("left or right char is nil.",from:self); return }
        // if target characters contain LF, no transpose.
        if left == "\n" || right == "\n" { return }
        textStorage.replaceCharacters(in: replace, with: [right, left])
        caretIndex = replace.lowerBound + 1
    }

    func shiftIndentedString(direction: KDirection) {
        guard let range = textStorage.lineRange(in: selectionRange) else { log("out of range.", from: self); return }
        if range.isEmpty { return }

        let tabWidth = layoutManager.tabWidth
        let paragraphs = textStorage.paragraphs
        let firstLine = textStorage.lineIndex(at: range.lowerBound)
        let lastLine = textStorage.lineIndex(at: range.upperBound)
        var repArray: [String] = []
        repArray.reserveCapacity(lastLine - firstLine + 1)

        for line in firstLine...lastLine {
            let paragraph = paragraphs[line]
            let (spaces, tabs) = paragraph.leadingSpacesAndTabs()
            // シフト時は従来どおりすべてのタブをtabWidth換算する。
            let headWidth = spaces + tabs * tabWidth
            let contentStart = paragraph.range.lowerBound + spaces + tabs
            let newWidth = max(headWidth + tabWidth * direction.rawValue, 0)
            let header = String(repeating: " ", count: newWidth)
            repArray.append(header + textStorage.string(in: contentStart..<paragraph.range.upperBound))
        }

        let res = repArray.joined(separator: "\n")

        textStorage.replaceString(in: range, with: res)
        selectionRange = range.lowerBound ..< (range.lowerBound + res.count)
    }

    func alignOperator(_ symbol: Character) {
        let parags = textStorage.paragraphs
        guard let indexRange = parags.paragraphIndexRange(containing: selectionRange),
              !indexRange.isEmpty else { log("#01",from:self); return }

        guard let opr = symbol.singleByteValue else { log("#02",from:self); return }

        // 各行の left/right を保持（nil は「演算子なし行」）
        var params: [(left: Range<Int>?, right: Range<Int>?)] = []
        params.reserveCapacity(indexRange.count)

        var maxLeft = 0

        // --- 1) 各行で左部分と右部分の Range を取得 ---
        for i in indexRange {
            let paragraph = parags[i]
            var leftRange: Range<Int>? = nil
            var rightRange: Range<Int>? = nil

            // 演算子位置を探す。
            if let hit = textStorage.scan(in: paragraph.range, targets: [opr], escape: nil) {
                let j = hit.index
                var lR = paragraph.range.lowerBound..<j
                var rR = (j + 1)..<paragraph.range.upperBound
                let whitespace = [FC.space, FC.tab]

                // 左辺末尾・右辺先頭の空白だけを除去する。
                if let run = textStorage.skip(in: lR, allowed: whitespace,
                                              includeNonASCII: false, direction: .backward) {
                    lR = lR.lowerBound..<run.lowerBound
                }
                if let run = textStorage.skip(in: rR, allowed: whitespace,
                                              includeNonASCII: false, direction: .forward) {
                    rR = run.upperBound..<rR.upperBound
                }

                leftRange = lR
                rightRange = rR

                maxLeft = max(maxLeft, lR.count)
            }

            params.append((leftRange, rightRange))
        }

        // --- 2) 行ごとの新しい文字列を構築 ---
        var out: [String] = []
        out.reserveCapacity(indexRange.count)

        for (lr, rr) in params {
            // 演算子がない行は元のテキストをそのまま出力
            guard let lr = lr, let rr = rr else {
                // snapshot から元行を復元
                let paragraph = parags[out.count + indexRange.lowerBound]
                let originalLine = String(textStorage.string(in: paragraph.range))
                out.append(originalLine)
                continue
            }

            let leftStr = textStorage.string(in: lr)
            let rightStr = textStorage.string(in: rr)

            let padCount = maxLeft - lr.count + 1
            let pads = String(repeating: " ", count: padCount)

            // symbol をそのまま返す
            let newLine = leftStr + pads + String(symbol) + " " + rightStr
            out.append(newLine)
        }

        // --- 3) テキスト全体を置換 ---
        let replaceRange = parags.paragraphRange(indexRange: indexRange)
        let newBlock = out.joined(separator: "\n")

        textStorage.replaceString(in: replaceRange, with: newBlock)

        selectionRange = replaceRange.lowerBound ..< (replaceRange.lowerBound + newBlock.count)
    }

    func escapeXmlEntityReferences(_ sender: Any?) {
        let selection = selectionRange
        guard !selection.isEmpty else {
            NSSound.beep()
            return
        }

        let replacements: [UInt8: String] = [
            FC.ampersand: "&amp;", FC.lt: "&lt;", FC.gt: "&gt;",
            FC.doubleQuote: "&quot;", FC.singleQuote: "&apos;"
        ]
        let targets = Array(replacements.keys)
        var result = ""
        var segmentStart = selection.lowerBound

        while let hit = textStorage.scan(in: segmentStart..<selection.upperBound,
                                         targets: targets, escape: nil) {
            guard let replacement = replacements[hit.ascii] else { break }
            if segmentStart < hit.index {
                result += textStorage.string(in: segmentStart..<hit.index)
            }
            result += replacement
            segmentStart = hit.index + 1
        }

        guard segmentStart != selection.lowerBound else {
            NSSound.beep()
            return
        }

        if segmentStart < selection.upperBound {
            result += textStorage.string(in: segmentStart..<selection.upperBound)
        }

        textStorage.replaceString(in: selection, with: result)
        selectionRange = selection.lowerBound..<selection.lowerBound + result.count
    }

    func unescapeXmlEntityReferences(_ sender: Any?) {
        let selection = selectionRange
        guard !selection.isEmpty else {
            NSSound.beep()
            return
        }

        var result = ""
        result.reserveCapacity(selection.count)

        var segmentStart = selection.lowerBound
        var scanIndex = selection.lowerBound
        var didChange = false

        while scanIndex < selection.upperBound {
            guard let ampIndex = textStorage.scan(in: scanIndex..<selection.upperBound, targets: [FC.ampersand], escape: nil)?.index else {
                break
            }

            let semicolonSearchRange = (ampIndex + 1)..<selection.upperBound
            guard let semicolonIndex = textStorage.scan(in: semicolonSearchRange, targets: [FC.semicolon], escape: nil)?.index else {
                scanIndex = ampIndex + 1
                continue
            }

            let entityRange = ampIndex...semicolonIndex
            let entityString = textStorage.string(in: ampIndex..<(semicolonIndex + 1))

            guard let decoded = decodeXmlEntityReference(entityString) else {
                scanIndex = ampIndex + 1
                continue
            }

            if segmentStart < ampIndex {
                result += textStorage.string(in: segmentStart..<ampIndex)
            }
            result += decoded

            didChange = true
            let nextIndex = entityRange.upperBound + 1
            segmentStart = nextIndex
            scanIndex = nextIndex
        }

        guard didChange else {
            NSSound.beep()
            return
        }

        if segmentStart < selection.upperBound {
            result += textStorage.string(in: segmentStart..<selection.upperBound)
        }

        textStorage.replaceString(in: selection, with: result)
        selectionRange = selection.lowerBound..<selection.lowerBound + result.count
    }

    func decodeXmlEntityReference(_ entityString: String) -> String? {
        switch entityString {
        case "&amp;":
            return "&"
        case "&lt;":
            return "<"
        case "&gt;":
            return ">"
        case "&quot;":
            return "\""
        case "&apos;":
            return "'"
        default:
            break
        }

        guard entityString.hasPrefix("&#"), entityString.hasSuffix(";") else { return nil }

        let bodyStart = entityString.index(entityString.startIndex, offsetBy: 2)
        let bodyEnd = entityString.index(before: entityString.endIndex)
        let body = entityString[bodyStart..<bodyEnd]
        guard !body.isEmpty else { return nil }

        let scalarValue: UInt32?

        if body.count >= 2, body.first == "0", body.dropFirst().first.map({ $0 == "x" || $0 == "X" }) == true {
            scalarValue = nil
        } else if body.first == "x" || body.first == "X" {
            let hexPart = body.dropFirst()
            guard !hexPart.isEmpty else { return nil }
            scalarValue = UInt32(hexPart, radix: 16)
        } else {
            scalarValue = UInt32(body, radix: 10)
        }

        guard let scalarValue,
              let scalar = UnicodeScalar(scalarValue) else { return nil }

        return String(Character(scalar))
    }
}

@main
struct KEditingScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        precondition(condition(), "\(message) (line \(line))")
    }

    static func verifyScanning(_ source: String) -> Int {
        let length = source.count
        let old = KLegacyEditingModel(source, selection: 0..<0)
        let new = KScanningEditingModel(source, selection: 0..<0)
        let storage = old.textStorage
        var checks = 0

        for i in 0...length {
            check(old.tokenRange(at: i) == new.tokenRange(at: i), "Token: \(String(reflecting: source)) at \(i)")
            check(old.firstPrintableCharacterIndexInParagraph(at: i) == new.firstPrintableCharacterIndexInParagraph(at: i),
                  "First printable: \(String(reflecting: source)) at \(i)")
            checks += 2

            for j in i...length {
                let range = i..<j
                let context = "\(String(reflecting: source)) at \(range)"
                check(old.nextTokenRange(from: range) == new.nextTokenRange(from: range), "Next token: " + context)
                check(old.previousTokenRange(from: range) == new.previousTokenRange(from: range), "Previous token: " + context)
                let legacyPair = KPairSpanLegacy(storage: storage, range: range)
                let scanningPair = KPairSpan(storage: storage, range: range)
                check(legacyPair.description == scanningPair.description, "Pair tree: " + context)
                // 選択行数と区切り文字の判定も旧Skeleton方式と比較する。
                let oldCount = range.isEmpty ? 0 : 1 + range.filter { storage.skeletonString[$0] == FC.lf }.count
                let newCount = range.isEmpty ? 0 : storage.lineIndex(at: j) - storage.lineIndex(at: i) + 1
                check(oldCount == newCount, "Line count: " + context)
                let separators = storage.caretWordSeparators
                let oldSeparators = range.allSatisfy { separators.contains(storage.skeletonString[$0]) }
                let newSeparators = storage.skip(in: range, allowed: separators, includeNonASCII: false, direction: .forward) == range
                check(oldSeparators == newSeparators, "Separators: " + context)
                checks += 5
            }
        }
        return checks
    }

    static func verifyPairSelection(_ source: String) -> Int {
        let storage = KTextStorage(source)
        let old = KPairSpanLegacy(storage: storage, range: 0..<storage.count)
        let new = KPairSpan(storage: storage, range: 0..<storage.count)
        // この試験は閉じた括弧・クオートだけを含む文書で行う。
        check(old.flatSpans.count == new.flatSpans.count, "Pair count")
        var checks = 1
        for (a, b) in zip(old.flatSpans, new.flatSpans) {
            check(a.outerRange == b.outerRange && a.innerRange == b.innerRange, "Pair ranges")
            checks += 1
        }
        for i in 0...storage.count {
            for j in i...storage.count {
                let selection = i..<j
                for direction in [KDirection.forward, .backward] {
                    for includeBrackets in [true, false] {
                        let a = old.nextSpan(contains: selection, includeBrackets: includeBrackets, direction: direction)
                        let b = new.nextSpan(contains: selection, includeBrackets: includeBrackets, direction: direction)
                        check(a?.range == b?.range && a?.bracketChar == b?.bracketChar, "Next pair: \(selection)")
                        checks += 1
                    }
                }
            }
        }
        return checks
    }

    static func verifyEditing(_ source: String, range: Range<Int>, tabWidth: Int = 4) -> Int {
        var checks = 0
        func compare(_ label: String, _ oldAction: (KLegacyEditingModel) -> Void,
                     _ newAction: (KScanningEditingModel) -> Void) {
            let old = KLegacyEditingModel(source, selection: range, tabWidth: tabWidth)
            let new = KScanningEditingModel(source, selection: range, tabWidth: tabWidth)
            oldAction(old)
            newAction(new)
            let a = old.textStorage.string(in: 0..<old.textStorage.count)
            let b = new.textStorage.string(in: 0..<new.textStorage.count)
            let context = "\(label): \(String(reflecting: source)) at \(range) (tabWidth \(tabWidth))"
            check(Array(a.utf8) == Array(b.utf8), "Edited text: " + context)
            check(old.selectionRange == new.selectionRange && old.caretIndex == new.caretIndex, "Selection: " + context)
            checks += 2
        }
        compare("Shift right", { $0.shiftIndentedString(direction: .forward) }, { $0.shiftIndentedString(direction: .forward) })
        compare("Shift left", { $0.shiftIndentedString(direction: .backward) }, { $0.shiftIndentedString(direction: .backward) })
        compare("Align equals", { $0.alignOperator("=") }, { $0.alignOperator("=") })
        compare("Align colons", { $0.alignOperator(":") }, { $0.alignOperator(":") })
        compare("XML escape", { $0.escapeXmlEntityReferences(nil) }, { $0.escapeXmlEntityReferences(nil) })
        compare("XML unescape", { $0.unescapeXmlEntityReferences(nil) }, { $0.unescapeXmlEntityReferences(nil) })
        // Backtabの選択消去後のcaret更新は実アプリのobserverが担当するため、
        // UIを持たないモデルでは選択がない場合だけ比較する。
        if range.isEmpty {
            compare("Backtab", { $0.insertBacktab(nil) }, { $0.insertBacktab(nil) })
            compare("Transpose", { $0.transpose(nil) }, { $0.transpose(nil) })
        }
        return checks
    }

    static func enumerate(_ alphabet: [String], depth: Int, prefix: String = "", body: (String) -> Void) {
        body(prefix)
        if depth > 0 {
            for symbol in alphabet {
                enumerate(alphabet, depth: depth - 1, prefix: prefix + symbol, body: body)
            }
        }
    }

    static func main() {
        var checks = 0
        enumerate(["a", "日", "e\u{301}", "👩🏽‍💻", "\r\n", "\n", "\t", " ", "(", ")", "[", "]", "{", "}", "\"",
                   "'", "`", "\\", "&", ";"], depth: 3) {
            checks += verifyScanning($0)
        }
        let balanced = ["(a[\"x\"])", "{[日](a) \"x\\\"y\"}", "a('日')\n`x\\`y`", "(\"a\\\\\")"]
        for source in balanced {
            checks += verifyScanning(source)
            checks += verifyPairSelection(source)
        }

        enumerate(["a", "日", " ", "\t", "\n", "\r\n", "=", "&"], depth: 3) { source in
            for i in 0...source.count {
                for j in i...source.count {
                    checks += verifyEditing(source, range: i..<j)
                }
            }
        }

        let editingCases = [
            "  \tfoo = 日\n\tbar\t= 2\nempty\n",
            "\t  \t\n    : x\n\n\t👩🏽‍💻:\t e\u{301}",
            "a\r\n  b = 日\n",
            "a &amp; &lt; &#65; &#x65E5; &bad; &amp &quot; < > \" '",
            "a\u{301} <&> &#0; &#x1f600; &#1114112; &#xD800; &apos; &#; &"
        ]
        for source in editingCases {
            let n = source.count
            checks += verifyScanning(source)
            for width in [2, 4, 8] {
                for i in 0...n {
                    checks += verifyEditing(source, range: i..<i, tabWidth: width)
                }
                for range in [0..<n, 0..<(n / 2), (n / 2)..<n] {
                    checks += verifyEditing(source, range: range, tabWidth: width)
                }
            }
        }
        print("All Stage 2e-3 editing scanning tests passed. (\(checks) differential checks)")
    }
}
