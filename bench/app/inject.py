import pathlib, sys
p = pathlib.Path(sys.argv[1]) / "Packages/SnipSnapLibrary/Sources/SnipSnapPersistence/SwiftDataSnipLibrary.swift"
s = p.read_text()
def after(anchor, text):
    global s
    assert s.count(anchor) == 1, anchor
    s = s.replace(anchor, anchor + text)
after("    seenRequestIDs: Set<UUID>\n  ) throws -> LoadedStore {\n", "    BenchCounters.load()\n")
if "rows = try current.rows()" in s: after("      rows = try current.rows()\n", "      BenchCounters.load()\n")
after("func makeContainer(storeURL: URL) throws -> ModelContainer {\n", "    BenchCounters.open()\n")
after("import SwiftData\n", "import Synchronization\n")
s += '''
public enum BenchCounters {
  public struct Values: Sendable { public var loads = 0, main = 0, opens = 0 }
  private static let values = Mutex(Values())
  static func load() { let main = Thread.isMainThread; values.withLock { $0.loads += 1; if main { $0.main += 1 } } }
  static func open() { values.withLock { $0.opens += 1 } }
  public static func take() -> Values { values.withLock { defer { $0 = Values() }; return $0 } }
}
'''
p.write_text(s)
