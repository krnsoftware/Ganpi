# Historical differential tests

Stage 2b–3b tests used a Character-array/KSkeletonString model of the original storage
and compared individual subsystems before the storage replacement. For reproducing those tests,
compile `Tests/Fixtures/KSkeletonString.swift` instead of the original app source, and
use `Tests/Fixtures/LegacyStorageScanning.swift` in place of the removed
`Ganpi/TextView/TextStorage/KTextStorage+Scanning.swift`. The Go/Swift and completion
tests that use the historical array-based snapshot should also compile
`Tests/Fixtures/LegacyCompletionSnapshot.swift` in place of the new app snapshot.

The fixtures are not compiled into Ganpi. For testing the current storage and the actual
C library, run `bash Tests/run_stage4b.sh` from the repository (macOS/Xcode).
