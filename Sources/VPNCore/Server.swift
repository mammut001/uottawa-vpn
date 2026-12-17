import Foundation

public enum VPNServer: String, CaseIterable, Sendable {
    case students
    case employees

    public var url: String {
        switch self {
        case .students: return "https://uovpn.uottawa.ca/students"
        case .employees: return "https://uovpn.uottawa.ca/uottawa"
        }
    }
}

public enum OpenConnect {
    /// Where a locally installed openconnect is looked for, in builds that do not bundle one.
    public static let candidatePaths = ["/opt/homebrew/bin/openconnect", "/usr/local/bin/openconnect"]

    public static func bundledPath(in bundle: URL = Bundle.main.bundleURL) -> String? {
        let path = bundle.appendingPathComponent("Contents/Helpers/openconnect").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    /// The openconnect shipped inside the app if there is one, otherwise a Homebrew install.
    public static func locate(bundled: String? = bundledPath(),
                              in paths: [String] = candidatePaths) -> String? {
        bundled ?? paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
