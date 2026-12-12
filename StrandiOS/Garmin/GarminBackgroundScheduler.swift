// Compiled ONLY when the GARMIN_CLOUD_IMPORT compilation condition is set.
#if os(iOS) && GARMIN_CLOUD_IMPORT
import BackgroundTasks
import Foundation

/// Opt-in BGAppRefreshTask for the Garmin personal API lane (iOS has no free-running timer).
/// Same shape as `HealthWritebackBackgroundScheduler`: one pending request, re-armed from inside its
/// own handler, best-effort cadence. Does nothing unless the person enabled it on the Garmin card
/// AND a key is stored.
@MainActor
enum GarminBackgroundScheduler {
    static let taskIdentifier = (Bundle.main.bundleIdentifier ?? "com.noopapp.noop") + ".garminrefresh"

    static func register(perform operation: @escaping @MainActor () async -> Bool) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            let completion = CompletionGuard(task: task)
            let worker = Task { @MainActor in
                updateSchedule()   // single-shot request: arm the successor before the work
                let ok = await operation()
                guard !Task.isCancelled else { return }
                completion.finish(success: ok)
            }
            task.expirationHandler = {
                worker.cancel()
                completion.finish(success: false)
            }
        }
    }

    /// Idempotent: submits exactly one request when enabled and connected, otherwise cancels.
    static func updateSchedule(now: Date = Date()) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
        guard GarminBackgroundPolicy.shouldSchedule(enabled: GarminBackgroundPolicy.isEnabled,
                                                    hasKey: GarminKeyStore.isConnected) else { return }
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = GarminBackgroundPolicy.earliestBeginDate(after: now)
        try? BGTaskScheduler.shared.submit(request)
    }

    static func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
    }

    private final class CompletionGuard: @unchecked Sendable {
        private let task: BGTask
        private let lock = NSLock()
        private var finished = false
        init(task: BGTask) { self.task = task }
        func finish(success: Bool) {
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return }
            finished = true
            task.setTaskCompleted(success: success)
            task.expirationHandler = nil
        }
    }
}
#endif
