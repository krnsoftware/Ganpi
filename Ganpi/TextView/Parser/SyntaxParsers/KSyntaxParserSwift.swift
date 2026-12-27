//
//  KSyntaxParserSwift.swift
//  Ganpi
//

import AppKit

final class KSyntaxParserSwift: KSyntaxParser {

    // MARK: - 行末状態

    private enum KFrame: Equatable {
        case blockComment(depth: Int)
        case string(hashCount: Int, multiline: Bool)
        case interpolation(parenDepth: Int)
        case multilineRegex(hashCount: Int)
    }

    private typealias KEndState = [KFrame]

    // nil は未確定の行。キャッシュは解析済みの連続した範囲だけ保持する。
    private var _lineStates: [KEndState?] = []
    private var _knownLineCount: Int? = nil
    private var _dirtyRange: Range<Int>? = nil

    private let _expressionPrefixWords = [
        "return", "throw", "yield", "case", "in", "try", "await"
    ]
    private let _identifierBytes = Array(UInt8(0x41)...UInt8(0x5A))
        + Array(UInt8(0x61)...UInt8(0x7A)) + Array(UInt8(0x30)...UInt8(0x39)) + [FC.underscore]
    private let _spaceBytes = [FC.space, FC.tab]
    private let _binaryDigitBytes: [UInt8] = [0x30, 0x31, FC.underscore]
    private let _octalDigitBytes = Array(UInt8(0x30)...UInt8(0x37)) + [FC.underscore]
    private let _decimalDigitBytes = Array(UInt8(0x30)...UInt8(0x39)) + [FC.underscore]
    private let _hexDigitBytes = Array(UInt8(0x30)...UInt8(0x39))
        + Array(UInt8(0x41)...UInt8(0x46)) + Array(UInt8(0x61)...UInt8(0x66)) + [FC.underscore]
    // 従来どおり、キーワード辞書の照合対象はASCIIのみ。
    private lazy var _keywordTexts = keywords.filter { $0.allSatisfy { $0 < 0x80 } }
        .map { String(decoding: $0, as: UTF8.self) }

    init(storage: KTextStorageReadable) {
        super.init(storage: storage, type: .swift)
    }

    override var lineCommentPrefix: String? { "//" }

    // MARK: - 差分解析

    override func noteEdit(oldRange: Range<Int>, newCount: Int) {
        super.noteEdit(oldRange: oldRange, newCount: newCount)

        let newLineCount = storage.hardLineCount
        let oldLineCount = _knownLineCount ?? newLineCount
        _knownLineCount = newLineCount

        let editedLine = storage.lineIndex(at: min(oldRange.lowerBound, storage.count))
        let editedBlock = editedLine / _structureBlockSize
        if editedBlock < _structureBlocks.count {
            _structureBlocks.removeSubrange(editedBlock..<_structureBlocks.count)
        }

        guard !_lineStates.isEmpty else { return }

        // 置換後の行範囲と行数差分から、置換前の行範囲を求める。
        let start = min(oldRange.lowerBound, storage.count)
        let end = min(start + newCount, storage.count)
        let firstLine = storage.lineIndex(at: start)
        let newLastLine = storage.lineIndex(at: end)
        let delta = newLineCount - oldLineCount
        let oldLastLine = newLastLine - delta

        // 未解析の範囲だけに及ぶ変更なら、キャッシュはそのままでよい。
        guard firstLine < _lineStates.count else { return }

        guard oldLastLine >= firstLine, oldLastLine < oldLineCount else {
            _lineStates.removeAll(keepingCapacity: true)
            _dirtyRange = nil
            return
        }

        let previousDirty = _dirtyRange
        let oldEnd = oldLastLine + 1
        let newEnd = newLastLine + 1

        if oldEnd >= _lineStates.count {
            // キャッシュ末尾に及ぶ変更。必要になった時点で再解析する。
            _lineStates.removeSubrange(firstLine..<_lineStates.count)
            if let dirty = previousDirty, dirty.lowerBound < firstLine {
                _dirtyRange = dirty.lowerBound..<min(dirty.upperBound, firstLine)
            } else {
                _dirtyRange = nil
            }
            return
        }

        // 変更されていない後続行のキャッシュを残し、行番号だけを調整する。
        _lineStates.replaceSubrange(firstLine..<oldEnd,
                                    with: Array<KEndState?>(repeating: nil,
                                                           count: newEnd - firstLine))

        var dirtyStart = firstLine
        var dirtyEnd = newEnd
        if let dirty = previousDirty {
            dirtyStart = min(dirtyStart, dirty.lowerBound)
            // 前回の未処理範囲が置換箇所より後ろなら、行番号を移動する。
            let adjustedEnd = dirty.upperBound > oldEnd
                ? dirty.upperBound + delta : dirty.upperBound
            dirtyEnd = max(dirtyEnd, min(adjustedEnd, _lineStates.count))
        }
        _dirtyRange = dirtyStart..<dirtyEnd
    }

    override func ensureUpToDate(for range: Range<Int>) {
        let lineCount = storage.hardLineCount
        // 基底クラスの編集通知は補完にも使われる。Swift の行キャッシュは独立して管理する。
        _ = consumeRescanPlan(for: range)

        if let known = _knownLineCount, known != lineCount {
            _lineStates.removeAll(keepingCapacity: true)
            _dirtyRange = nil
        }
        _knownLineCount = lineCount

        let requestedIndex = min(range.isEmpty ? range.lowerBound : range.upperBound - 1,
                                 storage.count)
        let requestedLine = storage.lineIndex(at: requestedIndex)

        if let dirty = _dirtyRange {
            var state: KEndState = dirty.lowerBound == 0
                ? [] : (_lineStates[dirty.lowerBound - 1] ?? [])

            for line in dirty.lowerBound..<_lineStates.count {
                let oldState = _lineStates[line]
                state = parseLine(lineRange: storage.lineRange(atLineIndex: line),
                                  startState: state,
                                  isFirstLine: line == 0,
                                  emit: nil)
                _lineStates[line] = state

                // 変更範囲を通過し、行末状態が収束したら終了する。
                if line >= dirty.upperBound - 1, oldState == state { break }
            }
            _dirtyRange = nil
        }

        // 初回や未解析の範囲への移動時は、必要な行まで解析する。
        if requestedLine >= _lineStates.count {
            var state: KEndState = _lineStates.last.flatMap { $0 } ?? []
            for line in _lineStates.count...requestedLine {
                state = parseLine(lineRange: storage.lineRange(atLineIndex: line),
                                  startState: state,
                                  isFirstLine: line == 0,
                                  emit: nil)
                _lineStates.append(state)
            }
        }
    }

    // MARK: - 着色

    override func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] {
        guard !range.isEmpty else { return [] }
        ensureUpToDate(for: range)

        let line = storage.lineIndex(at: range.lowerBound)
        let lineRange = storage.lineRange(atLineIndex: line)
        let state: KEndState = line == 0 ? [] : (_lineStates[line - 1] ?? [])
        var spans: [KAttributedSpan] = []

        _ = parseLine(lineRange: lineRange,
                      startState: state,
                      isFirstLine: line == 0) { tokenRange, role in
            let lower = max(range.lowerBound, tokenRange.lowerBound)
            let upper = min(range.upperBound, tokenRange.upperBound)
            if lower < upper {
                spans.append(self.makeSpan(range: lower..<upper, role: role))
            }
        }
        return spans
    }

    // MARK: - 単語範囲と補完

    // バッククォートは単語範囲に含めない。
    private static func isWordPrefix(_ byte: UInt8?) -> Bool {
        byte == FC.at || byte == FC.numeric || byte == FC.dollar
    }

    private static func isWordStart(_ byte: UInt8, prefix: UInt8?) -> Bool {
        prefix == FC.dollar ? byte.isIdentPartAZ09_ : byte.isIdentStartAZ_
    }

    private func isNonASCII(at index: Int) -> Bool {
        guard index >= 0, index < storage.count else { return false }
        return storage.skip(in: index..<(index + 1), allowed: [],
                            includeNonASCII: true, direction: .forward)?.isEmpty == false
    }

    private func isIdentifierStart(at index: Int) -> Bool {
        if let byte = storage.ascii(at: index) { return byte.isIdentStartAZ_ }
        return isNonASCII(at: index)
    }

    private func isIdentifierPart(at index: Int) -> Bool {
        if let byte = storage.ascii(at: index) { return byte.isIdentPartAZ09_ }
        return isNonASCII(at: index)
    }

    private func skipIdentifier(from start: Int, to end: Int) -> Int {
        storage.skip(in: start..<end, allowed: _identifierBytes,
                     includeNonASCII: true, direction: .forward)?.upperBound ?? start
    }

    private func skipASCII(from start: Int, to end: Int, allowed: [UInt8]) -> Int {
        storage.skip(in: start..<end, allowed: allowed,
                     includeNonASCII: false, direction: .forward)?.upperBound ?? start
    }

    private func matchesKeyword(in range: Range<Int>) -> Bool {
        var lo = 0
        var hi = _keywordTexts.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            guard let order = storage.compare(range, with: _keywordTexts[mid]) else { return false }
            if order == 0 { return true }
            if order < 0 { hi = mid } else { lo = mid + 1 }
        }
        return false
    }

    override func wordRange(at index: Int) -> Range<Int>? {
        let count = storage.count
        guard index >= 0, index <= count, count > 0 else { return nil }

        func containing(_ position: Int) -> Range<Int>? {
            guard position >= 0, position < count else { return nil }
            var left = position
            if !Self.isWordPrefix(storage.ascii(at: position)) {
                guard isIdentifierPart(at: position) else { return nil }
                left = storage.skip(in: 0..<position, allowed: _identifierBytes,
                                    includeNonASCII: true, direction: .backward)?.lowerBound ?? position
                if left > 0, Self.isWordPrefix(storage.ascii(at: left - 1)) { left -= 1 }
            }

            let byte = storage.ascii(at: left)
            let prefix = Self.isWordPrefix(byte) ? byte : nil
            let coreStart = prefix == nil ? left : left + 1
            guard coreStart < count,
                  (prefix == FC.dollar ? isIdentifierPart(at: coreStart)
                                       : isIdentifierStart(at: coreStart)) else { return nil }
            return left..<skipIdentifier(from: coreStart + 1, to: count)
        }

        // 文字位置を優先し、単語の直後（文書末尾を含む）では直前を参照する。
        return containing(index) ?? containing(index - 1)
    }

    override var completionNeedsOriginalCharacters: Bool { true }

    // 非ASCII文字を a に置換した skeleton から補完語を作らない。
    // Unicode 識別子の選択範囲は近似的に扱うが、補完は当面 ASCII に限定する。
    private static func isASCII(_ characters: ArraySlice<Character>) -> Bool {
        characters.allSatisfy { character in
            character.unicodeScalars.count == 1
                && (character.unicodeScalars.first?.value ?? 128) < 128
        }
    }

    override func completionPrefixBytes(in range: Range<Int>) -> [UInt8]? {
        guard let original = storage[range], Self.isASCII(original) else { return nil }
        return super.completionPrefixBytes(in: range)
    }

    // バックグラウンドで実行される。storage には触れず、不変のスナップショットだけを参照する。
    override func buildCompletionCatalog(bytes: [UInt8],
                                         minWordLength: Int,
                                         maxWordLength: Int,
                                         originalCharacters: ArraySlice<Character>?) -> [[UInt8]] {
        guard let originalCharacters, originalCharacters.count == bytes.count else { return [] }
        let base = originalCharacters.startIndex
        var catalog: Set<[UInt8]> = []
        var i = 0

        while i < bytes.count {
            let start = i
            let byte = bytes[i]
            let prefix = Self.isWordPrefix(byte) ? byte : nil
            let coreStart = prefix == nil ? i : i + 1

            // 数値から始まる英数字列もまとめて飛ばす（16進数などを単語にしない）。
            guard coreStart < bytes.count, bytes[coreStart].isIdentPartAZ09_ else {
                i += 1
                continue
            }
            i = coreStart + 1
            while i < bytes.count, bytes[i].isIdentPartAZ09_ { i += 1 }

            let length = i - start
            guard Self.isWordStart(bytes[coreStart], prefix: prefix),
                  length >= minWordLength, length <= maxWordLength,
                  Self.isASCII(originalCharacters[(base + start)..<(base + i)]) else { continue }
            catalog.insert(Array(bytes[start..<i]))
        }

        return catalog.sorted { $0.lexicographicallyPrecedes($1) }
    }

    // MARK: - アウトライン・コンテキスト

    private enum KStructureToken: Equatable {
        case word, escapedWord, symbol, attribute, directive, literal, lineComment
    }

    private enum KDeclarationKind: Equatable {
        case container, extensionType, function, initializer, deinitializer, subscriptDecl

        var isContainer: Bool { self == .container || self == .extensionType }
    }

    private struct KPendingDeclaration {
        let kind: KDeclarationKind
        let keywordRange: Range<Int>
        let isSingleton: Bool
        var nameRange: Range<Int>? = nil
        var nameFinished = false
        var operatorName = false
        var needsExtensionComponent = false
        var continuesHeader = false
    }

    private struct KContext: Equatable {
        var outer: Range<Int>? = nil
        var inner: Range<Int>? = nil
    }

    private struct KBrace {
        let context: KContext
        let level: Int
        let parenDepth: Int
        let bracketDepth: Int
        let suspendedDeclaration: KPendingDeclaration?
    }

    private struct KStructureState {
        var lexical: KEndState = []
        var context = KContext()
        var braces: [KBrace] = []
        var level = 0
        var parenDepth = 0
        var bracketDepth = 0
        var pending: KPendingDeclaration? = nil
        var hasPrefix = false
        var isSingleton = false
        var prefixParenBase: Int? = nil

        var atBase: Bool {
            parenDepth == (braces.last?.parenDepth ?? 0)
                && bracketDepth == (braces.last?.bracketDepth ?? 0)
        }
    }

    private struct KContextChange {
        let index: Int
        let context: KContext
    }

    private struct KStructureBlock {
        let initialContext: KContext
        let endState: KStructureState
        let items: [KOutlineItem]
        let changes: [KContextChange]
    }

    // 着色用キャッシュとは独立して、必要な区画まで構造を解析する。
    // カーソル移動で全文を再走査しない。編集時は該当区画以降を破棄する。
    private let _structureBlockSize = 128
    private var _structureBlocks: [KStructureBlock] = []

    private let _declarationModifiers: Set<String> = [
        "public", "private", "fileprivate", "internal", "package", "open",
        "final", "static", "override", "required", "convenience", "dynamic",
        "mutating", "nonmutating", "nonisolated", "isolated", "distributed",
        "indirect", "prefix", "postfix", "infix", "optional", "lazy", "weak",
        "unowned", "borrowing", "consuming", "sending", "async"
    ]

    override func outline(in range: Range<Int>?) -> [KOutlineItem] {
        let count = storage.count
        guard count > 0 else { return [] }
        if let range, range.isEmpty { return [] }
        // 名前が複数行にまたがる場合も拾えるよう全文の構造を確定する。
        ensureStructure(through: storage.hardLineCount - 1)
        return _structureBlocks.flatMap { block in
            guard let range else { return block.items }
            return block.items.filter { $0.nameRange.overlaps(range) }
        }
    }

    override func currentContext(at index: Int) -> (outer: String?, inner: String?) {
        guard index >= 0, index <= storage.count, storage.count > 0 else { return (nil, nil) }
        let line = storage.lineIndex(at: index)
        ensureStructure(through: line)
        let block = _structureBlocks[line / _structureBlockSize]
        // 直前のコンテキスト変更を二分探索する。
        var lo = 0
        var hi = block.changes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if block.changes[mid].index <= index { lo = mid + 1 }
            else { hi = mid }
        }
        let context = lo == 0 ? block.initialContext : block.changes[lo - 1].context
        let outer = context.outer.flatMap { storage[$0].map { String($0) } }
        let inner = context.inner.flatMap { storage[$0].map { String($0) } }
        // ステータスバーは outer と inner をそのまま連結する。
        return (outer, inner.map { (outer == nil ? "" : ".") + $0 + "()" })
    }

    private func ensureStructure(through line: Int) {
        let targetBlock = line / _structureBlockSize
        guard targetBlock >= _structureBlocks.count else { return }
        let lineCount = storage.hardLineCount
        var state = _structureBlocks.last?.endState ?? KStructureState()

        while _structureBlocks.count <= targetBlock {
            let firstLine = _structureBlocks.count * _structureBlockSize
            let lastLine = min(firstLine + _structureBlockSize, lineCount)
            let initialContext = state.context
            var items: [KOutlineItem] = []
            var changes: [KContextChange] = []
            for lineIndex in firstLine..<lastLine {
                scanStructureLine(lineRange: storage.lineRange(atLineIndex: lineIndex),
                                  isFirstLine: lineIndex == 0, state: &state,
                                  items: &items, changes: &changes)
            }
            _structureBlocks.append(KStructureBlock(initialContext: initialContext, endState: state,
                                                     items: items, changes: changes))
        }
    }

    private func declarationContext(_ declaration: KPendingDeclaration, parent: KContext) -> KContext {
        if declaration.kind.isContainer {
            return KContext(outer: declaration.nameRange, inner: nil)
        }
        return KContext(outer: parent.outer, inner: declaration.nameRange)
    }

    private func isStructureOperator(_ byte: UInt8?) -> Bool {
        // ASCII 演算子。Unicode 演算子は従来どおり識別子に近似する。
        switch byte {
        case 0x2F, 0x3D, 0x2D, 0x2B, 0x21, 0x2A, 0x25, 0x3C, 0x3E,
             0x26, 0x7C, 0x5E, 0x7E, 0x3F, 0x2E: return true
        default: return false
        }
    }

    private func markNameRange(comment: Range<Int>, line: Range<Int>) -> Range<Int>? {
        guard skipASCII(from: line.lowerBound, to: comment.lowerBound,
                        allowed: _spaceBytes) == comment.lowerBound else { return nil }
        var start = skipASCII(from: comment.lowerBound + 2, to: comment.upperBound,
                              allowed: _spaceBytes)
        let end = comment.upperBound
        guard 5 <= end - start,
              storage.compare(start..<(start + 5), with: "MARK:") == 0 else { return nil }
        start = skipASCII(from: start + 5, to: end, allowed: _spaceBytes)
        if start < end, storage.ascii(at: start) == FC.minus {
            start = skipASCII(from: start + 1, to: end, allowed: _spaceBytes)
        }
        let trimmedEnd = storage.skip(in: start..<end, allowed: _spaceBytes,
                                      includeNonASCII: false, direction: .backward)?.lowerBound ?? end
        return start < trimmedEnd ? start..<trimmedEnd : nil
    }

    private func scanStructureLine(lineRange: Range<Int>, isFirstLine: Bool,
                                   state: inout KStructureState,
                                   items: inout [KOutlineItem], changes: inout [KContextChange]) {
        var firstCode = true
        var declarationStart = state.atBase && state.prefixParenBase == nil
        var skipDirective = false
        var shownContext = state.context

        func show(_ context: KContext, at index: Int) {
            guard shownContext != context else { return }
            shownContext = context
            if changes.last?.index == index {
                changes[changes.count - 1] = KContextChange(index: index, context: context)
            } else {
                changes.append(KContextChange(index: index, context: context))
            }
        }

        func clearPrefix() {
            state.hasPrefix = false
            state.isSingleton = false
            state.prefixParenBase = nil
        }

        func finishName() {
            guard var declaration = state.pending, !declaration.nameFinished,
                  let name = declaration.nameRange, !declaration.needsExtensionComponent else { return }
            declaration.nameFinished = true
            state.pending = declaration
            items.append(KOutlineItem(kind: declaration.kind.isContainer ? .class : .method,
                                      nameRange: name, level: state.level,
                                      isSingleton: declaration.isSingleton))
            show(declarationContext(declaration, parent: state.context), at: name.lowerBound)
        }

        func discardPending(at index: Int) {
            state.pending = nil
            show(state.context, at: index)
        }

        func wordText(_ range: Range<Int>) -> String? {
            guard range.count <= 20 else { return nil }
            let word = storage.string(in: range)
            return word.utf8.allSatisfy { $0 < 0x80 } ? word : nil
        }

        func isHeaderContinuation(_ token: KStructureToken, _ range: Range<Int>, _ word: String?) -> Bool {
            if let word, ["where", "async", "throws", "rethrows", "sending", "nonisolated"].contains(word) {
                return true
            }
            if case .symbol = token {
                switch storage.ascii(at: range.lowerBound) {
                case FC.leftBrace, FC.leftParen, FC.colon, FC.comma, FC.minus,
                     FC.question, FC.exclamation, 0x3C, 0x3E, 0x26, FC.period: return true
                default: break
                }
            }
            return false
        }

        func tokenHandler(_ range: Range<Int>, _ token: KStructureToken) {
            guard !skipDirective else { return }
            let start = range.lowerBound
            let byte = storage.ascii(at: start)
            if case .lineComment = token {
                if let name = markNameRange(comment: range, line: lineRange) {
                    items.append(KOutlineItem(kind: .heading, nameRange: name,
                                              level: state.level + 1, isSingleton: false))
                }
                return
            }
            // 字句解析器が認識した通常コードだけがここに来る。
            let needsWord = firstCode || declarationStart || state.pending != nil || token == .directive
            let word: String? = needsWord && (token == .word || token == .directive) ? wordText(range) : nil
            if firstCode, token == .directive,
               let word, ["#if", "#elseif", "#else", "#endif", "#sourceLocation"].contains(word) {
                skipDirective = true
                return
            }
            let wasFirst = firstCode
            firstCode = false

            if var declaration = state.pending {
                if declaration.nameFinished, wasFirst, state.atBase {
                    // 本体のない protocol 要件などを次の独立した文へ持ち越さない。
                    let startsNewDeclaration = token == .attribute
                        || (word.map { _declarationModifiers.contains($0) ||
                            ["class", "struct", "enum", "protocol", "actor", "extension", "func",
                             "init", "deinit", "subscript", "var", "let", "typealias", "associatedtype"].contains($0) } ?? false)
                    let continuation = isHeaderContinuation(token, range, word)
                    if !continuation && (startsNewDeclaration || !declaration.continuesHeader) {
                        discardPending(at: start)
                    } else {
                        declarationStart = false
                        show(declarationContext(declaration, parent: state.context), at: start)
                    }
                } else if declaration.nameFinished, wasFirst {
                    // 複数行の引数リストも同じ宣言のヘッダとして表示する。
                    show(declarationContext(declaration, parent: state.context), at: start)
                }
                if state.pending != nil, !declaration.nameFinished {
                    if declaration.kind == .container, declaration.nameRange == nil,
                       wordText(declaration.keywordRange) == "class", let word,
                       word == "func" || word == "var" || word == "subscript" || _declarationModifiers.contains(word) {
                        // class func / class var の class は型宣言ではなく修飾子。
                        state.pending = nil
                        state.hasPrefix = true
                        state.isSingleton = true
                        declarationStart = true
                    } else if declaration.nameRange == nil {
                        if token == .word || token == .escapedWord {
                            // 不完全な宣言の直後に別の宣言が来た場合は後者を優先する。
                            if wasFirst, token == .word, let word,
                               ["class", "struct", "enum", "protocol", "extension", "func",
                                "init", "deinit", "subscript", "let", "var"].contains(word) {
                                state.pending = nil
                                declarationStart = wasFirst
                            } else {
                                declaration.nameRange = token == .escapedWord
                                    ? (start + 1)..<(range.upperBound - 1) : range
                                state.pending = declaration
                                declarationStart = false
                                return
                            }
                        } else if declaration.kind == .function, token == .symbol, isStructureOperator(byte) {
                            declaration.nameRange = range
                            declaration.operatorName = true
                            state.pending = declaration
                            declarationStart = false
                            return
                        } else {
                            discardPending(at: start)
                        }
                    } else if let name = declaration.nameRange {
                        if declaration.operatorName, token == .symbol, isStructureOperator(byte),
                           name.upperBound == start {
                            declaration.nameRange = name.lowerBound..<range.upperBound
                            state.pending = declaration
                            return
                        }
                        if declaration.kind == .extensionType {
                            if declaration.needsExtensionComponent, token == .word {
                                declaration.nameRange = name.lowerBound..<range.upperBound
                                declaration.needsExtensionComponent = false
                                state.pending = declaration
                                return
                            }
                            if !declaration.needsExtensionComponent, token == .symbol, byte == FC.period,
                               name.upperBound == start {
                                declaration.needsExtensionComponent = true
                                state.pending = declaration
                                return
                            }
                            if declaration.needsExtensionComponent {
                                declaration.needsExtensionComponent = false
                                state.pending = declaration
                            }
                        }
                        finishName()
                    }
                }
            }

            if token == .symbol {
                switch byte {
                case FC.leftBrace:
                    // シグネチャ内のデフォルト引数クロージャは本体ではない。
                    let body = state.atBase ? state.pending.flatMap { $0.nameFinished ? $0 : nil } : nil
                    let suspended = state.atBase ? nil : state.pending
                    state.braces.append(KBrace(context: state.context, level: state.level,
                                                parenDepth: state.parenDepth, bracketDepth: state.bracketDepth,
                                                suspendedDeclaration: suspended))
                    if let body {
                        state.context = declarationContext(body, parent: state.context)
                        state.level += 1
                    }
                    state.pending = nil
                    clearPrefix()
                    declarationStart = true
                    show(state.context, at: range.upperBound)
                    return
                case 0x7D: // }
                    discardPending(at: start)
                    if let brace = state.braces.popLast() {
                        state.context = brace.context
                        state.level = brace.level
                        state.parenDepth = brace.parenDepth
                        state.bracketDepth = brace.bracketDepth
                        state.pending = brace.suspendedDeclaration
                    } else {
                        state.context = KContext()
                        state.level = 0
                        state.parenDepth = 0
                        state.bracketDepth = 0
                    }
                    clearPrefix()
                    declarationStart = state.atBase
                    show(state.pending.flatMap { $0.nameFinished ? declarationContext($0, parent: state.context) : nil }
                         ?? state.context, at: range.upperBound)
                    return
                case FC.leftParen:
                    if declarationStart, state.hasPrefix { state.prefixParenBase = state.parenDepth }
                    state.parenDepth += 1
                    declarationStart = false
                case FC.rightParen:
                    state.parenDepth = max(state.braces.last?.parenDepth ?? 0, state.parenDepth - 1)
                    if let base = state.prefixParenBase, state.parenDepth == base {
                        state.prefixParenBase = nil
                        declarationStart = state.atBase
                    }
                case FC.leftBracket:
                    state.bracketDepth += 1
                    declarationStart = false
                case FC.rightBracket:
                    state.bracketDepth = max(state.braces.last?.bracketDepth ?? 0, state.bracketDepth - 1)
                case FC.semicolon:
                    if state.atBase {
                        discardPending(at: start)
                        clearPrefix()
                        declarationStart = true
                        return
                    }
                default:
                    if state.prefixParenBase == nil { declarationStart = false; clearPrefix() }
                }
                if var pending = state.pending, pending.nameFinished {
                    pending.continuesHeader = byte.map { [FC.comma, FC.colon, FC.minus, FC.equals, 0x26, 0x3C].contains($0) } == true
                        || (byte == 0x3E && start > lineRange.lowerBound && storage.ascii(at: start - 1) == FC.minus)
                    state.pending = pending
                }
                return
            }

            if var pending = state.pending, pending.nameFinished {
                pending.continuesHeader = word == "where"
                state.pending = pending
                declarationStart = false
                return
            }
            guard declarationStart, state.atBase, state.prefixParenBase == nil else { return }
            if token == .attribute {
                state.hasPrefix = true
                return
            }
            if let word, _declarationModifiers.contains(word) {
                state.hasPrefix = true
                if word == "static" { state.isSingleton = true }
                return
            }
            let kind: KDeclarationKind?
            switch word {
            case "class", "struct", "enum", "protocol", "actor": kind = .container
            case "extension": kind = .extensionType
            case "func": kind = .function
            case "init": kind = .initializer
            case "deinit": kind = .deinitializer
            case "subscript": kind = .subscriptDecl
            default: kind = nil
            }
            if let kind {
                let singleton = !kind.isContainer && state.isSingleton
                state.pending = KPendingDeclaration(kind: kind, keywordRange: range, isSingleton: singleton)
                if kind == .initializer || kind == .deinitializer || kind == .subscriptDecl {
                    state.pending?.nameRange = range
                    finishName()
                }
            }
            clearPrefix()
            declarationStart = false
        }

        let lexical = state.lexical
        let endState = parseLine(lineRange: lineRange,
                                 startState: lexical, isFirstLine: isFirstLine,
                                 emitsStructure: true, structureEmit: tokenHandler, emit: nil)
        state.lexical = endState
        // 名前の直後で行が終わってもアウトラインに登録する。
        if state.pending?.needsExtensionComponent == true { state.pending?.needsExtensionComponent = false }
        finishName()
        // 本体に入っていない宣言の表示は、次の行まで無条件には持ち越さない。
        if lineRange.upperBound < storage.count {
            show(state.context, at: lineRange.upperBound + 1)
        }
    }

    // MARK: - 数値リテラル

    // 符号は演算子として扱う。小数点・指数部は成立する場合だけ取り込む。
    private func scanNumber(from start: Int, end: Int) -> Int {
        @inline(__always)
        func isDigit(_ byte: UInt8?, radix: Int) -> Bool {
            guard let byte else { return false }
            if byte >= 0x30, byte <= 0x39 { return Int(byte - 0x30) < radix }
            if radix == 16 {
                return (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
            }
            return false
        }

        func scanDigits(from index: Int, radix: Int) -> Int {
            guard index < end, isDigit(storage.ascii(at: index), radix: radix) else { return index }
            let allowed: [UInt8]
            switch radix {
            case 2: allowed = _binaryDigitBytes
            case 8: allowed = _octalDigitBytes
            case 16: allowed = _hexDigitBytes
            default: allowed = _decimalDigitBytes
            }
            return skipASCII(from: index + 1, to: end, allowed: allowed)
        }

        func scanExponent(at index: Int, lower: UInt8, upper: UInt8) -> Int? {
            guard index < end, storage.ascii(at: index) == lower || storage.ascii(at: index) == upper else { return nil }
            var j = index + 1
            if j < end, storage.ascii(at: j) == FC.plus || storage.ascii(at: j) == FC.minus { j += 1 }
            let digitEnd = scanDigits(from: j, radix: 10)
            return digitEnd > j ? digitEnd : nil
        }

        // 2/8/16進数。未入力の数字を待つ編集中の接頭辞も着色する。
        if storage.ascii(at: start) == 0x30, start + 1 < end {
            let radix: Int
            switch storage.ascii(at: start + 1) {
            case 0x62: radix = 2  // b
            case 0x6F: radix = 8  // o
            case 0x78: radix = 16 // x
            default: radix = 10
            }
            if radix != 10 {
                let digitStart = start + 2
                let integerEnd = scanDigits(from: digitStart, radix: radix)
                guard radix == 16, integerEnd > digitStart else { return integerEnd }

                // 16進小数は p/P の指数部が必要。メンバーアクセスのドットと区別する。
                var fractionEnd = integerEnd
                if integerEnd + 1 < end, storage.ascii(at: integerEnd) == FC.period {
                    let scanned = scanDigits(from: integerEnd + 1, radix: 16)
                    if scanned > integerEnd + 1 { fractionEnd = scanned }
                }
                if let exponentEnd = scanExponent(at: fractionEnd, lower: 0x70, upper: 0x50) {
                    return exponentEnd
                }
                return integerEnd
            }
        }

        var i = scanDigits(from: start, radix: 10)
        // タプルの .0.1 のような連続メンバー参照を浮動小数点数としない。
        let followsDot = start > 0 && storage.ascii(at: start - 1) == FC.period
            && (start < 2 || storage.ascii(at: start - 2) != FC.period)
        if !followsDot, i + 1 < end, storage.ascii(at: i) == FC.period {
            let fractionEnd = scanDigits(from: i + 1, radix: 10)
            if fractionEnd > i + 1 { i = fractionEnd }
        }
        if !followsDot, let exponentEnd = scanExponent(at: i, lower: 0x65, upper: 0x45) {
            i = exponentEnd
        }
        return i
    }

    // MARK: - 正規表現リテラル

    @inline(__always)
    private func isHorizontalSpace(_ byte: UInt8?) -> Bool {
        byte == FC.space || byte == FC.tab
    }

    // 通常の /.../ は式の開始位置だけで試す。
    // 正規表現の文法そのものは検証せず、除算との識別に必要な条件に絞る。
    private func scanBareRegex(from start: Int, end: Int) -> Int? {
        guard start + 1 < end, !isHorizontalSpace(storage.ascii(at: start + 1)),
              storage.ascii(at: start + 1) != FC.slash, storage.ascii(at: start + 1) != FC.asterisk else { return nil }

        var i = start + 1
        var classDepth = 0
        var parenDepth = 0
        var trailingUnescapedSpace = false
        while i < end {
            // 通常文字はまとめて飛ばし、括弧・空白・エスケープだけ確認する。
            guard let hit = storage.scan(in: i..<end,
                                         targets: [FC.backSlash, FC.slash, FC.leftBracket, FC.rightBracket,
                                                   FC.leftParen, FC.rightParen, FC.space, FC.tab],
                                         escape: nil) else { return nil }
            if hit.index > i { trailingUnescapedSpace = false }
            i = hit.index
            let byte = hit.ascii
            if byte == FC.backSlash {
                guard i + 1 < end else { return nil }
                i += 2
                trailingUnescapedSpace = false
                continue
            }
            // Swift では文字クラスの中でも通常形式の / はエスケープが必要。
            if byte == FC.slash {
                guard classDepth == 0, parenDepth == 0,
                      !trailingUnescapedSpace else { return nil }
                // 閉じ / に識別子が直結する場合は独自演算子の可能性を優先する。
                if i + 1 < end, isIdentifierPart(at: i + 1) { return nil }
                return i + 1
            }
            if byte == FC.leftBracket {
                classDepth += 1
            } else if byte == FC.rightBracket, classDepth > 0 {
                classDepth -= 1
            } else if classDepth == 0 {
                if byte == FC.leftParen { parenDepth += 1 }
                if byte == FC.rightParen {
                    guard parenDepth > 0 else { return nil }
                    parenDepth -= 1
                }
            }
            trailingUnescapedSpace = isHorizontalSpace(byte)
            i += 1
        }
        return nil
    }

    // 拡張デリミタ形式では # の個数まで一致する /# が終端。
    // 文字クラス内でもデリミタの規則は変わらない。\ は通常の正規表現エスケープ。
    private func scanExtendedRegex(from start: Int, end: Int, hashCount: Int) -> Int? {
        var i = start
        while let hit = storage.scan(in: i..<end, targets: [FC.slash], escape: FC.backSlash) {
            i = hit.index + 1
            if hashCount <= end - i,
               skipASCII(from: i, to: i + hashCount, allowed: [FC.numeric]) == i + hashCount {
                return i + hashCount
            }
        }
        return nil
    }

    // MARK: - 字句解析

    // 状態更新と着色で同じ解析処理を使用する。
    // 文字列補間の区切りは文字列色、補間式内部は通常コードと同じ色を使用する。
    private func parseLine(lineRange: Range<Int>,
                           startState: KEndState,
                           isFirstLine: Bool,
                           emitsStructure: Bool = false,
                           structureEmit: (Range<Int>, KStructureToken) -> Void = { _, _ in },
                           emit: ((Range<Int>, KFunctionalColor) -> Void)?) -> KEndState {
        let end = lineRange.upperBound
        var i = lineRange.lowerBound
        var state = startState
        // 物理行の先頭では式の開始を許す。直前のトークンで保守的に更新する。
        var expectsExpression = true

        // 連続した同色の範囲をまとめ、長い文字列でも span を細分化しない。
        var pending: (range: Range<Int>, role: KFunctionalColor)? = nil
        func flush() {
            if let p = pending { emit?(p.range, p.role) }
            pending = nil
        }
        func paint(_ range: Range<Int>, role: KFunctionalColor? = nil) {
            guard emit != nil, !range.isEmpty else { return }
            // 呼び出し側で決定した色をそのまま使用する。
            guard let effectiveRole = role else {
                flush()
                return
            }
            if let p = pending, p.role == effectiveRole, p.range.upperBound == range.lowerBound {
                pending = (p.range.lowerBound..<range.upperBound, effectiveRole)
            } else {
                flush()
                pending = (range, effectiveRole)
            }
        }
        defer { flush() }

        @inline(__always)
        func has(_ byte: UInt8, at index: Int) -> Bool {
            index < end && storage.ascii(at: index) == byte
        }

        func matchingHashes(at index: Int, count: Int) -> Bool {
            guard count <= end - index else { return false }
            if count == 0 { return true }
            return skipASCII(from: index, to: index + count, allowed: [FC.numeric]) == index + count
        }

        func quoteCount(at index: Int) -> Int {
            guard has(FC.doubleQuote, at: index) else { return 0 }
            return has(FC.doubleQuote, at: index + 1) && has(FC.doubleQuote, at: index + 2) ? 3 : 1
        }

        while i < end {
            let start = i
            let b = storage.ascii(at: i)

            switch state.last {
            case .blockComment(let initialDepth):
                var depth = initialDepth
                while i < end {
                    guard let hit = storage.scan(in: i..<end, targets: [FC.slash, FC.asterisk],
                                                 escape: nil) else { i = end; break }
                    i = hit.index
                    if hit.ascii == FC.slash, has(FC.asterisk, at: i + 1) {
                        depth += 1
                        i += 2
                    } else if hit.ascii == FC.asterisk, has(FC.slash, at: i + 1) {
                        depth -= 1
                        i += 2
                        if depth == 0 { break }
                    } else {
                        i += 1
                    }
                }
                paint(start..<i, role: .comment)
                if depth == 0 { state.removeLast() }
                else { state[state.count - 1] = .blockComment(depth: depth) }

            case .string(let hashCount, let multiline):
                let delimiterLength = multiline ? 3 : 1
                var emitted = false
                while i < end {
                    guard let hit = storage.scan(in: i..<end, targets: [FC.backSlash, FC.doubleQuote],
                                                 escape: nil) else { i = end; break }
                    i = hit.index
                    // エスケープと補間は、開きデリミタと同じ数の # を要求する。
                    if hit.ascii == FC.backSlash, matchingHashes(at: i + 1, count: hashCount) {
                        let escaped = i + 1 + hashCount
                        if has(FC.leftParen, at: escaped) {
                            i = escaped + 1
                            paint(start..<i, role: .string)
                            emitted = true
                            state.append(.interpolation(parenDepth: 1))
                            expectsExpression = true
                            break
                        }
                        // エスケープされた1文字を飛ばす。行末を越えない。
                        i = min(end, escaped + 1)
                        continue
                    }

                    // 複数行文字列では単独・2連続の引用符は終端ではない。
                    if hit.ascii == FC.doubleQuote,
                       (!multiline || quoteCount(at: i) == 3),
                       delimiterLength <= end - i,
                       matchingHashes(at: i + delimiterLength, count: hashCount) {
                        i += delimiterLength + hashCount
                        paint(start..<i, role: .string)
                        emitted = true
                        state.removeLast()
                        expectsExpression = false
                        break
                    }
                    i += 1
                }
                if !emitted { paint(start..<i, role: .string) }

            case .multilineRegex(let hashCount):
                // 複数行形式の終端は行頭の空白に続く /#。後続コードは通常解析に戻す。
                let delimiter = skipASCII(from: i, to: end, allowed: _spaceBytes)
                if has(FC.slash, at: delimiter),
                   matchingHashes(at: delimiter + 1, count: hashCount) {
                    i = delimiter + 1 + hashCount
                    paint(start..<i, role: .string)
                    state.removeLast()
                    expectsExpression = false
                } else {
                    i = end
                    paint(start..<i, role: .string)
                }

            case .interpolation, nil:
                // 通常コードと補間式で共通の字句解析を行う。
                // 構造解析では文字列補間を含むリテラル内部のトークンを除外する。
                let outerCode = emitsStructure && state.isEmpty
                if b == FC.slash, has(FC.slash, at: i + 1) {
                    i = end
                    if outerCode { structureEmit(start..<i, .lineComment) }
                    paint(start..<i, role: .comment)
                    continue
                }
                if b == FC.slash, has(FC.asterisk, at: i + 1) {
                    i += 2
                    paint(start..<i, role: .comment)
                    state.append(.blockComment(depth: 1))
                    continue
                }
                if isFirstLine, i == lineRange.lowerBound,
                   state.isEmpty, b == FC.numeric, has(FC.exclamation, at: i + 1) {
                    i = end
                    paint(start..<i, role: .comment)
                    continue
                }

                // 通常形式の正規表現。コメントの判定より後に行う。
                if b == FC.slash, expectsExpression {
                    // 演算子に直結する / は独自演算子の可能性があるので認識しない。
                    let previous = storage.ascii(at: i - 1)
                    let separated = i == lineRange.lowerBound || isHorizontalSpace(previous)
                        || previous.map { [FC.leftParen, FC.leftBracket, FC.leftBrace, FC.comma,
                                           FC.colon, FC.semicolon].contains($0) } == true
                    if separated, let regexEnd = scanBareRegex(from: i, end: end) {
                        i = regexEnd
                        if outerCode { structureEmit(start..<i, .literal) }
                        paint(start..<i, role: .string)
                        expectsExpression = false
                        continue
                    }
                }

                // バッククォート付き識別子内の記号は構文として扱わない。
                if b == FC.backtick {
                    i = storage.scan(in: (i + 1)..<end, targets: [FC.backtick], escape: nil)?.index ?? end
                    let closed = i < end
                    if closed { i += 1 }
                    if outerCode {
                        structureEmit(start..<i, closed && i - start > 2 ? .escapedWord : .literal)
                    }
                    paint(start..<i)
                    expectsExpression = false
                    continue
                }

                // 通常・拡張デリミタ付きの文字列・正規表現の開始。
                if b == FC.doubleQuote || b == FC.numeric {
                    let quoteIndex = b == FC.numeric
                        ? skipASCII(from: i, to: end, allowed: [FC.numeric]) : i
                    // #/.../# には演算子との曖昧さがない。
                    if quoteIndex > start, has(FC.slash, at: quoteIndex) {
                        let hashCount = quoteIndex - start
                        let bodyStart = quoteIndex + 1
                        let firstNonSpace = skipASCII(from: bodyStart, to: end, allowed: _spaceBytes)
                        if firstNonSpace == end {
                            // 開きデリミタだけの行は複数行形式。入力途中でも状態を保持する。
                            i = end
                            state.append(.multilineRegex(hashCount: hashCount))
                        } else {
                            // 単一行形式の閉じ忘れを後続行へ持ち越さない。
                            i = scanExtendedRegex(from: bodyStart,
                                                  end: end, hashCount: hashCount) ?? end
                        }
                        if outerCode { structureEmit(start..<i, .literal) }
                        paint(start..<i, role: .string)
                        expectsExpression = false
                        continue
                    }
                    let quotes = quoteCount(at: quoteIndex)
                    if quotes > 0 {
                        let hashCount = quoteIndex - i
                        i = quoteIndex + quotes
                        state.append(.string(hashCount: hashCount, multiline: quotes == 3))
                        if outerCode { structureEmit(start..<i, .literal) }
                        paint(start..<i, role: .string)
                        continue
                    }
                    // #identifier はディレクティブ・マクロとして扱う。
                    // # が複数続く場合は、拡張デリミタ入力途中とみなす。
                    if quoteIndex == start + 1, quoteIndex < end,
                       isIdentifierStart(at: quoteIndex) {
                        i = skipIdentifier(from: quoteIndex + 1, to: end)
                        if outerCode { structureEmit(start..<i, .directive) }
                        paint(start..<i, role: .tag)
                    } else {
                        // # の連続を再走査しない。
                        i = max(i + 1, quoteIndex)
                        if outerCode { structureEmit(start..<i, .literal) }
                        paint(start..<i)
                    }
                    expectsExpression = false
                    continue
                }

                // 属性・暗黙の引数・プロパティラッパーの射影。
                if (b == FC.at || b == FC.dollar), i + 1 < end,
                   (b == FC.at ? isIdentifierStart(at: i + 1) : isIdentifierPart(at: i + 1)) {
                    i = skipIdentifier(from: i + 2, to: end)
                    if outerCode { structureEmit(start..<i, b == FC.at ? .attribute : .literal) }
                    paint(start..<i, role: b == FC.at ? .keyword : .variable)
                    expectsExpression = false
                    continue
                }

                // 数値は識別子とは独立に走査する。符号・範囲演算子は通常色。
                if b?.isAsciiDigit == true {
                    i = scanNumber(from: i, end: end)
                    if outerCode { structureEmit(start..<i, .literal) }
                    paint(start..<i, role: .number)
                    expectsExpression = false
                    continue
                }

                // 予約語・文脈依存キーワードは辞書で判定する。
                if b?.isIdentStartAZ_ == true || (b == nil && isNonASCII(at: i)) {
                    i = skipIdentifier(from: i + 1, to: end)
                    let wordRange = start..<i
                    if outerCode { structureEmit(wordRange, .word) }
                    // これらのキーワードの直後は式の開始を許す。
                    // ASCII の照合で、辞書の有無や着色の有無には依存しない。
                    expectsExpression = (2...6).contains(wordRange.count)
                        && _expressionPrefixWords.contains { storage.compare(wordRange, with: $0) == 0 }
                    // 状態走査時は辞書検索は不要。補間内でも同じ字句判定を行う。
                    if emit != nil, matchesKeyword(in: wordRange) {
                        paint(wordRange, role: .keyword)
                    } else {
                        paint(wordRange)
                    }
                    continue
                }

                if case .interpolation(let depth) = state.last {
                    if b == FC.leftParen {
                        state[state.count - 1] = .interpolation(parenDepth: depth + 1)
                    } else if b == FC.rightParen {
                        if depth == 1 {
                            state.removeLast()
                            i += 1
                            paint(start..<i, role: .string)
                            continue
                        } else {
                            state[state.count - 1] = .interpolation(parenDepth: depth - 1)
                        }
                    }
                }
                // 空白では直前の字句状態を維持する。曖昧な演算子では無理に認識しない。
                if !isHorizontalSpace(b) {
                    switch b {
                    case FC.equals, FC.leftParen, FC.leftBracket, FC.leftBrace,
                         FC.comma, FC.colon, FC.semicolon:
                        expectsExpression = true
                    case FC.question:
                        // 三項演算子の ? と Optional の ? を保守的に区別する。
                        expectsExpression = i > lineRange.lowerBound && isHorizontalSpace(storage.ascii(at: i - 1))
                    default:
                        expectsExpression = false
                    }
                }
                i += 1
                if outerCode, !isHorizontalSpace(b) { structureEmit(start..<i, .symbol) }
                paint(start..<i)
            }
        }

        // 未閉鎖の単一行文字列は次の物理行へ持ち越さない。
        // その内部の未閉鎖の補間やコメントも同時に破棄する。
        if let index = state.firstIndex(where: { frame in
            if case .string(_, multiline: false) = frame { return true }
            return false
        }) {
            state.removeSubrange(index..<state.count)
        }
        return state
    }
}
