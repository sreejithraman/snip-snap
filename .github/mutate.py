import sys
R="Sources/"
M={
"early":[("SnipSnapPersistence/SnipStoreLockWait.swift","limit / .nanoseconds(1)","limit / .microseconds(1)")],
"without":[
("SnipSnapPersistence/SnipStoreLockWait.swift","Int(limit / .nanoseconds(1))","Int(limit / .nanoseconds(1)) * 1000"),
("SnipSnapCLI/SnipCLIErrorReport.swift","where mayHaveEarlierAttempt:","where mayHaveEarlierAttempt && false:"),
("SnipSnapCLI/SnipCLICommands.swift","""      try await requireActiveLibrary(for: receipt, store: store)
    }""","""      do { try await requireActiveLibrary(for: receipt, store: store) }
      catch { try? await store.releaseReceipt(requestID); throw error }
    }"""),
]}
for f,a,b in M[sys.argv[1]]:
    s=open(R+f).read(); assert s.count(a)==1,(f,a); open(R+f,"w").write(s.replace(a,b))
