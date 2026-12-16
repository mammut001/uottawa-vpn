import Darwin
import Foundation

/// The address the internet sees, i.e. the VPN's exit while connected.
public enum PublicIP {
    public static func lookup(url: URL = URL(string: "https://api.ipify.org")!,
                              attempts: Int = 3) async -> String? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for attempt in 1...attempts {
            if let (data, response) = try? await session.data(from: url),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let address = parse(String(decoding: data, as: UTF8.self)) {
                return address
            }
            // Routes and DNS can take a moment to settle right after the tunnel comes up.
            if attempt < attempts { try? await Task.sleep(nanoseconds: 2_000_000_000) }
            if Task.isCancelled { break }
        }
        return nil
    }

    /// Accepts the body only if it is nothing but an IPv4 or IPv6 address.
    static func parse(_ body: String) -> String? {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        var v4 = in_addr(), v6 = in6_addr()
        guard inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1 else { return nil }
        return text
    }
}
