#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/ganpi-stage4b.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
lib=Ganpi/Libraries/libkindstring
for source in "$lib/src/kindstring.c" "$lib/vendor/libgrapheme/src/character.c" \
              "$lib/vendor/libgrapheme/src/utf8.c" "$lib/vendor/libgrapheme/src/util.c" \
              "$lib/vendor/libgrapheme/src/word.c"; do
    xcrun clang -O2 -std=c11 -I"$lib/include" -I"$lib/vendor/libgrapheme" \
        -c "$source" -o "$tmp/$(basename "$source" .c).o"
done

xcrun swiftc -O -swift-version 5 \
    -import-objc-header Ganpi/Libraries/Ganpi-Bridging-Header.h \
    Ganpi/Libraries/KIndexedString.swift \
    Ganpi/Utilities/Character.swift Ganpi/Utilities/UInt8.swift Ganpi/Utilities/KFuncChar.swift \
    Ganpi/TextView/Parser/KCompletionSnapshot.swift \
    Ganpi/SearchPanels/KSearchEngine.swift \
    Ganpi/TextView/TextStorage/KTextStorage.swift Ganpi/TextView/TextStorage/KTextParagraphs.swift \
    Ganpi/TextView/Undo/KUndoManager.swift Ganpi/TextView/Undo/KBlobRef.swift \
    Tests/test_indexed_storage.swift "$tmp"/*.o -o "$tmp/test_indexed_storage"
"$tmp/test_indexed_storage"

xcrun swiftc -O -swift-version 5 \
    -import-objc-header Ganpi/Libraries/Ganpi-Bridging-Header.h \
    Ganpi/Libraries/KIndexedString.swift \
    Ganpi/TextView/Undo/KUndoManager.swift Ganpi/TextView/Undo/KBlobRef.swift \
    Tests/test_indexed_undo.swift "$tmp"/*.o -o "$tmp/test_indexed_undo"
"$tmp/test_indexed_undo"

xcrun swiftc -O -swift-version 5 \
    -import-objc-header Ganpi/Libraries/Ganpi-Bridging-Header.h \
    Ganpi/Libraries/KIndexedString.swift \
    Ganpi/Utilities/UInt8.swift Ganpi/Utilities/KFuncChar.swift \
    Ganpi/TextView/Parser/SyntaxParsers/KSyntaxParserC.swift \
    Tests/test_indexed_c_parser.swift "$tmp"/*.o -o "$tmp/test_indexed_c_parser"
"$tmp/test_indexed_c_parser"

xcrun swiftc -O -swift-version 5 \
    -import-objc-header Ganpi/Libraries/Ganpi-Bridging-Header.h \
    Ganpi/Libraries/KIndexedString.swift \
    Ganpi/Utilities/UInt8.swift Ganpi/Utilities/KFuncChar.swift \
    Ganpi/TextView/Parser/SyntaxParsers/KSyntaxParserSh.swift \
    Tests/test_indexed_sh_parser.swift "$tmp"/*.o -o "$tmp/test_indexed_sh_parser"
"$tmp/test_indexed_sh_parser"
