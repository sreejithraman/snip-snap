import Foundation

public enum SnipOrigin: String, Codable, Sendable {
    case selection
    case quickEntry
    case clipboard
    case share
    case agent
}

public struct SnipList: Identifiable, Codable, Equatable, Sendable, Hashable {
    public static let inboxID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    public let id: UUID
    public var desiredName: String
    public var resolvedName: String
    public var name: String {
        get { resolvedName }
        set {
            let cleaned = SnipListNameAllocator.cleaned(newValue)
            desiredName = cleaned
            resolvedName = cleaned
        }
    }
    public var systemImage: String
    public var color: SnipListColorPreset?
    public var sortKey: SnipOrderKey
    public var position: Int {
        get { Int(sortKey.legacyProjection) }
        set { sortKey = .legacy(Int64(newValue)) }
    }

    public static let inbox = SnipList(
        id: inboxID,
        name: "Inbox",
        systemImage: "tray.fill",
        position: 0,
        sortKey: SnipOrderKey(rawDigits: [128, 0, 0, 0, 0, 0, 0, 0, 1, 128])
    )

    public init(
        id: UUID,
        name: String,
        systemImage: String,
        color: SnipListColorPreset? = nil,
        position: Int,
        sortKey: SnipOrderKey? = nil
    ) {
        self.id = id
        let cleaned = SnipListNameAllocator.cleaned(name)
        desiredName = cleaned
        resolvedName = cleaned
        self.systemImage = systemImage
        self.color = color
        self.sortKey = sortKey ?? .legacy(Int64(position))
    }

    package init(
        id: UUID,
        desiredName: String,
        resolvedName: String,
        systemImage: String,
        color: SnipListColorPreset? = nil,
        sortKey: SnipOrderKey
    ) {
        self.id = id
        self.desiredName = desiredName
        self.resolvedName = resolvedName
        self.systemImage = systemImage
        self.color = color
        self.sortKey = sortKey
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, desiredName, resolvedName, systemImage, colorPreset, position, sortKey
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        // `name` and `position` are written for readers of CLI receipts and the Share catalog.
        // Every tagged build since v0.5.0-beta.21 also writes the keys read here.
        desiredName = SnipListNameAllocator.cleaned(
            try container.decode(String.self, forKey: .desiredName))
        resolvedName = try container.decode(String.self, forKey: .resolvedName)
        systemImage = try container.decode(String.self, forKey: .systemImage)
        color = try container.decodeIfPresent(String.self, forKey: .colorPreset)
            .flatMap(SnipListColorPreset.init(rawValue:))
        sortKey = try container.decode(SnipOrderKey.self, forKey: .sortKey)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(resolvedName, forKey: .name)
        try container.encode(desiredName, forKey: .desiredName)
        try container.encode(resolvedName, forKey: .resolvedName)
        try container.encode(systemImage, forKey: .systemImage)
        try container.encode(color?.rawValue, forKey: .colorPreset)
        try container.encode(position, forKey: .position)
        try container.encode(sortKey, forKey: .sortKey)
    }
}

public struct SnipAttachment: Identifiable, Codable, Equatable, Sendable, Hashable {
    public let id: UUID
    public var fileName: String
    package var relativePath: String
    public var contentType: String?
    public var byteCount: Int64

    package init(
        id: UUID,
        fileName: String,
        relativePath: String,
        contentType: String?,
        byteCount: Int64
    ) {
        self.id = id
        self.fileName = fileName
        self.relativePath = relativePath
        self.contentType = contentType
        self.byteCount = byteCount
    }

    /// The attachment that named this file's folder. Sync can give an attachment a new ID and
    /// leave its file where it is.
    package var folderID: UUID? {
        relativePath.split(separator: "/").first.flatMap { UUID(uuidString: String($0)) }
    }
}

public enum SnipSortMode: String, CaseIterable, Codable, Sendable, Hashable {
    case chronological
    case oldestFirst = "oldest"
    case manual
}

public enum SnipCompletionFilter: String, CaseIterable, Sendable, Hashable {
    case all
    case done
    case notDone
}

public struct SnipSource: Codable, Equatable, Sendable {
    public var applicationName: String
    public var windowTitle: String?
    public var url: String?
    public var agentContext: SnipAgentContext?

    public var conciseLabel: String {
        [applicationName, windowTitle]
            .compactMap { value in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            .joined(separator: " — ")
    }

    public init(
        applicationName: String,
        windowTitle: String? = nil,
        url: String? = nil,
        agentContext: SnipAgentContext? = nil
    ) {
        self.applicationName = applicationName
        self.windowTitle = windowTitle
        self.url = url
        self.agentContext = agentContext
    }
}

public struct SnipAgentContext: Codable, Equatable, Sendable {
    public var sessionTitle: String?
    public var branchName: String?

    public var displayLabel: String? {
        Self.cleaned(sessionTitle) ?? Self.cleaned(branchName)
    }

    public init(sessionTitle: String? = nil, branchName: String? = nil) {
        self.sessionTitle = Self.cleaned(sessionTitle)
        self.branchName = Self.cleaned(branchName)
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}

public struct Snip: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let requestID: UUID
    public let createdAt: Date
    public var updatedAt: Date
    public var content: String
    public var origin: SnipOrigin
    public var source: SnipSource?
    public var listID: UUID
    public var isDone: Bool {
        didSet {
            if pinnedAt != nil { isDone = false }
            if !isDone { doneAt = nil }
        }
    }
    /// When the snip became Done. Nil for Not Done snips, and for Done snips saved before
    /// the app recorded it; `completedAt` falls back to `updatedAt` for those.
    /// Set it after `isDone`: a Not Done snip has no completion time.
    public var doneAt: Date? {
        didSet { if !isDone { doneAt = nil } }
    }
    public var pinnedAt: Date? {
        didSet { if pinnedAt != nil { isDone = false } }
    }
    public var isPinned: Bool { pinnedAt != nil }
    /// The best known time this snip became Done, or nil while it is Not Done.
    public var completedAt: Date? { isDone ? doneAt ?? updatedAt : nil }
    public var manualSortKey: SnipOrderKey
    public var manualPosition: Int64 {
        get { manualSortKey.legacyProjection }
        set { manualSortKey = .legacy(newValue) }
    }
    public var attachments: [SnipAttachment]

    public init(
        id: UUID = UUID(),
        requestID: UUID = UUID(),
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        content: String,
        origin: SnipOrigin,
        source: SnipSource? = nil,
        listID: UUID = SnipList.inboxID,
        isDone: Bool = false,
        doneAt: Date? = nil,
        pinnedAt: Date? = nil,
        manualPosition: Int64 = 0,
        manualSortKey: SnipOrderKey? = nil,
        attachments: [SnipAttachment] = []
    ) {
        self.id = id
        self.requestID = requestID
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.content = content
        self.origin = origin
        self.source = source
        self.listID = listID
        self.isDone = pinnedAt == nil && isDone
        self.doneAt = self.isDone ? doneAt : nil
        self.pinnedAt = pinnedAt
        self.manualSortKey = manualSortKey ?? .legacy(manualPosition)
        self.attachments = attachments
    }

    public static func sorted(_ snips: [Snip], by mode: SnipSortMode) -> [Snip] {
        // Sorting positions avoids moving whole snips at every step.
        snips.indices.sorted { left, right in
            let isPinned = snips[left].isPinned
            if isPinned != snips[right].isPinned { return isPinned }
            if let first = snips[left].pinnedAt, let second = snips[right].pinnedAt, first != second {
                return first > second
            }
            if snips[left].isDone != snips[right].isDone { return !snips[left].isDone }
            switch mode {
            case .chronological, .oldestFirst:
                if snips[left].createdAt != snips[right].createdAt {
                    return mode == .oldestFirst && !isPinned
                        ? snips[left].createdAt < snips[right].createdAt
                        : snips[left].createdAt > snips[right].createdAt
                }
            case .manual:
                if snips[left].manualSortKey != snips[right].manualSortKey {
                    return snips[left].manualSortKey < snips[right].manualSortKey
                }
            }
            return snips[left].id.uuidString < snips[right].id.uuidString
        }.map { snips[$0] }
    }

    private enum CodingKeys: String, CodingKey {
        case id, requestID, createdAt, updatedAt, content, origin, source, listID, isDone, doneAt
        case manualPosition, manualSortKey, attachments, pinnedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        requestID = try container.decode(UUID.self, forKey: .requestID)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        content = try container.decode(String.self, forKey: .content)
        origin = try container.decode(SnipOrigin.self, forKey: .origin)
        source = try container.decodeIfPresent(SnipSource.self, forKey: .source)
        listID = try container.decode(UUID.self, forKey: .listID)
        pinnedAt = try container.decodeIfPresent(Double.self, forKey: .pinnedAt)
            .map { Date(timeIntervalSinceReferenceDate: $0) }
        let decodedDone = try container.decode(Bool.self, forKey: .isDone)
        isDone = pinnedAt == nil && decodedDone
        doneAt = isDone
            ? try container.decodeIfPresent(Double.self, forKey: .doneAt).map { Date(timeIntervalSinceReferenceDate: $0) }
            : nil
        manualSortKey = try container.decode(SnipOrderKey.self, forKey: .manualSortKey)
        attachments = try container.decode([SnipAttachment].self, forKey: .attachments)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(requestID, forKey: .requestID)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(content, forKey: .content)
        try container.encode(origin, forKey: .origin)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encode(listID, forKey: .listID)
        try container.encode(isDone, forKey: .isDone)
        // Keep pin order precise even when an archive uses whole-second ISO dates.
        try container.encodeIfPresent(pinnedAt?.timeIntervalSinceReferenceDate, forKey: .pinnedAt)
        try container.encodeIfPresent(doneAt?.timeIntervalSinceReferenceDate, forKey: .doneAt)
        try container.encode(manualPosition, forKey: .manualPosition)
        try container.encode(manualSortKey, forKey: .manualSortKey)
        try container.encode(attachments, forKey: .attachments)
    }
}
