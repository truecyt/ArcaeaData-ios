import Foundation

public enum SharedGroupResolver {
    public static func resolveGroupIdentifier(bundle: Bundle, executableURL: URL? = nil) -> String? {
        let provisionURL = bundle.bundleURL.appendingPathComponent("embedded.mobileprovision")
        if let provision = try? Data(contentsOf: provisionURL),
           let group = appGroupIdentifier(inMobileProvision: provision) {
            return group
        }
        if let executableURL = executableURL ?? bundle.executableURL,
           let executable = try? Data(contentsOf: executableURL, options: .mappedIfSafe),
           let group = appGroupIdentifier(inMachO: executable) {
            return group
        }
        return validGroupIdentifier(bundle.object(forInfoDictionaryKey: "ArcaeaAppGroupID") as? String)
    }

    public static func isValidSharedImportFilename(_ filename: String) -> Bool {
        guard !filename.isEmpty, filename != ".", filename != "..", filename.utf8.count <= 255 else { return false }
        return filename.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 46 || $0 == 95 || $0 == 45
        }
    }

    static func appGroupIdentifier(inMobileProvision data: Data) -> String? {
        guard let plist = propertyList(in: data), let entitlements = plist["Entitlements"] as? [String: Any] else {
            return nil
        }
        return groupIdentifier(in: entitlements)
    }

    static func appGroupIdentifier(inEmbeddedEntitlementsXML data: Data) -> String? {
        guard let entitlements = propertyList(in: data) else { return nil }
        return groupIdentifier(in: entitlements)
    }

    static func appGroupIdentifier(inMachO data: Data) -> String? {
        if let group = appGroupIdentifier(inThinMachO: data) { return group }
        guard let magic = uint32(in: data, at: 0, littleEndian: false) else { return nil }
        let format: (littleEndian: Bool, is64Bit: Bool)
        switch magic {
        case 0xcafebabe: format = (false, false)
        case 0xbebafeca: format = (true, false)
        case 0xcafebabf: format = (false, true)
        case 0xbfbafeca: format = (true, true)
        default: return nil
        }
        let (littleEndian, is64Bit) = format
        let entrySize = is64Bit ? 32 : 20
        guard data.count >= 8, let count = uint32(in: data, at: 4, littleEndian: littleEndian),
              count > 0, UInt64(count) <= UInt64((data.count - 8) / entrySize) else { return nil }
        for index in 0..<Int(count) {
            let entry = 8 + index * entrySize
            let offset: UInt64?
            let size: UInt64?
            if is64Bit {
                offset = uint64(in: data, at: entry + 8, littleEndian: littleEndian)
                size = uint64(in: data, at: entry + 16, littleEndian: littleEndian)
            } else {
                offset = uint32(in: data, at: entry + 8, littleEndian: littleEndian).map(UInt64.init)
                size = uint32(in: data, at: entry + 12, littleEndian: littleEndian).map(UInt64.init)
            }
            guard let offset, let size, let sliceOffset = Int(exactly: offset), let sliceSize = Int(exactly: size),
                  sliceOffset >= 8 + Int(count) * entrySize,
                  let slice = bytes(in: data, at: sliceOffset, count: sliceSize) else { continue }
            if let group = appGroupIdentifier(inThinMachO: slice) { return group }
        }
        return nil
    }

    private static func appGroupIdentifier(inThinMachO data: Data) -> String? {
        guard let magic = uint32(in: data, at: 0, littleEndian: false) else { return nil }
        let format: (littleEndian: Bool, headerSize: Int)
        switch magic {
        case 0xfeedface: format = (false, 28)
        case 0xcefaedfe: format = (true, 28)
        case 0xfeedfacf: format = (false, 32)
        case 0xcffaedfe: format = (true, 32)
        default: return nil
        }
        let (littleEndian, headerSize) = format
        guard data.count >= headerSize,
              let commandCount = uint32(in: data, at: 16, littleEndian: littleEndian),
              let commandBytes = uint32(in: data, at: 20, littleEndian: littleEndian),
              UInt64(commandBytes) <= UInt64(data.count - headerSize), commandCount <= commandBytes / 8 else { return nil }
        let commandsEnd = headerSize + Int(commandBytes)
        var commandOffset = headerSize
        for _ in 0..<Int(commandCount) {
            guard let command = uint32(in: data, at: commandOffset, littleEndian: littleEndian),
                  let commandSize = uint32(in: data, at: commandOffset + 4, littleEndian: littleEndian),
                  commandSize >= 8, UInt64(commandSize) <= UInt64(commandsEnd - commandOffset) else { return nil }
            if command == 0x1d {
                guard commandSize >= 16,
                      let signatureOffset = uint32(in: data, at: commandOffset + 8, littleEndian: littleEndian),
                      let signatureSize = uint32(in: data, at: commandOffset + 12, littleEndian: littleEndian),
                      UInt64(signatureOffset) >= UInt64(commandsEnd),
                      let signature = bytes(in: data, at: Int(signatureOffset), count: Int(signatureSize)) else { return nil }
                return appGroupIdentifier(inCodeSignature: signature)
            }
            commandOffset += Int(commandSize)
        }
        return nil
    }

    private static func appGroupIdentifier(inCodeSignature data: Data) -> String? {
        guard uint32(in: data, at: 0, littleEndian: false) == 0xfade0cc0,
              let length = uint32(in: data, at: 4, littleEndian: false), length >= 12,
              UInt64(length) <= UInt64(data.count),
              let count = uint32(in: data, at: 8, littleEndian: false), count <= (length - 12) / 8 else { return nil }
        let indexEnd = 12 + Int(count) * 8
        for index in 0..<Int(count) {
            let entry = 12 + index * 8
            guard uint32(in: data, at: entry, littleEndian: false) == 5,
                  let offset = uint32(in: data, at: entry + 4, littleEndian: false),
                  UInt64(offset) >= UInt64(indexEnd), offset <= length, length - offset >= 8,
                  uint32(in: data, at: Int(offset), littleEndian: false) == 0xfade7171,
                  let blobLength = uint32(in: data, at: Int(offset) + 4, littleEndian: false),
                  blobLength >= 8, blobLength <= length - offset,
                  let xml = bytes(in: data, at: Int(offset) + 8, count: Int(blobLength) - 8) else { continue }
            if let group = appGroupIdentifier(inEmbeddedEntitlementsXML: xml) { return group }
        }
        return nil
    }

    private static func groupIdentifier(in entitlements: [String: Any]) -> String? {
        let groups = entitlements["com.apple.security.application-groups"] as? [String]
        return validGroupIdentifier(groups?.first)
    }

    private static func validGroupIdentifier(_ identifier: String?) -> String? {
        guard let identifier, identifier.hasPrefix("group."), identifier.utf8.count > 6,
              identifier.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                      || $0 == 46 || $0 == 45 || $0 == 95
              }) else { return nil }
        return identifier
    }

    private static func propertyList(in data: Data) -> [String: Any]? {
        guard let start = data.range(of: Data("<plist".utf8)),
              let end = data.range(of: Data("</plist>".utf8), options: [], in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), options: [], format: nil
              ) else { return nil }
        return plist as? [String: Any]
    }

    private static func uint32(in data: Data, at offset: Int, littleEndian: Bool) -> UInt32? {
        guard data.count >= 4, offset >= 0, offset <= data.count - 4 else { return nil }
        let shifts = littleEndian ? [0, 8, 16, 24] : [24, 16, 8, 0]
        return shifts.enumerated().reduce(UInt32(0)) { value, element in
            value | (UInt32(data[offset + element.offset]) << element.element)
        }
    }

    private static func uint64(in data: Data, at offset: Int, littleEndian: Bool) -> UInt64? {
        guard let first = uint32(in: data, at: offset, littleEndian: littleEndian),
              let second = uint32(in: data, at: offset + 4, littleEndian: littleEndian) else { return nil }
        return littleEndian ? UInt64(first) | (UInt64(second) << 32) : (UInt64(first) << 32) | UInt64(second)
    }

    private static func bytes(in data: Data, at offset: Int, count: Int) -> Data? {
        guard offset >= 0, count >= 0, offset <= data.count, count <= data.count - offset else { return nil }
        return data.subdata(in: offset..<(offset + count))
    }
}
