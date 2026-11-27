import Foundation

/// Lifecycle hooks the host app must supply around a restore.
///
/// A restore replaces the live database in place (`sqlite3_backup` into the
/// same file) and rewrites local files/settings. To avoid lost writes and
/// stale model state the app must:
/// 1. `prepareForRestore`: await pending saves, then block model writes.
/// 2. `reloadAfterRestore`: force-reload every model from the current live
///    data (bypass load guards) and drop any restoring/loading state. Called
///    on success and, after rollback, on failure — disk state is the current
///    truth in both cases. It must NOT reset root/navigation identity: on a
///    failed restore the settings screen stays visible so the error message is
///    not lost. Success-only UI resets belong to the `onRestored` callback.
/// 3. `finishRestore`: resume writes; called on success, failure and
///    cancellation, after `reloadAfterRestore` has completed.
public struct BackupRestoreHooks: Sendable {
    public var prepareForRestore: @Sendable @MainActor () async -> Void
    public var reloadAfterRestore: @Sendable @MainActor () async -> Void
    public var finishRestore: @Sendable @MainActor () async -> Void

    public init(
        prepareForRestore: @escaping @Sendable @MainActor () async -> Void = {},
        reloadAfterRestore: @escaping @Sendable @MainActor () async -> Void = {},
        finishRestore: @escaping @Sendable @MainActor () async -> Void = {}
    ) {
        self.prepareForRestore = prepareForRestore
        self.reloadAfterRestore = reloadAfterRestore
        self.finishRestore = finishRestore
    }
}
