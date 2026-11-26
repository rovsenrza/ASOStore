import Foundation
import Testing
@testable import RunnerCore

@Suite struct RebrandTests {
    private static let iconNames = ["RuStoreIcon60x60@2x.png", "RuStoreIcon60x60@3x.png", "RuStoreIcon76x76@2x~ipad.png", "RuStoreIcon83.5x83.5@2x~ipad.png"]

    private func png(_ tag: String) -> Data { Data("png-\(tag)".utf8) }

    private func icons(_ names: [String] = RebrandTests.iconNames) -> [SigningJob.Rebrand.Icon] {
        names.map { .init(name: $0, content: png($0).base64EncodedString()) }
    }

    /// A fixture .app: binary Info.plist with a catalog icon, a localized name, a vendor `.bundle`, one appex.
    private func withApp(_ body: (URL) throws -> Void) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let app = root.appendingPathComponent("Payload/Vendor.app", isDirectory: true)
        try files.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        try Self.writePlist([
            "CFBundleIdentifier": "com.vendor.app",
            "CFBundleName": "Vendor",
            "CFBundleDisplayName": "Vendor Bank",
            "CFBundleIconName": "AppIcon",
            "CFBundleIconFile": "OldIcon",
            "CFBundleShortVersionString": "1.2.3",
            "CFBundleIcons": [
                "CFBundlePrimaryIcon": ["CFBundleIconName": "AppIcon", "CFBundleIconFiles": ["AppIcon60x60"]],
                "CFBundleAlternateIcons": ["Dark": ["CFBundleIconFiles": ["Dark60x60"]]],
            ],
            "CFBundleIcons~ipad": [
                "CFBundlePrimaryIcon": ["CFBundleIconName": "AppIcon", "CFBundleIconFiles": ["AppIcon76x76"]],
                "CFBundleAlternateIcons": ["Dark": ["CFBundleIconFiles": ["Dark76x76"]]],
            ],
        ], to: app.appendingPathComponent("Info.plist"), format: .binary)

        // Localized names: one with a display name, one with only a bundle name, one with neither.
        for (locale, strings) in [("en", ["CFBundleDisplayName": "Vendor Bank", "NSCameraUsageDescription": "Camera"]),
                                  ("ru", ["CFBundleName": "Вендор"]),
                                  ("de", ["NSCameraUsageDescription": "Kamera"])] {
            let folder = app.appendingPathComponent("\(locale).lproj", isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Self.writePlist(strings, to: folder.appendingPathComponent("InfoPlist.strings"), format: .binary)
        }

        let bundle = app.appendingPathComponent("PlugIns/Resources.bundle", isDirectory: true)
        try files.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Self.writePlist(["CFBundlePackageType": "BNDL", "CFBundleName": "Resources", "CFBundleDisplayName": "Resources"],
                            to: bundle.appendingPathComponent("Info.plist"), format: .xml)
        try Data("resource".utf8).write(to: bundle.appendingPathComponent("data.bin"))

        try body(app)
    }

    private static func writePlist(_ plist: [String: Any], to file: URL, format: PropertyListSerialization.PropertyListFormat) throws {
        try PropertyListSerialization.data(fromPropertyList: plist, format: format, options: 0).write(to: file)
    }

    private static func readPlist(_ file: URL) throws -> [String: Any] {
        try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
    }

    private static func tree(_ folder: URL) throws -> [String: Data] {
        var found: [String: Data] = [:]
        let enumerator = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let url as URL in enumerator where (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
            found[String(url.path.dropFirst(folder.path.count))] = try Data(contentsOf: url)
        }
        return found
    }

    @Test func applyRebrandWritesNameStringsAndIconKeys() throws {
        try withApp { app in
            try Signer.applyRebrand(.init(displayName: "РСХБ", icons: icons()), app: app)

            let info = try Self.readPlist(app.appendingPathComponent("Info.plist"))
            #expect(info["CFBundleDisplayName"] as? String == "РСХБ")
            #expect(info["CFBundleName"] as? String == "РСХБ")
            // Identity and unrelated keys are untouched.
            #expect(info["CFBundleIdentifier"] as? String == "com.vendor.app")
            #expect(info["CFBundleShortVersionString"] as? String == "1.2.3")

            // The catalog icon is dropped, the alternates go with it, the new files are named.
            #expect(info["CFBundleIconName"] == nil)
            #expect(info["CFBundleIconFile"] == nil)
            #expect(info["CFBundleIconFiles"] as? [String] == ["RuStoreIcon60x60"])
            let iphone = try #require(info["CFBundleIcons"] as? [String: Any])
            #expect(iphone["CFBundleAlternateIcons"] == nil)
            let iphonePrimary = try #require(iphone["CFBundlePrimaryIcon"] as? [String: Any])
            #expect(iphonePrimary["CFBundleIconFiles"] as? [String] == ["RuStoreIcon60x60"])
            #expect(iphonePrimary["CFBundleIconName"] == nil)
            let ipad = try #require(info["CFBundleIcons~ipad"] as? [String: Any])
            #expect(ipad["CFBundleAlternateIcons"] == nil)
            let ipadPrimary = try #require(ipad["CFBundlePrimaryIcon"] as? [String: Any])
            #expect(ipadPrimary["CFBundleIconFiles"] as? [String] == ["RuStoreIcon60x60", "RuStoreIcon76x76", "RuStoreIcon83.5x83.5"])

            for name in Self.iconNames {
                #expect(try Data(contentsOf: app.appendingPathComponent(name)) == png(name))
            }

            // Localized names: set where the file names the app, left alone where it does not.
            let english = try Self.readPlist(app.appendingPathComponent("en.lproj/InfoPlist.strings"))
            #expect(english["CFBundleDisplayName"] as? String == "РСХБ")
            #expect(english["NSCameraUsageDescription"] as? String == "Camera")
            let russian = try Self.readPlist(app.appendingPathComponent("ru.lproj/InfoPlist.strings"))
            #expect(russian["CFBundleDisplayName"] as? String == "РСХБ")
            #expect(russian["CFBundleName"] as? String == "РСХБ")
            let german = try Self.readPlist(app.appendingPathComponent("de.lproj/InfoPlist.strings"))
            #expect(NSDictionary(dictionary: german) == ["NSCameraUsageDescription": "Kamera"])
        }
    }

    @Test func applyRebrandWithoutIconsKeepsTheOriginalIcon() throws {
        try withApp { app in
            let before = try Self.readPlist(app.appendingPathComponent("Info.plist"))
            try Signer.applyRebrand(.init(displayName: "Clone", icons: []), app: app)
            var after = try Self.readPlist(app.appendingPathComponent("Info.plist"))
            #expect(after["CFBundleDisplayName"] as? String == "Clone")
            #expect(after["CFBundleName"] as? String == "Clone")
            after["CFBundleDisplayName"] = before["CFBundleDisplayName"]
            after["CFBundleName"] = before["CFBundleName"]
            #expect(NSDictionary(dictionary: after) == NSDictionary(dictionary: before))
            let names = try FileManager.default.contentsOfDirectory(atPath: app.path)
            #expect(!names.contains { $0.hasPrefix("RuStoreIcon") })
        }
    }

    @Test func applyRebrandKeepsTheInfoPlistFormat() throws {
        try withApp { app in
            try Signer.applyRebrand(.init(displayName: "Clone", icons: icons()), app: app)
            let data = try Data(contentsOf: app.appendingPathComponent("Info.plist"))
            #expect(data.prefix(6) == Data("bplist".utf8))
        }
    }

    @Test func applyRebrandReadsATextStringsFile() throws {
        try withApp { app in
            try Data("\"CFBundleDisplayName\" = \"Vendor Bank\";\n\"NSCameraUsageDescription\" = \"Camera\";\n".utf8)
                .write(to: app.appendingPathComponent("de.lproj/InfoPlist.strings"))
            try Signer.applyRebrand(.init(displayName: "Clone", icons: []), app: app)
            let german = try Self.readPlist(app.appendingPathComponent("de.lproj/InfoPlist.strings"))
            #expect(german["CFBundleDisplayName"] as? String == "Clone")
            #expect(german["NSCameraUsageDescription"] as? String == "Camera")
        }
    }

    @Test func applyRebrandLeavesPlugInsBundlesUntouched() throws {
        try withApp { app in
            let bundle = app.appendingPathComponent("PlugIns/Resources.bundle")
            let before = try Self.tree(bundle)
            try Signer.applyRebrand(.init(displayName: "Clone", icons: icons()), app: app)
            #expect(try Self.tree(bundle) == before)
            // No icon file leaked into a nested bundle, either.
            #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.path).sorted() == ["Info.plist", "data.bin"])
        }
    }

    @Test func applyRebrandRefusesBadIconsAndNames() throws {
        try withApp { app in
            let before = try Self.tree(app)
            let good = png("x").base64EncodedString()
            let bad: [SigningJob.Rebrand] = [
                .init(displayName: "Clone", icons: [.init(name: "../RuStoreIcon60x60@2x.png", content: good)]),
                .init(displayName: "Clone", icons: [.init(name: "PlugIns/RuStoreIcon60x60@2x.png", content: good)]),
                .init(displayName: "Clone", icons: [.init(name: "..", content: good)]),
                .init(displayName: "Clone", icons: [.init(name: "Info.plist", content: good)]),
                .init(displayName: "Clone", icons: [.init(name: "RuStoreIcon60x60@2x.png", content: "not base64 @@@")]),
                .init(displayName: "Clone", icons: [.init(name: "RuStoreIcon60x60@2x.png", content: "")]),
                .init(displayName: "Clone", icons: icons([Self.iconNames[0], Self.iconNames[0]])),
                .init(displayName: "", icons: []),
                .init(displayName: "   ", icons: []),
                .init(displayName: String(repeating: "a", count: 300), icons: []),
                .init(displayName: "Line\nbreak", icons: []),
            ]
            for rebrand in bad {
                #expect {
                    try Signer.applyRebrand(rebrand, app: app)
                } throws: { error in
                    guard case let RunnerError.job(code, _, retryable) = error else { return false }
                    return code == "REBRAND_INVALID" && !retryable
                }
            }
            // Nothing was written by any refused call.
            #expect(try Self.tree(app) == before)
        }
    }

    @Test func setKeychainGroupWritesTheAppAndEveryAppex() throws {
        try withApp { app in
            var bundles = [app]
            for path in ["PlugIns/Tunnel.appex", "Extensions/Widget.appex"] {
                let appex = app.appendingPathComponent(path, isDirectory: true)
                try FileManager.default.createDirectory(at: appex, withIntermediateDirectories: true)
                try Self.writePlist(["CFBundleIdentifier": "com.vendor.app.\(appex.lastPathComponent)"], to: appex.appendingPathComponent("Info.plist"), format: .xml)
                bundles.append(appex)
            }
            let group = "ABCDE12345.com.example.clone.c7"
            try Signer.setKeychainGroup(group, bundles: bundles)

            for bundle in bundles {
                let info = try Self.readPlist(bundle.appendingPathComponent("Info.plist"))
                #expect(info["RuStoreKeychainGroup"] as? String == group)
                #expect(info["CFBundleIdentifier"] != nil)
            }
            // Formats are kept, and the vendor's resource bundle is not an appex.
            #expect(try Data(contentsOf: app.appendingPathComponent("Info.plist")).prefix(6) == Data("bplist".utf8))
            let resources = try Self.readPlist(app.appendingPathComponent("PlugIns/Resources.bundle/Info.plist"))
            #expect(resources["RuStoreKeychainGroup"] == nil)
        }
    }

    @Test func setKeychainGroupRefusesMalformedGroups() throws {
        try withApp { app in
            for group in ["", "com.example.clone", "abcde12345.com.example", "ABCDE12345.", "ABCDE12345.com example", "ABCDE12345.a/../b", "ABCDE12345.com.example\n"] {
                #expect(throws: RunnerError.self) { try Signer.setKeychainGroup(group, bundles: [app]) }
            }
            let info = try Self.readPlist(app.appendingPathComponent("Info.plist"))
            #expect(info["RuStoreKeychainGroup"] == nil)
        }
    }

    // MARK: Lease

    private func lease(_ extra: [String: Any]) throws -> SigningJob {
        var json: [String: Any] = [
            "job_id": "j", "signed_build_id": "b", "bundle_identifier": "com.example.clone.c7", "team_identifier": "ABCDE12345",
            "certificate_sha1": "AA", "profile": ["uuid": "p", "content": ""],
            "source": ["sha256": "00", "size_bytes": 1, "path": "/s"], "upload_path": "/u", "result_path": "/r",
        ]
        json.merge(extra) { _, new in new }
        return try JSONDecoder().decode(SigningJob.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func leaseDecodesRebrandAndKeychainGroupAndDefaultsToNone() throws {
        let plain = try lease([:])
        #expect(plain.rebrand == nil && plain.keychainGroup == nil)
        #expect(plain.injectIntoExtensions == false)
        #expect(plain.injectsIntoExtensions == false)

        let clone = try lease([
            "rebrand": ["display_name": "РСХБ", "icons": [["name": "RuStoreIcon60x60@2x.png", "content": png("a").base64EncodedString()]]],
            "keychain_group": "ABCDE12345.com.example.clone.c7",
        ])
        #expect(clone.rebrand?.displayName == "РСХБ")
        #expect(clone.rebrand?.icons.map(\.name) == ["RuStoreIcon60x60@2x.png"])
        #expect(clone.rebrand?.icons.first?.content == png("a").base64EncodedString())
        #expect(clone.keychainGroup == "ABCDE12345.com.example.clone.c7")
        // The group needs the shim inside the extensions too.
        #expect(clone.injectIntoExtensions == true)
        #expect(clone.injectsIntoExtensions == true)

        let renamed = try lease(["rebrand": ["display_name": "Name", "icons": []]])
        #expect(renamed.rebrand?.icons.isEmpty == true)
        #expect(renamed.injectsIntoExtensions == false)

        // A lease with an explicit false and a group is forced on.
        let forced = try lease(["inject_into_extensions": false, "keychain_group": "ABCDE12345.com.example.clone.c7"])
        #expect(forced.injectsIntoExtensions)
    }

    @Test func cacheKeyPartsChangeWithTheRebrandAndGroupAndAreEmptyWithout() throws {
        #expect(Signer.cloneCacheKey(rebrand: nil, keychainGroup: nil) == [])
        let one = SigningJob.Rebrand(displayName: "One", icons: icons())
        let renamed = SigningJob.Rebrand(displayName: "Two", icons: icons())
        let reicon = SigningJob.Rebrand(displayName: "One", icons: [.init(name: Self.iconNames[0], content: png("other").base64EncodedString())])
        let none = SigningJob.Rebrand(displayName: "One", icons: [])
        let keys = [one, renamed, reicon, none].map { Signer.cloneCacheKey(rebrand: $0, keychainGroup: nil) }
        #expect(Set(keys.map { $0.joined(separator: "|") }).count == 4)
        #expect(Signer.cloneCacheKey(rebrand: one, keychainGroup: nil) == Signer.cloneCacheKey(rebrand: .init(displayName: "One", icons: icons().reversed()), keychainGroup: nil))
        #expect(Signer.cloneCacheKey(rebrand: nil, keychainGroup: "ABCDE12345.a.b") != Signer.cloneCacheKey(rebrand: nil, keychainGroup: "ABCDE12345.a.c"))
        #expect(Signer.cloneCacheKey(rebrand: nil, keychainGroup: "ABCDE12345.a.b") != [])
    }

    @Test func aCloneJobGetsItsOwnCacheTree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("src.ipa")
        let payload = root.appendingPathComponent("Payload/App.app", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: payload.appendingPathComponent("App"))
        try Shell.require("TEST", "sh", ["-c", "cd '\(root.path)' && zip -qry '\(source.path)' Payload"])
        let job = try lease(["source": ["sha256": try RequestSigner.sha256(fileAt: source), "size_bytes": 1, "path": "/s"]])
        let settings = RunnerCache.Settings(directory: root.appendingPathComponent("cache"))

        func build(_ key: [String]) throws -> Bool {
            let workspace = try RunnerCache.workspace(source: source, job: job, zsign: "/bin/echo", injectKey: key, settings: settings)
            defer { withExtendedLifetime(workspace) {} }
            try workspace.commit()
            return workspace.hit
        }
        let clone = Signer.cloneCacheKey(rebrand: .init(displayName: "Clone", icons: []), keychainGroup: "ABCDE12345.a.b")
        #expect(try build([]) == false)
        #expect(try build([]) == true)
        // The plain tree is warm, but a clone job must still start cold.
        #expect(try build(clone) == false)
        #expect(try build(clone) == true)
    }
}

extension SigningTests {
    /// A clone job end to end with the real zsign: the edits are made before the seal, so the signed
    /// app verifies, and the app and the extension carry the group. A plain job leaves no trace.
    @Test func signsACloneWithRebrandAndKeychainGroup() throws {
        let setup = try SigningSetup()
        defer { setup.remove() }
        let (source, plain, _) = try setup.withExtension()
        var job = plain
        let group = "TESTTEAM01.com.ruappstore.test"
        job.rebrand = .init(displayName: "Clone", icons: [.init(name: "RuStoreIcon60x60@2x.png", content: Data("png".utf8).base64EncodedString())])
        job.keychainGroup = group

        let output = try Signer().sign(job: job, identity: setup.identity, source: source, workDirectory: setup.work)
        #expect(output.report["rebranded"] == "yes")
        let checked = try Signer.unpack(output.ipa, into: setup.work.appendingPathComponent("checked-clone"), code: "TEST_SETUP")
        for bundle in [checked, checked.appendingPathComponent("PlugIns/Tunnel.appex")] {
            let info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: bundle.appendingPathComponent("Info.plist")), format: nil) as? [String: Any])
            #expect(info["RuStoreKeychainGroup"] as? String == group)
        }
        let info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: checked.appendingPathComponent("Info.plist")), format: nil) as? [String: Any])
        #expect(info["CFBundleDisplayName"] as? String == "Clone")
        #expect(FileManager.default.fileExists(atPath: checked.appendingPathComponent("RuStoreIcon60x60@2x.png").path))

        let other = try Signer().sign(job: plain, identity: setup.identity, source: source, workDirectory: setup.folder.root.appendingPathComponent("job-plain", isDirectory: true).createdDirectory())
        #expect(other.report["rebranded"] == nil && other.report["keychain_group"] == nil)
        let plainApp = try Signer.unpack(other.ipa, into: setup.work.appendingPathComponent("checked-plain"), code: "TEST_SETUP")
        let plainInfo = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: plainApp.appendingPathComponent("Info.plist")), format: nil) as? [String: Any])
        #expect(plainInfo["RuStoreKeychainGroup"] == nil)
        #expect(!FileManager.default.fileExists(atPath: plainApp.appendingPathComponent("RuStoreIcon60x60@2x.png").path))
    }

    /// A clone's tree is private to its job (the prod disk is nearly full): nothing of it stays in the
    /// shared cache, while a plain job still leaves its tree there.
    @Test func aCloneJobLeavesNoTreeInTheSharedCache() throws {
        let setup = try SigningSetup()
        defer { setup.remove() }
        let settings = RunnerCache.Settings(directory: setup.folder.root.appendingPathComponent("cache"))
        let signer = Signer(cache: settings)
        func trees() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: settings.directory.appendingPathComponent("entries").path)) ?? []).filter { $0.hasPrefix("sign-") }
        }

        var clone = setup.job
        clone.rebrand = .init(displayName: "Clone", icons: [])
        let output = try signer.sign(job: clone, identity: setup.identity, source: setup.source, workDirectory: setup.work)
        #expect(output.report["workspace_cache"] == "miss")
        #expect(trees().isEmpty)

        var grouped = setup.job
        grouped.keychainGroup = "TESTTEAM01.com.example.storefront.demo"
        _ = try signer.sign(job: grouped, identity: setup.identity, source: setup.source,
                            workDirectory: setup.folder.root.appendingPathComponent("job-group", isDirectory: true).createdDirectory())
        #expect(trees().isEmpty)

        _ = try signer.sign(job: setup.job, identity: setup.identity, source: setup.source,
                            workDirectory: setup.folder.root.appendingPathComponent("job-plain", isDirectory: true).createdDirectory())
        #expect(trees().count == 1)
    }
}

private extension URL {
    func createdDirectory() throws -> URL {
        try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
        return self
    }
}
