import Foundation

/// App-wide restore barrier. Feature models consult ``isRestoring`` before any
/// write and compare ``generation`` against the epoch captured when an async
/// operation started, so work that began before the restore is discarded
/// instead of being written over the restored database and JSON stores.
@MainActor
public enum BackupRuntimeState {
    /// Bumped by every `beginRestore()`; captured by in-flight work as its epoch.
    public private(set) static var generation: UInt64 = 0
    /// `true` from `beginRestore()` until `finishRestore()`.
    public private(set) static var isRestoring = false

    public static func beginRestore() {
        isRestoring = true
        generation &+= 1
    }

    public static func finishRestore() {
        isRestoring = false
    }
}

/// Surfaced by a mutation that was rejected because a restore owns the stores.
/// Feature models keep this out of user-visible notices: the backup screen
/// already explains the state.
public struct BackupRestoreInProgressError: Error, LocalizedError, Equatable, Sendable {
    public init() {}

    public var errorDescription: String? { "正在恢复备份，暂时不能保存修改。" }
}
