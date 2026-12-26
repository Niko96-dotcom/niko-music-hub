import Darwin
import Foundation

/// Files that Dropbox, iCloud Drive and the like list on this Mac while their content is only in the cloud.
/// Reading one downloads it whole, so nothing reads one just because its song is on screen.
public enum CloudOnlyFile {
    /// Asks for the file's status only, which downloads nothing. A missing file is not in the cloud.
    public static func isCloudOnly(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    }

    /// Returns `true` once the content is on this Mac, at once for an ordinary or missing file, and `false` when
    /// the task was cancelled first. A finished download changes neither the file's date nor its size, so no
    /// rescan reports it: the status is read again every few seconds for as long as the caller waits.
    public static func waitUntilLocal(
        _ url: URL,
        every interval: Duration = .seconds(3),
        isCloudOnly: @Sendable (URL) -> Bool = isCloudOnly
    ) async -> Bool {
        while !Task.isCancelled, isCloudOnly(url) {
            try? await Task.sleep(for: interval, tolerance: interval / 3)
        }
        return !Task.isCancelled
    }
}
