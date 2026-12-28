//
//  KTextView.swift
//  Ganpi
//
//  Created by KARINO Masatugu on 2025/06/08.
//

import Cocoa

final class KTextView: NSView, NSTextInputClient, NSDraggingSource, NSUserInterfaceValidations {
    
    // MARK: - Struct and Enum
    /*
    private enum KTextEditDirection : Int {
        case forward = 1
        case backward = -1
    }*/
    
    private enum KMouseSelectionMode {
        case character
        case word
        case line
    }
    
    // MARK: - Properties
    // 外部インスタンスの参照
    private var _textStorageRef: KTextStorageProtocol// = KTextStorage()
    private var _layoutManager: KLayoutManager
    private let _caretView = KCaretView()
    private var _containerView: KTextViewContainerView?
    
    // 選択範囲
    private var _selectionRange: Range<Int> = 0..<0
    
    // キャレットの表示に関するプロパティ
    private var _caretBlinkTimer: Timer?
    
    // フォーカスリングの表示に関するプロパティ
    private weak var _owningContainer: KTextViewContainerView?
    
    // 前回のcontentview.boundsを記録しておくためのプロパティ
    private var _prevContentViewBounds: CGRect = .zero
    
    // キャレットの動作に関するプロパティ
    private var _caretIndex: Int
    private var _verticalCaretX: CGFloat?        // 縦方向にキャレットを移動する際の基準X。
    private var _verticalSelectionBase: Int?     // 縦方向に選択範囲を拡縮する際の基準点。
    private var _horizontalSelectionBase: Int?   // 横方向に選択範囲を拡縮する際の基準点。
    private var _lastActionSelector: Selector?   // 前回受け取ったセレクタ。
    private var _currentActionSelector: Selector? { // 今回受け取ったセレクタ。
        willSet { _lastActionSelector = _currentActionSelector }
    }
    // キャレット位置に於ける現在の行。
    private var _currentLineIndex: Int?
    
    // set markのオンオフ
    private var _setMarkedFlag: Bool = false
        
    // yank関連
    private var _yankSelection: Range<Int>?
    private var _isApplyingYank: Bool = false
    
    // Delete Buffer関連
    private var _selectionBuffer: Range<Int>? // Action control only.
    
    // jump history
    private lazy var _jumpHistory: KJumpHistory = .init(textStorageRef: _textStorageRef)
    private var _suppressJumpHistoryRecording: Bool = false
    
    // Edit mode.
    private var _editMode: KEditMode = .normal
    
    // completion.
    private lazy var _completion: KCompletionController = .init(textView: self)
    
    // 検索折り返し表示
    private var _searchWrapIndicatorView: KSearchWrapIndicatorView?
    
    // スクロール関連
    private var _isSmoothScrollEnabled = true
    
    private let _smoothScrollDuration: TimeInterval = 0.2
    private let _searchWrapIndicatorDelayMargin: TimeInterval = 0.02
    
    // マウスによる領域選択に関するプロパティ
    private var _latestClickedCharacterIndex: Int?
    private var _mouseSelectionMode: KMouseSelectionMode = .character
    private var _isDraggingFromLineNumber = false
    
    // マウスによる領域選択でvisibleRectを越えた場合のオートスクロールに関するプロパティ
    private var _dragTimer: Timer?
    
    // ドラッグ&ドロップに関するプロパティ
    private var _dragStartPoint: NSPoint? = nil
    private var _prepareDraggingText: Bool = false
    private let _minimumDragDistance: CGFloat = 3.0
    private var _singleClickPending: Bool = false
    
    // 文書の編集や外見に関するプロパティ
    private var _showLineNumbers: Bool = true
    private var _showInvisibleCharacters: Bool = true
    private var _autoIndent: Bool = true
    private var _wordWrap: Bool = true
    private var _useStandardKeyAssign: Bool = false
    
    // live resize 時に大きな文書のレイアウト更新を止めるためのプロパティ
    private var _prevContentViewWidthForLayout: CGFloat = 0.0
    private let _liveResizeFreezeThreshold: Int = 100_000

    private var _isFrozenDuringLiveResize: Bool {
        // _liveResizeFreezeThreshold文字以上のときだけ live resize 中のレイアウト更新を止める
        inLiveResize && (_textStorageRef.count >= _liveResizeFreezeThreshold)
    }
    
    // Text Input Clientの実装。
    // IME変換中のテキスト（確定前）
    private var _markedText: NSAttributedString = NSAttributedString()

    // required.
    var markedText: NSAttributedString {
        get { _markedText }
    }
    
    // IMEへ公開する仮想文書上のUTF-16範囲。書記素の範囲とは別物。
    var markedTextRange: Range<Int>? {
        guard let rep = _replacementRange, _markedText.length > 0,
              let start = textStorage.utf16Range(for: rep)?.lowerBound else { return nil }
        return start..<(start + _markedText.length)
    }
    
    // 実ストレージ上の置換予定範囲（書記素座標）。
    private var _replacementRange: Range<Int>? = nil
    private var _selectedRangeInMarkedText = NSRange(location: 0, length: 0)
    var replacementRange: Range<Int>? { get { _replacementRange } }
    
    
    // MARK: - Computed variables
    
    
    var selectionRange: Range<Int> {
        get { _selectionRange }
        set {
            let oldRange = _selectionRange
            _selectionRange = newValue

            if !_suppressJumpHistoryRecording {
                _jumpHistory.recordJumpIfNeeded(from: oldRange.upperBound, to: newValue.upperBound)
            }

            endYankCycle()

            if completion.isInCompletionMode {
                completion.update()
            }

            _ = currentLineIndex

            updateCaretPosition()
            sendStatusBarUpdateAction()
            updateCaretActiveStatus()
            syncCompletionMenu()

            needsDisplay = true
        }
    }
    
    private var currentLineIndex: Int {
        let lines = layoutManager.lines
        
        // 現在の行が存在しており、その左端・右端にキャレットがある場合、現在の行のインデックスはそのままにする。
        if let currentLineIndex = _currentLineIndex,
            currentLineIndex < lines.count,
            let currentLine = lines[currentLineIndex],
            (currentLine.range.upperBound == caretIndex || currentLine.range.lowerBound == caretIndex) {
            return currentLineIndex
        }
        // そうでなければ新規に計算する。
        let newLineInfo = lines.lineInfo(at: caretIndex)
        let newLineIndex = newLineInfo.lineIndex < 0 ? 0 : newLineInfo.lineIndex
        _currentLineIndex = newLineIndex
                
        return newLineIndex
    }
    
    
    var caretIndex: Int {
        get { selectionRange.upperBound }
        set { selectionRange = newValue..<newValue }
    }
    
    
    // 読み取り専用として公開
    var textStorage: KTextStorageProtocol {//KTextStorageReadable {
        return _textStorageRef
    }
    
    var layoutManager: KLayoutManager {
        return _layoutManager
    }
    
    var editMode: KEditMode {
        get { _editMode }
        set {
            if !KPreference.shared.bool(.editorUseEditMode), _editMode == .normal {
                return
            }
            _editMode = newValue
            sendStatusBarUpdateAction()
        }
    }
    
    var completion: KCompletionController {
        _completion
    }
    
    var selectionBuffer: Range<Int>? { _selectionBuffer }
    
    var wordWrap: Bool {
        get { _wordWrap }
        set {
            _wordWrap = newValue
            applyWordWrapToEnclosingScrollView()
            
            _layoutManager.rebuildLayout()
            updateFrameSizeToFitContent()
            updateCaretPosition()
            centerSelectionInVisibleArea(self)
            needsDisplay = true
        }
    }
    
    var autoIndent: Bool {
        get { _autoIndent }
        set { _autoIndent = newValue }
    }
    
    var showLineNumbers: Bool {
        get { _showLineNumbers }
        set {
            _showLineNumbers = newValue
            _layoutManager.rebuildLayout()
            updateFrameSizeToFitContent()
            updateCaretPosition()
            needsDisplay = true
        }
    }
    
    var showInvisibleCharacters: Bool {
        get { _showInvisibleCharacters }
        set {
            _showInvisibleCharacters = newValue
            _layoutManager.rebuildLayout()
            updateFrameSizeToFitContent()
            updateCaretPosition()
            needsDisplay = true
        }
    }
    
    
    // 表示する機能文字の種類。個別設定は一括表示のオンオフとは独立して保持する。
    var visibleInvisibleCharacters: Set<Character> = ["\n", "\t", " ", "\u{3000}"] {
        didSet {
            if oldValue != visibleInvisibleCharacters { needsDisplay = true }
        }
    }


    var containerView: KTextViewContainerView? {
        get { _containerView }
        set { _containerView = newValue}
    }
    
    // 今回のセレクタが垂直方向にキャレット選択範囲を動かすものであるか返す。
    private var isVerticalAction: Bool {
        guard let sel = _currentActionSelector else { return false }
        return sel.isVerticalAction
    }
    
    // 前回のセレクタが垂直方向にキャレット・選択範囲を動かすものだったか返す。
    private var wasVerticalAction: Bool {
        guard let sel = _lastActionSelector else { return false }
        return sel.isVerticalAction
    }
    
    // 前回のセレクタが垂直方向の選択範囲を動かすものだったか返す。
    private var wasVerticalActionWithModifySelection: Bool {
        guard let sel = _lastActionSelector else { return false }
        return sel.isVerticalActionWithModifierSelection
    }
    
    // 前回のセレクタが水平方向に選択範囲を動かすものだったか返す。
    private var wasHorizontalActionWithModifySelection: Bool {
        guard let sel = _lastActionSelector else { log("#01"); return false }
        return sel.isHorizontalActionWithModifierSelection
    }
    
    // 今回のセレクタがYankに属するものか返す。
    private var isYankFamilyAction: Bool {
        guard let sel = _currentActionSelector else { return false }
        return sel.isYankFamilyAction
    }
    
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { return true } // for IME testing. then remove.
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    
    
    // MARK: - Initialization (KTextView methods)
    
    // Designated Initializer #1（既定: 新規生成）
    override init(frame: NSRect) {
        let storage:KTextStorageProtocol = KTextStorage()
        _caretIndex = 0
        self._textStorageRef = storage
        _layoutManager = KLayoutManager(textStorageRef: storage)
        super.init(frame: frame)
        
        self.wantsLayer = false
        commonInit()
    }
    
    // Designated Initializer #2（外部からストレージ注入）
    init(frame: NSRect, textStorageRef: KTextStorageProtocol) {
        self._textStorageRef = textStorageRef
        self._layoutManager = KLayoutManager(textStorageRef: textStorageRef)
        _caretIndex = 0
        super.init(frame: frame)
        
        //log("_textStorageRef.count: \(_textStorageRef.count)")
        
        commonInit()
    }
    
    // Designated Initializer #3（完全注入: 将来用）
    init(frame: NSRect, textStorageRef: KTextStorageProtocol, layoutManager: KLayoutManager) {
        self._textStorageRef = textStorageRef
        self._layoutManager = layoutManager
        _caretIndex = 0
        super.init(frame: frame)
        commonInit()
    }
    
    // Interface Builder用
    required init?(coder: NSCoder) {
        let storage = KTextStorage()
        self._textStorageRef = storage
        self._layoutManager = KLayoutManager(textStorageRef: storage)
        _caretIndex = 0
        super.init(coder: coder)
        commonInit()
    }
    
    private func commonInit() {
        addSubview(_caretView)
        wantsLayer = true
        
        _layoutManager.textView = self
        
        _showLineNumbers = KPreference.shared.bool(.documentShowLineNumber)
        
        registerForDraggedTypes([.string, .fileURL])
    }
    
    func loadPreferences() {
        let prefs = KPreference.shared
        let lang = textStorage.parser.type
        
        _wordWrap = prefs.bool(.parserWordWrap, lang: lang)
        _showInvisibleCharacters = prefs.bool(.parserShowInvisibles, lang: lang)
        let invisibleSettings: [(Character, KPrefKey)] = [
            ("\n", .parserShowInvisiblesNewline),
            ("\t", .parserShowInvisiblesTab),
            (" ", .parserShowInvisiblesSpace),
            ("\u{3000}", .parserShowInvisiblesFullwidthSpace)
        ]
        visibleInvisibleCharacters = Set(invisibleSettings.compactMap {
            prefs.bool($0.1, lang: lang) ? $0.0 : nil
        })
        _editMode = prefs.editMode()
        _showLineNumbers = prefs.bool(.documentShowLineNumber, lang: lang)
        
    }
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        
        // scrollviewのscrollerの状態をセット
        DispatchQueue.main.async { [weak self] in
            self?.applyWordWrapToEnclosingScrollView()
        }
                
        window?.makeFirstResponder(self)
        
        // キャレットの位置を再計算して表示しておく。
        updateCaretPosition()
        startCaretBlinkTimer()
        
        
        // 古い監視を解除
        NotificationCenter.default.removeObserver(self)
        
        // 新しい window があれば監視を開始
        if let window = self.window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowBecameKey),
                name: NSWindow.didBecomeKeyNotification,
                object: window
            )
            
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowResignedKey),
                name: NSWindow.didResignKeyNotification,
                object: window
            )
        }
        
        if let clipView = enclosingScrollView?.contentView {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(clipViewBoundsDidChange(_:)),
                name: NSView.boundsDidChangeNotification,
                object: clipView
            )
        }
    }
    
    private var _needsInitialReload = true
    
    override func viewWillDraw() {
        super.viewWillDraw()

        // 最初の読み込み時にlayoutを1回やりなおす。
        // 短かい文章だけのviewをsplitする際に行の横幅が極端に短かくなる問題を解決。
        if _needsInitialReload {
            layoutManager.rebuildLayout()
            
            // frameのサイズは正しいがhitTestに反応しない不具合を回避するため、frameのサイズを再設定する。
            frame.size = NSSize(width: frame.size.width,height: frame.size.height)

            // 初回の比較基準をここで確定させる。
            if let contentBounds = enclosingScrollView?.contentView.bounds {
                
                _prevContentViewBounds = contentBounds
                _prevContentViewWidthForLayout = contentBounds.width
            }

            _needsInitialReload = false
        }

        // ソフトラップの場合、visibleRectに合わせて行の横幅を変更する必要があるが、
        // scrollview.clipViewでの変更がないため通知含めvisibleRectの変更を知るすべがない。
        // このため、viewWillDraw()でdraw()される直前に毎回チェックを行なうことにした。
        guard let currentContentViewWidth = enclosingScrollView?.contentView.bounds.width
        else { log("enclosingScrollVie: nil", from: self); return }

        // 10万文字以上のときは live resize 中のレイアウト更新を完全に止める。
        // 旧レイアウトのまま描画を継続し、終了時にまとめて1回更新する。
        if _isFrozenDuringLiveResize {
            return
        }

        if currentContentViewWidth != _prevContentViewWidthForLayout {
            _prevContentViewWidthForLayout = currentContentViewWidth
            _layoutManager.textViewFrameInvalidated()
            updateFrameSizeToFitContent()
            updateCaretPosition()
        }
    }

    
    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()

        // large document のときだけ、終了時にまとめて1回だけ更新する
        guard _textStorageRef.count >= _liveResizeFreezeThreshold else { return }
        guard let contentBounds = enclosingScrollView?.contentView.bounds else { return }

        _prevContentViewWidthForLayout = contentBounds.width
        _layoutManager.textViewFrameInvalidated()
        updateFrameSizeToFitContent()
        updateCaretPosition()
        needsDisplay = true
    }

    
    
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        containerView?.setActiveEditor(true)
        
        _haskeyBoardFocus = true
        sendStatusBarUpdateAction()
        updateCaretActiveStatus()
        return accepted
    }
    
    override func resignFirstResponder() -> Bool {
        //print("\(#function)")
        let accepted = super.resignFirstResponder()
        endYankCycle()
        containerView?.setActiveEditor(false)
        
        _haskeyBoardFocus = false
        updateCaretActiveStatus()
        return accepted
    }
    
    //test.
    // window?.firstResopnder === self はresignFirstResponder()の関数内ではtrueのため、
    // 同関数がfalseを返す可能性は無視して同関数が呼ばれた時点でfocusが外れたとみなす。
    private var _haskeyBoardFocus :Bool = false
    
    func updateCaretActiveStatus() {
        let shouldShow = (window?.isKeyWindow == true) &&
                //window?.firstResponder === self &&
                _haskeyBoardFocus &&
                selectionRange.isEmpty

        if shouldShow {
            _caretView.isHidden = false
            _caretView.alphaValue = 1.0
            restartCaretBlinkTimer()
        } else {
            _caretView.isHidden = true
        }
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        // 意味不明のため一度comment out.
        //let width = frame.size.width
        //frame.size = NSSize(width: width+10, height: frame.size.height)
        if bounds.contains(localPoint) {
            //print("✅ Returning self")
            return self
        } else {
            //print("❌ Returning nil")
            return nil
        }
    }
    
    deinit {
        _caretBlinkTimer?.invalidate()
        
        NotificationCenter.default.removeObserver(self)
    }
    
    
    // MARK: - Caret (KTextView methods)
    
    private func updateCaretPosition() {
        guard let layoutRects = layoutManager.makeLayoutRects() else { log("layoutRects is nil.", from:self); return }
        guard let caretPosition = layoutRects.characterPosition(lineIndex: currentLineIndex, characterIndex: caretIndex) else { log("caretPosition is nil.", from:self); return }
        
        _caretView.updateFrame(x: caretPosition.x, y: caretPosition.y, height: layoutManager.fontHeight)
        
        _caretView.alphaValue = 1.0
        restartCaretBlinkTimer()
        
    }
    
    
    
    private func startCaretBlinkTimer() {
        _caretBlinkTimer?.invalidate()
        _caretBlinkTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self._caretView.alphaValue = (self._caretView.alphaValue < 0.5) ? 1.0 : 0.0
        }
    }
    
    private func restartCaretBlinkTimer() {
        _caretBlinkTimer?.invalidate()
        startCaretBlinkTimer()
    }
    
    func scrollCaretToVisible() {
        scrollSelectionToVisible()
    }
    
    func scrollSelectionToVisible() {
        guard window?.isKeyWindow == true else { log("#01",from:self); return }
        guard window?.firstResponder === self else { log("#02",from:self); return }
        
        guard let scrollView = self.enclosingScrollView else { log("#03",from:self); return }
        guard let layoutRects = layoutManager.makeLayoutRects() else { log("#04",from:self); return }
        
        guard let startPosition = characterPosition(at: selectionRange.lowerBound) else { log("#05",from:self); return }
        guard let endPosition = characterPosition(at: selectionRange.upperBound) else { log("#06",from:self); return }
        // 選択範囲の上下1行分・左右に10ptだけ表示領域を増やす。
        // 行番号表示の横幅分だけ左のinsetを増やしておく。
        let rect = CGRect(
            x: min(startPosition.x, endPosition.x) - 10.0 - layoutRects.horizontalInsets,
            y: min(startPosition.y, endPosition.y) - layoutManager.lineHeight,
            width: abs(endPosition.x - startPosition.x) + 30.0 + layoutRects.horizontalInsets,
            height: abs(endPosition.y - startPosition.y) + 3 * layoutManager.lineHeight
        )
        DispatchQueue.main.async {
            scrollView.contentView.scrollToVisible(rect)
        }
        
    }
    
    // MARK: - Drawing (NSView methods)
    
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        
        guard let layoutRects = _layoutManager.makeLayoutRects() else {
            print("\(#function): layoutRects is nil")
            return
        }
        
        let lines = _layoutManager.lines
        let lineHeight = _layoutManager.lineHeight
        let textRect = layoutRects.textRegion.rect
        
        // 行が見える範囲にあるかどうか確認するためのRange。
        // if verticalRange.contains(textPoint.y) のようにして使う。
        let verticalRange = (visibleRect.minY - lineHeight)..<visibleRect.maxY
        
        /*
        // 見える範囲だけを走査するようにしてみたが、10万行で1msの差も出ないため外した。
        let visibleLowerBound = max(0, Int((verticalRange.lowerBound - layoutRects.textEdgeInsets.top) / lineHeight))
        let visibleUpperBound = min(lines.count, Int((verticalRange.upperBound - layoutRects.textEdgeInsets.top) / lineHeight))
        let visibleLineRange = visibleLowerBound..<visibleUpperBound
        //log("visibleLineRange: \(visibleLineRange)")
        */
        
        let textBackgroundColor = textStorage.parser.backgroundColor
        
        // 背景塗り潰し
        textBackgroundColor.setFill()
        bounds.fill()
        
        let selectedTextBGColor = window?.isKeyWindow == true
        ? NSColor.selectedTextBackgroundColor
        : NSColor.unemphasizedSelectedTextBackgroundColor
        
        
        for i in 0..<lines.count {
        //for i in visibleLineRange {
            guard let line = lines[i] else { log("line[i] is nil.", from:self); continue }
            let y = CGFloat(i) * lineHeight + layoutRects.textEdgeInsets.top
            
            if !verticalRange.contains(y) {
                continue
            }
            
            // 選択範囲の描画
            let lineRange = line.range
            let selection = selectionRange.clamped(to: lineRange)
            if selection.isEmpty && !lineRange.isEmpty && !selectionRange.contains(lineRange.upperBound){ continue }
            
            
            let startOffset = line.characterOffset(at: selection.lowerBound - lineRange.lowerBound)
            var endOffset = line.characterOffset(at: selection.upperBound - lineRange.lowerBound)
            
            // 改行が選択範囲に含まれている場合、その行はboundsの右端まで選択描画。
            if selectionRange.contains(lineRange.upperBound) {
                endOffset = bounds.width - textRect.origin.x - startOffset
            } else {
                endOffset -= startOffset
            }
            
            
            
            let selectionRect = CGRect(
                x: textRect.origin.x + startOffset + layoutRects.horizontalInsets,
                y: y,
                width: endOffset,
                height: ceil(layoutManager.lineHeight)
            )
            selectedTextBGColor.setFill()
            selectionRect.fill()
            
            
        }
        
        // テキストを描画
        // IMの変換中文字列あれば、それをKLinesにFakeLineとして追加する。
        if hasMarkedText(), validateCompositionState(), let rep = _replacementRange {
            lines.addIMFakeLine(replacementRange: rep,
                                attrString: _markedText,
                                selectedRangeInMarkedText: _selectedRangeInMarkedText)
        
        // 単語補完中であれば、それをKLinesにFakeLineとして追加する。
        } else if completion.isInCompletionMode, let attrString = completion.currentWordTail {
            lines.addCompletionFakeLine(replacementRange: caretIndex..<caretIndex, attrString: attrString)
        }

        for i in 0..<lines.count {
            let y = CGFloat(i) * lineHeight + layoutRects.textEdgeInsets.top
            
            let textPoint = CGPoint(x: textRect.origin.x + layoutRects.horizontalInsets ,
                                    y: textRect.origin.y + y)
            
            guard let line = lines[i] else { continue }
            
            if verticalRange.contains(textPoint.y) {
                line.draw(at: textPoint, in: bounds)
            }
        }
        
        lines.removeFakeLines()
        
        // 行番号部分を描画。
        if _showLineNumbers, let lnRect = layoutRects.lineNumberRegion?.rect {
            
            textBackgroundColor.setFill()
            
            let fadeWidth: CGFloat = 12.0
            
            // draw opaque area.
            let opaqueRect = NSRect(origin: lnRect.origin, size: NSSize(width: lnRect.width - fadeWidth, height: lnRect.height))
            opaqueRect.fill()
            
            // draw tranceparent area.
            let fadeRectOrigin = NSPoint(x: lnRect.origin.x + lnRect.width - fadeWidth, y: lnRect.origin.y)
            let fadeRectSize = NSSize(width: fadeWidth + layoutRects.textEdgeInsets.right, height: lnRect.height)
            let fadeRect =  NSRect(origin: fadeRectOrigin, size: fadeRectSize)
            let transparent = textBackgroundColor.withAlphaComponent(0.0)
            let gradient = NSGradient(colors: [textBackgroundColor, transparent])
            gradient?.draw(in: fadeRect, angle: 0)
            
            
            // 非選択行の文字のattribute
            let attrs: [NSAttributedString.Key: Any] = [
                .font: textStorage.lineNumberFont,
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            // 選択行の文字のattribute
            let attrs_emphasized: [NSAttributedString.Key: Any] = [
                .font: textStorage.lineNumberFontEmph,
                .foregroundColor: NSColor.labelColor
            ]
            
            for i in 0..<lines.count {
                guard let line = lines[i] else { log("line number: line[i] is nil.", from:self); continue }
                let y = CGFloat(i) * lineHeight + layoutRects.textEdgeInsets.top
                
                if line.softLineIndex > 0 || !verticalRange.contains(y) {
                    continue
                }
                
                let number = "\(line.hardLineIndex + 1)"
                
                let size = number.size(withAttributes: attrs)
                
                let numberPointX = lnRect.maxX - size.width - KLayoutRects.KLineNumberEdgeInsets.default.right
                // 上下がずれないよう、base lineを合わせる。
                let numberPointY = lnRect.origin.y + y - visibleRect.origin.y + textStorage.baseFont.ascender - textStorage.lineNumberFont.ascender
                let numberPoint = CGPoint(x: numberPointX, y: numberPointY)
                
                if !verticalRange.contains(numberPoint.y) { continue }
                
                let lineRange = textStorage.lineRange(at: line.range.lowerBound) ?? line.range
                let isActive =
                selectionRange.overlaps(lineRange)
                || (selectionRange.isEmpty && (
                    lineRange.contains(selectionRange.lowerBound)
                    || selectionRange.lowerBound == lineRange.upperBound
                ))
                || (!selectionRange.isEmpty &&
                    selectionRange.lowerBound <= lineRange.lowerBound &&
                    selectionRange.upperBound >= lineRange.upperBound)
                if  isActive {
                    number.draw(at: numberPoint, withAttributes: attrs_emphasized)
                } else {
                    number.draw(at: numberPoint, withAttributes: attrs)
                }
                
            }
        }
        
    }
    
    
    override func setFrameSize(_ newSize: NSSize) {
        guard let rects = _layoutManager.makeLayoutRects() else {
            print("\(#function) error")
            return
        }
        
        super.setFrameSize(NSSize(width: rects.textRegion.rect.width, height: rects.textRegion.rect.height))
    }
    
    // MARK: - UI validation (NSUserInterfaceValidations)

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(yankPop(_:)), #selector(yankPopReverse(_:)):
            if !KPreference.shared.bool(.editorUseYankPop) { return false }
            let buffer = KClipBoardBuffer.shared
            return buffer.isInCycle && _yankSelection != nil
        default:
            return true
        }
    }
    
    // MARK: - Keyboard Input (NSResponder methods)
    
    override func keyDown(with event: NSEvent) {
        // 標準キーアサインを使用する場合
        if _useStandardKeyAssign {
            if inputContext?.handleEvent(event) == true { return }
            interpretKeyEvents([event])
            return
        }

        // Application専用キーアサインを使用する場合
        // IM変換中はそちらを優先
        if hasMarkedText() {
            completion.isInCompletionMode = false
            syncCompletionMenu()
            _ = inputContext?.handleEvent(event)
            return
        }

        // 補完機能に渡してキーが消費されるか確認。
        if completion.estimate(event: event) {
            syncCompletionMenu()
            needsDisplay = true
            return
        }

        // キーアサインに適合するかチェック。適合しなければinputContextに投げて、そちらでも使われなければkeyDown()へ。
        guard let keyStroke = KKeyStroke(event: event) else { log("#01"); return }
        let status = KKeyAssign.shared.estimateKeyStroke(keyStroke, requester: self, mode: _editMode)
        if status == .passthrough {
            if inputContext?.handleEvent(event) == true { return }
            nextResponder?.keyDown(with: event)
        }
    }
    
    
    // 前回のアクションのセレクタを保存するために実装
    override func doCommand(by selector: Selector) {
        _currentActionSelector = selector
        
        if !selector.isHorizontalAction {
            _setMarkedFlag = false
        }
        
        if !isYankFamilyAction {
            KClipBoardBuffer.shared.endCycle()
            _yankSelection = nil
        }
        
        if responds(to: selector){
            perform(selector, with: nil)
            return
        }
        
        // doCommandは親viewまでしかactionが届かない。
        // TextView内で消費しない場合、sendActionで投げ直してwindow/document/application delegateまで通す。
        NSApp.sendAction(selector, to: nil, from: self)
    }
    
    override func cancelOperation(_ sender:Any?) {
        // ctrl+.をpass throughするための空メソッド。
    }
    
    // MARK: - Mouse Interaction (NSView methods)
    
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        _isDraggingFromLineNumber = false
        
        endYankCycle()
        
        //キャレット移動のセレクタ記録に残すためのダミーセレクタ。
        doCommand(by: #selector(clearCaretContext(_:)))
        
        guard let layoutRects = _layoutManager.makeLayoutRects() else {
            print("\(#function): layoutRects is nil")
            return
        }
        
        // 日本語入力中の場合はクリックに対応して変換を確定する。
        if hasMarkedText() {
            insertText(markedText.string, replacementRange: NSRange(location: NSNotFound, length: 0))
            if !hasMarkedText() { inputContext?.discardMarkedText() }
            return
        }
        
        let location = convert(event.locationInWindow, from: nil)
        
        switch layoutRects.regionType(for: location){
        case .text(let index, let lineIndex):
            _latestClickedCharacterIndex = index
            _singleClickPending = false
            
            switch event.clickCount {
            case 1: // シングルクリック - クリック位置にキャレットを移動。
                //_horizontalSelectionBase = selectionRange.lowerBound
                _horizontalSelectionBase = index
                _mouseSelectionMode = .character
                
                // 選択領域がありその領域をクリックしている場合、テキストのドラッグ開始とみなす。
                if !selectionRange.isEmpty, selectionRange.contains(index) {
                    _prepareDraggingText = true
                    _dragStartPoint = location
                    _singleClickPending = true
                    return
                }
                
                // シフトキーを押しながらシングルクリックすると、現在の選択領域からクリックした文字まで選択領域を拡大する。
                let flags = event.modifierFlags
                if flags.contains(.shift) {
                    let lower = min(index, selectionRange.lowerBound)
                    let upper = max(index, selectionRange.upperBound)
                    selectionRange = lower..<upper
                    return
                }
                
                _currentLineIndex = lineIndex
                caretIndex = index
                
            case 2: // ダブルクリック - クリックした部分を単語選択。
                if let wordRange = textStorage.wordRange(at: index) {
                    selectionRange = wordRange
                } else {
                    caretIndex = index
                }
                _horizontalSelectionBase = selectionRange.lowerBound
                _mouseSelectionMode = .word
                
                // コマンドキーを押下している場合は、選択範囲を検索語に設定する。
                let flags = event.modifierFlags
                if !selectionRange.isEmpty, flags.contains(.command) {
                    KSearchPanel.shared.searchString = textStorage.string(in: selectionRange)
                    //search()
                }
                
            case 3: // トリプルクリック - クリックした部分の行全体を選択。
                guard let hardLineRange = textStorage.lineRange(at: index) else { log("lineRange is nil", from:self); return }
                let isLastLine = hardLineRange.upperBound == textStorage.count
                selectionRange = hardLineRange.lowerBound..<hardLineRange.upperBound + (isLastLine ? 0 : 1)
                
                _horizontalSelectionBase = selectionRange.lowerBound
                _mouseSelectionMode = .line
                
            default:
                break
            }
        case .lineNumber(let line):
            _isDraggingFromLineNumber = true
            let selection = selectionRange
            guard let line = layoutManager.lines[line] else { log("line is nil", from:self); return }
            guard let hardLineRange = textStorage.lineRangeWithEOL(in: line.range) else { log("hardLineRange is nil", from:self); return }
            
            // shiftキーを押下している場合は選択領域を拡張する。
            if !event.modifierFlags.contains(.shift) {
                selectionRange = hardLineRange
            } else {
                selectionRange = min(selection.lowerBound, hardLineRange.lowerBound)..<max(selection.upperBound, hardLineRange.upperBound)
            }
            _horizontalSelectionBase = selectionRange.lowerBound
            
        case .outside:
            break
        }
        
        updateCaretPosition()
        scrollCaretToVisible()
        
    }
    
    override func mouseUp(with event: NSEvent) {
        
        // マウスボタンがアップされたら選択モードを.characterに戻す。
        _mouseSelectionMode = .character
        
        // mouseDown()の際に選択領域の内部をシングルクリックした後、ドラッグ&ドロップが発生せずにmouseUp()した場合の処理。
        // 単純なシングルクリックの動作をするだけだが、普通のシングルクリックはmouseDown()時に確定するが、こちらはmouseUp()時に確定する。
        // _latestClickedCharacterIndexを参照させたいところだが、draggingSesson()でtermnateが呼ばれるため、参照しにくい。
        // 仕方なくlayoutRectを利用して現在のマウス位置からクリック位置を推測している。
        if _singleClickPending {
            let location = convert(event.locationInWindow, from: nil)
            if let layoutRect = _layoutManager.makeLayoutRects() {
                switch layoutRect.regionType(for: location) {
                case .text(let index, _):
                    caretIndex = index
                    updateCaretPosition()
                    //log("text: \(index)", from:self)
                    
                case .lineNumber(let line):
                    log("lineNumber: \(line)", from:self)
                case .outside:
                    log("outside: ", from:self)
                }
            }
        }
        
        // マウスドラッグによる域外選択の際のオートスクロールに関するプロパティを初期化する。
        terminateDraggingOperation()
        
    }
    
    
    
    
    override func mouseDragged(with event: NSEvent) {
        endYankCycle()
        
        guard let layoutRects = _layoutManager.makeLayoutRects() else { log("#01",from:self); return }
        //キャレット移動のセレクタ記録に残すためのダミーセレクタ。
        doCommand(by: #selector(clearCaretContext(_:)))
        
        
        let location = convert(event.locationInWindow, from: nil)
        
        // オートスクロール用のタイマー設定
        if _dragTimer == nil {
            _dragTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                self?.updateDraggingSelection()
            }
        }
        
        // テキストのドラッグ中の場合、draggingSessionを開始する。
        if _prepareDraggingText, let dragStartPoint = _dragStartPoint {
            let dragDistance: CGFloat = hypot(location.x - dragStartPoint.x, location.y - dragStartPoint.y)
            if dragDistance >= _minimumDragDistance {
                let str = textStorage.string(in: selectionRange)
                let pasteboardItem = NSPasteboardItem()
                pasteboardItem.setString(str, forType: .string)
                
                let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
                let dragImage = dragImage()
                let imageSize = dragImage.size
                let isDraggingDownward = location.y - dragStartPoint.y > 0
                
                // 上にドラッグした場合は下に、下にドラッグした場合は上にイメージを表示する。
                let originX = location.x - imageSize.width / 2
                let originY = location.y - imageSize.height / 2  +  (isDraggingDownward ? -imageSize.height : imageSize.height)
                let imageOrigin = CGPoint(x: originX, y: originY)
                
                draggingItem.setDraggingFrame(NSRect(origin: imageOrigin, size: dragImage.size), contents: dragImage)
                beginDraggingSession(with: [draggingItem], event: event, source: self)
                _singleClickPending = false
            }
            return
        }
        
        if _isDraggingFromLineNumber {
            guard let lineNumber = lineNumberForDraggingLocation(location, layoutRects: layoutRects) else {
                return
            }

            updateLineNumberDraggingSelection(to: lineNumber)

            _ = self.autoscroll(with: event)

            updateCaretPosition()
            return
        }
        
        switch layoutRects.regionType(for: location){
        case .text(let index, _):
            if updateMouseDraggingSelection(to: index) {
                return
            }
            
        case .lineNumber(let lineNumber):
            guard let line = _layoutManager.lines[lineNumber] else {
                log("#02", from:self)
                return
            }
            
            if updateMouseDraggingSelection(to: line.range.lowerBound) {
                return
            }
            
        case .outside:
            let clampedLocation = clampedDraggingLocation(location, layoutRects: layoutRects)
            
            switch layoutRects.regionType(for: clampedLocation) {
            case .text(let index, _):
                if updateMouseDraggingSelection(to: index) {
                    return
                }
                
            case .lineNumber(let lineNumber):
                guard let line = _layoutManager.lines[lineNumber] else {
                    log("#04", from:self)
                    return
                }
                
                if updateMouseDraggingSelection(to: line.range.lowerBound) {
                    return
                }
                
            case .outside:
                return
            }
        }
        
        _ = self.autoscroll(with: event)
        
        updateCaretPosition()
    }

    // ドラッグ&ドロップ時に使用するアイコンを生成する。
    // 色々試したけどこれが一番見やすい。
    private func dragImage() -> NSImage {
        let cardSize = NSSize(width: 48, height: 48)
        let extraMargin: CGFloat = 36  // 周囲の透明枠
        let fullSize = NSSize(width: cardSize.width + extraMargin,
                              height: cardSize.height + extraMargin)
        
        let image = NSImage(size: fullSize)
        image.lockFocus()
        
        // 背景を完全透明
        NSColor.clear.setFill()
        NSRect(origin: .zero, size: fullSize).fill()
        
        // 中央に白いカード
        let cardRect = NSRect(
            x: (fullSize.width - cardSize.width) / 2,
            y: (fullSize.height - cardSize.height) / 2,
            width: cardSize.width,
            height: cardSize.height
        )
        let path = NSBezierPath(roundedRect: cardRect, xRadius: 6, yRadius: 6)
        NSColor(calibratedWhite: 0.97, alpha: 1.0).setFill()
        path.fill()
        
        // 枠線を明瞭に
        NSColor(calibratedWhite: 0.55, alpha: 1.0).setStroke()
        path.lineWidth = 1
        path.stroke()
        
        // アイコンを中央に描画
        if let symbol = NSImage(systemSymbolName: "text.alignleft", accessibilityDescription: nil) {
            let inset: CGFloat = 12
            let symbolRect = NSRect(
                x: cardRect.minX + inset,
                y: cardRect.minY + inset,
                width: cardRect.width - inset * 2,
                height: cardRect.height - inset * 2
            )
            symbol.draw(in: symbolRect, from: .zero, operation: .sourceOver, fraction: 0.85)
        }
        
        image.unlockFocus()
        return image
    }
    
    private func updateMouseDraggingSelection(to index: Int) -> Bool {
        guard let anchor = _latestClickedCharacterIndex else {
            log("_latestClickedCharacterIndex is nil", from:self)
            return false
        }
        
        switch _mouseSelectionMode {
        case .character:
            selectionRange = min(anchor, index)..<max(anchor, index)
            
        case .word:
            if let wordRangeForIndex = textStorage.wordRange(at: index),
               let wordRangeForAnchor = textStorage.wordRange(at: anchor) {
                selectionRange = min(wordRangeForIndex.lowerBound, wordRangeForAnchor.lowerBound)..<max(wordRangeForIndex.upperBound, wordRangeForAnchor.upperBound)
            }
            
        case .line:
            if let lineRangeForIndex = textStorage.lineRange(at: index),
               let lineRangeForAnchor = textStorage.lineRange(at: anchor) {
                let lower = min(lineRangeForIndex.lowerBound, lineRangeForAnchor.lowerBound)
                let upper = max(lineRangeForIndex.upperBound, lineRangeForAnchor.upperBound)
                let isLastLine = (textStorage.count == upper)
                selectionRange = lower..<(isLastLine ? upper : upper + 1)
            }
        }
        
        // スクロールがcaretの位置で行なわれるため上方向の領域拡大で上スクロールが生じないためコードを追加する。
        if index < anchor {
            guard let scrollView = enclosingScrollView else {
                log("#01", from:self)
                return false
            }
            guard let point = characterPosition(at: index) else {
                log("#02", from:self)
                return false
            }
            
            DispatchQueue.main.async {
                scrollView.contentView.scrollToVisible(NSRect(x: point.x, y: point.y, width: 1, height: 1))
            }
            return true
        }
        
        return false
    }

    private func updateLineNumberDraggingSelection(to lineNumber: Int) {
        // 指定された表示行を含む物理行全体を対象に、
        // horizontalSelectionBaseを固定端として行単位の選択範囲を更新する。
        guard let line = _layoutManager.lines[lineNumber] else { log("#01",from:self); return }
        guard let hardLineRange = textStorage.lineRangeWithEOL(in: line.range) else { log("#02",from:self); return }
        
        let baseIndex = _horizontalSelectionBase ?? caretIndex
        
        if hardLineRange.upperBound > baseIndex {
            selectionRange = baseIndex..<hardLineRange.upperBound
        } else {
            selectionRange = hardLineRange.lowerBound..<baseIndex
        }
    }

    private func lineNumberForDraggingLocation(_ location: CGPoint, layoutRects: KLayoutRects) -> Int? {
        guard layoutManager.lineCount > 0 else { return nil }

        let rawLineNumber = Int((location.y - layoutRects.textEdgeInsets.top) / layoutManager.lineHeight)
        return min(max(rawLineNumber, 0), layoutManager.lineCount - 1)
    }

    private func clampedDraggingLocation(_ location: CGPoint, layoutRects: KLayoutRects) -> CGPoint {
        let textRect = layoutRects.textRegion.rect
        
        let minX = textRect.minX + layoutRects.horizontalInsets
        let maxX = textRect.maxX - layoutRects.textEdgeInsets.right
        let minY = textRect.minY + layoutRects.textEdgeInsets.top
        let maxY = textRect.minY + CGFloat(_layoutManager.lineCount) * _layoutManager.lineHeight + layoutRects.textEdgeInsets.top
        
        return CGPoint(
            x: min(max(location.x, minX), maxX),
            y: min(max(location.y, minY), maxY)
        )
    }




    
    // MARK: - DraggingSource methods
    
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        switch context {
        case .withinApplication:
            return [.copy, .move]
        case .outsideApplication:
            return [.copy]
        @unknown default:
            return []
        }
    }
    
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        //log("Dragging session ended", from: self)
        
        terminateDraggingOperation()
        updateCaretPosition()
    }
    
    // MARK: - DraggingDestination methods
    
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let pb = sender.draggingPasteboard

        // Finder 等からのファイルURL
        if pb.canReadObject(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) {
            return .copy
        }

        // 文字列
        if pb.canReadObject(forClasses: [NSString.self], options: nil) {
            return .copy
        }

        return []
    }

    
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard

        let locationInView = convert(sender.draggingLocation, from: nil)
        guard let layoutRects = _layoutManager.makeLayoutRects() else { log("layoutRects is nil", from: self); return false }

        // ドロップ先インデックスを確定（テキスト領域以外は拒否）
        let dropIndex: Int
        switch layoutRects.regionType(for: locationInView) {
        case .text(let index, _):
            dropIndex = index
        default:
            return false
        }

        // ---- 1) Finder等からのファイルURLドロップ（優先） ----
        if let urls = readDroppedFileURLs(from: pasteboard), !urls.isEmpty {
            return insertDroppedFileURLs(urls, at: dropIndex, modifiers: NSEvent.modifierFlags)
        }
        
        // ---- 2) ブラウザ等からのWeb URLドロップ ----
        if let urls = readDroppedWebURLs(from: pasteboard), !urls.isEmpty {
            return insertDroppedWebURLs(urls, at: dropIndex, modifiers: NSEvent.modifierFlags)
        }

        // ---- 3) 文字列ドロップ ----
        guard let items = pasteboard.readObjects(forClasses: [NSString.self], options: nil) as? [String],
              let rawDroppedString = items.first else {
            log("items is nil", from: self)
            return false
        }

        let droppedString = rawDroppedString.normalizedString

        let isSenderMyself = sender.draggingSource as AnyObject? === self
        let isOptionKeyPressed = NSEvent.modifierFlags.contains(.option)

        // 自身のdrag and dropで現在の選択範囲内部をポイントした場合は無効。
        if isSenderMyself && selectionRange.contains(dropIndex) { return false }

        if isOptionKeyPressed || !isSenderMyself { // .copy
            guard let edit = replaceText(in: dropIndex..<dropIndex, with: droppedString) else { return false }
            selectionRange = edit.insertedRange
        } else { // .move
            let selection = selectionRange
            if selection.isEmpty || dropIndex == selection.upperBound { return true }

            let movedString = textStorage.string(in: selection)
            let delegate = NSApp.delegate as? AppDelegate
            let previousDeleteBuffer = delegate?.deleteBuffer

            // 移動を一回の編集にする。削除後に別の書記素へ結合したり、
            // 挿入が失敗して元の文字列だけ失われたりすることを避ける。
            let targetRange: Range<Int>
            let replacement: String
            let movedBytes: Range<Int>
            if dropIndex < selection.lowerBound {
                let intervening = textStorage.string(in: dropIndex..<selection.lowerBound)
                targetRange = dropIndex..<selection.upperBound
                replacement = movedString + intervening
                movedBytes = 0..<movedString.utf8.count
            } else {
                let intervening = textStorage.string(in: selection.upperBound..<dropIndex)
                targetRange = selection.lowerBound..<dropIndex
                replacement = intervening + movedString
                let start = intervening.utf8.count
                movedBytes = start..<(start + movedString.utf8.count)
            }
            guard let edit = replaceText(in: targetRange, with: replacement) else { return false }
            // 置換範囲全体ではなく、従来どおり移動元の選択を削除バッファへ格納。
            if let delegate, let previousDeleteBuffer {
                delegate.deleteBuffer = selection.count >= 2 ? movedString : previousDeleteBuffer
            }
            selectionRange = insertedSubrange(movedBytes, in: edit) ?? edit.insertedRange
        }
        return true
    }
    
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        return true
    }
    
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let draggingLocationInWindow = sender.draggingLocation
        let locationInView = convert(draggingLocationInWindow, from: nil)
        
        let isOptionKeyPressed = NSEvent.modifierFlags.contains(.option)
        let isSenderMyself = sender.draggingSource as AnyObject? === self
        let dragOperation: NSDragOperation = isSenderMyself ?  (isOptionKeyPressed ? .copy : .move) : .copy
        //log("dragOperation: \(dragOperation), isSenderMyself: \(isSenderMyself)", from: self)
        
        // 該当位置の文字インデックスを取得
        guard let layoutRects = _layoutManager.makeLayoutRects() else { log("layoutRects is nil", from: self); return []}
        switch layoutRects.regionType(for: locationInView) {
        case .text(let index, _):
            // キャレットを一時的に移動（選択範囲は変更しない）
            moveDropCaret(to: index)
            return dragOperation
            
        default:
            // テキスト領域外の場合はキャレットを非表示にしてコピーを拒否
            hideDropCaret()
            return []
        }
    }
    
    // ドロップ用のキャレット位置へ移動（通常の updateCaretPosition を使わない）
    private func moveDropCaret(to index: Int) {
        guard let point = characterPosition(at: index) else { log("#01",from:self); return }
        _caretView.updateFrame(x: point.x, y: point.y, height: _layoutManager.lineHeight)
        _caretView.isHidden = false
        
        guard let scrollView = self.enclosingScrollView else { log("#02",from:self); return }
        DispatchQueue.main.async {
            scrollView.contentView.scrollToVisible(NSRect(x:point.x, y:point.y, width: 1, height: 1))
        }
    }
    
    // ドロップ候補がなくなった場合にキャレットを非表示に
    private func hideDropCaret() {
        _caretView.isHidden = true
    }
    
    // Finder 等からドロップされた fileURL を読む
    private func readDroppedFileURLs(from pasteboard: NSPasteboard) -> [URL]? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        guard let objs = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return nil
        }
        return objs
    }
    
    // ブラウザ等からドロップされたURLを読む（file:// は除外）
    private func readDroppedWebURLs(from pasteboard: NSPasteboard) -> [URL]? {
        guard let objs = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] else {
            return nil
        }

        let webURLs = objs.filter { url in
            guard !url.isFileURL else { return false }
            guard let scheme = url.scheme?.lowercased() else { return false }
            
            let permittedSchemes = ["http", "https", "ftp", "mailto", "tel"]
            
            //return scheme == "http" || scheme == "https"
            return permittedSchemes.contains(scheme)
        }

        return webURLs.isEmpty ? nil : webURLs
    }

    // 現在ドキュメントの基準ディレクトリ（相対パス用）を取得
    private func documentBaseDirectoryURL() -> URL? {
        guard let doc = window?.windowController?.document else { return nil }
        guard let fileURL = doc.fileURL ?? nil else { return nil }
        return fileURL.deletingLastPathComponent()
    }


    // baseDir から見た相対パスを可能な限り生成する。
    // - 同一ボリューム上なら ../ を使って相対化する
    // - ルート（例: /Volumes/XXX）が異なる等で相対化が破綻する場合のみ absolute を返す
    private func makeRelativePathIfPossible(fileURL: URL, baseDir: URL) -> String {
        let basePath = baseDir.standardizedFileURL.path
        let filePath = fileURL.standardizedFileURL.path

        let baseComps = (basePath as NSString).pathComponents
        let fileComps = (filePath as NSString).pathComponents

        if baseComps.isEmpty || fileComps.isEmpty {
            return filePath
        }

        // 共通プレフィックス長を求める
        var commonCount = 0
        while commonCount < baseComps.count && commonCount < fileComps.count {
            if baseComps[commonCount] != fileComps[commonCount] { break }
            commonCount += 1
        }

        // ルートが一致しない（例: /Volumes/A と /Volumes/B）場合は相対化が破綻するので absolute
        // 目安として先頭（"/"）に続くトップレベルまで一致しない場合は諦める
        if commonCount < 2 {
            return filePath
        }

        // baseDir から共通部まで戻る分の ".."
        let upCount = max(0, baseComps.count - commonCount)
        var relComps: [String] = []
        relComps.reserveCapacity(upCount + (fileComps.count - commonCount))

        for _ in 0..<upCount {
            relComps.append("..")
        }

        // 目的地側の残り
        relComps.append(contentsOf: fileComps.dropFirst(commonCount))

        // 同一ディレクトリなどで空になった場合は "." にする（ここでは起きにくいが保険）
        if relComps.isEmpty {
            return "."
        }

        return relComps.joined(separator: "/")
    }

    // file drop の挿入本体
    private func insertDroppedFileURLs(_ urls: [URL], at index: Int, modifiers: NSEvent.ModifierFlags) -> Bool {
        // モード判定：
        //  - cmd+opt : 内容挿入
        //  - opt     : 絶対パス
        //  - none    : 相対パス（可能なら）/ できなければ絶対パス
        //  - shift   : パスについて.htmlの場合のみaタグ挿入とする。
        let isInsertContents = modifiers.contains(.command) && modifiers.contains(.option)
        let isAbsolutePath = modifiers.contains(.option) && !isInsertContents
        let isInHtmlMode = modifiers.contains(.shift)

        if isInsertContents {
            return insertDroppedFileContents(urls, at: index)
        } else {
            return insertDroppedFilePaths(urls, at: index, absolute: isAbsolutePath, tagMode: isInHtmlMode)
        }
    }
    
    private func insertDroppedWebURLs(_ urls: [URL], at index: Int, modifiers: NSEvent.ModifierFlags) -> Bool {
        // モード判定：
        //  - shift   : パスについて.htmlの場合のみaタグ挿入とする。
        
        let webURLString = urls[0].absoluteString
        
        if textStorage.parser.type == .html, modifiers.contains(.shift) {
            let selection = selectionRange
            
            let selectedString = selection.count == 0 ? webURLString : textStorage.string(in: selection)
            let tagString = "<a href=\"\(webURLString)\">\(selectedString)</a>"
            guard let edit = replaceText(in: selection, with: tagString) else { return false }
            selectionRange = edit.insertedRange
            return true
        }
        
        guard let edit = replaceText(in: index..<index, with: webURLString) else { return false }
        selectionRange = edit.insertedRange
        
        return true
        
    }

    private func insertDroppedFilePaths(_ urls: [URL], at index: Int, absolute: Bool, tagMode: Bool) -> Bool {
        let baseDir = documentBaseDirectoryURL()

        // 複数は改行区切り（実用性優先）
        let paths: [String] = urls.map { url in
            //if !absolute, let baseDir, let rel = makeRelativePathIfPossible(fileURL: url, baseDir: baseDir) {
            if !absolute, let baseDir {
                return makeRelativePathIfPossible(fileURL: url, baseDir: baseDir)
            }
            return url.path
        }
        
        // HTMLモードで、pathが1つでかつshift keyが押下されている場合はaタグを挿入する。
        // 絶対パスの冒頭はfile:になるのが本来だが、今のところ実装していない。
        if paths.count == 1, tagMode, textStorage.parser.type == .html {
            let selection = selectionRange
            let fileName = urls[0].lastPathComponent
            let selectedString = selection.count == 0 ? fileName : textStorage.string(in: selection)
            let tagString = "<a href=\"\(paths[0])\">\(selectedString)</a>"
            return replaceText(in: selection, with: tagString) != nil
        }
        
        // 複数ある場合は改行(lf)区切りとする。
        let joined = paths.joined(separator: "\n")

        guard let edit = replaceText(in: index..<index, with: joined) else { return false }

        // パスは全体選択
        selectionRange = edit.insertedRange

        return true
    }

    private func insertDroppedFileContents(_ urls: [URL], at index: Int) -> Bool {
        // 複数の連結規則（現時点は「区切りなし」固定。後でpref化するならここだけ差し替え）
        let separator = ""

        var inserted = ""
        var detectedLogs: [(path: String, enc: KTextEncoding, ret: String.ReturnCharacter)] = []

        for (i, url) in urls.enumerated() {
            do {
                let data = try Data(contentsOf: url)
                let info = try Document.normalizeRawData(from: data)

                if i > 0 { inserted += separator }
                inserted += info.normalizedString

                detectedLogs.append((url.path, info.detectedEncoding, info.detectedReturnCharacter))
            } catch {
                log("File drop read failed: \(url.path), error: \(error)", from: self)
                NSSound.beep()
                return false
            }
        }

        guard replaceText(in: index..<index, with: inserted) != nil else { return false }

        // 内容は後端にキャレット（編集通知で設定済み）。

        // 検出結果をユーザログに出す（KLogがある前提。なければ log() に寄せてください）
        for item in detectedLogs {
            KLog.shared.log(
                id: "TextView:Drop",
                message: "Dropped file decoded: \(item.path) (encoding: \(item.enc), newline: \(item.ret))"
            )
        }

        return true
    }

    
    
    // MARK: - Search Functions
    
    @discardableResult
    func search(for direction: KDirection = .forward) -> Bool {
        guard let engine = makePanelSearchEngine() else {
            NSSound.beep()
            return false
        }

        if let result = engine.searchAdvancingIfNeeded(
            in: textStorage,
            anchorRange: selectionRange,
            direction: direction
        ) {
            selectionRange = result
            centerSelectionInVisibleArea(nil)
            return true
        }

        let wrappedAnchorRange = wrappedSearchAnchorRange(for: direction)

        guard let wrappedResult = engine.searchAdvancingIfNeeded(
            in: textStorage,
            anchorRange: wrappedAnchorRange,
            direction: direction
        ) else {
            NSSound.beep()
            return false
        }

        selectionRange = wrappedResult
        centerSelectionInVisibleArea(nil)
        
        let delay = _isSmoothScrollEnabled ? _smoothScrollDuration + _searchWrapIndicatorDelayMargin  : 0.0

        // smooth scrollの後にSearchWrapIndicatorを表示する。
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.showSearchWrapIndicator(for: direction)
        }

        return true
    }
    
    @discardableResult
    func search(for direction: KDirection, anchorRange: Range<Int>) -> Range<Int>? {
        guard let engine = makePanelSearchEngine() else {
            return nil
        }
        return engine.searchAdvancingIfNeeded(in: textStorage, anchorRange: anchorRange, direction: direction)
    }
    
    @discardableResult
    func replace() -> Bool {
        if selectionRange.isEmpty {
            NSSound.beep()
            return false
        }
        guard let entry = makePanelSearchEntry() else {
            NSSound.beep()
            return false
        }
        
        let (count, _) = replaceAll(for: selectionRange, entry: entry)
        if count == 0 { return false }
        
        updateCaretPosition()
        scrollCaretToVisible()
        return true
    }
    
    @discardableResult
    func replaceAll() -> Bool {
        if textStorage.count == 0 {
            NSSound.beep()
            return false
        }
        guard let entry = makePanelSearchEntry() else {
            NSSound.beep()
            return false
        }
        
        let targetRange: Range<Int>
        
        let selectionOnly = UserDefaults.standard.bool(forKey: KDefaultSearchKey.selectionOnly)
        if selectionOnly {
            targetRange = selectionRange
        } else {
            targetRange = 0..<textStorage.count
        }
        
        let (count, resultRange) = replaceAll(for: targetRange, entry: entry)
        var postSelection = resultRange
        if postSelection == 0..<textStorage.count {
            postSelection = 0..<0
        }
        selectionRange = postSelection
        
        updateCaretPosition()
        scrollCaretToVisible()
        
        KLog.shared.log(id: "TextView:replaceAll", message: "Replace All: \(count) replacement done.")
        return true
    }
    
    @discardableResult
    func replaceAll(for range: Range<Int>) -> (count: Int, range: Range<Int>) {
        guard let entry = makePanelSearchEntry() else {
            return (0, range)
        }
        return replaceAll(for: range, entry: entry)
    }
    
    @discardableResult
    func replaceAll(for range: Range<Int>, entry: KSearchEntry) -> (count: Int, range: Range<Int>) {
        if range.isEmpty {
            NSSound.beep()
            return (0, range)
        }
        guard range.lowerBound >= 0, range.upperBound <= textStorage.count else {
            log("range is out of bounds.", from: self)
            return (0, range)
        }
        
        let engine: KSearchEngine
        do {
            engine = try KSearchEngine(entry: entry)
        } catch {
            log("searchString is invalid.", from: self)
            NSSound.beep()
            return (0, range)
        }
        
        guard let result = engine.replaceAll(in: textStorage, range: range) else {
            log("replaceAll failed.", from: self)
            return (0, range)
        }
        
        guard result.count > 0 else {
            return (0, range)
        }
        
        guard let edit = replaceText(in: range, with: result.string) else { return (0, range) }
        return (result.count, edit.insertedRange)
    }
    
    private func makePanelSearchEntry() -> KSearchEntry? {
        let entry = KSearchPanel.shared.searchEntry
        guard !entry.searchString.isEmpty else {
            log("searchString is empty.", from: self)
            return nil
        }
        return entry
    }
    
    func makePanelSearchEngine() -> KSearchEngine? {
        guard let entry = makePanelSearchEntry() else {
            return nil
        }
        
        do {
            return try KSearchEngine(entry: entry)
        } catch {
            log("searchString is invalid.", from: self)
            return nil
        }
    }
    
    private func wrappedSearchAnchorRange(for direction: KDirection) -> Range<Int> {
        switch direction {
        case .forward:
            return 0..<0

        case .backward:
            return textStorage.count..<textStorage.count
        }
    }

    private func showSearchWrapIndicator(for direction: KDirection) {
        _searchWrapIndicatorView?.removeFromSuperview()

        let symbol: String
        switch direction {
        case .forward:
            symbol = "↻"

        case .backward:
            symbol = "↺"
        }

        let indicatorView = KSearchWrapIndicatorView(symbol: symbol)
        _searchWrapIndicatorView = indicatorView

        addSubview(indicatorView)

        let visible = visibleRect
        indicatorView.frame.origin = CGPoint(
            x: visible.midX - indicatorView.frame.width / 2,
            y: visible.midY - indicatorView.frame.height / 2
        )

        indicatorView.showAndFadeOut { [weak self, weak indicatorView] in
            guard let self, let indicatorView else { return }

            if self._searchWrapIndicatorView === indicatorView {
                self._searchWrapIndicatorView = nil
            }

            indicatorView.removeFromSuperview()
        }
    }
    
    
    // MARK: - Notifications

    @objc private func windowBecameKey(_ notification: Notification) {
        updateCaretActiveStatus()
    }

    @objc private func windowResignedKey(_ notification: Notification) {
        updateCaretActiveStatus()
    }

    @objc private func clipViewBoundsDidChange(_ notification: Notification) {
        guard let contentBounds = enclosingScrollView?.contentView.bounds
        else { log("cvBounds==nil", from: self); return }

        // 10万文字以上のときは live resize 中の「サイズ変化」による余計な再描画要求を抑止する。
        // ただし横スクロール（origin.xの変化）は caret の表示制御があるので最低限追従する。
        if _isFrozenDuringLiveResize {
            if contentBounds.origin.x != _prevContentViewBounds.origin.x {
                if let layoutRects = _layoutManager.makeLayoutRects(),
                   let contentView = enclosingScrollView?.contentView {
                    guard let pos = characterPosition(at: caretIndex) else { log("#01",from:self); return }
                    let currentX = pos.x - layoutRects.horizontalInsets - contentView.bounds.minX

                    // 選択が空のときだけ表示可。行番号領域に隠れたら消す。
                    _caretView.isHidden = !selectionRange.isEmpty || (currentX < 0)
                }

                _prevContentViewBounds = contentBounds
                syncCompletionMenu()
                needsDisplay = true
            } else {
                _prevContentViewBounds = contentBounds
            }
            return
        }

        if contentBounds.origin.x != _prevContentViewBounds.origin.x {
            if let layoutRects = _layoutManager.makeLayoutRects(),
               let contentView = enclosingScrollView?.contentView {
                guard let pos = characterPosition(at: caretIndex) else { log("#02",from:self); return }
                let currentX = pos.x - layoutRects.horizontalInsets - contentView.bounds.minX

                // 選択が空のときだけ表示可。行番号領域に隠れたら消す。
                _caretView.isHidden = !selectionRange.isEmpty || (currentX < 0)
            }
        }

        _prevContentViewBounds = contentBounds
        syncCompletionMenu()
        needsDisplay = true
    }

    
    
    
    
    
    // MARK: - NSTextInputClient Implementation

    func hasMarkedText() -> Bool {
        _replacementRange != nil && _markedText.length > 0
    }

    func markedRange() -> NSRange {
        guard let range = markedTextRange else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(range)
    }

    func selectedRange() -> NSRange {
        if let marked = markedTextRange {
            let selected = clampedMarkedSelection(_selectedRangeInMarkedText, length: _markedText.length)
            return NSRange(location: marked.lowerBound + selected.location, length: selected.length)
        }
        guard let selected = textStorage.utf16Range(for: selectionRange) else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(selected)
    }

    private func clampedMarkedSelection(_ selection: NSRange, length: Int) -> NSRange {
        let location = selection.location == NSNotFound ? length : max(0, min(selection.location, length))
        return NSRange(location: location, length: max(0, min(selection.length, length - location)))
    }

    private func inputTextContext() -> KInputTextContext? {
        if hasMarkedText() {
            return KInputTextContext(storage: textStorage, replacementRange: _replacementRange,
                                     markedText: _markedText)
        }
        return KInputTextContext(storage: textStorage)
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        endYankCycle()

        let rawString: String
        if let str = string as? String { rawString = str }
        else if let attrStr = string as? NSAttributedString { rawString = attrStr.string }
        else { return }

        _ = validateCompositionState()
        let normalized = rawString.normalizedString

        // 通常入力・変換確定では実ストレージの範囲をそのまま使用。
        // 明示されたUTF-16範囲に限り、仮想文書の座標変換を行う。
        if replacementRange.location == NSNotFound {
            let range = _replacementRange ?? selectionRange
            guard replaceText(in: range, with: normalized) != nil else { return }
            clearCompositionState()
            return
        }

        guard let incoming = KInputTextContext.checkedRange(replacementRange),
              let context = inputTextContext() else { return }
        // 変換開始時の実置換範囲を再通知するIMEとの互換性。
        let requested: Range<Int>
        if let mark = context.markedRange, let rep = _replacementRange,
           textStorage.utf16Range(for: rep) == incoming {
            requested = mark
        } else {
            requested = incoming
        }

        guard let plan = context.replacement(for: requested, with: NSAttributedString(string: normalized)),
              let edit = replaceText(in: plan.range, with: plan.text.string) else { return }
        clearCompositionState()
        let offset = plan.caretByteOffset
        if let caret = insertedSubrange(offset..<offset, in: edit)?.lowerBound,
           caret != caretIndex {
            caretIndex = caret
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let attrString: NSAttributedString
        if let str = string as? String { attrString = NSAttributedString(string: str) }
        else if let attr = string as? NSAttributedString { attrString = attr }
        else { return }

        // OS標準IME/AquaSKKは空文字列で変換終了を通知する場合がある。
        guard attrString.length > 0 else { unmarkText(); return }
        _ = validateCompositionState()

        var range: Range<Int>
        var marked = attrString
        var insertedStart = 0
        let wasComposing = hasMarkedText()

        if replacementRange.location == NSNotFound {
            range = _replacementRange ?? selectionRange
        } else {
            guard var requested = KInputTextContext.checkedRange(replacementRange),
                  let context = inputTextContext() else { return }
            if let mark = context.markedRange, let rep = _replacementRange {
                if textStorage.utf16Range(for: rep) == requested {
                    // 従来の実置換範囲を明示する場合は未確定部分全体を更新。
                    requested = mark
                } else if requested.upperBound < mark.lowerBound || requested.lowerBound > mark.upperBound {
                    // 絶対座標と解釈できない場合のみ、markedText内相対座標を許容。
                    guard requested.upperBound <= mark.count else { return }
                    requested = (mark.lowerBound + requested.lowerBound)..<(mark.lowerBound + requested.upperBound)
                }
            }
            guard let plan = context.replacement(for: requested, with: attrString) else { return }
            range = plan.range
            marked = plan.text
            insertedStart = plan.insertedUTF16Range.lowerBound
        }

        // 初回に選択されていたテキストを削除する従来の仕様を維持する。
        // 明示的な置換範囲は削除前に変換しておく。
        if !wasComposing && !selectionRange.isEmpty && range == selectionRange {
            guard let edit = replaceText(in: range, with: "") else { return }
            let caret = edit.caretAfterEdit
            range = caret..<caret
        }
        // FakeLineは一つの物理行を置き換えるため、明示された複数行への
        // 再変換は無理に行わない（初回の選択削除は上で実行済み）。
        guard textStorage.lineIndex(at: range.lowerBound) == textStorage.lineIndex(at: range.upperBound) else {
            return
        }

        let fixed = NSMutableAttributedString(attributedString: marked)
        fixed.addAttribute(.font, value: textStorage.baseFont,
                           range: NSRange(location: 0, length: fixed.length))
        let relative = clampedMarkedSelection(selectedRange, length: attrString.length)
        _selectedRangeInMarkedText = NSRange(location: insertedStart + relative.location, length: relative.length)

        if selectionRange != range.lowerBound..<range.lowerBound {
            caretIndex = range.lowerBound
        }
        _replacementRange = range
        _markedText = fixed
        _caretView.isHidden = true
        needsDisplay = true
    }

    func unmarkText() {
        clearCompositionState()
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [
            .underlineStyle,
            .underlineColor
        ]
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let requested = KInputTextContext.checkedRange(range),
              let result = inputTextContext()?.attributedSubstring(for: requested) else { return nil }
        actualRange?.pointee = NSRange(result.actualRange)
        return result.text
    }

    func characterIndex(for point: NSPoint) -> Int {
        guard let window else { return NSNotFound }
        let windowPoint = window.convertPoint(fromScreen: point)
        let viewPoint = convert(windowPoint, from: nil)
        guard let layoutRects = layoutManager.makeLayoutRects() else { return NSNotFound }

        switch layoutRects.regionType(for: viewPoint) {
        case let .text(index, _):
            let clamped = max(0, min(index, textStorage.count))
            if hasMarkedText() {
                return inputTextContext()?.virtualOffset(atDocumentIndex: clamped) ?? NSNotFound
            }
            return textStorage.utf16Range(for: clamped..<clamped)?.lowerBound ?? NSNotFound
        case .lineNumber, .outside:
            return NSNotFound
        }
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let index: Int
        let offset: Int
        if let rep = _replacementRange, let mark = markedTextRange {
            // 仮想文書上のUTF-16座標を、未確定文字列内の座標へ変換する。
            if let requested = KInputTextContext.checkedRange(range),
               requested.lowerBound >= mark.lowerBound, requested.lowerBound <= mark.upperBound {
                let lower = requested.lowerBound - mark.lowerBound
                let upper = min(requested.upperBound, mark.upperBound) - mark.lowerBound
                let relative = lower..<upper
                if let window,
                   let result = _layoutManager.lines.firstRectForMarkedText(replacementRange: rep,
                                                                            attrString: _markedText,
                                                                            range: relative) {
                    actualRange?.pointee = NSRange(location: mark.lowerBound + result.actualRange.lowerBound,
                                                   length: result.actualRange.count)
                    return window.convertToScreen(convert(result.rect, to: nil))
                }
            }

            // 範囲が不明、またはFakeLineを生成できない場合は従来の位置を使う。
            index = rep.lowerBound
            offset = mark.lowerBound
        } else {
            guard let requested = KInputTextContext.checkedRange(range),
                  let context = inputTextContext(),
                  let mapped = context.documentIndex(atVirtualOffset: requested.lowerBound),
                  let utf16 = textStorage.utf16Range(for: mapped..<mapped)?.lowerBound else { return .zero }
            index = mapped
            offset = utf16
        }
        guard let window, let point = _layoutManager.lines.pointForFirstRect(for: index) else { return .zero }
        let screenPoint = window.convertPoint(toScreen: convert(point, to: nil))
        actualRange?.pointee = NSRange(location: offset, length: 0)
        return NSRect(x: screenPoint.x, y: screenPoint.y, width: 1, height: _layoutManager.lineHeight)
    }

    func baselineDelta(for characterIndex: Int) -> CGFloat {
        0
    }

    func windowLevel() -> Int {
        0
    }
    

    private func validateCompositionState() -> Bool {
        if _replacementRange == nil && _markedText.length == 0 { return true }
        guard let rep = _replacementRange, _markedText.length > 0,
              rep.lowerBound >= 0, rep.upperBound <= textStorage.count,
              let selected = KInputTextContext.checkedRange(_selectedRangeInMarkedText),
              selected.upperBound <= _markedText.length else {
            clearCompositionState()
            return false
        }
        return true
    }

    private func clearCompositionState() {
        guard _replacementRange != nil || _markedText.length > 0 else { return }
        _replacementRange = nil
        _markedText = NSAttributedString()
        _selectedRangeInMarkedText = NSRange(location: 0, length: 0)
        updateCaretActiveStatus()
        needsDisplay = true
    }


    // MARK: - KTextView methods (helpers)
    
    
    
    func textStorageDidModify(_ modification: KStorageModified) {
        switch modification {
        case let .textChanged(info):
            _suppressJumpHistoryRecording = true
            defer { _suppressJumpHistoryRecording = false }
            
            let coordinates = info.coordinates
            let request = coordinates.requestedRange
            // originが明示されている編集は、他の分割ビューと同じ位置にいても区別する。
            // 旧来のBool API（originなし）は指定された編集範囲から従来どおり推定する。
            let isOwnEdit = info.origin.map { $0 == ObjectIdentifier(self) }
                ?? (request.lowerBound == selectionRange.lowerBound ||
                    request.upperBound == selectionRange.lowerBound)

            if isOwnEdit {
                caretIndex = coordinates.caretAfterEdit
                scrollSelectionToVisible()
            } else {
                let adjusted = coordinates.adjustedSelection(selectionRange)
                if adjusted != selectionRange {
                    selectionRange = adjusted
                } else {
                    updateCaretPosition()
                }
            }

            // 別ビュー・外部からの編集で未確定範囲がずれないようにする。
            if info.origin != ObjectIdentifier(self), let rep = _replacementRange {
                if coordinates.oldRange.overlaps(rep) ||
                    (rep.isEmpty && coordinates.oldRange.contains(rep.lowerBound)) ||
                    (request.isEmpty && rep.contains(request.lowerBound)) {
                    clearCompositionState()
                } else {
                    _replacementRange = coordinates.adjustedSelection(rep)
                }
            }

            _jumpHistory.adjust(for: info)
            if let buffer = _selectionBuffer {
                _selectionBuffer = coordinates.adjustedSelection(buffer)
            }
            
            updateFrameSizeToFitContent()
            resetCaretControllProperties()
            needsDisplay = true
            
        case .colorChanged(_):
            updateFrameSizeToFitContent()
            updateCaretPosition()
            scrollCaretToVisible()
            needsDisplay = true
            
        case .parserChanged:
            log("parserChanged:",from:self)
        }
    }
    
    private func resetCaretControllProperties() {
        _verticalCaretX = nil
        _verticalSelectionBase = nil
        _horizontalSelectionBase = nil
        _currentLineIndex = nil
    }

    // 別のKTextViewインスタンスから下記の設定を複製する。
    func loadSettings(from textView:KTextView) {
        autoIndent = textView.autoIndent
        wordWrap = textView.wordWrap
        showInvisibleCharacters = textView.showInvisibleCharacters
        visibleInvisibleCharacters = textView.visibleInvisibleCharacters
        showLineNumbers = textView.showLineNumbers
        editMode = textView.editMode
        
        layoutManager.lineSpacing = textView.layoutManager.lineSpacing
        layoutManager.wrapLineOffsetType = textView.layoutManager.wrapLineOffsetType
    }
    
    // このビューが行う編集は必ず編集元を指定し、実際の編集座標を受け取る。
    @discardableResult
    func replaceText(in range: Range<Int>, with string: String) -> KIndexedString.EditCoordinates? {
        textStorage.replaceStringWithResult(in: range, with: string,
                                            origin: ObjectIdentifier(self))?.coordinates
    }

    // 複合置換のうち、入力されたUTF-8の一部分を選択する。
    func insertedSubrange(_ bytes: Range<Int>,
                          in edit: KIndexedString.EditCoordinates) -> Range<Int>? {
        guard bytes.lowerBound >= 0, bytes.upperBound <= edit.insertedByteRange.count else { return nil }
        let start = edit.insertedByteRange.lowerBound
        return textStorage.rangeCoveringUTF8Bytes((start + bytes.lowerBound)..<(start + bytes.upperBound))
    }

    // 現在選択されている文字列を扱う。
    var selectedString: String {
        get { textStorage.string(in: selectionRange) }
        set {
            let selection = selectionRange
            let repString = newValue
            guard let edit = replaceText(in: selection, with: repString) else { return }
            selectionRange = edit.insertedRange
        }
    }
    
    // 現在のところinternalとしているが、将来的に公開レベルを変更する可能性あり。
    func updateFrameSizeToFitContent() {
        
        guard let layoutRects = _layoutManager.makeLayoutRects() else {
            log("_layoutManger.makeLayoutRects() - nil.", from:self)
            return
        }
        
        let textRegionRect = layoutRects.textRegion.rect
        
        let frameSize = frame.size
        let newFrameSize = CGSize(width: textRegionRect.width, height: textRegionRect.height)
        //setFrameSize(CGSize(width: textRegionRect.width, height: textRegionRect.height))
        if frameSize != newFrameSize {
            setFrameSize(newFrameSize)
        }
        enclosingScrollView?.contentView.needsLayout = true
        enclosingScrollView?.reflectScrolledClipView(enclosingScrollView!.contentView)
        enclosingScrollView?.tile()

    }
    
    
    // characterIndex文字目の文字が含まれる行の位置。textRegion左上原点。
    private func linePosition(at characterIndex:Int) -> CGPoint {
        guard let layoutRects = _layoutManager.makeLayoutRects() else { log("#0"); return .zero }
        guard let lineIndex = layoutManager.lines.lineIndex(at: characterIndex) else { log("#1"); return .zero }
        return layoutRects.linePosition(at: lineIndex)
        
    }
    
    // characterIndex文字目の文字の位置。textRegion左上原点。
    // 元々privateだがinternalに変更。
    func characterPosition(at characterIndex:Int) -> CGPoint? {
        guard let layoutRects = layoutManager.makeLayoutRects() else { log("#0"); return nil }
        guard let lineIndex = layoutManager.lines.lineIndex(at: characterIndex) else { log("#1"); return nil }
        
        return layoutRects.characterPosition(lineIndex: lineIndex, characterIndex: characterIndex)
    }
    
    
    // オートスクロール用のメソッド。タイマーから呼び出される。
    private func updateDraggingSelection() {
        guard let window = self.window else { log("updateDraggingSelection: self or window is nil", from:self); return }
        
        // 現在のマウスポインタの位置を取得
        let location = window.mouseLocationOutsideOfEventStream
        
        guard let contentView = self.enclosingScrollView?.contentView else { log("contentView is nil", from:self); return }
        let locationInClipView = contentView.convert(location, from: nil)
        if  contentView.bounds.contains(locationInClipView) {
            // テキストが見えている場所にマウスポインタがある場合はなにもせず待機。
            return
        }
        
        let event = NSEvent.mouseEvent(with: .leftMouseDragged, location: location,
                                       modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                       clickCount: 1, pressure: 0)
        
        if let event = event {
            self.mouseDragged(with: event)
        }
    }
    
    private func terminateDraggingOperation() {
        _dragTimer?.invalidate()
        _dragTimer = nil
        _latestClickedCharacterIndex = nil
        _dragStartPoint = nil
        _prepareDraggingText = false
        _isDraggingFromLineNumber = false
        updateCaretActiveStatus()
    }
    
    private func sendStatusBarUpdateAction() {
        NSApp.sendAction(#selector(KStatusBarUpdateAction.statusBarNeedsUpdate(_:)),
                                         to: nil, from: self)
    }
    
    
    // 行番号ジャンプのためのメソッド
    // 対象を1つないし2つの指定子で指定する。
    // 指定子は「行:文字」で表される文字列で、それぞれ1から始まる行番号・行頭からの文字番号を示す。
    // 番号は省略が可能で、省略した場合は1と見做される。
    // L:C はL行目のC番目の文字、L: はL行目の1番目の文字、:Cは1行目のC番目の文字、:は1行目の1番目の文字を表す。
    // 単独の数値LはL行目全体(行末の改行含む)を表す。
    // 文字番号CはL行目の文字数を越えても問題ない。単にL行目の1文字目から数えてC文字目を表す。
    // 2つの指定子を並べた場合、1つ目と2つ目の示す領域全体を表す。
    // L1:C1 L2:C2 は、L1:C1 から L2:C2までを表す。L1 L2はL1行目からL2行目まで。L1:C1 L2 はL1のC1文字目から行L2の行末まで。
    // +を挟んだ場合、2つ目の指定子は1つ目からの相対指定と見做す。相対指定では省略値を0とする。
    // 例: 10 +2 は 10 12、10:5 +2:3 は 10:5 12:8 と同じ。
    // 3つ目以降の指定子、数値(0-9)・コロン・プラスを除く文字は全てスペーサーと見做される。
    func selectString(with spec: String) -> Range<Int>? {
        struct SpecToken {
            let text: String
            let hasLeadingPlus: Bool
        }

        struct PositionSpec {
            let line: Int
            let column: Int
            let hasColon: Bool
            let isPureLine: Bool
        }

        let newlines = textStorage.newlineIndices
        let docLen = textStorage.count

        func startOfLine(_ line: Int) -> Int? {
            guard line >= 1 else { return nil }
            if line == 1 { return 0 }
            let idx = line - 2
            guard idx < newlines.count else { return nil }
            return newlines[idx] + 1
        }

        func lineEndExclusive(from start: Int) -> Int {
            newlines.first(where: { $0 >= start }) ?? docLen
        }

        func tokenize(_ spec: String) -> [SpecToken]? {
            var tokens: [SpecToken] = []
            var buffer = ""
            var hasLeadingPlus = false
            var sawPlus = false

            func flush() {
                guard !buffer.isEmpty else { return }
                tokens.append(SpecToken(text: buffer, hasLeadingPlus: hasLeadingPlus))
                buffer = ""
                hasLeadingPlus = false
            }

            for char in spec {
                if char.isNumber || char == ":" {
                    buffer.append(char)
                    continue
                }

                if char == "+" {
                    flush()

                    if sawPlus { return nil }
                    sawPlus = true
                    hasLeadingPlus = true
                    continue
                }

                flush()
            }

            flush()

            guard tokens.count <= 2 else { return nil }
            return tokens
        }

        func parseAbsoluteSpec(_ text: String) -> PositionSpec? {
            if let line = Int(text), !text.contains(":") {
                guard line >= 1 else { return nil }
                return PositionSpec(line: line, column: 1, hasColon: false, isPureLine: true)
            }

            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { return nil }

            let lineText = parts.first.map(String.init) ?? ""
            let columnText = parts.count > 1 ? String(parts[1]) : ""

            let line = lineText.isEmpty ? 1 : Int(lineText) ?? 1
            let column = columnText.isEmpty ? 1 : Int(columnText) ?? 1

            guard line >= 1, column >= 1 else { return nil }

            return PositionSpec(line: line, column: column, hasColon: true, isPureLine: false)
        }

        func parseRelativeSpec(_ text: String) -> PositionSpec? {
            if let line = Int(text), !text.contains(":") {
                guard line >= 0 else { return nil }
                return PositionSpec(line: line, column: 0, hasColon: false, isPureLine: true)
            }

            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { return nil }

            let lineText = parts.first.map(String.init) ?? ""
            let columnText = parts.count > 1 ? String(parts[1]) : ""

            let line = lineText.isEmpty ? 0 : Int(lineText) ?? 0
            let column = columnText.isEmpty ? 0 : Int(columnText) ?? 0

            guard line >= 0, column >= 0 else { return nil }

            return PositionSpec(line: line, column: column, hasColon: true, isPureLine: false)
        }

        func rangeForSpec(_ spec: PositionSpec, isRightEdge: Bool) -> (start: Int, end: Int)? {
            if spec.isPureLine {
                guard let start = startOfLine(spec.line) else { return nil }
                let endEx = lineEndExclusive(from: start)
                guard endEx < docLen else { return nil }
                let end = endEx + 1
                return isRightEdge ? (end, end) : (start, end)
            }

            guard let lineStart = startOfLine(spec.line) else { return nil }

            let pos = lineStart + (spec.column - 1)
            return (pos, pos)
        }

        guard let tokens = tokenize(spec), !tokens.isEmpty else { return nil }

        guard !tokens[0].hasLeadingPlus else { return nil }

        guard let firstSpec = parseAbsoluteSpec(tokens[0].text) else { return nil }
        guard let firstRange = rangeForSpec(firstSpec, isRightEdge: false) else { return nil }

        if tokens.count == 1 {
            return firstRange.start..<firstRange.end
        }

        let secondToken = tokens[1]

        let secondSpec: PositionSpec
        if secondToken.hasLeadingPlus {
            guard let relativeSpec = parseRelativeSpec(secondToken.text) else { return nil }

            let line = firstSpec.line + relativeSpec.line
            let column = firstSpec.column + relativeSpec.column

            guard line >= 1, column >= 1 else { return nil }

            secondSpec = PositionSpec(
                line: line,
                column: column,
                hasColon: firstSpec.hasColon || relativeSpec.hasColon,
                isPureLine: firstSpec.isPureLine && relativeSpec.isPureLine
            )
        } else {
            guard let absoluteSpec = parseAbsoluteSpec(secondToken.text) else { return nil }
            secondSpec = absoluteSpec
        }

        guard let secondRange = rangeForSpec(secondSpec, isRightEdge: true) else { return nil }

        guard firstRange.start <= secondRange.start else { return nil }
        return firstRange.start < secondRange.end ? firstRange.start..<secondRange.end : nil
    }


    // mouseDown()などのSelector履歴を残す目的のSelector。
    @objc func clearCaretContext(_ sender: Any?) {
        _setMarkedFlag = false
    }
    
    // キーアサインを無効にするためのダミー。
    @objc func disableKeyBinding(_ sender: Any?) { }
    
    // 繰り返し実行開始のトリガー
    @objc func beginRepeatCountInput(_ sender: Any?) {
        KKeyAssign.shared.isRepeating = true
    }
    
    // キーボードショートカットやメニューから機能を実行するためのメソッド。
    @objc func performUserActions(_ sender: Any?) {
        let actions: [KUserAction]?
        
        if let menuItem = sender as? NSMenuItem {
            actions = menuItem.representedObject as? [KUserAction]
        } else if let actionsArg = sender as? [KUserAction] {
            actions = actionsArg
        } else {
            actions = nil
        }
        
        guard let actions else { log("#01"); return }
        
        let shouldDisableSmoothScroll = KKeyAssign.shared.isRepeating
        let savedIsSmoothScrollEnabled = _isSmoothScrollEnabled
        
        if shouldDisableSmoothScroll {
            _isSmoothScrollEnabled = false
        }
        
        defer {
            if shouldDisableSmoothScroll {
                _isSmoothScrollEnabled = savedIsSmoothScrollEnabled
            }
        }
        
        for action in actions {
            switch action {
            case .selector(let name):
                doCommand(by: Selector(name + ":"))
            case .command(let cmd):
                guard let result = cmd.execute(for: textStorage, in: selectionRange) else { log("#02"); return }
                let string = result.string
                let targetRange = result.options.target == .selection ? selectionRange : 0..<textStorage.count
                guard let edit = replaceText(in: targetRange, with: string) else { return }
                switch result.options.caret {
                case .left: caretIndex = edit.startBoundary.before
                case .right: caretIndex = edit.caretAfterEdit
                case .select: selectionRange = edit.insertedRange
                }
            }
        }
    }


    
    // scrollviewの水平スクローラーのオンオフを設定に追従させる。
    private func applyWordWrapToEnclosingScrollView() {
        guard let scrollView = enclosingScrollView else { return }

        var didChangeScroller = false

        if _wordWrap {
            if scrollView.hasHorizontalScroller {
                scrollView.hasHorizontalScroller = false
                didChangeScroller = true
            }
        } else {
            if !scrollView.hasHorizontalScroller {
                scrollView.hasHorizontalScroller = true
                didChangeScroller = true
            }
        }

        scrollView.tile()

        if didChangeScroller {
            _layoutManager.textViewFrameInvalidated()
            updateFrameSizeToFitContent()
            updateCaretPosition()
            needsDisplay = true
        }
    }
    
    // textviewの周囲にフォーカスリングを表示する必要があるか返す。
    private func shouldShowFocusBorder() -> Bool {
        guard window?.isKeyWindow == true else { return false }
        guard window?.firstResponder === self else { return false }
        // 祖先にある NSSplitView を探す
        var aView: NSView? = self
        while let s = aView, !(s is NSSplitView) { aView = s.superview }
        if let sv = aView as? NSSplitView { return sv.subviews.count > 1 }
        // SplitView不在（=1枚表示）は描かない
        return false
    }
    
    // textviewの周囲にフォーカスリングを表示する。
    @inline(__always)
    private func drawFocusBorderIfNeeded() {
        guard shouldShowFocusBorder() else { return }
        
        let vRect = self.visibleRect                    // ← スクロール中の可視領域（自座標系）
        guard !vRect.isEmpty else { return }
        
        let inset: CGFloat = 0.5
        let innerRect = vRect.insetBy(dx: inset, dy: inset)
        let path = NSBezierPath(roundedRect: innerRect, xRadius: 2, yRadius: 2)
        let accent = NSColor.controlAccentColor
        
        // --- ソフトグロー（外側ふわっと） ---
        NSGraphicsContext.saveGraphicsState()
        let glow = NSShadow()
        glow.shadowOffset = .zero
        glow.shadowBlurRadius = 3              // 2〜4で好み調整
        glow.shadowColor = accent.withAlphaComponent(0.45)
        glow.set()
        
        accent.withAlphaComponent(0.25).setStroke()
        path.lineWidth = 1.0
        
        // 可視領域の内側に収める（グローが外へはみ出さない）
        NSBezierPath(rect: vRect).addClip()
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
        
        // --- 芯のヘアライン ---
        NSGraphicsContext.saveGraphicsState()
        accent.withAlphaComponent(0.4).setStroke()
        path.lineWidth = 1.0
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }
    
    private func scrollClipView(to point: CGPoint) {
        guard let clipView = enclosingScrollView?.contentView else { return }

        if _isSmoothScrollEnabled {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = _smoothScrollDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                clipView.animator().setBoundsOrigin(point)
            }
        } else {
            clipView.setBoundsOrigin(point)
        }

        enclosingScrollView?.reflectScrolledClipView(clipView)
    }


    
    
    
    
    //MARK: - Caret Movement
    
    private func moveCaretVertically(to direction: KDirection, extendSelection: Bool) {
        /*
         private var isVerticalAction: 今回のセレクタが垂直方向にキャレット・選択範囲を動かすか否か。
         private var wasVerticalAction: 前回のセレクタが垂直方向にキャレット・選択範囲を動かしたか否か。
         private var wasVerticalActionWithModifySelection: 前回のセレクタが垂直方向の選択範囲を動かしたか否か。
         private var wasHorizontalActionWithModifySelection: 全体のセレクタが水平方向に選択範囲を動かしたか否か。
         private var verticalCaretX: CGFloat?        // 縦方向にキャレットを移動する際の基準X。
         private var verticalSelectionBase: Int?     // 縦方向に選択範囲を拡縮する際の基準点。
         private var horizontalSelectionBase: Int?   // 横方向に選択範囲を拡縮する際の基準点。
         */
        
        if !wasVerticalActionWithModifySelection && extendSelection {
            _verticalSelectionBase = selectionRange.lowerBound
        }
        if _verticalSelectionBase == nil {
            _verticalSelectionBase = caretIndex
        }
        
        guard let currentLine = layoutManager.lines[currentLineIndex] else { log("currentLine is nil.",from:self); return }
        
        if _verticalCaretX == nil || !wasVerticalAction {
            let indexInLine = caretIndex - currentLine.range.lowerBound
            _verticalCaretX = currentLine.characterOffset(at: indexInLine)
        }
        
        guard let verticalCaretX = _verticalCaretX else { log("_verticalCaretX is nil.",from:self); return }
        guard let verticalSelectionBase = _verticalSelectionBase else { log("_verticalSelectionBase is nil.",from:self); return }
        var newCharacterIndex:Int = 0
        
        if selectionRange.lowerBound < verticalSelectionBase {
            guard let currentLowerBoundLineIndex = layoutManager.lines.lineIndex(at: selectionRange.lowerBound) else { log("currentLowerBoundLine is nil.",from:self); return }
            if currentLowerBoundLineIndex >= 0 {
                let newLineIndex = currentLowerBoundLineIndex + direction.rawValue
                if newLineIndex < 0 || newLineIndex > layoutManager.lines.count - 1 { log("<ok.newLineIndex is out of range.>",from:self); return }
                guard let newLine = layoutManager.lines[newLineIndex] else { log("newLine is nil.",from:self); return }
                let indexInLine = newLine.characterIndex(for: verticalCaretX)
                _currentLineIndex = newLineIndex
                newCharacterIndex = indexInLine + newLine.range.lowerBound
            } else {
                newCharacterIndex = 0
            }
        } else {
            let newLineIndex = currentLineIndex + direction.rawValue
            if newLineIndex < 0 || newLineIndex > layoutManager.lines.count - 1 { log("<ok.newLineIndex is out of range.>",from:self); return }
            guard let newLine = layoutManager.lines[newLineIndex] else { log("newLine is nil.",from:self); return }
            let indexInLine = newLine.characterIndex(for: verticalCaretX)
            _currentLineIndex = newLineIndex
            newCharacterIndex = indexInLine + newLine.range.lowerBound
        }
        
        
        if extendSelection {
            let lower = min(verticalSelectionBase, newCharacterIndex)
            let upper = max(verticalSelectionBase, newCharacterIndex)
            selectionRange = lower..<upper
        } else {
            caretIndex = newCharacterIndex
        }
        
        scrollCaretToVisible()
        
    }
    
    enum KCaretHorizontalMoveKind {
        case character
        case word
        case wordProximal
        case token
        case tokenProximal
        case line
        case paragraph
        case document
    }


    // キーアサイン用のキャレット移動をサポートする関数
    // 水平方向の移動をサポート
    // 既存の moveSelectionHorizontally(for:to:extendSelection:remove:ignoreLeadingSpaces:) を置換
    @discardableResult
    private func moveSelectionHorizontally(
        for kind: KCaretHorizontalMoveKind,
        to direction: KDirection,
        extendSelection: Bool) -> Bool
    {
        let selection = selectionRange
        let shouldExtendSelection = extendSelection || _setMarkedFlag

        if shouldExtendSelection {
            if _setMarkedFlag {
                if _horizontalSelectionBase == nil {
                    _horizontalSelectionBase = caretIndex
                }
            } else {
                if _horizontalSelectionBase == nil || !wasHorizontalActionWithModifySelection {
                    _horizontalSelectionBase = selection.lowerBound
                }
            }
        }

        if kind == .character && !shouldExtendSelection && !selection.isEmpty {
            selectionRange = direction == .forward
            ? selection.upperBound..<selection.upperBound
            : selection.lowerBound..<selection.lowerBound

            _verticalCaretX = nil
            scrollCaretToVisible()
            return true
        }

        let movingSelection: Range<Int>
        if shouldExtendSelection, let base = _horizontalSelectionBase, !selection.isEmpty {
            let movingIndex = (base == selection.lowerBound) ? selection.upperBound : selection.lowerBound
            movingSelection = movingIndex..<movingIndex
        } else {
            movingSelection = selection
        }

        guard let destination = horizontalMoveDestination(
            for: kind,
            movingIndex: movingSelection.lowerBound,
            direction: direction)
        else {
            return false
        }

        let newRange: Range<Int>
        if shouldExtendSelection {
            let base = _horizontalSelectionBase ?? selection.lowerBound
            newRange = min(base, destination)..<max(base, destination)
        } else {
            newRange = destination..<destination
        }

        selectionRange = newRange
        _verticalCaretX = nil
        scrollCaretToVisible()

        return true
    }
    
    @discardableResult
    private func deleteHorizontally(
        for kind: KCaretHorizontalMoveKind,
        to direction: KDirection) -> Bool
    {
        let selection = selectionRange
        let deleteRange: Range<Int>

        if kind == .character {
            if !selection.isEmpty {
                deleteRange = selection
            } else {
                let caretIndex = selection.lowerBound
                let destination = caretIndex + direction.rawValue
                guard destination >= 0 && destination <= textStorage.count else {
                    return false
                }
                deleteRange = min(caretIndex, destination)..<max(caretIndex, destination)
            }
        } else {
            let caretIndex = horizontalDeleteCaretIndex(for: direction)

            guard let range = horizontalDeleteRange(
                for: kind,
                caretIndex: caretIndex,
                direction: direction)
            else {
                return false
            }

            deleteRange = range
        }

        guard !deleteRange.isEmpty else {
            return false
        }

        guard replaceText(in: deleteRange, with: "") != nil else { return false }
        _verticalCaretX = nil
        scrollCaretToVisible()

        return true
    }
    

    private func horizontalMoveDestination(
        for kind: KCaretHorizontalMoveKind,
        movingIndex: Int,
        direction: KDirection) -> Int?
    {
        let count = textStorage.count
        

        switch kind {
        case .character:
            let destination = movingIndex + direction.rawValue
            guard destination >= 0 && destination <= count else {
                return nil
            }
            return destination

        case .word:
            guard let currentWordRange = textStorage.wordRange(forCaretAt: movingIndex) else {
                return nil
            }
            if direction == .forward {
                if movingIndex != currentWordRange.upperBound {
                    return currentWordRange.upperBound
                }
                
                guard let range = nextWordRange(from: movingIndex..<movingIndex) else {
                    return nil
                }
                return range.upperBound
                
                
            } else {
                if movingIndex != currentWordRange.lowerBound {
                    return currentWordRange.lowerBound
                }
                
                guard let range = previousWordRange(from: movingIndex..<movingIndex) else {
                    return nil
                }
                return range.lowerBound
            }
            
        case .wordProximal:
            guard let currentWordRange = textStorage.wordRange(forCaretAt: movingIndex) else {
                return nil
            }
            if direction == .forward {
                if movingIndex != currentWordRange.upperBound {
                    guard let range = nextWordRange(from: currentWordRange.upperBound..<currentWordRange.upperBound) else {
                        return nil
                    }
                    return range.lowerBound
                }
                
                guard let range = nextWordRange(from: movingIndex..<movingIndex) else {
                    return nil
                }
                return range.lowerBound
                
            } else {
                if movingIndex != currentWordRange.lowerBound {
                    guard let range = previousWordRange(from: currentWordRange.lowerBound..<currentWordRange.lowerBound) else {
                        return nil
                    }
                    return range.upperBound
                }
                
                guard let range = previousWordRange(from: movingIndex..<movingIndex) else {
                    return nil
                }
                return range.upperBound
            }

        case .token:
            if direction == .forward {
                guard let range = nextTokenRange(from: movingIndex..<movingIndex) else {
                    return nil
                }
                return range.upperBound
            } else {
                guard let range = previousTokenRange(from: movingIndex..<movingIndex) else {
                    return nil
                }
                return range.lowerBound
            }
        
        case .tokenProximal:
            guard let currentTokenRange = tokenRange(at: movingIndex) else {
                return nil
            }

            if direction == .forward {
                if movingIndex != currentTokenRange.upperBound {
                    guard let range = nextTokenRange(from: currentTokenRange.upperBound..<currentTokenRange.upperBound) else {
                        return nil
                    }
                    return range.lowerBound
                }

                guard let range = nextTokenRange(from: movingIndex..<movingIndex) else {
                    return nil
                }
                return range.lowerBound

            } else {
                if movingIndex != currentTokenRange.lowerBound {
                    guard let range = previousTokenRange(from: currentTokenRange.lowerBound..<currentTokenRange.lowerBound) else {
                        return nil
                    }
                    return range.upperBound
                }

                guard let range = previousTokenRange(from: movingIndex..<movingIndex) else {
                    return nil
                }
                return range.upperBound
            }

        case .line:

            let lineInfo = layoutManager.lines.lineInfo(at: movingIndex)
            guard let line = lineInfo.line else {
                log("line is nil.", from: self)
                return nil
            }

            return direction == .forward ? line.range.upperBound : line.range.lowerBound

        case .paragraph:
            if direction == .forward {
                guard let range = textStorage.lineRange(at: movingIndex) else {
                    log("lineRange is nil.", from: self)
                    return nil
                }
                return range.upperBound
            } else {
                guard let range = textStorage.lineRange(at: movingIndex) else {
                    log("lineRange is nil.", from: self)
                    return nil
                }
                return range.lowerBound
            }

        case .document:
            return direction == .forward ? count : 0
        }
    }
    
    
    private func horizontalDeleteCaretIndex(for direction: KDirection) -> Int
    {
        let selection = selectionRange

        if selection.isEmpty {
            return selection.lowerBound
        }

        return direction == .forward ? selection.upperBound : selection.lowerBound
    }
    
    private func horizontalDeleteRange(
        for kind: KCaretHorizontalMoveKind,
        caretIndex: Int,
        direction: KDirection) -> Range<Int>?
    {
        let caretSelection = caretIndex..<caretIndex

        let destination: Int?
        switch kind {
        case .character:
            let index = caretIndex + direction.rawValue
            guard index >= 0 && index <= textStorage.count else {
                return nil
            }
            destination = index

        case .word:
            if direction == .forward {
                guard let range = nextWordRange(from: caretSelection) else {
                    return nil
                }
                destination = range.upperBound
            } else {
                guard let range = previousWordRange(from: caretSelection) else {
                    return nil
                }
                destination = range.lowerBound
            }
            
        case .wordProximal:
            guard let currentWordRange = textStorage.wordRange(forCaretAt: caretIndex) else {
                return nil
            }

            if direction == .forward {
                if caretIndex != currentWordRange.upperBound {
                    guard let range = nextWordRange(from: currentWordRange.upperBound..<currentWordRange.upperBound) else {
                        return nil
                    }
                    destination = range.lowerBound
                } else {
                    guard let range = nextWordRange(from: caretIndex..<caretIndex) else {
                        return nil
                    }
                    destination = range.lowerBound
                }

            } else {
                if caretIndex != currentWordRange.lowerBound {
                    guard let range = previousWordRange(from: currentWordRange.lowerBound..<currentWordRange.lowerBound) else {
                        return nil
                    }
                    destination = range.upperBound
                } else {
                    guard let range = previousWordRange(from: caretIndex..<caretIndex) else {
                        return nil
                    }
                    destination = range.upperBound
                }
            }

        case .token:
            if direction == .forward {
                guard let range = nextTokenRange(from: caretSelection) else {
                    return nil
                }
                destination = range.upperBound
            } else {
                guard let range = previousTokenRange(from: caretSelection) else {
                    return nil
                }
                destination = range.lowerBound
            }
            
        case .tokenProximal:
            guard let currentTokenRange = tokenRange(at: caretIndex) else {
                return nil
            }

            if direction == .forward {
                if caretIndex != currentTokenRange.upperBound {
                    guard let range = nextTokenRange(from: currentTokenRange.upperBound..<currentTokenRange.upperBound) else {
                        return nil
                    }
                    destination = range.lowerBound
                } else {
                    guard let range = nextTokenRange(from: caretIndex..<caretIndex) else {
                        return nil
                    }
                    destination = range.lowerBound
                }

            } else {
                if caretIndex != currentTokenRange.lowerBound {
                    guard let range = previousTokenRange(from: currentTokenRange.lowerBound..<currentTokenRange.lowerBound) else {
                        return nil
                    }
                    destination = range.upperBound
                } else {
                    guard let range = previousTokenRange(from: caretIndex..<caretIndex) else {
                        return nil
                    }
                    destination = range.upperBound
                }
            }

        case .line:
            let lineInfo = layoutManager.lines.lineInfo(at: caretIndex)
            guard let line = lineInfo.line else {
                log("line is nil.", from: self)
                return nil
            }

            destination = direction == .forward ? line.range.upperBound : line.range.lowerBound

        case .paragraph:
            guard let range = textStorage.lineRange(at: caretIndex) else {
                log("lineRange is nil.", from: self)
                return nil
            }

            destination = direction == .forward ? range.upperBound : range.lowerBound

        case .document:
            destination = direction == .forward ? textStorage.count : 0
        }

        guard let destination else {
            return nil
        }

        return min(caretIndex, destination)..<max(caretIndex, destination)
    }
    
    private func firstPrintableCharacterIndexInParagraph(at index: Int) -> Int?
    {
        guard let range = textStorage.lineRange(at: index) else {
            log("lineRange is nil.", from: self)
            return nil
        }

        return textStorage.skip(in: range, allowed: [FC.space, FC.tab],
                                includeNonASCII: false, direction: .forward)?.upperBound ?? range.lowerBound
    }
    
    @discardableResult
    private func moveSelectionToFirstPrintableCharacterInParagraph(extendSelection: Bool) -> Bool
    {
        let selection = selectionRange
        let shouldExtendSelection = extendSelection || _setMarkedFlag

        if shouldExtendSelection {
            if _setMarkedFlag {
                if _horizontalSelectionBase == nil {
                    _horizontalSelectionBase = caretIndex
                }
            } else {
                if _horizontalSelectionBase == nil || !wasHorizontalActionWithModifySelection {
                    _horizontalSelectionBase = selection.lowerBound
                }
            }
        }

        let movingIndex: Int
        if shouldExtendSelection, let base = _horizontalSelectionBase, !selection.isEmpty {
            movingIndex = (base == selection.lowerBound) ? selection.upperBound : selection.lowerBound
        } else {
            movingIndex = selection.lowerBound
        }

        guard let destination = firstPrintableCharacterIndexInParagraph(at: movingIndex) else {
            return false
        }

        let newRange: Range<Int>
        if shouldExtendSelection {
            let base = _horizontalSelectionBase ?? selection.lowerBound
            newRange = min(base, destination)..<max(base, destination)
        } else {
            newRange = destination..<destination
        }

        selectionRange = newRange
        _verticalCaretX = nil
        scrollCaretToVisible()

        return true
    }
    
    @discardableResult
    private func deleteToBeginningOfParagraphWithoutLeadingSpaces() -> Bool
    {
        let selection = selectionRange
        let caretIndex = selection.isEmpty ? selection.lowerBound : selection.lowerBound

        guard let destination = firstPrintableCharacterIndexInParagraph(at: caretIndex) else {
            return false
        }

        let deleteRange = min(caretIndex, destination)..<max(caretIndex, destination)
        guard !deleteRange.isEmpty else {
            return false
        }

        guard replaceText(in: deleteRange, with: "") != nil else { return false }
        _verticalCaretX = nil
        scrollCaretToVisible()

        return true
    }
    
    
    enum KPageVerticalMoveKind {
        case fullPage
        case halfPage
    }
    
    // 縦方向のキャレット移動のうちページ単位で動作するもの。移動を半分にもできる。
    // キャレットはNSTextViewの挙動のようにキャレットのページ内での位置を再現しない。
    // .forwardの場合には左端最上段、.backwardの場合は左端最下段に表示される。
    private func moveSelectionVertically(for kind: KPageVerticalMoveKind, to direction: KDirection) {
        guard let scrollView = enclosingScrollView else {
            log("enclosingScrollView is nil", from: self)
            return
        }
        let clipView = scrollView.contentView
        guard let layoutRects = layoutManager.makeLayoutRects() else {
            log("layoutRects is nil", from: self)
            return
        }

        let topInset = layoutRects.textEdgeInsets.top
        let lineHeight = layoutManager.lineHeight
        let pageHeight = clipView.bounds.height
        let clipOrigin = clipView.bounds.origin

        // 現在の先頭行インデックスを整数で取得（誤差排除）
        let firstVisibleLineIndex = Int(floor((clipOrigin.y - topInset) / lineHeight))
        let visibleLineCount = Int(floor(pageHeight / lineHeight))

        // ---- 移動量（行数）を算出 ----
        let moveLines: Int
        switch kind {
        case .fullPage:
            moveLines = visibleLineCount
        case .halfPage:
            moveLines = visibleLineCount / 2
        }

        let offsetLines = direction == .forward ? moveLines : -moveLines
        var newFirstVisibleLineIndex = firstVisibleLineIndex + offsetLines
        newFirstVisibleLineIndex = max(0, min(layoutManager.lines.count - 1, newFirstVisibleLineIndex))

        // ---- スクロール位置を整数行単位で決定 ----
        let newY = CGFloat(newFirstVisibleLineIndex) * lineHeight + topInset
        //clipView.scroll(to: CGPoint(x: clipOrigin.x, y: newY))
        scrollClipView(to: CGPoint(x: clipOrigin.x, y: newY))
        scrollView.reflectScrolledClipView(clipView)

        // ---- キャレット位置の決定 ----
        let targetLineIndex: Int
        switch direction {
        case .forward:
            targetLineIndex = newFirstVisibleLineIndex
        case .backward:
            targetLineIndex = min(layoutManager.lines.count - 1,
                                  newFirstVisibleLineIndex + visibleLineCount - 1)
        }

        guard let line = layoutManager.lines[targetLineIndex] else {
            log("target line out of range", from: self)
            return
        }

        // キャレットを左端に固定
        caretIndex = line.range.lowerBound

    }




    
    // ページスクロール専用のメソッド。キャレット移動なし。
    // line毎のスクロールを廃止。代りにハーフページ移動を導入。テスト未。
    private func scrollVertically(for kind:KPageVerticalMoveKind, to direction:KDirection) {
        guard let scrollView = enclosingScrollView else { log("enclosingScrollView is nil",from: self); return }
        guard let documentBounds = scrollView.documentView?.bounds else { log("documentView is nil",from: self); return }
        let clipView = scrollView.contentView
        let lineHeight = layoutManager.lineHeight
        let pageHeight = clipView.bounds.height
        let clipViewOrigin = clipView.bounds.origin
        
        let overlapLineCount = 1.0
        let overLapHeight = overlapLineCount * lineHeight
                
        var y = 0.0
        switch direction {
        case .forward:
            switch kind {
                /*
            case .page: y = min(documentBounds.height - clipView.bounds.height, clipViewOrigin.y + pageHeight - overLapHeight)
            case .line: y = min(documentBounds.height - clipView.bounds.height, clipViewOrigin.y + lineHeight)*/
            case .fullPage: y = min(documentBounds.height - clipView.bounds.height, clipViewOrigin.y + pageHeight - overLapHeight)
            case .halfPage: y = min(documentBounds.height - clipView.bounds.height, clipViewOrigin.y + pageHeight / 2 - overLapHeight)
            }
        case .backward:
            switch kind {
                /*
            case .page: y = max(0, clipViewOrigin.y - pageHeight + overLapHeight)
            case .line: y = max(0, clipViewOrigin.y - lineHeight)*/
            case .fullPage: y = max(0, clipViewOrigin.y - pageHeight + overLapHeight)
            case .halfPage: y = max(0, clipViewOrigin.y - pageHeight / 2 + overLapHeight)
            }
        }
        // サブピクセル丸め
        y = y.rounded(.toNearestOrAwayFromZero)
        
        let point = CGPoint(x: clipViewOrigin.x, y: y)
        //clipView.scroll(to: point)
        scrollClipView(to: point)
        scrollView.reflectScrolledClipView(clipView)
    }
    

    
    // MARK: - Vertical Movement
    
    @IBAction override func moveUp(_ sender: Any?) {
        if completion.isInCompletionMode, completion.nowCompleting {
            completion.selectPrevious()
            syncCompletionMenu()
            needsDisplay = true
            return
        }
        moveCaretVertically(to: .backward, extendSelection: false)
    }
    
    @IBAction override func moveDown(_ sender: Any?) {
        if completion.isInCompletionMode, completion.nowCompleting {
            completion.selectNext()
            syncCompletionMenu()
            needsDisplay = true
            return
        }
        moveCaretVertically(to: .forward, extendSelection: false)
    }
    
    @IBAction override func moveUpAndModifySelection(_ sender: Any?) {
        moveCaretVertically(to: .backward, extendSelection: true)
    }
    
    @IBAction override func moveDownAndModifySelection(_ sender: Any?) {
        moveCaretVertically(to: .forward, extendSelection: true)
    }
    
    // Page.
    @IBAction override func pageUp(_ sender: Any?) {
        //moveSelectionVertically(for: .page, to: .backward, extendSelection: false)
        moveSelectionVertically(for: .fullPage, to: .backward)
    }
    
    @IBAction override func pageDown(_ sender: Any?) {
        //moveSelectionVertically(for: .page, to: .forward, extendSelection: false)
        moveSelectionVertically(for: .fullPage, to: .forward)
    }
    
    @IBAction func pageUpHalf(_ sender: Any?) {
        moveSelectionVertically(for: .halfPage, to: .backward)
    }
    
    @IBAction func pageDownHalf(_ sender: Any?) {
        moveSelectionVertically(for: .halfPage, to: .forward)
    }
    
    /*
    @IBAction override func pageUpAndModifySelection(_ sender: Any?) {
        moveSelectionVertically(for: .page, to: .backward, extendSelection: true)
    }
    
    @IBAction override func pageDownAndModifySelection(_ sender: Any?) {
        moveSelectionVertically(for: .page, to: .forward, extendSelection: true)
    }
    */
    
    // MARK: - Horizontal Movement
    
    // Character.
    @IBAction override func moveLeft(_ sender: Any?) {
        moveSelectionHorizontally(for: .character, to: .backward, extendSelection: false)
    }
    
    @IBAction override func moveRight(_ sender: Any?) {
        moveSelectionHorizontally(for: .character, to: .forward, extendSelection: false)
    }
    
    @IBAction override func moveLeftAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .character, to: .backward, extendSelection: true)
    }
    
    @IBAction override func moveRightAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .character, to: .forward, extendSelection: true)
    }
    
    
    // Word.
    @IBAction override func moveWordLeft(_ sender: Any?) {
        moveSelectionHorizontally(for: .word, to: .backward, extendSelection: false)
    }
    
    @IBAction override func moveWordRight(_ sender: Any?) {
        moveSelectionHorizontally(for: .word, to: .forward, extendSelection: false)
    }
    
    @IBAction override func moveWordLeftAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .word, to: .backward, extendSelection: true)
    }
    
    @IBAction override func moveWordRightAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .word, to: .forward, extendSelection: true)
    }
    
    @IBAction func moveWordProximalLeft(_ sender: Any?) {
        moveSelectionHorizontally(for: .wordProximal, to: .backward, extendSelection: false)
    }
    
    @IBAction func moveWordProximalRight(_ sender: Any?) {
        moveSelectionHorizontally(for: .wordProximal, to: .forward, extendSelection: false)
    }
    
    @IBAction func moveWordProximalLeftAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .wordProximal, to: .backward, extendSelection: true)
    }
    
    @IBAction func moveWordProximalRightAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .wordProximal, to: .forward, extendSelection: true)
    }
    
    
    // Token. (whitespace-delimited)
    @IBAction func moveTokenLeft(_ sender: Any?) {
        moveSelectionHorizontally(for: .token, to: .backward, extendSelection: false)
    }
    
    @IBAction func moveTokenRight(_ sender: Any?) {
        moveSelectionHorizontally(for: .token, to: .forward, extendSelection: false)
    }
    
    @IBAction func moveTokenLeftAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .token, to: .backward, extendSelection: true)
    }
    
    @IBAction func moveTokenRightAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .token, to: .forward, extendSelection: true)
    }
    
    @IBAction func moveTokenProximalLeft(_ sender: Any?) {
        moveSelectionHorizontally(for: .tokenProximal, to: .backward, extendSelection: false)
    }

    @IBAction func moveTokenProximalRight(_ sender: Any?) {
        moveSelectionHorizontally(for: .tokenProximal, to: .forward, extendSelection: false)
    }

    @IBAction func moveTokenProximalLeftAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .tokenProximal, to: .backward, extendSelection: true)
    }

    @IBAction func moveTokenProximalRightAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .tokenProximal, to: .forward, extendSelection: true)
    }
    
    
    // Line.
    @IBAction override func moveToBeginningOfLine(_ sender: Any?) {
        moveSelectionHorizontally(for: .line, to: .backward, extendSelection: false)
    }
    
    @IBAction override func moveToEndOfLine(_ sender: Any?) {
        moveSelectionHorizontally(for: .line, to: .forward, extendSelection: false)
    }
    
    @IBAction override func moveToBeginningOfLineAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .line, to: .backward, extendSelection: true)
    }
    
    @IBAction override func moveToEndOfLineAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .line, to: .forward, extendSelection: true)
    }
    
    
    // Paragraph.
    @IBAction override func moveToBeginningOfParagraph(_ sender: Any?) {
        moveSelectionHorizontally(for: .paragraph, to: .backward, extendSelection: false)
    }
    
    @IBAction override func moveToEndOfParagraph(_ sender: Any?) {
        moveSelectionHorizontally(for: .paragraph, to: .forward, extendSelection: false)
    }
    
    @IBAction override func moveToBeginningOfParagraphAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .paragraph, to: .backward, extendSelection: true)
    }
    
    @IBAction override func moveToEndOfParagraphAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .paragraph, to: .forward, extendSelection: true)
    }
    
    // Document.
    @IBAction override func moveToBeginningOfDocument(_ sender: Any?) {
        moveSelectionHorizontally(for: .document, to: .backward, extendSelection: false)
    }
    
    @IBAction override func moveToEndOfDocument(_ sender: Any?) {
        moveSelectionHorizontally(for: .document, to: .forward, extendSelection: false)
    }
    
    @IBAction override func moveToBeginningOfDocumentAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .document, to: .backward, extendSelection: true)
    }
    
    @IBAction override func moveToEndOfDocumentAndModifySelection(_ sender: Any?) {
        moveSelectionHorizontally(for: .document, to: .forward, extendSelection: true)
    }
    
    // Paragraph without leading white spaces.
    @IBAction func moveToFirstPrintableCharacterInParagraph(_ sender: Any?) {
        moveSelectionToFirstPrintableCharacterInParagraph(extendSelection: false)
    }
    
    @IBAction func moveToFirstPrintableCharacterInParagraphAndModifySelection(_ sender: Any?) {
        moveSelectionToFirstPrintableCharacterInParagraph(extendSelection: true)
    }
    
    
    
    // Selection.
    @IBAction func moveToBeginningOfSelection(_ sender: Any?) {
        caretIndex = selectionRange.lowerBound
        scrollCaretToVisible()
    }
    
    @IBAction func moveToEndOfSelection(_ sender: Any?) {
        caretIndex = selectionRange.upperBound
        scrollCaretToVisible()
    }
    
    
    //MARK: - Select.
    
    @IBAction override func selectWord(_ sender: Any?) {
        if selectionRange.isEmpty {
            guard let range = textStorage.wordRange(forCaretAt: selectionRange.lowerBound) else {
                log("no current.", from: self)
                return
            }
            selectionRange = range
            return
        }
        
        let upper = max(selectionRange.upperBound - 1, selectionRange.lowerBound)
        guard let lowerRange = textStorage.wordRange(at: selectionRange.lowerBound) else {
            log("no lower.", from: self)
            return
        }
        guard let upperRange = textStorage.wordRange(at: upper) else {
            log("no upper.", from: self)
            return
        }
        selectionRange = lowerRange.lowerBound..<upperRange.upperBound
    }
    
    @IBAction func selectNextWord(_ sender: Any?) {
        guard let range = nextWordRange(from: selectionRange) else {
            log("no next word.", from: self)
            return
        }
        selectionRange = range
    }
    
    @IBAction func selectPreviousWord(_ sender: Any?) {
        guard let range = previousWordRange(from: selectionRange) else {
            log("no previous word.", from: self)
            return
        }
        selectionRange = range
    }
    
    @IBAction override func selectLine(_ sender: Any?) {
        let lowerInfo = layoutManager.lines.lineInfo(at: selectionRange.lowerBound)
        let upperInfo = layoutManager.lines.lineInfo(at: selectionRange.upperBound)
        guard let lowerLine = lowerInfo.line else { log("no lower.",from:self); return }
        guard let upperLine = upperInfo.line else { log("no upper.",from:self); return }
        selectionRange = lowerLine.range.lowerBound..<upperLine.range.upperBound
    }
    
    @IBAction override func selectParagraph(_ sender: Any?) {
        guard let lowerRange = textStorage.lineRange(at: selectionRange.lowerBound) else { log("no lower.",from:self); return }
        guard let upperRange = textStorage.lineRange(at: selectionRange.upperBound) else { log("no upper.",from:self); return }
        selectionRange = lowerRange.lowerBound..<upperRange.upperBound
    }
    
    @IBAction func selectParagraphWithEOL(_ sender: Any?) {
        guard let range = textStorage.lineRangeWithEOL(in: selectionRange) else {
            log("line range is nil.",from:self)
            return
        }
        selectionRange = range
    }
    
    @IBAction func selectRange(_ sender: Any?) {
        
        guard let item = sender as? NSMenuItem, let range = item.representedObject as? Range<Int> else { return }
        selectionRange = range
        centerSelectionInVisibleArea(self)
    }
    
    @IBAction func selectNextToken(_ sender: Any?) {
        guard let range = nextTokenRange(from: selectionRange) else {
            log("no next token.", from: self)
            return
        }
        selectionRange = range
    }
    
    @IBAction func selectPreviousToken(_ sender: Any?) {
        guard let range = previousTokenRange(from: selectionRange) else {
            log("no next token.", from: self)
            return
        }
        selectionRange = range
    }
    
    private func nextWordRange(from selectionRange: Range<Int>) -> Range<Int>? {
        let currentRange: Range<Int>
        let startIndex: Int
        
        if selectionRange.isEmpty {
            guard let range = textStorage.wordRange(forCaretAt: selectionRange.lowerBound) else {
                return nil
            }
            currentRange = range
            startIndex = range.upperBound
        } else {
            currentRange = selectionRange
            startIndex = selectionRange.upperBound
        }
        
        guard startIndex < textStorage.count else { return nil }
        
        var index = startIndex
        while index < textStorage.count {
            guard let range = textStorage.wordRange(at: index) else {
                index += 1
                continue
            }
            
            if range == currentRange {
                index = max(index + 1, range.upperBound)
                continue
            }
            
            let isSeparatorRange = textStorage.skip(in: range, allowed: textStorage.caretWordSeparators,
                                                    includeNonASCII: false, direction: .forward) == range
            if !isSeparatorRange {
                return range
            }
            
            index = max(index + 1, range.upperBound)
        }
        
        return nil
    }

    private func previousWordRange(from selectionRange: Range<Int>) -> Range<Int>? {
        let startIndex: Int
        let caretIndex: Int
        let currentRange: Range<Int>?

        if selectionRange.isEmpty {
            caretIndex = selectionRange.lowerBound
            startIndex = caretIndex - 1
            currentRange = nil
        } else {
            caretIndex = selectionRange.lowerBound
            startIndex = selectionRange.lowerBound - 1
            currentRange = selectionRange
        }

        guard startIndex >= 0 else { return nil }

        var index = startIndex
        while index >= 0 {
            guard let range = textStorage.wordRange(at: index) else {
                index -= 1
                continue
            }

            if let currentRange, range == currentRange {
                if range.lowerBound == 0 { return nil }
                index = range.lowerBound - 1
                continue
            }

            let isSeparatorRange = textStorage.skip(in: range, allowed: textStorage.caretWordSeparators,
                                                    includeNonASCII: false, direction: .forward) == range
            if isSeparatorRange {
                if range.lowerBound == 0 { return nil }
                index = range.lowerBound - 1
                continue
            }

            if selectionRange.isEmpty, range.upperBound >= caretIndex {
                if range.lowerBound == 0 { return nil }
                index = range.lowerBound - 1
                continue
            }

            return range
        }

        return nil
    }
    
    // for token.
    private static let _tokenDelimiters = [FC.space, FC.tab, FC.lf]
    private static let _tokenBytes = (UInt8(0)..<UInt8(0x80)).filter {
        $0 != FC.space && $0 != FC.tab && $0 != FC.lf
    }

    private func tokenRange(at index: Int) -> Range<Int>? {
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

    private func nextTokenRange(from selection: Range<Int>) -> Range<Int>? {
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

    private func previousTokenRange(from selection: Range<Int>) -> Range<Int>? {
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

    private func isTokenDelimiter(_ byte: UInt8?) -> Bool {
        byte == FC.space || byte == FC.tab || byte == FC.lf
    }
    
    
    //MARK: - Delete.
    
    @IBAction override func deleteBackward(_ sender: Any?) {
        deleteHorizontally(for: .character, to: .backward)
    }
    
    @IBAction override func deleteForward(_ sender: Any?) {
        deleteHorizontally(for: .character, to: .forward)
    }
    
    @IBAction override func deleteWordBackward(_ sender: Any?) {
        deleteHorizontally(for: .word, to: .backward)
    }
    
    @IBAction override func deleteWordForward(_ sender: Any?) {
        deleteHorizontally(for: .word, to: .forward)
    }
    
    @IBAction override func deleteToBeginningOfLine(_ sender: Any?) {
        deleteHorizontally(for: .line, to: .backward)
    }
    
    @IBAction override func deleteToEndOfLine(_ sender: Any?) {
        deleteHorizontally(for: .line, to: .forward)
    }
    
    @IBAction override func deleteToBeginningOfParagraph(_ sender: Any?) {
        deleteHorizontally(for: .paragraph, to: .backward)
    }
    
    @IBAction override func deleteToEndOfParagraph(_ sender: Any?) {
        deleteHorizontally(for: .paragraph, to: .forward)
    }
    
    @IBAction func deleteToBeginningOfParagraphWithoutLeadingSpaces(_ sender: Any?) {
        deleteToBeginningOfParagraphWithoutLeadingSpaces()
    }
    
    

    //MARK: - Scrolling.

    @IBAction override func scrollPageUp(_ sender: Any?) {
        //scrollVertically(for: .page, to: .backward)
        scrollVertically(for: .fullPage, to: .backward)
    }
    
    @IBAction override func scrollPageDown(_ sender: Any?) {
        //scrollVertically(for: .page, to: .forward)
        scrollVertically(for: .fullPage, to: .forward)
    }
    
    @IBAction override func scrollLineUp(_ sender: Any?) {
        //scrollVertically(for: .line, to: .backward)
    }
    
    @IBAction override func scrollLineDown(_ sender: Any?) {
        //scrollVertically(for: .line, to: .forward)
    }
    
    @IBAction override func centerSelectionInVisibleArea(_ sender: Any?) {
        guard let scrollView = enclosingScrollView else { log("#01",from:self); return }
        let clipView = scrollView.contentView

        guard let caretPosition = characterPosition(at: caretIndex) else { log("#02",from:self); return }
        let lineHeight = layoutManager.lineHeight
        let caretRect = NSRect(x: caretPosition.x,
                               y: caretPosition.y - lineHeight * 0.7,
                               width: 2,
                               height: lineHeight)

        let visibleSize = clipView.bounds.size
        let documentBounds = bounds

        // wrap=false のときだけ横スクロールを考慮
        let targetX: CGFloat = {
            guard !wordWrap else { return clipView.bounds.origin.x }
            let rawX = caretRect.midX - visibleSize.width / 2
            let maxX = max(0, documentBounds.width - visibleSize.width)
            return max(0, min(rawX, maxX))
        }()

        // 縦方向
        let rawY = caretRect.midY - visibleSize.height / 2
        let maxY = max(0, documentBounds.height - visibleSize.height)
        let targetY = max(0, min(rawY, maxY))

        //clipView.scroll(to: NSPoint(x: targetX, y: targetY))
        scrollClipView(to: NSPoint(x: targetX, y: targetY))
        scrollView.reflectScrolledClipView(clipView)
    }
    
    
    
    // MARK: - Insert Functional Characters
    
    @IBAction override func insertNewline(_ sender: Any?) {
        let newlineChar:Character = "\n"
        
        var spaces:[Character] = [newlineChar]
        
        if _autoIndent && selectionRange.lowerBound != 0 && textStorage[selectionRange.lowerBound - 1] != newlineChar {
            var range = 0..<0
            for i in (0..<selectionRange.lowerBound - 1).reversed() {
                if i == 0 {
                    range = 0..<selectionRange.lowerBound
                } else if textStorage[i] == newlineChar {
                    range = (i + 1)..<selectionRange.lowerBound
                    break
                }
            }
            
            for i in range {
                if let c = textStorage[i] {
                    if !" \t".contains(c) { break }
                    spaces.append(c)
                }
            }
        }
        
        replaceText(in: selectionRange, with: String(spaces))
    }
    

    // 複数行を選択している場合はshiftRight:を実行する。
    // 単行の場合は、選択範囲の先頭が行頭の空白(space|tab混合)内ならtab stop相当までspaceを入力、
    // そうでなければ1文字のspaceを入力する。
    // tabをspaceで置換しないオプション指定の場合は単にtabを入力する。
    @IBAction override func insertTab(_ sender: Any?) {
        let parags = textStorage.paragraphs
        
        if let indexRange = parags.paragraphIndexRange(containing: selectionRange),
                indexRange.count > 1 {
            shiftRight(self)
            return
        }
        
        let selection = selectionRange
        
        if !KPreference.shared.bool(.parserIndentUsingSpaces) {
            replaceText(in: selection, with: "\t")
            return
        }
        
        let tabWidth = layoutManager.tabWidth
        guard let pIndex = parags.paragraphIndex(containing: selection.lowerBound) else { log("0"); return }
        let width = parags[pIndex].tabStopDeltaInIndent(at: selection.lowerBound, tabWidth: tabWidth, direction: .forward)
        replaceText(in: selection, with: String(repeating: " ", count: max(1, width)))
    }
    
    // insertTab()が標準でspaceを入力する仕様のため、代わりに\tを入力するためのアクション。
    @IBAction func insertLiteralTabCharacter(_ sender: Any?) {
        replaceText(in: selectionRange, with: "\t")
    }
    
    // 複数行を選択している場合はshiftLeft:を実行する。
    // 単行の場合は選択範囲を削除した上で、行頭の空白(space|tab混合)内ならtab stop相当までspace|tabを削除、
    // そうでなければ直前の1文字のspaceを削除するか、なにもしない。
    @IBAction override func insertBacktab(_ sender: Any?) {
        let tabWidth = layoutManager.tabWidth
        let parags = textStorage.paragraphs

        if let idxRange = parags.paragraphIndexRange(containing: selectionRange),
           idxRange.count > 1 {
            shiftLeft(self)
            return
        }

        // 選択があれば消去（caret は自動で末尾へ）
        if !selectionRange.isEmpty {
            guard replaceText(in: selectionRange, with: "") != nil else { return }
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
                    replaceText(in: prev..<caret, with: "")
                }
            }
            return
        }

        // ★ まずタブを優先的に食う
        if caret > head.lowerBound, textStorage.ascii(at: caret - 1) == FC.tab {
            replaceText(in: (caret - 1)..<caret, with: "")
            return
        }

        // タブでなければ、前ストップまでのスペースを削除
        let delta = paragraph.tabStopDeltaInIndent(at: caret, tabWidth: tabWidth, direction: .backward)

        let limit = max(head.lowerBound, caret - delta)
        let to = textStorage.skip(in: limit..<caret, allowed: [FC.space],
                                  includeNonASCII: false, direction: .backward)?.lowerBound ?? caret
        if to < caret {
            replaceText(in: to..<caret, with: "")
        }
    }
    
    
    // MARK: - Edit Characters.
    
    @IBAction override func transpose(_ sender: Any?) {
        let caret = caretIndex
        if textStorage.count < 2 || caret == 0 { return }
        var replace:Range<Int>
        if caret == textStorage.count || textStorage.ascii(at: caret) == FC.lf {
            replace = caret - 2..<caret // if the caret stays end of the text, last 2 characters will transpose.
        } else {
            replace = caret - 1..<caret + 1
        }
        guard replace.lowerBound >= 0, replace.upperBound <= textStorage.count else { return }
        // LFを含む2文字は交換しない。
        if textStorage.ascii(at: replace.lowerBound) == FC.lf ||
            textStorage.ascii(at: replace.lowerBound + 1) == FC.lf { return }
        guard let left = textStorage.stringIfValid(in: replace.lowerBound..<(replace.lowerBound + 1)),
              let right = textStorage.stringIfValid(in: (replace.lowerBound + 1)..<replace.upperBound),
              let edit = replaceText(in: replace, with: right + left) else { return }
        let middle = right.utf8.count
        caretIndex = insertedSubrange(middle..<middle, in: edit)?.lowerBound ?? edit.caretAfterEdit
    }
    
    @IBAction func toggleCase(_ sender: Any?) {
        let targetRange: Range<Int>
        
        if selectionRange.isEmpty {
            let caret = caretIndex
            guard caret < textStorage.count else { return }
            targetRange = caret..<caret + 1
        } else {
            targetRange = selectionRange
        }
        
        let targets = Array(UInt8(0x41)...UInt8(0x5A)) + Array(UInt8(0x61)...UInt8(0x7A))
        var result = ""
        var start = targetRange.lowerBound
        while let hit = textStorage.scan(in: start..<targetRange.upperBound, targets: targets, escape: nil) {
            result += textStorage.string(in: start..<hit.index)
            result += String(UnicodeScalar(Int(hit.ascii ^ 0x20))!)
            start = hit.index + 1
        }
        guard start != targetRange.lowerBound else { return }
        result += textStorage.string(in: start..<targetRange.upperBound)
        guard let edit = replaceText(in: targetRange, with: result) else { return }
        selectionRange = edit.insertedRange
    }
    
    @IBAction override func capitalizeWord(_ sender: Any?) {
        convertCaseOfWord(for: .capitalized)
    }
    
    @IBAction override func lowercaseWord(_ sender: Any?) {
        convertCaseOfWord(for: .lowercased)
    }
    
    @IBAction override func uppercaseWord(_ sender: Any?) {
        convertCaseOfWord(for: .uppercased)
    }
    
    @IBAction func capitalizeWordToEndOfWord(_ sender: Any?) {
        convertCaseOfWord(for: .capitalized, wholeWord: false)
    }
    
    @IBAction func lowercaseWordToEndOfWord(_ sender: Any?) {
        convertCaseOfWord(for: .lowercased, wholeWord: false)
    }
    
    @IBAction func uppercaseWordToEndOfWord(_ sender: Any?) {
        convertCaseOfWord(for: .uppercased, wholeWord: false)
    }
    
    enum KCaseCoversionType {
        case lowercased
        case uppercased
        case capitalized
    }
    
    // 現在のcaret位置から変換範囲を計算し、大文字小文字変換を行う。
    // 単語全体に拡張する場合はwholeWord==true、caretより右にのみ拡張する場合にはfalseをセットする。
    private func convertCaseOfWord(for type:KCaseCoversionType, wholeWord: Bool = true) {
        let upper = max(selectionRange.upperBound - 1, selectionRange.lowerBound)
        guard let lowerRange = textStorage.wordRange(at: selectionRange.lowerBound) else { log("no lower.",from:self); return }
        guard let upperRange = textStorage.wordRange(at: upper) else { log("no upper.",from:self); return }
        
        let lowerBound = lowerRange.lowerBound
        let newSelection = wholeWord ? lowerBound..<upperRange.upperBound : selectionRange.lowerBound..<upperRange.upperBound
        if newSelection.isEmpty { return }
        
        let string = textStorage.string(in: newSelection)
        var newString:String
        
        switch type {
        case .lowercased: newString = string.lowercased()
        case .uppercased: newString = string.uppercased()
        case .capitalized: newString = string.capitalized
        }
        guard let edit = replaceText(in: newSelection, with: newString) else { return }
        selectionRange = edit.insertedRange
        
    }
    
    @IBAction override func yank(_ sender: Any?) {
        paste(sender)
    }
    
    @IBAction func yankPop(_ sender: Any?) {
        if !KPreference.shared.bool(.editorUseYankPop){
            endYankCycle()
            NSSound.beep()
            return
        }
        
        let buffer = KClipBoardBuffer.shared
        guard buffer.isInCycle, let selection = _yankSelection else { NSSound.beep(); return }
        _isApplyingYank = true
        defer { _isApplyingYank = false }
        guard textStorage.undo(origin: ObjectIdentifier(self)) else {
            buffer.endCycle()
            _yankSelection = nil
            NSSound.beep()
            return
        }
        buffer.pop()
        guard replaceText(in: selection, with: buffer.currentBuffer) != nil else {
            buffer.endCycle()
            _yankSelection = nil
            return
        }
    }
    
    @IBAction func yankPopReverse(_ sender: Any?) {
        if !KPreference.shared.bool(.editorUseYankPop){
            endYankCycle()
            NSSound.beep()
            return
        }
        
        let buffer = KClipBoardBuffer.shared
        guard buffer.isInCycle, let selection = _yankSelection else { NSSound.beep(); return }
        _isApplyingYank = true
        defer { _isApplyingYank = false }
        guard textStorage.undo(origin: ObjectIdentifier(self)) else {
            buffer.endCycle()
            _yankSelection = nil
            NSSound.beep()
            return
        }
        buffer.popReverse()
        guard replaceText(in: selection, with: buffer.currentBuffer) != nil else {
            buffer.endCycle()
            _yankSelection = nil
            return
        }
    }
    
    // Yankの動作を終了させるためのメソッド。一時的にここに置く。
    private func endYankCycle() {
        if !_isApplyingYank {
            KClipBoardBuffer.shared.endCycle()
            _yankSelection = nil
        }
    }
    
    
    
    // MARK: - Completion
    
    @IBAction func setCompletionModeOn(_ sender: Any?) {
        if !KPreference.shared.bool(.editorUseWordCompletion) { return }

        textStorage.parser.startCompletionCatalogBuildIfNeeded()
        completion.isInCompletionMode = true
        completion.update()
        syncCompletionMenu()
        needsDisplay = true
    }
    
    @IBAction func setCompletionModeOff(_ sender: Any?) {
        completion.isInCompletionMode = false
        syncCompletionMenu()
        needsDisplay = true
    }
    
    @IBAction func toggleCompletionMode(_ sender: Any?) {
        if !KPreference.shared.bool(.editorUseWordCompletion), !completion.isInCompletionMode { return }

        let nextMode = !completion.isInCompletionMode

        if nextMode {
            textStorage.parser.startCompletionCatalogBuildIfNeeded()
        }

        completion.isInCompletionMode = nextMode

        if completion.isInCompletionMode {
            completion.update()
        }

        syncCompletionMenu()
        needsDisplay = true
    }
    
    private func syncCompletionMenu() {
        guard let containerView else { return }

        if completion.isInCompletionMode, completion.nowCompleting {
            containerView.updateCompletionMenu()
        } else {
            containerView.hideCompletionMenu()
        }
    }
    
    //MARK: - Jump History
    
    @IBAction func jumpBackwardInHistory(_ sender: Any?) {
        guard let targetIndex = _jumpHistory.jumpBackward(from: caretIndex) else {
            NSSound.beep()
            return
        }
        
        caretIndex = targetIndex
        centerSelectionInVisibleArea(self)
        _jumpHistory.finishNavigation()
    }
    
    @IBAction func jumpForwardInHistory(_ sender: Any?) {
        guard let targetIndex = _jumpHistory.jumpForward(from: caretIndex) else {
            NSSound.beep()
            return
        }
        
        caretIndex = targetIndex
        centerSelectionInVisibleArea(self)
        _jumpHistory.finishNavigation()
    }
    
    // MARK: - COPY and Paste (NSResponder method)
    
    @IBAction func cut(_ sender: Any?) {
        copy(sender)
        
        replaceText(in: selectionRange, with: "")
    }
    
    @IBAction func copy(_ sender: Any?) {
        if selectionRange.isEmpty { return }
        
        guard let selectedText = textStorage.stringIfValid(in: selectionRange) else { return }
        
        let buffer = KClipBoardBuffer.shared
        buffer.append()
        
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(selectedText, forType: .string)
    }
    
    @IBAction func paste(_ sender: Any?) {
        _isApplyingYank = true
        defer { _isApplyingYank = false }
        
        let buffer = KClipBoardBuffer.shared
        
        _yankSelection = selectionRange
        buffer.beginCycle()
        let string = buffer.currentBuffer
        guard replaceText(in: selectionRange, with: string) != nil else {
            buffer.endCycle()
            _yankSelection = nil
            return
        }
    }
    
    @IBAction override func selectAll(_ sender: Any?) {
        selectionRange = 0..<textStorage.count
        
    }
    
    // クリップボードの文字列をペーストする際、選択範囲の文字列をクリップボードにコピーする。
    // 次のペーストは前回のペーストで削除された文字列に入れ替わる。
    @IBAction func exchangePaste(_ sender: Any?) {
        _isApplyingYank = true
        defer { _isApplyingYank = false }
        
        let buffer = KClipBoardBuffer.shared
        
        _yankSelection = selectionRange
        buffer.beginCycle()
        let pasteString = buffer.currentBuffer
        let removedString = textStorage.string(in: selectionRange)
        guard replaceText(in: selectionRange, with: pasteString) != nil else {
            buffer.endCycle()
            _yankSelection = nil
            return
        }

        if removedString.isEmpty { return }
        
        buffer.append()
        
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(removedString, forType: .string)
    }
    
    // MARK: - Look Up

    @IBAction func lookUpAction(_ sender: Any?) {
        guard let targetRange = lookUpTargetRange() else {
            NSSound.beep()
            return
        }

        let targetString = textStorage.string(in: targetRange)
        if targetString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            NSSound.beep()
            return
        }

        guard let point = lookUpPresentationPoint(for: targetRange) else {
            NSSound.beep()
            return
        }

        let attributedString = NSAttributedString(
            string: targetString,
            attributes: [
                .font: textStorage.baseFont
            ]
        )

        showDefinition(for: attributedString, at: point)
    }

    private func lookUpTargetRange() -> Range<Int>? {
        if !selectionRange.isEmpty {
            return selectionRange
        }

        return textStorage.wordRange(forCaretAt: caretIndex)
    }

    private func lookUpPresentationPoint(for range: Range<Int>) -> CGPoint? {
        guard let position = characterPosition(at: range.lowerBound) else {
            return nil
        }

        return CGPoint(
            x: position.x,
            y: position.y + textStorage.baseFont.ascender
        )
    }
    
    // MARK: - Others.
    
    @IBAction func insertDeleteBuffer(_ sender: Any?) {
        if let deleteBuffer = (NSApp.delegate as? AppDelegate)?.deleteBuffer {
            replaceText(in: selectionRange, with: deleteBuffer)
        } else {
            log("no delete buffer.", from:self)
        }
        
    }

    @IBAction func storeSelectionRange(_ sender: Any?) {
        _selectionBuffer = selectionRange
    }
    
    @IBAction func restoreSelectionRange(_ sender: Any?) {
        if let buffer = selectionBuffer {
            //log("buffer:\(buffer)",from:self)
            let selection = selectionRange
            let lower = max(selection.lowerBound, buffer.lowerBound)
            let upper = min(selection.upperBound, buffer.upperBound)
            guard lower <= upper else { return }
            selectionRange = lower..<upper
        } else {
            log("no selection buffer.", from:self)
        }
    }
    
    @IBAction func setMarkedModeOn(_ sender: Any?) {
        log("On")
        _horizontalSelectionBase = caretIndex
        _setMarkedFlag = true
    }
    
    @IBAction func setMarkedModeOff(_ sender: Any?) {
        log("Off")
        _horizontalSelectionBase = nil
        _setMarkedFlag = false
    }
    
    //MARK: - Mini Search Panel function.
    
    private func miniSearchPanelOrigin() -> CGPoint? {
        guard var point = characterPosition(at: caretIndex) else { log("#01",from:self); return nil }
        point.y = point.y + layoutManager.lineHeight
        if let window = self.window {
            point = convert(point, to: nil)
            point = window.convertPoint(toScreen: point)
        }
        return point
    }

    @IBAction func showMiniSearchPanel(_ sender: Any?) {
        guard let point = miniSearchPanelOrigin() else { log("#01",from:self); return }
        KMiniSearchPanel.shared.show(at: point, font: textStorage.baseFont, mode: .search)
    }

    @IBAction func showSubstituteCommandLineAction(_ sender: Any?) {
        guard let point = miniSearchPanelOrigin() else { log("#01",from:self); return }
        KMiniSearchPanel.shared.show(at: point, font: textStorage.baseFont, mode: .substitute)
    }
    
    @IBAction func showSelectionSubstituteCommandLineAction(_ sender: Any?) {
        guard let point = miniSearchPanelOrigin() else { log("#01",from:self); return }
        KMiniSearchPanel.shared.show(at: point, font: textStorage.baseFont, mode: .selectionSubstitute)
    }

    @IBAction func showWholeDocumentSubstituteCommandLineAction(_ sender: Any?) {
        guard let point = miniSearchPanelOrigin() else { log("#01",from:self); return }
        KMiniSearchPanel.shared.show(at: point, font: textStorage.baseFont, mode: .wholeDocumentSubstitute)
    }

    @IBAction func showGlobalFilterCommandLineAction(_ sender: Any?) {
        guard let point = miniSearchPanelOrigin() else { log("#01",from:self); return }
        KMiniSearchPanel.shared.show(at: point, font: textStorage.baseFont, mode: .globalFilter)
    }

    @IBAction func showInverseGlobalFilterCommandLineAction(_ sender: Any?) {
        guard let point = miniSearchPanelOrigin() else { log("#01",from:self); return }
        KMiniSearchPanel.shared.show(at: point, font: textStorage.baseFont, mode: .inverseGlobalFilter)
    }
    
    @IBAction func showSelectionSpecifierPanelAction(_ sender: Any?) {
        guard let point = miniSearchPanelOrigin() else { log("#01",from:self); return }
        KMiniSearchPanel.shared.show(at: point, font: textStorage.baseFont, mode: .selectionSpecifier)
    }
    
}

