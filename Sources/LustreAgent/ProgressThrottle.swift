import Foundation
import LustreCore
import os

/// Decides which progress reports of one run are worth writing to disk.
final class ProgressThrottle: Sendable {
    private let last = OSAllocatedUnfairLock<(progress: DownloadProgress, date: Date)?>(initialState: nil)

    /// Admits phase and total changes, completion, and otherwise one report per 512 KB or half second.
    func admits(_ progress: DownloadProgress, now: Date = .now) -> Bool {
        last.withLock { last in
            if let previous = last?.progress, let date = last?.date,
               previous.phase == progress.phase,
               previous.totalBytes == progress.totalBytes,
               previous.totalIsEstimated == progress.totalIsEstimated,
               progress.fraction != 1,
               (0..<512 * 1_024).contains(progress.bytesWritten - previous.bytesWritten),
               now.timeIntervalSince(date) < 0.5 {
                return false
            }
            last = (progress, now)
            return true
        }
    }
}
