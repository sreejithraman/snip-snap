import AppKit
import SnipSnapCore

@MainActor
final class ClipboardSequence {
    enum Stop {
        case finished, cancelled, changed, unavailable, writeFailed, expired
    }

    /// Queue only identities. Deleting an entry must also remove the ability to paste it.
    private struct Item {
        let id: UUID
        let fingerprint: String

        init(_ entry: ClipboardEntry) {
            id = entry.id
            fingerprint = entry.fingerprint
        }

        @MainActor
        func resolve(in history: ClipboardHistory) -> ClipboardEntry? {
            guard let current = history.entry(id: id), current.fingerprint == fingerprint else { return nil }
            return current
        }
    }

    private let items: [Item]
    private let history: ClipboardHistory
    private let destination: NSRunningApplication?
    private let focus: ApplicationFocus
    private let canPaste: () -> Bool
    private let write: (ClipboardEntry) -> Int?
    private let onStop: (Stop) -> Void
    private let controls: ClipboardSequencePanel?
    private var work: Task<Void, Never>?
    private var expiresAt: ContinuousClock.Instant?
    private var changeCount = 0
    private(set) var index = 0
    private(set) var isWaiting = false
    private var stopped = false

    init(entries: [ClipboardEntry], history: ClipboardHistory, destination: NSRunningApplication?,
         focus: ApplicationFocus, controls: ClipboardSequencePanel?, canPaste: @escaping () -> Bool,
         write: @escaping (ClipboardEntry) -> Int?, onStop: @escaping (Stop) -> Void) {
        items = entries.map(Item.init)
        self.history = history
        self.destination = destination
        self.focus = focus
        self.canPaste = canPaste
        self.controls = controls
        self.write = write
        self.onStop = onStop
    }

    isolated deinit {
        work?.cancel()
        if !stopped { controls?.close() }
    }

    func start(firstChangeCount: Int, deadline: ContinuousClock.Instant) {
        guard !items.isEmpty, !stopped else { return }
        deliver(firstChangeCount, deadline: deadline)
    }

    func applicationActivated(_ app: NSRunningApplication) {
        if let destination, app != destination { stop(.changed) }
    }

    func stop(_ reason: Stop = .cancelled) {
        guard !stopped else { return }
        stopped = true
        isWaiting = false
        work?.cancel()
        work = nil
        controls?.close()
        onStop(reason)
    }

    func advance() {
        guard isWaiting, !stopped else { return }
        guard let expiresAt, ContinuousClock.now < expiresAt else { return stop(.expired) }
        guard canContinue(), let entry = items[index + 1].resolve(in: history) else { return stop(.changed) }
        isWaiting = false
        work?.cancel()
        controls?.hide()
        guard let count = write(entry) else { return stop(.writeFailed) }
        index += 1
        deliver(count, deadline: .now + .milliseconds(600))
    }

    private func deliver(_ count: Int, deadline: ContinuousClock.Instant) {
        changeCount = count
        guard let destination else { return waitForNext() }
        work = Task { [weak self] in
            guard let self else { return }
            let result = await focus.paste(
                to: destination, history: history, changeCount: count, deadline: deadline,
                isCurrent: { !self.stopped && self.items[self.index].resolve(in: self.history) != nil },
                canPaste: canPaste
            )
            switch result {
            case .posted: waitForNext()
            case .clipboardChanged, .superseded: stop(.changed)
            case .unavailable: stop(.unavailable)
            }
        }
    }

    private func canContinue() -> Bool {
        guard !stopped, history.pasteboardChangeCount == changeCount,
              items.dropFirst(index + 1).allSatisfy({ $0.resolve(in: history) != nil }) else { return false }
        guard let destination else { return true }
        return !destination.isTerminated && focus.frontmostApplication() == destination && canPaste()
    }

    private func waitForNext() {
        guard canContinue() else { return stop(.changed) }
        guard index + 1 < items.count else { return stop(.finished) }
        isWaiting = true
        controls?.show(
            completed: index + 1, total: items.count, destination: destination,
            advance: { [weak self] in self?.advance() }, cancel: { [weak self] in self?.stop() }
        )
        let deadline = ContinuousClock.now + .seconds(120)
        expiresAt = deadline
        work = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self else { return }
                if ContinuousClock.now >= deadline { return stop(.expired) }
                if !canContinue() { return stop(.changed) }
            }
        }
    }
}

extension ApplicationFocus {
    @MainActor
    func paste(to destination: NSRunningApplication, history: ClipboardHistory, changeCount: Int,
               deadline: ContinuousClock.Instant, isCurrent: () -> Bool,
               canPaste: () -> Bool) async -> ClipboardPasteDelivery.Result {
        await ClipboardPasteDelivery.deliver(
            to: destination.processIdentifier,
            frontmost: { frontmostApplication()?.processIdentifier },
            isCurrent: isCurrent,
            clipboardUnchanged: { history.pasteboardChangeCount == changeCount },
            canPaste: { !destination.isTerminated && canPaste() },
            post: postPaste, deadline: deadline, modifiersReleased: pasteModifiersReleased
        )
    }
}
