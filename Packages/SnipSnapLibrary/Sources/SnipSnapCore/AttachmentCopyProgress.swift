/// Lets a save watch its attachment copies. Only the iOS save sets a reporter, so every other copy
/// (the Mac app, sync, the CLI, imports) runs without one.
public enum AttachmentCopyProgress {
  /// Called on the copying thread with the size of each chunk an attachment copy reads, in order.
  @TaskLocal public static var report: (@Sendable (Int64) -> Void)?
}
