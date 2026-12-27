// KTextStorage+Scanning.swiftの単体試験。
// 実際のKSkeletonStringと走査実装を利用する。UI、Undo、通知等は対象外。

enum KDirection: Int {
    case forward = 1
    case backward = -1
}

// 走査拡張が必要とするKTextStorageの部分だけを再現する。
final class KTextStorage {
    private var _characters: [Character] = []
    let skeletonString = KSkeletonString()

    var count: Int { _characters.count }
    var characterSlice: ArraySlice<Character> { _characters[...] }

    init(_ characters: [Character]) {
        replace(in: 0..<0, with: characters)
    }

    func replace(in range: Range<Int>, with characters: [Character]) {
        _characters.replaceSubrange(range, with: characters)
        skeletonString.replaceCharacters(range, with: characters)
    }
}

@main
struct KTextStorageScanningTests {
    static func check(_ condition: @autoclosure () -> Bool,
                      _ message: String, line: Int = #line) {
        precondition(condition(), "\(message) (line \(line))")
    }

    static func bytes(_ characters: [Character], in range: Range<Int>) -> [UInt8] {
        characters[range].flatMap { $0.utf8 }
    }

    static func referenceASCII(_ character: Character) -> UInt8? {
        let utf8 = Array(character.utf8)
        return utf8.count == 1 && utf8[0] < 0x80 ? utf8[0] : nil
    }

    static func referenceFind(_ needle: [UInt8], in range: Range<Int>,
                              characters: [Character], direction: KDirection) -> Range<Int>? {
        if needle.isEmpty { return nil }

        var matches: [Range<Int>] = []
        for start in range {
            for end in (start + 1)...range.upperBound {
                let candidate = start..<end
                if bytes(characters, in: candidate) == needle {
                    matches.append(candidate)
                }
            }
        }

        switch direction {
        case .forward: return matches.first
        case .backward: return matches.last
        }
    }

    static func referenceCompare(_ lhs: [UInt8], _ rhs: [UInt8]) -> Int {
        if lhs == rhs { return 0 }
        return lhs.lexicographicallyPrecedes(rhs) ? -1 : 1
    }

    static func referenceScan(in range: Range<Int>, characters: [Character], targets: [UInt8],
                              escape: UInt8?) -> (index: Int, ascii: UInt8)? {
        var ignoreNext = false
        for index in range {
            if ignoreNext {
                ignoreNext = false
                continue
            }
            guard let ascii = referenceASCII(characters[index]) else { continue }
            if ascii == escape {
                ignoreNext = true
            } else if targets.contains(ascii) {
                return (index, ascii)
            }
        }
        return nil
    }

    static func referenceSkip(in range: Range<Int>, characters: [Character], allowed: [UInt8],
                              includeNonASCII: Bool, direction: KDirection) -> Range<Int> {
        func permits(_ index: Int) -> Bool {
            if let ascii = referenceASCII(characters[index]) { return allowed.contains(ascii) }
            return includeNonASCII && characters[index].utf8.contains(where: { $0 >= 0x80 })
        }

        switch direction {
        case .forward:
            let skipped = range.prefix(while: permits).count
            return range.lowerBound..<(range.lowerBound + skipped)
        case .backward:
            let skipped = range.reversed().prefix(while: permits).count
            return (range.upperBound - skipped)..<range.upperBound
        }
    }

    static func explicitTests() {
        let storage = KTextStorage(["a", "日", "a\u{301}", "a", "\0", "\r\n", "👨‍👩‍👧‍👦", "a", "K", "K"])
        let range = 0..<storage.count
        check(storage.ascii(at: 0) == 0x61, "real ASCII a")
        check(storage.ascii(at: 1) == nil, "non-ASCII")
        check(storage.ascii(at: 2) == nil, "combined ASCII")
        check(storage.ascii(at: 4) == 0, "NUL")
        check(storage.ascii(at: 5) == nil, "CRLF")
        check(storage.ascii(at: 9) == nil, "Kelvin sign")
        check(storage.ascii(at: -1) == nil && storage.ascii(at: storage.count) == nil, "invalid indices")

        check(storage.find("a", in: range, direction: .forward) == 0..<1, "forward find")
        check(storage.find("a", in: range, direction: .backward) == 7..<8, "backward find")
        check(storage.find("a", in: 1..<3, direction: .forward) == nil, "fake ASCII match")
        check(storage.find("a\u{301}", in: range, direction: .forward) == 2..<3, "combined cluster")
        check(storage.find("\u{301}", in: range, direction: .forward) == nil, "inside cluster")
        check(storage.find("\r\n", in: range, direction: .forward) == 5..<6, "CRLF match")
        check(storage.find("\n", in: 5..<6, direction: .forward) == nil, "inside CRLF")
        check(storage.find("K", in: range, direction: .backward) == 8..<9, "no canonical equivalence")
        check(storage.compare(9..<10, with: "K") == 1, "Kelvin sign differs from K")
        check(storage.compare(2..<3, with: "á") == -1, "UTF-8 byte order")
        check(storage.compare(2..<3, with: "a") == 1, "prefix within cluster is not equal")

        check(storage.scan(in: 1..<4, targets: [0x61], escape: nil)?.index == 3, "genuine target")
        check(storage.scan(in: 1..<4, targets: [0x61], escape: 0x61) == nil, "escape wins over target")
        check(storage.skip(in: 0..<6, allowed: [0x61, 0], includeNonASCII: true, direction: .forward) == 0..<5,
              "CRLF is not a non-ASCII cluster")
        check(storage.skip(in: 1..<4, allowed: [0x61], includeNonASCII: false, direction: .backward) == 3..<4,
              "backward skip")

        // 旧ストレージは編集後も既存のCharacter配列の境界を維持する。
        let separate = KTextStorage(["a"])
        separate.replace(in: 1..<1, with: ["\u{301}"])
        check(separate.count == 2, "existing storage indices")
        check(separate.find("a\u{301}", in: 0..<2, direction: .forward) == 0..<2, "stored boundaries")
        check(separate.find("a", in: 0..<2, direction: .forward) == 0..<1, "stored ASCII boundary")
        separate.replace(in: 0..<2, with: ["a\u{301}"])
        check(separate.find("a", in: 0..<1, direction: .forward) == nil, "updated skeleton")
        check(separate.ascii(at: 0) == nil, "updated genuine ASCII")

        let separateCRLF = KTextStorage(["\r", "\n"])
        check(separateCRLF.find("\r\n", in: 0..<2, direction: .forward) == 0..<2, "separate CR and LF")

        check(storage.find("", in: range, direction: .forward) == nil, "empty needle invalid")
        check(storage.find("a", in: -1..<1, direction: .forward) == nil, "invalid find range")
        check(storage.compare(0..<(storage.count + 1), with: "") == nil, "invalid compare range")
        check(storage.scan(in: range, targets: [0x80], escape: nil) == nil, "invalid target")
        check(storage.scan(in: range, targets: [0x61], escape: 0x80) == nil, "invalid escape")
        check(storage.skip(in: range, allowed: [0x80], includeNonASCII: true, direction: .forward) == nil, "invalid allowed")
        check(storage.skip(in: range, allowed: [], includeNonASCII: false, direction: .backward) == storage.count..<storage.count,
              "empty allowed")
    }

    static func differentialTests() -> Int {
        let alphabet: [Character] = ["a", "b", "\\", "\0", "日", "a\u{301}", "\r\n", "\r", "\n"]
        let needles = ["a", "b", "ab", "日", "a\u{301}", "\u{301}", "\r", "\n", "\r\n", "\0", "\\", "aa", "a日"]
        let sets: [[UInt8]] = [[], [0x61], [0x62], [0x61, 0x62], [0, 0x0A, 0x0D], [0x5C, 0x61]]
        let escapes: [UInt8?] = [nil, 0x5C, 0x61]
        let directions: [KDirection] = [.forward, .backward]

        var cases = 0

        func verify(_ characters: [Character]) {
            let storage = KTextStorage(characters)
            for index in characters.indices {
                check(storage.ascii(at: index) == referenceASCII(characters[index]), "ASCII differential")
                cases += 1
            }
            for lower in 0...characters.count {
                for upper in lower...characters.count {
                    let range = lower..<upper
                    let original = bytes(characters, in: range)
                    check(storage.compare(range, with: "") == referenceCompare(original, []), "empty compare")
                    cases += 1
                    for needle in needles {
                        let needleBytes = Array(needle.utf8)
                        check(storage.compare(range, with: needle) == referenceCompare(original, needleBytes), "compare differential")
                        cases += 1
                        for direction in directions {
                            check(storage.find(needle, in: range, direction: direction) ==
                                  referenceFind(needleBytes, in: range, characters: characters, direction: direction),
                                  "find differential")
                            cases += 1
                        }
                    }
                    for set in sets {
                        for escape in escapes {
                            let actual = storage.scan(in: range, targets: set, escape: escape)
                            let expected = referenceScan(in: range, characters: characters, targets: set, escape: escape)
                            check(actual?.index == expected?.index && actual?.ascii == expected?.ascii, "scan differential")
                            cases += 1
                        }
                        for includeNonASCII in [false, true] {
                            for direction in directions {
                                check(storage.skip(in: range, allowed: set, includeNonASCII: includeNonASCII, direction: direction) ==
                                      referenceSkip(in: range, characters: characters, allowed: set,
                                                    includeNonASCII: includeNonASCII, direction: direction),
                                      "skip differential")
                                cases += 1
                            }
                        }
                    }
                }
            }
        }

        func visit(_ prefix: [Character], remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for character in alphabet {
                visit(prefix + [character], remaining: remaining - 1)
            }
        }

        visit([], remaining: 3)
        return cases
    }

    static func main() {
        explicitTests()
        let cases = differentialTests()
        print("All Stage 2b scanning tests passed. (\(cases) differential checks)")
    }
}
