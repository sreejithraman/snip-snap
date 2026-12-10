/// Lets a save watch its attachment copies. Only the iOS save sets a reporter, around its library command, so
/// the Mac app, the CLI and imports run without one; the sync it schedules starts without it too. Copies the
/// command makes besides the snip's own, such as a long text it stores as a file, count as well.
public enum AttachmentCopyProgress {
  /// Called on the copying thread with the size of each chunk an attachment copy reads, in order.
  @TaskLocal public static var report: (@Sendable (Int64) -> Void)?
}
