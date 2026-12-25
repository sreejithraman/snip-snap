#!/bin/bash
# Adds the throwaway bench target and load counters to a checkout. usage: apply.sh <checkout> [FIX]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); pkg="$1/Packages/SnipSnapLibrary"; flag="${2:-}"
mkdir -p "$pkg/Sources/clipbench"; cp "$here/main.swift" "$pkg/Sources/clipbench/main.swift"
/usr/bin/python3 - "$pkg" "$flag" <<'PY'
import sys, pathlib
pkg, flag = pathlib.Path(sys.argv[1]), sys.argv[2]
def sub(path, old, new):
    p = pkg / path; s = p.read_text(); assert s.count(old) == 1, (path, old, s.count(old)); p.write_text(s.replace(old, new))
settings = f', swiftSettings: [.define("{flag}")]' if flag else ''
sub("Package.swift", "        .executableTarget(\n            name: \"SnipSnapCLI\"",
    "        .executableTarget(name: \"clipbench\", dependencies: [\"SnipSnapCore\", \"SnipSnapPersistence\", \"SnipSnapCloud\"]" + settings + "),\n"
    "        .executableTarget(\n            name: \"SnipSnapCLI\"")
sub("Sources/SnipSnapCloud/ClipboardCloudTransport.swift", "    init(generation: String, bound:", "    package init(generation: String, bound:")
store = "Sources/SnipSnapPersistence/ClipboardHistoryStore.swift"
sub(store, "        try JSONDecoder().decode(ClipboardHistoryState.self, from: data)\n", "        BenchCounter.add(data.count)\n        return try JSONDecoder().decode(ClipboardHistoryState.self, from: data)\n")
p = pkg / store
p.write_text(p.read_text() + """
package enum BenchCounter {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value = (loads: 0, bytes: 0)
    package static var totals: (loads: Int, bytes: Int) { lock.withLock { value } }
    package static func reset() { lock.withLock { value = (0, 0) } }
    static func add(_ bytes: Int) { lock.withLock { value.loads += 1; value.bytes += bytes } }
}
""")
PY
