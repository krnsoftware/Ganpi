//
//  KTextStorage.swift
//  Ganpi
//
//  Created by KARINO Masatugu on 2025/06/08.
//

import Cocoa
import AppKit

// MARK: - General enum and struct

// Observingに使用するenumとstruct
struct KStorageModifiedInfo {
    let coordinates: KIndexedString.EditCoordinates
    let deletedNewlineCount: Int
    let insertedNewlineCount: Int
    // 編集を指示したビューの識別子。ストレージはビューを所有しない。
    let origin: ObjectIdentifier?

    // 既存のレイアウト・パーサー向けの実変更範囲。
    var range: Range<Int> { coordinates.oldRange }
    var insertedCount: Int { coordinates.newRange.count }
}

enum KStorageModified {
    case textChanged(info: KStorageModifiedInfo)
    case colorChanged(range: Range<Int>)
    case parserChanged
}

// 方向を示すenum
enum KDirection: Int {
    case forward = 1
    case backward = -1
}

/// ストレージ上の範囲を等価判定するためのキー。
struct TextRangeRef: Hashable {
    unowned let storage: KTextStorageReadable
    let range: Range<Int>
    private let _cachedHash: Int

    init(storage: KTextStorageReadable, range: Range<Int>) {
        self.storage = storage
        self.range = range
        self._cachedHash = storage.hash(of: range)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(_cachedHash)
    }

    static func == (lhs: TextRangeRef, rhs: TextRangeRef) -> Bool {
        #if DEBUG
        precondition(lhs.storage === rhs.storage, "TextRangeRef compared across different storages.")
        #endif
        // 早期棄却
        if lhs._cachedHash != rhs._cachedHash { return false }
        // 等価判定（最終確認）
        return lhs.storage.equals(lhs.range, rhs.range)
    }
}


// MARK: - KTextStorageProtocol
// read-onlyとして利用する場合にはKTextStorageReadableを使用。
// read & writeとして利用する場合にはKTextStorageProtocolを使用。

// 共通プロパティ（読み書き両方が依存する基本インターフェース）
protocol KTextStorageCommon: AnyObject {
    // basic.
    var count: Int { get }
    subscript(index: Int) -> Character? { get }
    
    // propaties.
    var baseFont: NSFont { get }
    var parser: KSyntaxParser { get }

    // observers.
    func addObserver(_ owner: AnyObject, _ handler: @escaping (KStorageModified) -> Void)
    func removeObserver(_ owner: AnyObject)
    
    // undo.
    @discardableResult
    func undo() -> Bool

    @discardableResult
    func undo(origin: ObjectIdentifier?) -> Bool

    @discardableResult
    func redo() -> Bool

    @discardableResult
    func redo(origin: ObjectIdentifier?) -> Bool
}

// 読み取り専用プロトコル
protocol KTextStorageReadable: KTextStorageCommon {
    var string: String { get }
    var paragraphs: KTextParagraphs { get }
    var hardLineCount: Int { get } // if _character is empty, return 1. if end of chars is '\n', add 1.
    var newlineIndices: [Int] { get }
    var invisibleCharacters: KInvisibleCharacters? { get }
    var spaceAdvance: CGFloat { get }
    var lineNumberCharacterMaxWidth: CGFloat { get }
    var lineNumberFont: NSFont { get }
    var lineNumberFontEmph: NSFont { get }
    var caretWordSeparators: [UInt8] { get }
    
    func string(in range:Range<Int>) -> String
    func stringIfValid(in range: Range<Int>) -> String?
    func completionSnapshot() -> KCompletionSnapshot
    func utf16Coordinates() -> KIndexedString.UTF16Coordinates?
    func utf16Boundaries(in range: Range<Int>) -> [Int]?
    func rangeCoveringUTF8Bytes(_ byteRange: Range<Int>) -> Range<Int>?

    // 文字単位の検索・比較・字句走査。Skeletonの表現には依存しない。
    func ascii(at index: Int) -> UInt8?
    func find(_ needle: String, in range: Range<Int>, direction: KDirection) -> Range<Int>?
    func compare(_ range: Range<Int>, with string: String) -> Int?
    func scan(in range: Range<Int>, targets: [UInt8], escape: UInt8?) -> (index: Int, ascii: UInt8)?
    func skip(in range: Range<Int>, allowed: [UInt8], includeNonASCII: Bool, direction: KDirection) -> Range<Int>?

    func wordRange(at index: Int) -> Range<Int>?
    func wordRange(forCaretAt index: Int) -> Range<Int>?
    func attributedString(for range: Range<Int>, tabWidth: Int?, withoutColors: Bool) -> NSAttributedString?
    func lineIndex(at characterIndex: Int) -> Int
    func lineRange(atLineIndex lineIndex: Int) -> Range<Int>
    func lineRange(contains range: Range<Int>) -> Range<Int>
    func lineRange(at index: Int) -> Range<Int>?
    func lineRange(in range: Range<Int>) -> Range<Int>?
    func lineRangeWithEOL(in range: Range<Int>) -> Range<Int>?
    func lineAndColumnNumber(at index:Int) -> (line:Int, column:Int) // index(0..), line(1..), column(1..)
    
    // comparing characters using ranges.
    func equals(_ rangeA: Range<Int>, _ rangeB: Range<Int>) -> Bool
    func hash(of range: Range<Int>) -> Int
    
    // helpers for wordRange().
    func spaceOrTabRunRange(at index: Int) -> Range<Int>?
    func japaneseClusterRange(at index: Int) -> Range<Int>?
    func asciiIdentifierRange(at index: Int) -> Range<Int>?
}

// 書き込み可能プロトコル（読み取り継承なし）
protocol KTextStorageWritable: KTextStorageCommon {
    var string: String { get set }
    var baseFont: NSFont { get set }

    @discardableResult
    func replaceString(in range: Range<Int>, with newString: String) -> Bool

    @discardableResult
    func replaceStringWithResult(in range: Range<Int>, with newString: String,
                                 origin: ObjectIdentifier?) -> KStorageModifiedInfo?

    @discardableResult
    func insertCharacter(_ character: Character, at index: Int) -> Bool

    @discardableResult
    func insertString(_ string: String, at index: Int) -> Bool

    @discardableResult
    func deleteCharacters(in range: Range<Int>) -> Bool

    @discardableResult
    func swapAdjacentCharacters(at index: Int) -> Bool
}

// 両対応型（明示的に定義）
typealias KTextStorageProtocol = KTextStorageReadable & KTextStorageWritable

// MARK: - KTextStorage

// Ganpi用軽量テキストストレージ
final class KTextStorage: KTextStorageProtocol {
    // MARK: - Enum and Struct
    
    
    // attribute runの仮実装
    struct KAttributeRun {
        let range: Range<Int>
        let attributes: [NSAttributedString.Key: Any]
    }
    
    private struct KObserverEntry {
        weak var owner: AnyObject?
        let handler: (KStorageModified) -> Void
    }
    
    
    // MARK: - Properties
    
    // data.
    // 空のストレージを生成できなければ文書自体を開始できない。
    private let _indexed: KIndexedString = try! KIndexedString()
    private var _observers: [KObserverEntry] = []
    private lazy var _parser: KSyntaxParser = KSyntaxParserPlain(storage: self)
    
    // separators to estimate the word boundary.
    var caretWordSeparators: [UInt8] = [
        FC.space,
        FC.tab,
        FC.lf
    ]
    
    // propaties for appearances.
    private var _baseFont: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
    private var _lineNumberFont: NSFont =
    NSFont(name: "Menlo-Regular", size: 11) ??
        .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private var _lineNumberFontEmph: NSFont = NSFont(name: "Menlo-Bold", size: 11) ??
        .monospacedDigitSystemFont(ofSize: 11, weight: .bold)
    
    // caches.
    private var _spaceAdvanceCache: CGFloat?
    private var _hardLineCount: Int?
    private var _newlineCache: [Int]?
    private var _invisibleCharacters: KInvisibleCharacters?
    private var _lineNumberCharacterMaxWidth: CGFloat?
    private var _paragraphs: KTextParagraphs?
    private var _string: String?
    private var _utf16Coordinates: KIndexedString.UTF16Coordinates?
    
    // for undo.
    private let _undoBlobDirectory: URL?
    private lazy var _undoManager: KUndoManager = .init(with: self, blobDirectory: _undoBlobDirectory)
    
    // MARK: - Public API
    
    var count: Int { _indexed.count }
    
    var string: String {
        get {
            if let cached = _string { return cached }
            let newString = string(in: 0..<count)
            _string = newString
            return newString
        }
        set {
            replaceString(in: 0..<count, with: newValue)
        }
    }
    
    var baseFont: NSFont {
        get { _baseFont }
        set {
            _baseFont = newValue
            resetCaches()
            notifyColoringChanged(in: 0..<count)
        }
    }
    
    var fontSize: CGFloat {
        get { _baseFont.pointSize }
        set {
            _baseFont = _baseFont.withSize(newValue)
            resetCaches()
            notifyColoringChanged(in: 0..<count)
        }
    }
    
    // 行番号表示に使用するフォント
    var lineNumberFont: NSFont {
        get { _lineNumberFont }
        set {
            _lineNumberFont = newValue
            _lineNumberCharacterMaxWidth = nil
        }
    }
    
    // 行番号表示に使用するフォント。強調表示用。
    var lineNumberFontEmph: NSFont {
        get { _lineNumberFontEmph }
        set {
            _lineNumberFontEmph = newValue
            _lineNumberCharacterMaxWidth = nil
        }
    }
    
    var fontSizeOfLineNumber: CGFloat {
        get { _lineNumberFont.pointSize }
        set {
            _lineNumberFont = _lineNumberFont.withSize(newValue)
            _lineNumberFontEmph = _lineNumberFontEmph.withSize(newValue)
        }
    }
    
    // 行番号用の数字の最大 advance 幅（通常/強調の両方を考慮してキャッシュ）
    var lineNumberCharacterMaxWidth: CGFloat {
        if let cachedWidth = _lineNumberCharacterMaxWidth {
            return cachedWidth
        }
        
        func maxDigitAdvance(for font: NSFont) -> CGFloat {
            let ctFont = font as CTFont
            var maxAdvanceWidth: CGFloat = 0
            for scalar in "0123456789".unicodeScalars {
                var glyph = CGGlyph()
                var unicodeValue = UniChar(scalar.value)
                guard CTFontGetGlyphsForCharacters(ctFont, &unicodeValue, &glyph, 1) else { continue }
                var advance = CGSize.zero
                CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &advance, 1)
                if advance.width > maxAdvanceWidth {
                    maxAdvanceWidth = advance.width
                }
            }
            return maxAdvanceWidth
        }
        
        // 通常フォントと強調フォントの両方で確認し、最大値を採用
        let normalWidth = maxDigitAdvance(for: _lineNumberFont)
        let emphasizedWidth = maxDigitAdvance(for: _lineNumberFontEmph)
        let maxWidth = ceil(max(normalWidth, emphasizedWidth))
        
        _lineNumberCharacterMaxWidth = maxWidth
        return maxWidth
    }
    
    
    // メインスレッドで独立した読取り専用スナップショットを生成する。
    func completionSnapshot() -> KCompletionSnapshot {
        do {
            return try KCompletionSnapshot(copyOf: _indexed)
        } catch {
            log("Could not clone completion snapshot: \(error)", from: self)
            return .empty
        }
    }

    // 検索など全文の座標変換が必要なときだけ生成し、文書変更まで再利用する。
    func utf16Coordinates() -> KIndexedString.UTF16Coordinates? {
        if let cached = _utf16Coordinates { return cached }
        let coordinates = try? _indexed.utf16Coordinates(source: string)
        _utf16Coordinates = coordinates
        return coordinates
    }

    func utf16Boundaries(in range: Range<Int>) -> [Int]? {
        try? _indexed.utf16Boundaries(in: range)
    }

    func rangeCoveringUTF8Bytes(_ byteRange: Range<Int>) -> Range<Int>? {
        try? _indexed.rangeCoveringUTF8Bytes(byteRange)
    }

    var invisibleCharacters: KInvisibleCharacters? {
        if let invisibleCharacters = _invisibleCharacters {
            return invisibleCharacters
        }
        let font = NSFont.monospacedSystemFont(ofSize: fontSize * 0.8, weight: .regular)
        let attr: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        _invisibleCharacters = KInvisibleCharacters(syntaxType: parser.type, attributes: attr)
        return _invisibleCharacters
    }
    
    
    // 改行位置のインデックス。必要時に生成し、文字列の編集時に破棄する。
    var newlineIndices: [Int] {
        if let cache = _newlineCache { return cache }
        var result: [Int] = []
        var start = 0
        let targets = [FC.lf]
        let end = count
        while start < end, let match = scan(in: start..<end, targets: targets, escape: nil) {
            result.append(match.index)
            start = match.index + 1
        }
        _newlineCache = result
        return result
    }

    // 論理行の数を返す。
    var hardLineCount: Int {
        if let cached = _hardLineCount { return cached }
        let count = newlineIndices.count + 1
        _hardLineCount = count
        return count
    }
    
    // タブ幅の元になるspaceの幅を返す。
    var spaceAdvance: CGFloat {
        if let cached = _spaceAdvanceCache {
            return cached
        }
        let newCache = " ".size(withAttributes: [.font: baseFont]).width
        _spaceAdvanceCache = newCache
        return newCache
    }
    
    //var parser: KSyntaxParserProtocol {
    var parser: KSyntaxParser {
        get { _parser }
        set {
            _parser = newValue
            _parser.noteEdit(oldRange: 0..<count, newCount: count)
            notifyObservers(.parserChanged)
        }
    }
    
    var paragraphs: KTextParagraphs {
        if let cache = _paragraphs { return cache }
        
        let parags = KTextParagraphs(storage: self)
        _paragraphs = parags
        return parags
    }
    
    
    init(undoBlobDirectory: URL? = nil) {
        _undoBlobDirectory = undoBlobDirectory
    }
    
    @discardableResult
    func replaceString(in range: Range<Int>, with newString: String) -> Bool {
        replaceString(in: range, with: newString, origin: nil)
    }

    @discardableResult
    func replaceString(in range: Range<Int>, with newString: String, origin: ObjectIdentifier?) -> Bool {
        replaceStringWithResult(in: range, with: newString, origin: origin) != nil
    }

    // 最終的に全ての文字列の変更はこのメソッドを通じて行う。
    @discardableResult
    func replaceStringWithResult(in range: Range<Int>, with newString: String,
                                 origin: ObjectIdentifier?) -> KStorageModifiedInfo? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }

        // deleteBufferは実際の削除指示の範囲。Undoのため拡張された範囲とは区別する。
        let delegate = !_undoManager.isPerformingUndoRedo && range.count >= 2
            ? NSApp?.delegate as? AppDelegate : nil
        let deletedString: String?
        let edit: KIndexedString.EditResult
        do {
            if delegate == nil {
                deletedString = nil
            } else {
                deletedString = try _indexed.string(in: range)
            }
            edit = try _indexed.replace(in: range, with: newString)
        } catch {
            log("Replace failed: \(error)", from: self)
            return nil
        }

        // replace成功後の実範囲の読取りは有効であることがC APIの契約。
        // ここで失敗して編集前の状態であるかのようにfalseを返してはいけない。
        guard let actualNewString = try? _indexed.string(in: edit.newRange) else {
            preconditionFailure("Invalid edit result from libkindstring.")
        }
        if let deletedString { delegate?.deleteBuffer = deletedString }

        _undoManager.register(oldRange: edit.oldRange, newRange: edit.newRange,
                              oldString: edit.oldString, newString: actualNewString)

        let oldReturnCount = Self.newlineCount(in: edit.oldString)
        let newReturnCount = Self.newlineCount(in: actualNewString)
        if oldReturnCount != newReturnCount { _hardLineCount = nil }
        _paragraphs = nil
        _string = nil
        _utf16Coordinates = nil
        _newlineCache = nil

        _parser.noteEdit(oldRange: edit.oldRange, newCount: edit.newRange.count)

        let info = KStorageModifiedInfo(coordinates: edit.coordinates,
                                        deletedNewlineCount: oldReturnCount,
                                        insertedNewlineCount: newReturnCount,
                                        origin: origin)
        notifyObservers(.textChanged(info: info))
        return info
    }

    // LF単体だけを改行として扱う従来の規約。CRLFは1クラスタだが対象外。
    // 実変更範囲は書記素境界に揃っているので、その内部のUTF-8で判定できる。
    private static func newlineCount(in string: String) -> Int {
        var result = 0
        var previous: UInt8? = nil
        for byte in string.utf8 {
            if byte == FC.lf, previous != FC.cr { result += 1 }
            previous = byte
        }
        return result
    }

    @discardableResult
    func insertCharacter(_ newCharacter: Character, at index: Int) -> Bool {
        replaceString(in: index..<index, with: String(newCharacter))
    }

    @discardableResult
    func insertString(_ newString: String, at index: Int) -> Bool {
        replaceString(in: index..<index, with: newString)
    }

    @discardableResult
    func deleteCharacters(in range: Range<Int>) -> Bool {
        replaceString(in: range, with: "")
    }

    // UTF-8の内容を交換し、隣接部分も含めてlibkindstringで再分割する。
    @discardableResult
    func swapAdjacentCharacters(at index: Int) -> Bool {
        guard index >= 0, index < count - 1,
              let first = stringIfValid(in: index..<(index + 1)),
              let second = stringIfValid(in: (index + 1)..<(index + 2)) else { return false }
        return replaceString(in: index..<(index + 2), with: second + first)
    }

    subscript(index: Int) -> Character? {
        _indexed.character(at: index)
    }

    // 範囲をクランプせず、範囲外ならnilを返す。
    func stringIfValid(in range: Range<Int>) -> String? {
        try? _indexed.string(in: range)
    }

    func string(in range: Range<Int>) -> String {
        let clampedRange = range.clamped(to: 0..<count)
        guard let result = stringIfValid(in: clampedRange) else {
            log("Could not read text.", from: self)
            return ""
        }
        return result
    }

    // MARK: - 検索・字句走査

    func ascii(at index: Int) -> UInt8? {
        try? _indexed.ascii(at: index)
    }

    func find(_ needle: String, in range: Range<Int>, direction: KDirection) -> Range<Int>? {
        try? _indexed.find(needle, in: range, direction: direction == .forward ? .forward : .backward)
    }

    func compare(_ range: Range<Int>, with string: String) -> Int? {
        try? _indexed.compare(range, with: string)
    }

    func scan(in range: Range<Int>, targets: [UInt8], escape: UInt8?) -> (index: Int, ascii: UInt8)? {
        guard let result = try? _indexed.scan(in: range, targets: targets, escape: escape) else { return nil }
        return (result.index, result.ascii)
    }

    func skip(in range: Range<Int>, allowed: [UInt8], includeNonASCII: Bool,
              direction: KDirection) -> Range<Int>? {
        try? _indexed.skip(in: range, allowed: allowed, includeNonASCII: includeNonASCII,
                           direction: direction == .forward ? .forward : .backward)
    }


    // MARK: - Undo functions
    
    @discardableResult
    func undo() -> Bool { undo(origin: nil) }

    @discardableResult
    func undo(origin: ObjectIdentifier?) -> Bool { _undoManager.undo(origin: origin) }

    @discardableResult
    func redo() -> Bool { redo(origin: nil) }

    @discardableResult
    func redo(origin: ObjectIdentifier?) -> Bool { _undoManager.redo(origin: origin) }
    
    func canUndo() -> Bool { return _undoManager.canUndo() }
    func canRedo() -> Bool { return _undoManager.canRedo() }
    func resetUndoHistory() { _undoManager.resetUndoHistory() }
    
    
    // MARK: - Utilities
    
    // 指定された文字インデックスを含む物理行の行番号を返す。0開始。
    func lineIndex(at characterIndex: Int) -> Int {
        let newlines = newlineIndices
        var lo = 0, hi = newlines.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if newlines[mid] < characterIndex { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    // 指定された物理行番号（0開始）の範囲を返す。末尾の改行は含まない。
    func lineRange(atLineIndex lineIndex: Int) -> Range<Int> {
        let newlines = newlineIndices
        let start = lineIndex == 0 ? 0 : newlines[lineIndex - 1] + 1
        let end = lineIndex < newlines.count ? newlines[lineIndex] : count
        return start..<end
    }

    // 指定範囲を含む物理行の行頭から行末までを返す。末尾の改行は含まない。
    func lineRange(contains range: Range<Int>) -> Range<Int> {
        let startIndex = range.lowerBound
        let endIndex = range.isEmpty ? startIndex : range.upperBound - 1
        let firstLine = lineIndex(at: startIndex)
        let lastLine = lineIndex(at: endIndex)
        return lineRange(atLineIndex: firstLine).lowerBound..<lineRange(atLineIndex: lastLine).upperBound
    }

    // index文字目のある場所を含む行のRangeを返す。改行は含まない。
    func lineRange(at index: Int) -> Range<Int>? {
        guard index >= 0 && index <= count else {
            log("index out of range.", from: self)
            return nil
        }
        
        let lineIndex = self.lineIndex(at: index)
        return lineRange(atLineIndex: lineIndex)
    }
    
    // rangeを内包する最初の行の行頭から最後の行の行末までの範囲を返す。最後の改行は含まない。
    func lineRange(in range: Range<Int>) -> Range<Int>? {
        guard range.lowerBound >= 0 && range.upperBound <= count else {
            log("range is out of range.", from: self)
            return nil
        }
        
        if range.isEmpty {
            let lineIndex = self.lineIndex(at: range.lowerBound)
            return lineRange(atLineIndex: lineIndex)
        }
        
        return lineRange(contains: range)
    }
    
    // rangeを内包する最初の行の行頭から最後の行の行末までの範囲を返す。最後の改行を含む。
    func lineRangeWithEOL(in range: Range<Int>) -> Range<Int>? {
        guard let lineRange = lineRange(in: range) else { return nil }
        if lineRange.upperBound < count {
            return lineRange.lowerBound..<(lineRange.upperBound + 1)
        }
        return lineRange
    }
    
    
    // attributeの変更についてはテキストの変更時に自動ではなくattributeの変更の際に手動で送信する。
    func notifyColoringChanged(in range: Range<Int>) {
        //_attributeVersion &+= 1
        notifyObservers(.colorChanged(range: range))
    }
    
    
    // TextStorageのindexを含む単語を返す。
    // scape/tabの連続、日本語文字のクラスタ、パーサ毎の単語抽出、ASCII文字列境界の順に検証される。
    func wordRange(at index: Int) -> Range<Int>? {
        if let spaceTabRange = spaceOrTabRunRange(at: index) { return spaceTabRange }
        if let japaneseRange = japaneseClusterRange(at: index) { return japaneseRange }
        if let parserRange = _parser.wordRange(at: index) { return parserRange }
        if let asciiIdentifierRange = asciiIdentifierRange(at: index) { return asciiIdentifierRange }
        return asciiSymbolClusterRange(at: index)
    }
    
    // caret位置から選択すべき単語範囲を返す。
    // ダブルクリック用の wordRange(at:) とは別に、境界 index を解決するための関数。
    func wordRange(forCaretAt index: Int) -> Range<Int>? {
        let textCount = count
        guard textCount > 0 else { return nil }
        guard index >= 0 && index <= textCount else { return nil }
        
        let leftRange = wordRange(containingCharacterAt: index - 1)
        let rightRange = wordRange(containingCharacterAt: index)
        
        if let leftRange, let rightRange {
            if leftRange == rightRange {
                return leftRange
            }
            
            let leftIsSeparator = ascii(at: index - 1).map { caretWordSeparators.contains($0) } ?? false
            let rightIsSeparator = ascii(at: index).map { caretWordSeparators.contains($0) } ?? false
            
            if !leftIsSeparator, rightIsSeparator {
                return leftRange
            }
            if leftIsSeparator, !rightIsSeparator {
                return rightRange
            }
            
            return rightRange
        }
        
        if let leftRange { return leftRange }
        if let rightRange { return rightRange }
        return nil
    }
    
    // 指定した「文字位置」そのものを含む範囲を返す。
    // wordRange(at:) と違い、index-1 への後退補正は行わない。
    private func wordRange(containingCharacterAt index: Int) -> Range<Int>? {
        guard index >= 0 && index < count else { return nil }
        
        if let range = spaceOrTabRunRange(at: index), range.contains(index) {
            return range
        }
        if ascii(at: index) == FC.lf {
            return index..<(index + 1)
        }
        if let range = japaneseClusterRange(at: index), range.contains(index) {
            return range
        }
        if let range = _parser.wordRange(at: index), range.contains(index) {
            return range
        }
        if let range = asciiIdentifierRange(at: index), range.contains(index) {
            return range
        }
        if let range = asciiSymbolClusterRange(at: index), range.contains(index) {
            return range
        }
        
        return index..<(index + 1)
    }
    
    
    // 指定した範囲からattributed stringを返す。parserによる色指定を含む。
    // withoutColors==trueで、parserによる色指定を無視してフォント・フォントサイズだけから高速に文字のoffset取得用attributed stringを返す。
    func attributedString(for range: Range<Int>,
                          tabWidth: Int? = nil,
                          withoutColors: Bool = false) -> NSAttributedString? {
        // 文字列を再分割せず、描画用の単独ASCIIタブだけをスペースに置換する。
        guard let source = stringIfValid(in: range) else { return nil }
        let fullString: String
        if source.utf8.contains(FC.tab) {
            var bytes = Array(source.utf8)
            var leadingTabsDone = false
            for i in bytes.indices {
                if bytes[i] == FC.tab {
                    if leadingTabsDone { bytes[i] = FC.space }
                } else {
                    leadingTabsDone = true
                }
            }
            fullString = String(decoding: bytes, as: UTF8.self)
        } else {
            fullString = source
        }

        // 3) Base attributes (font + default color + optional paragraph style)
        // カーニング等が有効だと、約物（例：「。」）の直後境界が後続文字で揺れることがあるため、
        // caret/offset の安定性を優先して明示的に無効化する。
        var baseAttrs: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: _parser.baseTextColor,
            .kern: 0.0,
            .ligature: 0
        ]
        if let tabWidth = tabWidth {
            let ps = NSMutableParagraphStyle()
            ps.defaultTabInterval = CGFloat(tabWidth) * spaceAdvance
            baseAttrs[.paragraphStyle] = ps
        }
        
        // 4) Build attributed string with base attributes
        let mas = NSMutableAttributedString(string: fullString, attributes: baseAttrs)
        
        // 5) Fast path: skip coloring entirely when requested (CTLine bootstrap, etc.)
        if withoutColors { return mas }
        
        // 5.5) Ensure parser state is up-to-date before applying colors
        _parser.ensureUpToDate(for: range)
        
        // 6) Apply syntax spans (character-offset based)
        let spans = _parser.attributes(in: range, tabWidth: tabWidth ?? 0)
        guard !spans.isEmpty else { return mas }
        
        // タブとスペースは同じUTF-16長。元のストレージの書記素境界を保持する。
        guard let boundaries = try? _indexed.utf16Boundaries(in: range, source: source) else { return nil }

        @inline(__always)
        func nsRangeClipped(_ span: Range<Int>) -> NSRange? {
            let localLower = max(span.lowerBound - range.lowerBound, 0)
            let localUpper = min(span.upperBound - range.lowerBound, range.count)
            guard localUpper > localLower else { return nil }
            let start = boundaries[localLower]
            return NSRange(location: start, length: boundaries[localUpper] - start)
        }

        var applied = 0
        for s in spans {
            if let r = nsRangeClipped(s.range) {
                mas.addAttributes(s.attributes, range: r)
                applied &+= 1
            }
        }
        
        return mas
    }
    
    
    // 登録：owner を弱参照で保持。handler はクロージャ。
    func addObserver(_ owner: AnyObject, _ handler: @escaping (KStorageModified) -> Void) {
        // 既存の owner を一掃してから登録（重複防止）
        _observers.removeAll { $0.owner === owner || $0.owner == nil }
        _observers.append(KObserverEntry(owner: owner, handler: handler))
    }
    
    // 解除：owner 一致だけ除去
    func removeObserver(_ owner: AnyObject) {
        _observers.removeAll { $0.owner === owner || $0.owner == nil }
    }
    
    // 指定したindexが論理行の何行目で、行頭から何文字目かを返す。いずれも1スタート。
    func lineAndColumnNumber(at index: Int) -> (line: Int, column: Int) {
        guard index >= 0 && index <= count else { return (0, 0) }
        
        let lineIndex = self.lineIndex(at: index)
        let lineRange = self.lineRange(atLineIndex: lineIndex)
        
        return (lineIndex + 1, index - lineRange.lowerBound + 1)
    }
    
    
    func replaceParser(for type: KSyntaxType) {
        parser = type.makeParser(storage: self)
    }
    
    func resetInvisibleCharacters() {
        _invisibleCharacters = nil
    }
    
    func loadPreferences() {
        baseFont = KPreference.shared.font(.parserFont)
    }
    
    // MARK: - Range Comparison

    /// 完全一致検索とは異なり、従来の正規化等価を維持する。
    func equals(_ rangeA: Range<Int>, _ rangeB: Range<Int>) -> Bool {
        guard rangeA.count == rangeB.count else { return false }
        if rangeA.isEmpty { return true }
        guard rangeA.lowerBound >= 0, rangeB.lowerBound >= 0,
              rangeA.upperBound <= count, rangeB.upperBound <= count else { return false }
        if (try? _indexed.compare(rangeA, with: _indexed, in: rangeB)) == 0 { return true }
        guard let lhs = stringIfValid(in: rangeA), let rhs = stringIfValid(in: rangeB) else { return false }
        return lhs == rhs
    }

    func hash(of range: Range<Int>) -> Int {
        guard range.lowerBound >= 0, range.upperBound <= count, !range.isEmpty,
              let text = stringIfValid(in: range) else { return 0 }
        // StringのHashableは正規化等価と整合する。
        var hasher = Hasher()
        hasher.combine(range.count)
        hasher.combine(text)
        return hasher.finalize()
    }


    // MARK: - Private

    // 通知：同期。死んだ参照はついでに掃除。
    private func notifyObservers(_ note: KStorageModified) {
        var alive: [KObserverEntry] = []
        alive.reserveCapacity(_observers.count)
        for e in _observers {
            if let _ = e.owner {
                e.handler(note)
                alive.append(e)
            }
        }
        _observers = alive
    }
    
    private func resetCaches() {
        _spaceAdvanceCache = nil
        _invisibleCharacters = nil
        _lineNumberCharacterMaxWidth = nil
        
        fontSizeOfLineNumber = baseFont.pointSize - 1.0
        
    }
    
    // MARK: - wordRange helpers.
    
    // 空白文字とタブの連続を検出する。
    @inline(__always)
    func spaceOrTabRunRange(at index: Int) -> Range<Int>? {
        let n = count
        if n == 0 { return nil }

        // 末尾クリックは末尾-1を観察
        var i = max(0, min(index, n))
        if i == n { i = n - 1 }

        let whitespace = [FC.space, FC.tab]
        guard let pivot = ascii(at: i), whitespace.contains(pivot) else { return nil }

        let lo = skip(in: 0..<i, allowed: whitespace,
                      includeNonASCII: false, direction: .backward)?.lowerBound ?? i
        let hi = skip(in: (i + 1)..<n, allowed: whitespace,
                      includeNonASCII: false, direction: .forward)?.upperBound ?? (i + 1)
        return lo..<hi
    }


    // ひらがな/カタカナ/漢字クラスタ（ーは仮名に結合）
    @inline(__always)
    func japaneseClusterRange(at index: Int) -> Range<Int>? {
        
        let n = count
        if n == 0 { return nil }
        
        // 末尾クリックは末尾-1を観察
        var i = max(0, min(index, n))
        if i == n { i = max(0, n - 1) }
        
        guard let pivot = self[i] else { return nil }
        
        // クリックが長音そのもの → その1文字だけ
        if pivot.isKanaProlong { return i..<(i + 1) }
        
        // ピボットスクリプト（漢字/ひらがな/カタカナ）
        guard let script = pivot.jpScript else { return nil }
        
        // ひらがな/カタカナのときは長音を“同クラスタ扱い”にする
        @inline(__always)
        func matchesPivotScript(_ ch: Character) -> Bool {
            if (script == .hiragana || script == .katakana), ch.isKanaProlong { return true }
            if let s = ch.jpScript { return s == script }
            return false
        }
        
        var lo = i
        while lo > 0, let ch = self[lo - 1], matchesPivotScript(ch) { lo -= 1 }
        
        var hi = i + 1
        while hi < n, let ch = self[hi], matchesPivotScript(ch) { hi += 1 }
        
        return lo..<hi
    }

    private static let _identifierBytes: [UInt8] = (0..<128).map { UInt8($0) }.filter {
        $0.isIdentPartAZ09_
    }

    private static let _symbolBytes: [UInt8] = (0..<128).map { UInt8($0) }.filter {
        $0 != FC.space && $0 != FC.tab && $0 != FC.lf && !$0.isIdentPartAZ09_
    }

    // ASCII 識別子（[A-Za-z0-9_]+）。該当しないなら nil を返す。
    func asciiIdentifierRange(at index: Int) -> Range<Int>? {
        asciiRunRange(at: index, allowed: Self._identifierBytes)
    }

    // 空白・タブ・改行・ASCII識別子以外のASCII文字の連続。
    func asciiSymbolClusterRange(at index: Int) -> Range<Int>? {
        asciiRunRange(at: index, allowed: Self._symbolBytes)
    }

    private func asciiRunRange(at index: Int, allowed: [UInt8]) -> Range<Int>? {
        let n = count
        guard index >= 0, index <= n, n > 0 else { return nil }
        func matches(_ position: Int) -> Bool {
            ascii(at: position).map { allowed.contains($0) } ?? false
        }
        let pivot: Int
        if index < n, matches(index) {
            pivot = index
        } else if index > 0, matches(index - 1) {
            pivot = index - 1
        } else {
            return nil
        }
        let lower = skip(in: 0..<pivot, allowed: allowed, includeNonASCII: false,
                         direction: .backward)?.lowerBound ?? pivot
        let upper = skip(in: (pivot + 1)..<n, allowed: allowed, includeNonASCII: false,
                         direction: .forward)?.upperBound ?? (pivot + 1)
        return lower..<upper
    }

}
