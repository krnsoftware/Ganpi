//
//  Document.swift
//  Ganpi
//
//  Created by KARINO Masatugu on 2025/05/25.
//

import Cocoa
import CryptoKit


class Document: NSDocument {
    private static var lastCascadeTopLeft: NSPoint?
    private var _defaultWindowSize = NSSize(width: 600, height: 600)
    private let _windowMinimumSize = NSSize(width: 480, height: 320)
    
    private var _characterCode: KTextEncoding = .utf32
    private var _returnCode: String.ReturnCharacter = .lf
    private var _syntaxType: KSyntaxType = .plain
    
    
    private var _textStorage: KTextStorage = .init()
    
    var characterCode: KTextEncoding {
        get { _characterCode }
        set { _characterCode = newValue; notifyStatusBarNeedsUpdate()  }
    }
    
    var returnCode: String.ReturnCharacter {
        get { _returnCode }
        set { _returnCode = newValue; notifyStatusBarNeedsUpdate()  }
    }
    
    var syntaxType: KSyntaxType {
        get { _syntaxType }
        set {
            guard _syntaxType != newValue else {
                notifyStatusBarNeedsUpdate()
                return
            }
            
            _syntaxType = newValue
            textStorage.replaceParser(for: newValue)
            notifyStatusBarNeedsUpdate()
        }
    }
    
    var textStorage: KTextStorage {
        _textStorage
    }
    
    
    override init() {
        super.init()
        
        loadDefaultSettings()
        
        textStorage.loadPreferences()
        textStorage.replaceParser(for: syntaxType)
        
        textStorage.addObserver(self) { [weak self] modification in
            self?.textStorageDidModify(modification)
        }
        
    }
    
    override class var autosavesInPlace: Bool {
        return false
    }
    
    deinit {
        textStorage.removeObserver(self)
    }
    
    override var windowNibName: NSNib.Name? {
        // Returns the nib file name of the document
        // If you need to use a subclass of NSWindowController or if your document supports multiple NSWindowControllers, you should remove this property and override -makeWindowControllers instead.
        return NSNib.Name("Document")
    }
    
    override func makeWindowControllers() {
        // ---- 1) NIBロード & Content VC ----
        let wc = NSWindowController(windowNibName: "Document")
        addWindowController(wc)
        _ = wc.window
        wc.contentViewController = KViewController()
        wc.window?.contentMinSize = _windowMinimumSize
        wc.window?.isRestorable = false
        
        // Document参照をVCに渡す
        if let vc = wc.contentViewController as? KViewController { vc.document = self }
        
        // ---- 2) ハッシュ化 autosave 名（ネスト関数）----
        func windowAutosaveKey(for url: URL) -> String {
            let data = Data(url.path.utf8)
            let digest = SHA256.hash(data: data)
            let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
            return "GanpiWindow:\(hex)"
        }
        func hasSavedFrame(for autosaveName: String) -> Bool {
            UserDefaults.standard.string(forKey: "NSWindow Frame \(autosaveName)") != nil
        }
        
        guard let window = wc.window else { return }
        
        // ---- 3) 既存ファイル：保存済みフレームがあれば復元 ----
        if let url = fileURL {
            let name = windowAutosaveKey(for: url)
            if hasSavedFrame(for: name) {
                wc.windowFrameAutosaveName = name     // ここで自動復元
                return
            } else {
                // 初回オープン：左上からカスケード配置 → 以後この autosave 名で保存される
                window.setContentSize(_defaultWindowSize)
                let screenFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 100, y: 100, width: 1200, height: 800)
                var seedTopLeft = Document.lastCascadeTopLeft ?? NSPoint(x: screenFrame.minX, y: screenFrame.maxY)
                // 最初の1枚目が中央に寄らないよう、明示的にフレームを作ってからカスケード
                let baseOrigin = NSPoint(x: seedTopLeft.x,
                                         y: seedTopLeft.y - _defaultWindowSize.height)
                window.setFrame(NSRect(origin: baseOrigin, size: _defaultWindowSize), display: false)
                seedTopLeft = window.cascadeTopLeft(from: seedTopLeft)
                Document.lastCascadeTopLeft = seedTopLeft
                
                wc.windowFrameAutosaveName = name
                return
            }
        }
        
        // ---- 4) 新規書類：左上からカスケード ----
        window.setContentSize(_defaultWindowSize)
        let screenFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 100, y: 100, width: 1200, height: 800)
        var topLeft = Document.lastCascadeTopLeft ?? NSPoint(x: screenFrame.minX + 20, y: screenFrame.maxY + 20)
        
        // 1枚目用に基準フレームを置いてからカスケードさせると、左上スタックが安定します
        let firstOrigin = NSPoint(x: topLeft.x,
                                  y: topLeft.y - _defaultWindowSize.height)
        window.setFrame(NSRect(origin: firstOrigin, size: _defaultWindowSize), display: false)
        
        topLeft = window.cascadeTopLeft(from: topLeft)
        Document.lastCascadeTopLeft = topLeft
    }
    
    
    override func write(to url:URL, ofType typeName: String) throws {
        let string = textStorage.string
        
        let convertedString: String
        switch returnCode {
        case .lf:
            convertedString = string
        case .cr:
            convertedString = string.replacingOccurrences(of: "\n", with: "\r")
        case .crlf:
            convertedString = string.replacingOccurrences(of: "\n", with: "\r\n")
        }
        
        if let data = convertedString.data(using: characterCode.stringEncoding(), allowLossyConversion: false) {
            try data.write(to:url, options: .atomic)
            return
        }
        
        if let first = convertedString.unicodeScalars.first {
            log("First char U+\(String(format: "%04X", first.value))",from:self)
        }
        
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The selected encoding cannot represent some characters in this document."
        alert.informativeText = "If you choose to save with substitution, characters that cannot be converted will be replaced with alternative symbols."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Save with Substitution")
        
        let res = alert.runModal()
        if res == .alertSecondButtonReturn {
            guard let lossyData = convertedString.data(using: characterCode.stringEncoding(), allowLossyConversion: true) else {
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteInapplicableStringEncodingError, userInfo: [NSLocalizedDescriptionKey: "Failed to save with substitution."])
            }
            try lossyData.write(to:url, options: .atomic)
            return
        } else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError, userInfo: nil)
        }
        
    }
    
    
    override func read(from data: Data, ofType typeName: String) throws {
        let prefs = KPreference.shared
        
        // ファイルからの得られたDataから変換後の文字列・推定された文字コード・推定された改行コードを得る。
        let info = try Self.normalizeRawData(from: data)
        let normalizedString = info.normalizedString
        characterCode = info.detectedEncoding
        returnCode = info.detectedReturnCharacter
        
        // 本文を TextStorage へ投入（全文置換）
        textStorage.replaceString(in: 0..<_textStorage.count, with: normalizedString)
        textStorage.resetUndoHistory()
        
        if prefs.bool(.systemAutoDetectionFileType) {
            // シンタックスタイプを推定
            let fileExt = fileURL?.pathExtension
            let detectedType = KSyntaxType.detect(fromTypeName: typeName, orExtension: fileExt, content: normalizedString)
            syntaxType = prefs.isAutoDetectionExcluded(detectedType) ? .plain : detectedType
        }
        
        // 読み込み完了（未変更状態へ）
        updateChangeCount(.changeCleared)
        
    }
    
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(save(_:)) {
            return isDocumentEdited // 編集されている時だけ有効
        }
        return super.validateUserInterfaceItem(item)
    }
    
    
    // ドキュメントを保存せずに閉じるアクション。
    @IBAction func performCloseWithoutStore(_ sender: Any?) {
        if let autosaveURL = autosavedContentsFileURL {
            try? FileManager.default.removeItem(at: autosaveURL)
            autosavedContentsFileURL = nil
        }
        updateChangeCount(.changeCleared)
        close()
    }
    

    static func normalizeRawData(from data: Data) throws -> (normalizedString: String, detectedEncoding: KTextEncoding, detectedReturnCharacter: String.ReturnCharacter) {
        // 文字コードの推定 → 文字列化
        let encoding = String.estimateCharacterCode(from: data) ?? .utf8
        guard var decodedString = String(bytes: data, encoding: encoding) else {
            throw NSError(domain: NSCocoaErrorDomain,
                          code: NSFileReadUnknownStringEncodingError,
                          userInfo: [NSLocalizedDescriptionKey: "Unsupported text encoding"])
        }
        
        // 先頭にBOM(FEFF)がある場合は先頭一文字を落とす。
        if decodedString.unicodeScalars.first == "\u{FEFF}" {
            decodedString.removeFirst()
        }
        
        // 改行の正規化（内部は常に LF）、最初に見つかった外部改行を記録
        let prefs = KPreference.shared
        let normalizedInfo = decodedString.normalizeNewlinesAndDetect()
        let characterCode = KTextEncoding.normalized(from: encoding) ?? .utf8
        let returnCode = normalizedInfo.detected ?? prefs.newlineType()
        let normalizedString = normalizedInfo.normalized
        
        return (normalizedString, characterCode, returnCode)
    }
    
    
    private func loadDefaultSettings() {
        let prefs = KPreference.shared
        _characterCode = prefs.characterCodeType()
        _returnCode = prefs.newlineType()
        _syntaxType = prefs.syntaxType()
        
        let width = prefs.float(.documentSizeWidth)
        let height = prefs.float(.documentSizeHeight)
        _defaultWindowSize = NSSize(width: width, height: height)
    }
    
}

// MARK: - AppleScript

extension Document {
    
    @objc dynamic var scriptSyntaxTypes: NSArray {
        KSyntaxType.allCases.map { $0.settingName } as NSArray
    }
    
    @objc func handleSearchScriptCommand(_ command: NSScriptCommand) -> NSAppleEventDescriptor {
        guard let targetString = scriptStringArgument("targetString", in: command) else {
            setScriptError("Missing search string.", in: command)
            return NSAppleEventDescriptor.list()
        }
        
        let caseSensitive = scriptBoolArgument("caseSensitive", in: command, defaultValue: true)
        let regularExpression = scriptBoolArgument("regularExpression", in: command, defaultValue: false)
        
        let entry = KSearchEntry(
            searchString: targetString,
            replaceString: nil,
            useRegex: regularExpression,
            ignoreCase: !caseSensitive
        )
        
        do {
            let engine = try KSearchEngine(entry: entry)
            guard let ranges = engine.allMatches(in: textStorage, range: 0..<textStorage.count) else {
                setScriptError("Invalid search range.", in: command)
                return NSAppleEventDescriptor.list()
            }
            
            let resultDescriptor = NSAppleEventDescriptor.list()
            
            for range in ranges {
                let pairDescriptor = NSAppleEventDescriptor.list()
                pairDescriptor.insert(NSAppleEventDescriptor(int32: Int32(range.lowerBound + 1)), at: 0)
                pairDescriptor.insert(NSAppleEventDescriptor(int32: Int32(range.count)), at: 0)
                resultDescriptor.insert(pairDescriptor, at: 0)
            }
            
            return resultDescriptor
        } catch KSearchEngineError.emptySearchString {
            setScriptError("The search string is empty.", in: command)
            return NSAppleEventDescriptor.list()
        } catch {
            setScriptError("Invalid regular expression.", in: command)
            return NSAppleEventDescriptor.list()
        }
    }
    
    @objc func handleReplaceScriptCommand(_ command: NSScriptCommand) -> NSNumber {
        guard let targetString = scriptStringArgument("targetString", in: command) else {
            setScriptError("Missing search string.", in: command)
            return 0
        }
        guard let replacementString = scriptStringArgument("replacementString", in: command) else {
            setScriptError("Missing replacement string.", in: command)
            return 0
        }
        
        let caseSensitive = scriptBoolArgument("caseSensitive", in: command, defaultValue: true)
        let regularExpression = scriptBoolArgument("regularExpression", in: command, defaultValue: false)
        
        let entry = KSearchEntry(
            searchString: targetString,
            replaceString: replacementString,
            useRegex: regularExpression,
            ignoreCase: !caseSensitive
        )
        
        do {
            let engine = try KSearchEngine(entry: entry)
            guard let result = engine.replaceAll(in: textStorage, range: 0..<textStorage.count) else {
                setScriptError("Invalid replacement range.", in: command)
                return 0
            }
            
            if result.count > 0,
               !textStorage.replaceString(in: 0..<textStorage.count, with: result.string) {
                setScriptError("Replacement failed.", in: command)
                return 0
            }
            
            return NSNumber(value: result.count)
        } catch KSearchEngineError.emptySearchString {
            setScriptError("The search string is empty.", in: command)
            return 0
        } catch {
            setScriptError("Invalid regular expression.", in: command)
            return 0
        }
    }
    
    private func scriptStringArgument(_ name: String, in command: NSScriptCommand) -> String? {
        guard let arguments = command.evaluatedArguments else { return nil }
        
        if let value = arguments[name] as? String {
            return value
        }
        
        switch name {
        case "targetString":
            return arguments["for"] as? String ?? arguments["Gfor"] as? String
            
        case "replacementString":
            return arguments["with"] as? String ?? arguments["Gwth"] as? String
            
        default:
            return nil
        }
    }
    
    private func scriptBoolArgument(_ name: String, in command: NSScriptCommand, defaultValue: Bool) -> Bool {
        guard let arguments = command.evaluatedArguments else {
            return defaultValue
        }
        
        let value: Any?
        switch name {
        case "caseSensitive":
            value = arguments[name] ?? arguments["case sensitive"] ?? arguments["Gcas"]
            
        case "regularExpression":
            value = arguments[name] ?? arguments["regular expression"] ?? arguments["Greg"]
            
        default:
            value = arguments[name]
        }
        
        if let boolValue = value as? Bool {
            return boolValue
        }
        
        if let numberValue = value as? NSNumber {
            return numberValue.boolValue
        }
        
        return defaultValue
    }
    
    private func setScriptError(_ message: String, in command: NSScriptCommand) {
        command.scriptErrorNumber = -1701
        command.scriptErrorString = message
    }
    
    private func setCurrentScriptError(_ message: String) {
        guard let command = NSScriptCommand.current() else { return }
        command.scriptErrorNumber = -1701
        command.scriptErrorString = message
    }

    private var scriptViewControllers: [KViewController] {
        windowControllers.compactMap { $0.contentViewController as? KViewController }
    }

    private func scriptActiveViewController() -> KViewController? {
        if let keyWindow = NSApp.keyWindow,
           let viewController = windowControllers.first(where: { $0.window === keyWindow })?.contentViewController as? KViewController {
            return viewController
        }
        
        return scriptViewControllers.first
    }
    
    @objc dynamic var scriptText: String {
        get {
            textStorage.string
        }
        set {
            textStorage.string = newValue
        }
    }
    
    @objc dynamic var scriptCharacterCode: FourCharCode {
        get {
            characterCode.appleScriptCode
        }
        set {
            guard let newCharacterCode = KTextEncoding(appleScriptCode: newValue) else { return }
            guard characterCode != newCharacterCode else { return }
            
            characterCode = newCharacterCode
            updateChangeCount(.changeDone)
        }
    }

    @objc dynamic var scriptReturnCode: FourCharCode {
        get {
            returnCode.appleScriptCode
        }
        set {
            guard let newReturnCode = String.ReturnCharacter(appleScriptCode: newValue) else { return }
            guard returnCode != newReturnCode else { return }
            
            returnCode = newReturnCode
            updateChangeCount(.changeDone)
        }
    }
    
    @objc dynamic var scriptSyntaxType: String {
        get {
            syntaxType.settingName
        }
        set {
            guard let newSyntaxType = KSyntaxType.fromSetting(newValue) else { return }
            guard syntaxType != newSyntaxType else { return }
            
            syntaxType = newSyntaxType
            updateChangeCount(.changeDone)
        }
    }
    
    @objc dynamic var scriptFontName: String {
        get {
            textStorage.baseFont.fontName
        }
        set {
            guard !newValue.isEmpty else {
                setCurrentScriptError("The font name is empty.")
                return
            }
            
            guard let font = NSFont(name: newValue, size: textStorage.fontSize) else {
                setCurrentScriptError("The specified font is not available.")
                return
            }
            
            textStorage.baseFont = font
            notifyStatusBarNeedsUpdate()
        }
    }

    @objc dynamic var scriptFontSize: Double {
        get {
            Double(textStorage.fontSize)
        }
        set {
            guard newValue >= 5 else {
                setCurrentScriptError("The font size must be 5 or greater.")
                return
            }
            
            textStorage.fontSize = CGFloat(newValue)
            notifyStatusBarNeedsUpdate()
        }
    }

    @objc dynamic var scriptLineSpacing: Double {
        get {
            guard let lineSpacing = scriptActiveViewController()?.lineSpacingForScripting() else {
                setCurrentScriptError("Cannot get line spacing because the document has no visible view.")
                return 0
            }
            
            return Double(lineSpacing)
        }
        set {
            guard newValue >= 0 else {
                setCurrentScriptError("The line spacing must be 0 or greater.")
                return
            }
            
            let viewControllers = scriptViewControllers
            guard !viewControllers.isEmpty else {
                setCurrentScriptError("Cannot set line spacing because the document has no visible view.")
                return
            }
            
            // syncOptionに関わらず全てのKTextViewについてLineSpacingを変更する。
            for viewController in viewControllers {
                viewController.setLineSpacingForScripting(CGFloat(newValue))
            }
        }
    }
}


// MARK: - Document extension and others.
extension Document {
    /// 自分のウインドウ群だけ確実に更新（レスポンダチェーンに頼らない）
    func notifyStatusBarNeedsUpdate() {
        for wc in windowControllers {
            (wc.contentViewController as? KViewController)?.updateStatusBar()
        }
    }
}

// MARK: - Temporary tab document

extension Document {

    /// 文字列から「一時ドキュメント」を生成し、可能なら parentWindow にタブとして組み込む。
    /// - 生成したドキュメントは「未編集状態」に戻す（閉じる時に保存確認を出さないため）。
    @discardableResult
    static func openTemporaryTabDocument(parentWindow: NSWindow?,
                                        title: String,
                                        content: String,
                                        syntaxType: KSyntaxType? = nil) -> Document? {
        do {
            guard let typeName = NSDocumentController.shared.defaultType else {
                log("NSDocumentController.defaultType is nil.", from: self)
                NSSound.beep()
                return nil
            }

            guard let doc = try NSDocumentController.shared.makeUntitledDocument(ofType: typeName) as? Document else {
                log("Failed to make untitled Document.", from: self)
                NSSound.beep()
                return nil
            }

            NSDocumentController.shared.addDocument(doc)

            // 内容投入（全文置換）
            doc.textStorage.replaceString(in: 0 ..< doc.textStorage.count, with: content)
            doc.textStorage.resetUndoHistory()

            if let st = syntaxType {
                doc.syntaxType = st
            }

            // 重要：未編集状態へ（閉じるとき保存確認を出さない）
            doc.updateChangeCount(.changeCleared)

            // 先にWindowを作る（まだ表示しない）
            doc.makeWindowControllers()

            // タイトル
            doc.displayName = title
            let newWindow = doc.windowControllers.first?.window
            newWindow?.title = title

            // 親ウインドウがあるなら「表示する前に」タブとして結合
            if let parentWindow,
               let newWindow,
               newWindow !== parentWindow {
                parentWindow.addTabbedWindow(newWindow, ordered: .above)

                // 新しく追加されたタブ（= newWindow）を選択して前面化
                newWindow.makeKeyAndOrderFront(nil)
                return doc
            }

            // 親がない/結合できない場合だけ通常表示
            doc.showWindows()
            newWindow?.makeKeyAndOrderFront(nil)

            return doc
        } catch {
            log("Failed to create temporary document: \(error)", from: self)
            NSSound.beep()
            return nil
        }
    }
}

//MARK: - TextStorage Action


@objc protocol KTextStorageAction {
    @objc func textStorageDidEdit(_ sender: Any?)
}

extension Document: KTextStorageAction {
    @IBAction func textStorageDidEdit(_ sender: Any?) {
        updateChangeCount(.changeDone)
    }
    
    func textStorageDidModify(_ modification: KStorageModified) {
        switch modification {
        case .textChanged(_):
            updateChangeCount(.changeDone)
        case .colorChanged(_), .parserChanged:
            break
        }
    }
}

