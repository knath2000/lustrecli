import Foundation

/// A helper program Lustre runs. Only these fixed locations are trusted, never `PATH`.
enum CommandLineTool {
    case ffmpeg
    case ytDlp
    case rclone

    var allowedPaths: [String] {
        switch self {
        case .ffmpeg: ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        case .ytDlp: ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp", "/opt/local/bin/yt-dlp"]
        case .rclone: ["/usr/local/bin/rclone", "/opt/homebrew/bin/rclone"]
        }
    }

    /// The installed program, or `nil` when it is missing.
    @Sendable func locate() -> URL? {
        allowedPaths.first(where: FileManager.default.isExecutableFile).map { URL(fileURLWithPath: $0) }
    }
}
