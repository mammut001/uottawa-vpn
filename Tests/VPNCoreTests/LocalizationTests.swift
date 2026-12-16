import XCTest

final class LocalizationTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func table(_ language: String) throws -> [String: String] {
        let url = root.appendingPathComponent("Resources/\(language).lproj/Localizable.strings")
        return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String], "cannot parse \(url.path)")
    }

    func testAllLanguagesHaveTheSameKeys() throws {
        let en = try table("en")
        XCTAssertFalse(en.isEmpty)
        for language in ["zh-Hans", "fr"] {
            let other = try table(language)
            XCTAssertEqual(Set(en.keys).subtracting(other.keys), [], "missing in \(language)")
            XCTAssertEqual(Set(other.keys).subtracting(en.keys), [], "extra in \(language)")
            XCTAssertFalse(other.values.contains(""), "empty value in \(language)")
        }
    }

    /// Every localized literal in the app sources has an entry, so nothing silently stays English.
    func testEveryUIStringIsTranslated() throws {
        let keys = Set(try table("en").keys)
        let sources = root.appendingPathComponent("Sources/UOttawaVPN")
        let pattern = try NSRegularExpression(pattern:
            #"(?:String\(localized: |Text\(|Button\(|TextField\(|SecureField\(|Toggle\(|Label\(|DisclosureGroup\(|BusyRow\(text: |WideButton\(title: |row\()"((?:[^"\\]|\\.)+)""#)
        var found = 0
        for file in try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        where file.pathExtension == "swift" && file.lastPathComponent != "Snapshots.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let key = String(text[Range(match.range(at: 1), in: text)!])
                XCTAssertTrue(keys.contains(key), "\(file.lastPathComponent): no translation for “\(key)”")
                found += 1
            }
        }
        XCTAssertGreaterThan(found, 35)
    }
}
