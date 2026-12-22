import Foundation
import MuesliCore

/// The app this CLI is bundled in. Each build (Muesli, MuesliDev, a lane) keeps its data in its own folder.
enum AppLane {
    static func appURL(of executable: URL) -> URL {
        executable.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    static func supportDirectoryName(of executable: URL) -> String? {
        Bundle(url: appURL(of: executable))?.object(forInfoDictionaryKey: "MuesliSupportDirectoryName") as? String
    }

    static func defaultSupportDirectoryURL(executable: URL? = Bundle.main.executableURL) -> URL {
        MuesliPaths.defaultSupportDirectoryURL(appName: executable.flatMap(supportDirectoryName) ?? "Muesli")
    }
}
