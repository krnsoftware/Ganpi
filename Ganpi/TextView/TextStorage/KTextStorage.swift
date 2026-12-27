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
    let range: Range<Int>
    let insertedCount: Int
    let deletedNewlineCount: Int
    let insertedNewlineCount: Int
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

/// ストレージ上の範囲をゼロコピーで等価判定するためのキー。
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
        // ゼロコピー等価判定（最終確認）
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
    var characterSlice: ArraySlice<Character> { get }
    subscript(index: Int) -> Character? { get }
    subscript(range: Range<Int>) -> ArraySlice<Character>? { get }
    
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
    func redo() -> Bool
}

// 読み取り専用プロトコル
protocol KTextStorageReadable: KTextStorageCommon {
    var string: String { get }
    var skeletonString: KSkeletonString { get }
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
    func replaceCharacters(in range: Range<Int>, with characters: [Character]) -> Bool
    
    @discardableResult
    func replaceString(in range: Range<Int>, with newString: String) -> Bool

    @discardableResult
    func insertCharacters(_ characters: [Character], at index: Int) -> Bool

    @discardableResult
    func insertCharacter(_ character: Character, at index: Int) -> Bool

    @discardableResult
    func insertString(_ string: String, at index: Int) -> Bool

    @discardableResult
    func deleteCharacters(in range: Range<Int>) -> Bool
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
    private(set) var _characters: [Character] = []
    private var _observers: [KObserverEntry] = []
    private lazy var _parser: KSyntaxParser = KSyntaxParserPlain(storage: self)
    private var _skeletonString: KSkeletonString = .init()
    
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
    
    // for undo.
    private lazy var _undoManager: KUndoManager = .init(with: self)
    
    // MARK: - Public API
    
    var count: Int { _characters.count }
    
    var string: String {
        get {
            if let cached = _string { return cached }
            let newString = String(_characters)
            _string = newString
            return newString
        }
        set {
            replaceCharacters(in: 0..<_characters.count, with: Array(newValue))
        }
    }
    
    var characters: [Character] {
        get { _characters }
        set { replaceCharacters(in: 0..<_characters.count, with: newValue) }
    }
    
    var skeletonString: KSkeletonString {
        get { _skeletonString }
    }
    
    var baseFont: NSFont {
        get { _baseFont }
        set {
            _baseFont = newValue
            resetCaches()
            notifyColoringChanged(in: 0..<_characters.count)
        }
    }
    
    var fontSize: CGFloat {
        get { _baseFont.pointSize }
        set {
            _baseFont = _baseFont.withSize(newValue)
            resetCaches()
            notifyColoringChanged(in: 0..<_characters.count)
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
    
    
    var characterSlice: ArraySlice<Character> {
        _characters[_characters.indices]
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
        let result = _skeletonString.indices(of: FC.lf)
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
    
    
    init() {
        
    }
    
    // 最終的に全ての文字列の変更はこのメソッドを通じて行う。
    @discardableResult
    func replaceCharacters(in range: Range<Int>, with newCharacters: [Character]) -> Bool {
        guard range.lowerBound >= 0,
              range.upperBound <= _characters.count,
              range.lowerBound <= range.upperBound else {
            return false
        }
        
        let oldCharacters = Array(_characters[range])
        
        // 通常編集時の削除文字列を deleteBuffer に保存する。
        // Undo/Redo 実行中の置換では保存しない。
        if !_undoManager.isPerformingUndoRedo,
           !range.isEmpty,
           oldCharacters.count >= 2,
           let delegate = (NSApp.delegate as? AppDelegate) {
            delegate.deleteBuffer = String(oldCharacters)
        }
        
        // undo registering.
        _undoManager.register(
            range: range,
            oldString: String(oldCharacters),
            newString: String(newCharacters)
        )
        
        // 改行の数が旧テキストと新テキストで異なれば _hardLineCount が変化する。
        let oldReturnCount = oldCharacters.filter { $0 == "\n" }.count
        let newReturnCount = newCharacters.filter { $0 == "\n" }.count
        if oldReturnCount != newReturnCount {
            _hardLineCount = nil
        }
        _paragraphs = nil
        _string = nil
        
        // replacement.
        _characters.replaceSubrange(range, with: newCharacters)
        _skeletonString.replaceCharacters(range, with: newCharacters)
        _newlineCache = nil
        
        // 構文カラーリングのパーサーに通す。
        _parser.noteEdit(oldRange: range, newCount: newCharacters.count)
        
        // notification.
        notifyObservers(
            .textChanged(
                info: .init(
                    range: range,
                    insertedCount: newCharacters.count,
                    deletedNewlineCount: oldReturnCount,
                    insertedNewlineCount: newReturnCount
                )
            )
        )
        
        return true
    }
    
    @discardableResult
    func replaceString(in range: Range<Int>, with newString: String) -> Bool {
        replaceCharacters(in: range, with: Array(newString))
    }
    
    @discardableResult
    func insertCharacters(_ newCharacters: [Character], at index: Int) -> Bool {
        replaceCharacters(in: index..<index, with: newCharacters)
    }
    
    @discardableResult
    func insertCharacter(_ newCharacter: Character, at index: Int) -> Bool {
        insertCharacters([newCharacter], at: index)
    }
    
    @discardableResult
    func insertString(_ newString: String, at index: Int) -> Bool {
        insertCharacters(Array(newString), at: index)
    }
    
    @discardableResult
    func deleteCharacters(in range: Range<Int>) -> Bool {
        replaceCharacters(in: range, with: [])
    }
    
    subscript(index: Int) -> Character? {
        guard index >= 0, index < _characters.count else { return nil }
        return _characters[index]
    }
    
    subscript(range: Range<Int>) -> ArraySlice<Character>? {
        guard range.lowerBound >= 0 && range.upperBound <= _characters.count else { return nil }
        return _characters[range]
    }
    
    subscript(string range: Range<Int>) -> String {
        let clampedRange = range.clamped(to: 0..<_characters.count)
        return String(_characters[clampedRange])
    }
    
    func string(in range:Range<Int>) -> String {
        let clampedRange = range.clamped(to: 0..<_characters.count)
        return String(_characters[clampedRange])
    }
    
    
    
    // MARK: - Undo functions
    
    @discardableResult
    func undo() -> Bool { _undoManager.undo() }
    
    @discardableResult
    func redo() -> Bool { _undoManager.redo() }
    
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
            
            let leftByte = skeletonString[index - 1]
            let rightByte = skeletonString[index]
            let leftIsSeparator = caretWordSeparators.contains(leftByte)
            let rightIsSeparator = caretWordSeparators.contains(rightByte)
            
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
        if skeletonString[index] == FC.lf {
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
        // 1) Character slice (indices are character-based and match skeleton indices)
        guard let slice = self[range] else { return nil }
        
        // 2) Detect tabs on skeleton and build output buffer with tab->space (except leading tabs)
        let skel = skeletonString.bytes(in: range) // 1 char == 1 byte ('a' for non-ASCII)
        var buffer: [Character] = []
        buffer.reserveCapacity(slice.count)
        
        var leadingTabsDone = false
        var iSkel = skel.startIndex
        var iChar = slice.startIndex
        while iSkel < skel.endIndex {
            let ch = slice[iChar]
            let isTab = (skel[iSkel] == FC.tab)
            if !leadingTabsDone {
                if isTab {
                    buffer.append(ch)            // keep leading tabs
                } else {
                    leadingTabsDone = true
                    buffer.append(isTab ? " " : ch)
                }
            } else {
                buffer.append(isTab ? " " : ch)  // replace later tabs with space
            }
            slice.formIndex(after: &iChar)
            iSkel &+= 1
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
        let fullString = String(buffer)
        let mas = NSMutableAttributedString(string: fullString, attributes: baseAttrs)
        
        // 5) Fast path: skip coloring entirely when requested (CTLine bootstrap, etc.)
        if withoutColors { return mas }
        
        // 5.5) Ensure parser state is up-to-date before applying colors
        _parser.ensureUpToDate(for: range)
        
        // 6) Apply syntax spans (character-offset based)
        let spans = _parser.attributes(in: range, tabWidth: tabWidth ?? 0)
        guard !spans.isEmpty else { return mas }
        
        @inline(__always)
        func nsRangeClipped(_ span: Range<Int>) -> NSRange? {
            let localLower = max(span.lowerBound - range.lowerBound, 0)
            let localUpper = min(span.upperBound - range.lowerBound, fullString.count)
            guard localUpper > localLower else { return nil }
            let s = fullString.index(fullString.startIndex, offsetBy: localLower)
            let e = fullString.index(fullString.startIndex, offsetBy: localUpper)
            return NSRange(s..<e, in: fullString)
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

    /// 指定された2つの範囲の内容が完全に等しいかを判定する。
    /// [Character]の直接比較で、String生成を行わない。
    func equals(_ rangeA: Range<Int>, _ rangeB: Range<Int>) -> Bool {
        // 範囲の長さが異なる場合は即不一致
        if rangeA.count != rangeB.count {
            return false
        }

        // 空範囲は一致とみなす
        if rangeA.isEmpty {
            return true
        }

        // 範囲外アクセス防止
        if rangeA.lowerBound < 0 || rangeB.lowerBound < 0 ||
           rangeA.upperBound > characters.count || rangeB.upperBound > characters.count {
            log("equals: out of range.", from: self)
            return false
        }

        // [Character]を直接比較
        let len = rangeA.count
        for i in 0..<len {
            if characters[rangeA.lowerBound + i] != characters[rangeB.lowerBound + i] {
                return false
            }
        }

        return true
    }
    
    
    func hash(of range: Range<Int>) -> Int {
        // 範囲チェック
        if range.lowerBound < 0 || range.upperBound > characters.count {
            log("hash(of:): out of range.", from: self)
            return 0
        }
        if range.isEmpty { return 0 }  // 空行は一定値

        var hasher = Hasher()
        var i = range.lowerBound
        // Character は Hashable。コピーせずに combine できる
        while i < range.upperBound {
            hasher.combine(characters[i])
            i += 1
        }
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

        @inline(__always)
        func isSpaceTab(_ b: UInt8) -> Bool { b == FC.space || b == FC.tab }

        let pivot = skeletonString[i]
        guard isSpaceTab(pivot) else { return nil }

        var lo = i
        while lo > 0, isSpaceTab(skeletonString[lo - 1]) { lo -= 1 }

        var hi = i + 1
        while hi < n, isSpaceTab(skeletonString[hi]) { hi += 1 }

        return lo..<hi
    }


    // ひらがな/カタカナ/漢字クラスタ（ーは仮名に結合）
    @inline(__always)
    func japaneseClusterRange(at index: Int) -> Range<Int>? {
        
        let n = count
        if n == 0 { return nil }
        
        let chars = characterSlice
        let base  = chars.startIndex
        
        // 末尾クリックは末尾-1を観察
        var i = max(0, min(index, n))
        if i == n { i = max(0, n - 1) }
        
        let pivot = chars[base + i]
        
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
        while lo > 0, matchesPivotScript(chars[base + lo - 1]) { lo -= 1 }
        
        var hi = i + 1
        while hi < n, matchesPivotScript(chars[base + hi]) { hi += 1 }
        
        return lo..<hi
    }

    // ASCII 識別子（[A-Za-z0-9_]+）。該当しないなら nil を返す。
    @inline(__always)
    func asciiIdentifierRange(at index: Int) -> Range<Int>? {
        let n = count
        if n == 0 { return nil }
        if index < 0 || index > n { return nil }

        let chars = characterSlice
        let base = chars.startIndex

        @inline(__always)
        func isAsciiIdent(_ ch: Character) -> Bool {
            guard ch.unicodeScalars.allSatisfy({ $0.value <= 0x7F }) else { return false }
            if let u = ch.unicodeScalars.first?.value {
                return (0x30...0x39).contains(u) || (0x41...0x5A).contains(u) ||
                       (0x61...0x7A).contains(u) || u == 0x5F
            }
            return false
        }

        var p: Int? = nil

        if index < n, isAsciiIdent(chars[base + index]) {
            p = index
        } else if index > 0, isAsciiIdent(chars[base + index - 1]) {
            p = index - 1
        }
        guard let pos = p else { return nil }

        var lo = pos
        while lo > 0, isAsciiIdent(chars[base + lo - 1]) { lo -= 1 }

        var hi = pos + 1
        while hi < n, isAsciiIdent(chars[base + hi]) { hi += 1 }

        return lo..<hi
    }
    
    // ASCII 記号の連続を返す。
    // 空白・タブ・改行・ASCII識別子以外の ASCII 文字を、記号クラスタとして扱う。
    @inline(__always)
    func asciiSymbolClusterRange(at index: Int) -> Range<Int>? {
        let n = count
        if n == 0 { return nil }
        if index < 0 || index > n { return nil }

        let chars = characterSlice
        let base = chars.startIndex

        @inline(__always)
        func isAsciiIdentifier(_ ch: Character) -> Bool {
            guard ch.unicodeScalars.count == 1,
                  let scalar = ch.unicodeScalars.first,
                  scalar.value <= 0x7F else {
                return false
            }

            let value = scalar.value
            return (0x30...0x39).contains(value) ||
                   (0x41...0x5A).contains(value) ||
                   (0x61...0x7A).contains(value) ||
                   value == 0x5F
        }

        @inline(__always)
        func isAsciiSymbol(_ ch: Character) -> Bool {
            guard ch.unicodeScalars.count == 1,
                  let scalar = ch.unicodeScalars.first,
                  scalar.value <= 0x7F else {
                return false
            }

            let value = UInt8(scalar.value)

            if value == FC.space || value == FC.tab || value == FC.lf {
                return false
            }

            if isAsciiIdentifier(ch) {
                return false
            }

            return true
        }

        var pivotIndex: Int? = nil

        if index < n, isAsciiSymbol(chars[base + index]) {
            pivotIndex = index
        } else if index > 0, isAsciiSymbol(chars[base + index - 1]) {
            pivotIndex = index - 1
        }

        guard let pivotIndex else { return nil }

        var lowerBound = pivotIndex
        while lowerBound > 0, isAsciiSymbol(chars[base + lowerBound - 1]) {
            lowerBound -= 1
        }

        var upperBound = pivotIndex + 1
        while upperBound < n, isAsciiSymbol(chars[base + upperBound]) {
            upperBound += 1
        }

        return lowerBound..<upperBound
    }
    
}


