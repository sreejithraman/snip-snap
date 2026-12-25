
@MainActor func benchOpenPanel(_ model: AppModel, _ lifecycle: SnipSnapICloudSyncLifecycle) async throws {
  let active = try await lifecycle.activeLibrary()
  await model.replaceLibrary(active.library, recoveryScope: active.recoveryScope)
}
