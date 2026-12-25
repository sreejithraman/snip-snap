
@MainActor func benchOpenPanel(_ model: AppModel, _ lifecycle: SnipSnapICloudSyncLifecycle) async throws {
  let active = try await lifecycle.unreadActiveLibrary()
  try await model.replaceLibraryIfReadable(active.library, recoveryScope: active.recoveryScope)
}
