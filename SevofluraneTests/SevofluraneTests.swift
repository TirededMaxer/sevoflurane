import Foundation
import Testing
@testable import Sevoflurane

struct LicenseParsingTests {
    private let future = "[crossmac]\ncustomer=user\nexpires=2099/01/01\n[license]\nid=abc123\n"
    private let past = "[crossmac]\ncustomer=user\nexpires=2020/01/01\n[license]\nid=abc123\n"

    @Test
    func `valid license`() {
        let result = SetupProbe.parseLicense(future)
        #expect(result.licensed)
        #expect(result.expires == "2099/01/01")
    }

    @Test
    func `support expiry only excludes newer builds`() throws {
        let build = try #require(SetupProbe.buildDate(from: """
        [CrossOver]
        "BuildTimestamp" = "20260715T104829Z"
        """))
        let license = "\u{FEFF}[license]\r\nid=abc\r\n[crossmac]\r\nexpires=2026/12/25\r\n[crosslin]\r\nexpires=2020/01/01"
        let result = SetupProbe.parseLicense(license, build: build)
        #expect(result.licensed)
        #expect(result.expires == "2026/12/25")
        #expect(SetupProbe.parseLicense(license.replacingOccurrences(of: "12/25", with: "07/15"), build: build).licensed)
        #expect(!SetupProbe.parseLicense(past, build: build).licensed)
        #expect(!SetupProbe.parseLicense(past).licensed)
    }

    @Test
    func `a covered system license is also considered`() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let user = directory.appendingPathComponent("user")
        let system = directory.appendingPathComponent("system")
        try past.write(to: user, atomically: true, encoding: .utf8)
        try future.write(to: system, atomically: true, encoding: .utf8)
        #expect(SetupProbe.licenseStatus(user: user, system: system, build: nil).licensed)
    }

    @Test
    func `missing or partial license`() {
        #expect(!SetupProbe.parseLicense("").licensed)
        #expect(!SetupProbe.parseLicense("[license]\nid=\n").licensed)
        #expect(!SetupProbe.parseLicense("[license]\nid=abc\n[crosslin]\nexpires=2099/01/01").licensed)
        #expect(!SetupProbe.parseLicense("[license]\nid=abc\n[crossmac]\nexpires=invalid").licensed)
        #expect(!SetupProbe.parseLicense("[crossmac]\nexpires=2099/01/01\n").licensed)
    }

    @Test
    func `no expiry still licensed`() {
        #expect(SetupProbe.parseLicense("[license]\nid=abc123\n").licensed)
    }
}

struct SetAsideBottleTests {
    @Test
    func `a retired copy of a bottle is not offered as one`() {
        #expect(SetupProbe.isSetAside("Steam ttest.discard"))
        #expect(SetupProbe.isSetAside("Steam.stub-1308"))
        #expect(SetupProbe.isSetAside("Steam.quarantined"))
        #expect(SetupProbe.isSetAside("Steam.OLD"))
        #expect(SetupProbe.isSetAside(".Steam"))
    }

    @Test
    func `a bottle whose name has a dot in it is still a bottle`() {
        #expect(!SetupProbe.isSetAside("Steam"))
        #expect(!SetupProbe.isSetAside("Steam 2.0"))
        #expect(!SetupProbe.isSetAside("Steam.games"))
    }
}
