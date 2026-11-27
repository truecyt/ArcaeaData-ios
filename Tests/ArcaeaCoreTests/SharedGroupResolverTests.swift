import Foundation
import XCTest
@testable import ArcaeaCore

final class SharedGroupResolverTests: XCTestCase {
    func testParsesAppGroupFromMobileProvisionBytes() {
        let provision = Data([0x30, 0x82, 0x01, 0x10]) + provisionXML(group: "group.com.user.arcaea") + Data([0x00, 0xff])

        XCTAssertEqual(
            SharedGroupResolver.appGroupIdentifier(inMobileProvision: provision),
            "group.com.user.arcaea"
        )
    }

    func testParsesAppGroupFromEmbeddedEntitlementsXML() {
        let data = Data([0xfa, 0xde, 0x71, 0x71, 0x00]) + entitlementsXML(group: "group.dev.chartarchive.arcaea")

        XCTAssertEqual(
            SharedGroupResolver.appGroupIdentifier(inEmbeddedEntitlementsXML: data),
            "group.dev.chartarchive.arcaea"
        )
    }

    func testReadsAppGroupOnlyFromMachOCodeSignatureEntitlementsSlot() {
        let executable = machO(group: "group.com.resigned.arcaea")

        XCTAssertEqual(
            SharedGroupResolver.appGroupIdentifier(inMachO: executable),
            "group.com.resigned.arcaea"
        )
    }

    func testIgnoresUnrelatedPlistInExecutable() {
        var executable = Data(repeating: 0, count: 32)
        setUInt32(0xfeedfacf, at: 0, in: &executable)
        executable.append(entitlementsXML(group: "group.unrelated.arcaea"))

        XCTAssertNil(SharedGroupResolver.appGroupIdentifier(inMachO: executable))
        XCTAssertNil(SharedGroupResolver.appGroupIdentifier(inMachO: machO(group: "group.wrong.slot", slot: 0)))
    }

    func testRejectsOutOfBoundsMachOSignaturesAndEntitlementBlobs() {
        let executable = machO(group: "group.valid.arcaea")
        for length in [0, 4, 31, 40, 47, executable.count - 1] {
            XCTAssertNil(SharedGroupResolver.appGroupIdentifier(inMachO: Data(executable.prefix(length))))
        }

        var invalidCommand = executable
        setUInt32(UInt32.max, at: 36, in: &invalidCommand)
        XCTAssertNil(SharedGroupResolver.appGroupIdentifier(inMachO: invalidCommand))

        var invalidSignatureOffset = executable
        setUInt32(UInt32.max, at: 40, in: &invalidSignatureOffset)
        XCTAssertNil(SharedGroupResolver.appGroupIdentifier(inMachO: invalidSignatureOffset))

        var invalidBlobOffset = executable
        setUInt32(UInt32.max, at: 144, in: &invalidBlobOffset, littleEndian: false)
        XCTAssertNil(SharedGroupResolver.appGroupIdentifier(inMachO: invalidBlobOffset))

        var invalidBlobLength = executable
        setUInt32(UInt32.max, at: 152, in: &invalidBlobLength, littleEndian: false)
        XCTAssertNil(SharedGroupResolver.appGroupIdentifier(inMachO: invalidBlobLength))
    }

    func testReadsAppGroupFromFatMachOSlice() {
        let slice = machO(group: "group.fat.arcaea")
        var executable = Data(repeating: 0, count: 64)
        setUInt32(0xcafebabe, at: 0, in: &executable, littleEndian: false)
        setUInt32(1, at: 4, in: &executable, littleEndian: false)
        setUInt32(64, at: 16, in: &executable, littleEndian: false)
        setUInt32(UInt32(slice.count), at: 20, in: &executable, littleEndian: false)
        executable.append(slice)

        XCTAssertEqual(SharedGroupResolver.appGroupIdentifier(inMachO: executable), "group.fat.arcaea")
    }

    func testResolverPrefersResignedProvisionThenMachOThenInfo() throws {
        let directory = try temporaryDirectory()
        let bundleURL = directory.appendingPathComponent("Fixture.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "dev.chartarchive.fixture.\(UUID().uuidString)",
            "CFBundlePackageType": "BNDL",
            "ArcaeaAppGroupID": "group.info.arcaea"
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundleURL.appendingPathComponent("Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: bundleURL))
        let executableURL = directory.appendingPathComponent("fixture")
        let provisionURL = bundleURL.appendingPathComponent("embedded.mobileprovision")
        try machO(group: "group.binary.arcaea").write(to: executableURL)
        try provisionXML(group: "group.provision.arcaea").write(to: provisionURL)

        XCTAssertEqual(
            SharedGroupResolver.resolveGroupIdentifier(bundle: bundle, executableURL: executableURL),
            "group.provision.arcaea"
        )
        try FileManager.default.removeItem(at: provisionURL)
        XCTAssertEqual(
            SharedGroupResolver.resolveGroupIdentifier(bundle: bundle, executableURL: executableURL),
            "group.binary.arcaea"
        )
        try Data([0, 1, 2]).write(to: executableURL)
        XCTAssertEqual(
            SharedGroupResolver.resolveGroupIdentifier(bundle: bundle, executableURL: executableURL),
            "group.info.arcaea"
        )
    }

    func testRejectsTraversalInSharedImportFilename() {
        for name in ["", ".", "..", "../secret.db", "folder/image.jpg", "folder\\image.jpg", "%2e%2e%2fsecret.db", "%252e%252e.jpg", "image?.jpg", "图片.jpg"] {
            XCTAssertFalse(SharedGroupResolver.isValidSharedImportFilename(name), name)
        }
        for name in ["A6AC5E01-1694-4F52-9FF7-D5035CB6756F.jpg", "image_1.2-test.jpg"] {
            XCTAssertTrue(SharedGroupResolver.isValidSharedImportFilename(name), name)
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func provisionXML(group: String) -> Data {
        Data("<plist version=\"1.0\"><dict><key>Entitlements</key><dict><key>com.apple.security.application-groups</key><array><string>\(group)</string></array></dict></dict></plist>".utf8)
    }

    private func entitlementsXML(group: String) -> Data {
        Data("<plist version=\"1.0\"><dict><key>com.apple.security.application-groups</key><array><string>\(group)</string></array></dict></plist>".utf8)
    }

    private func machO(group: String, slot: UInt32 = 5) -> Data {
        let xml = entitlementsXML(group: group)
        var signature = Data(repeating: 0, count: 28)
        setUInt32(0xfade0cc0, at: 0, in: &signature, littleEndian: false)
        setUInt32(UInt32(28 + xml.count), at: 4, in: &signature, littleEndian: false)
        setUInt32(1, at: 8, in: &signature, littleEndian: false)
        setUInt32(slot, at: 12, in: &signature, littleEndian: false)
        setUInt32(20, at: 16, in: &signature, littleEndian: false)
        setUInt32(0xfade7171, at: 20, in: &signature, littleEndian: false)
        setUInt32(UInt32(8 + xml.count), at: 24, in: &signature, littleEndian: false)
        signature.append(xml)
        var executable = Data(repeating: 0, count: 128)
        setUInt32(0xfeedfacf, at: 0, in: &executable)
        setUInt32(1, at: 16, in: &executable)
        setUInt32(16, at: 20, in: &executable)
        setUInt32(0x1d, at: 32, in: &executable)
        setUInt32(16, at: 36, in: &executable)
        setUInt32(128, at: 40, in: &executable)
        setUInt32(UInt32(signature.count), at: 44, in: &executable)
        executable.append(signature)
        return executable
    }

    private func setUInt32(_ value: UInt32, at offset: Int, in data: inout Data, littleEndian: Bool = true) {
        let shifts = littleEndian ? [0, 8, 16, 24] : [24, 16, 8, 0]
        data.replaceSubrange(offset..<(offset + 4), with: shifts.map { UInt8(truncatingIfNeeded: value >> $0) })
    }
}
