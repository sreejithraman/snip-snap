import Foundation
import SwiftData

/// When a snip became Done. A side record, like pins, so the shipped snip model stays unchanged.
@Model
final class StoredSnipDoneRecord {
  @Attribute(.unique) var id: UUID
  var doneAt: Date

  init(id: UUID, doneAt: Date) {
    self.id = id
    self.doneAt = doneAt
  }
}

extension ModelContext {
  func snipDoneAt(_ id: UUID) throws -> Date? {
    try fetch(FetchDescriptor<StoredSnipDoneRecord>(
      predicate: #Predicate { $0.id == id }
    )).first?.doneAt
  }

  func allSnipDoneDates() throws -> [UUID: Date] {
    Dictionary(
      try fetch(FetchDescriptor<StoredSnipDoneRecord>()).map { ($0.id, $0.doneAt) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  func setSnipDoneAt(_ doneAt: Date?, id: UUID) throws {
    let records = try fetch(FetchDescriptor<StoredSnipDoneRecord>(
      predicate: #Predicate { $0.id == id }
    ))
    if let doneAt {
      if let record = records.first { record.doneAt = doneAt }
      else { insert(StoredSnipDoneRecord(id: id, doneAt: doneAt)) }
    } else {
      records.forEach { delete($0) }
    }
  }
}
