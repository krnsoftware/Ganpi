// Stage 3a：文字列編集APIの新旧比較試験。
// AppKitを使わずに、KTextStorageの編集入口を同じ配列実体で比較する。
import Foundation

struct KEditRecord: Equatable {
    let range: Range<Int>
    let oldBytes: [[UInt8]]
    let newBytes: [[UInt8]]
    let deletedNewlineCount: Int
    let insertedNewlineCount: Int
}

final class KStorageModel {
    private var _characters: [Character]
    private(set) var records: [KEditRecord] = []

    init(_ source: String) {
        _characters = Array(source)
    }

    var count: Int { _characters.count }
    var characterBytes: [[UInt8]] { _characters.map { Array($0.utf8) } }

    // 通常の配列置換と、Undo/編集通知に渡す内容をモデル化する。
    @discardableResult
    func replaceCharacters(in range: Range<Int>, with newCharacters: [Character]) -> Bool {
        guard range.lowerBound >= 0, range.upperBound <= count else { return false }
        let oldCharacters = _characters[range]
        records.append(KEditRecord(range: range,
                                   oldBytes: oldCharacters.map { Array($0.utf8) },
                                   newBytes: newCharacters.map { Array($0.utf8) },
                                   deletedNewlineCount: oldCharacters.filter { $0 == "\n" }.count,
                                   insertedNewlineCount: newCharacters.filter { $0 == "\n" }.count))
        _characters.replaceSubrange(range, with: newCharacters)
        return true
    }

    // 旧APIの読み取り。
    func legacySlice(in range: Range<Int>) -> ArraySlice<Character>? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
        return _characters[range]
    }

    // 新API：実際のKTextStorageから抜き出した編集入口。
    @discardableResult
    func replaceString(in range: Range<Int>, with newString: String) -> Bool {
        replaceCharacters(in: range, with: Array(newString))
    }

    @discardableResult
    func insertCharacter(_ newCharacter: Character, at index: Int) -> Bool {
        replaceCharacters(in: index..<index, with: [newCharacter])
    }

    @discardableResult
    func insertString(_ newString: String, at index: Int) -> Bool {
        replaceString(in: index..<index, with: newString)
    }

    @discardableResult
    func deleteCharacters(in range: Range<Int>) -> Bool {
        replaceCharacters(in: range, with: [])
    }

    @discardableResult
    func swapAdjacentCharacters(at index: Int) -> Bool {
        guard index >= 0, index < count - 1 else { return false }
        return replaceCharacters(in: index..<(index + 2),
                                 with: [_characters[index + 1], _characters[index]])
    }

    func string(in range:Range<Int>) -> String {
        let clampedRange = range.clamped(to: 0..<_characters.count)
        return String(_characters[clampedRange])
    }
}

@main
struct KStorageEditingAPITests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        precondition(condition(), "\(message) (line \(line))")
    }

    static func compare(_ source: String, _ label: String,
                        legacy: (KStorageModel) -> Bool,
                        current: (KStorageModel) -> Bool) -> Int {
        let old = KStorageModel(source)
        let new = KStorageModel(source)
        let a = legacy(old)
        let b = current(new)
        check(a == b, "Return value: \(label)")
        check(old.characterBytes == new.characterBytes, "Character boundaries: \(label)")
        check(old.records == new.records, "Edit records: \(label)")
        return 3
    }

    static func verify(_ source: String, replacements: [String]) -> Int {
        var checks = 0
        let n = source.count
        let storage = KStorageModel(source)

        // 空範囲・範囲外の編集を含めて比較する。
        for i in -1...(n + 1) {
            for j in i...(n + 1) {
                let range = i..<j
                let context = "\(String(reflecting: source)) at \(range)"
                for replacement in replacements {
                    checks += compare(source, "Replace: " + context,
                                      legacy: { $0.replaceCharacters(in: range, with: Array(replacement)) },
                                      current: { $0.replaceString(in: range, with: replacement) })
                }
                checks += compare(source, "Delete: " + context,
                                  legacy: { $0.replaceCharacters(in: range, with: []) },
                                  current: { $0.deleteCharacters(in: range) })
                if let old = storage.legacySlice(in: range) {
                    check(Array(String(old).utf8) == Array(storage.string(in: range).utf8), "Read: " + context)
                    checks += 1
                }
            }

            for replacement in replacements {
                checks += compare(source, "Insert string at \(i)",
                                  legacy: { $0.replaceCharacters(in: i..<i, with: Array(replacement)) },
                                  current: { $0.insertString(replacement, at: i) })
                if let ch = replacement.first {
                    checks += compare(source, "Insert character at \(i)",
                                      legacy: { $0.replaceCharacters(in: i..<i, with: [ch]) },
                                      current: { $0.insertCharacter(ch, at: i) })
                }
            }

            checks += compare(source, "Swap at \(i)",
                              legacy: {
                                  guard i >= 0, i + 1 < $0.count,
                                        let chars = $0.legacySlice(in: i..<(i + 2)) else { return false }
                                  return $0.replaceCharacters(in: i..<(i + 2), with: Array(chars.reversed()))
                              },
                              current: { $0.swapAdjacentCharacters(at: i) })
        }
        return checks
    }

    static func enumerate(_ alphabet: [String], depth: Int, prefix: String = "", body: (String) -> Void) {
        body(prefix)
        if depth > 0 {
            for ch in alphabet {
                enumerate(alphabet, depth: depth - 1, prefix: prefix + ch, body: body)
            }
        }
    }

    static func main() {
        // 空文書、日本語、複合絵文字、CR/LF、埋め込みNUL、結合文字。
        let alphabet = ["a", "日", "\n", "\r", "\t", "\u{0}", "\u{301}", "👩🏽‍💻", "🇯🇵"]
        let replacements = [""] + alphabet + ["e\u{301}", "\r\n", "ab\n日"]
        var checks = 0
        enumerate(alphabet, depth: 2) {
            checks += verify($0, replacements: replacements)
        }
        for source in ["abc\n日\t", "e\u{301}\n🇯🇵", "\u{301}e", "\n\r", "👨‍👩‍👧‍👦", "🇦x🇧"] {
            checks += verify(source, replacements: replacements)
        }

        // Stringとして逆順に連結すると結合する場合も、現段階では2文字のまま維持する。
        let combining = KStorageModel("\u{301}e")
        check(combining.swapAdjacentCharacters(at: 0), "Combining character swap")
        check(combining.count == 2 && combining.characterBytes == [[0x65], [0xCC, 0x81]],
              "Do not merge grapheme boundaries until storage migration")
        let newline = KStorageModel("\n\r")
        check(newline.swapAdjacentCharacters(at: 0), "CR/LF swap")
        check(newline.count == 2 && newline.characterBytes == [[0x0D], [0x0A]],
              "Do not merge CRLF until storage migration")
        checks += 4

        print("All Stage 3a editing API tests passed. (\(checks) differential checks)")
    }
}
