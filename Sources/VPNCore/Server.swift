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
    /// The only two locations v1 will run openconnect from.
    public static let candidatePaths = ["/opt/homebrew/bin/openconnect", "/usr/local/bin/openconnect"]

    public static func locate(in paths: [String] = candidatePaths) -> String? {
        paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
