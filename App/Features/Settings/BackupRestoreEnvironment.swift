import SwiftUI

private struct BackupRestoreHooksKey: EnvironmentKey {
    static let defaultValue: BackupRestoreHooks? = nil
}

private struct BackupRestoreDidCompleteKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (BackupRestoreReport) -> Void)? = nil
}

extension EnvironmentValues {
    var backupRestoreHooks: BackupRestoreHooks? {
        get { self[BackupRestoreHooksKey.self] }
        set { self[BackupRestoreHooksKey.self] = newValue }
    }

    var backupRestoreDidComplete: (@MainActor @Sendable (BackupRestoreReport) -> Void)? {
        get { self[BackupRestoreDidCompleteKey.self] }
        set { self[BackupRestoreDidCompleteKey.self] = newValue }
    }
}
