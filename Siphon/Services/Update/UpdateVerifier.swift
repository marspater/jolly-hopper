//
//  UpdateVerifier.swift
//  Siphon
//

import Foundation
import Security
import CryptoKit

public enum UpdateVerificationError: LocalizedError, Sendable {
    case fileNotFound(URL)
    case checksumMismatch(expected: String, actual: String)
    case bundleNotFound(URL)
    case invalidBundleIdentifier(expected: String, actual: String?)
    case codeSignatureInvalid(OSStatus, String)
    case teamIDMismatch(expected: String, actual: String?)
    case architectureMismatch(expected: String)
    case verificationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let url):
            return String(format: LanguageService.s("update_err_file_not_found"), url.path)
        case .checksumMismatch(let expected, let actual):
            return String(format: LanguageService.s("update_err_checksum_mismatch"), expected, actual)
        case .bundleNotFound(let url):
            return String(format: LanguageService.s("update_err_bundle_not_found"), url.path)
        case .invalidBundleIdentifier(let expected, let actual):
            return String(format: LanguageService.s("update_err_bundle_id"), expected, actual ?? "nil")
        case .codeSignatureInvalid(let status, let msg):
            return String(format: LanguageService.s("update_err_code_signature"), Int(status), msg)
        case .teamIDMismatch(let expected, let actual):
            return String(format: LanguageService.s("update_err_team_id"), expected, actual ?? "nil")
        case .architectureMismatch(let expected):
            return String(format: LanguageService.s("update_err_architecture"), expected)
        case .verificationFailed(let msg):
            return String(format: LanguageService.s("update_err_verification_failed"), msg)
        }
    }
}

public struct UpdateVerifier: Sendable {
    /// The running app's identifier (`com.marspater.siphon`); an update must carry the same one.
    public static let siphonBundleID = Bundle.main.bundleIdentifier ?? "com.marspater.siphon"

    /// Bundle identifiers are case-insensitive to Launch Services.
    public static func bundleIDsMatch(_ actual: String?, _ expected: String) -> Bool {
        actual?.caseInsensitiveCompare(expected) == .orderedSame
    }

    static func strippedVersionPrefix(_ version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
    }

    public init() {
        // Intentionally empty initializer for struct instantiation (swift:S1186)
    }

    /// Computes the SHA-256 hexadecimal hash of a file using streaming chunks to bound memory.
    public static func computeSHA256(for fileURL: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw UpdateVerificationError.fileNotFound(fileURL)
        }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        let bufferSize = 64 * 1024
        var hasMoreData = true
        while hasMoreData {
            hasMoreData = try autoreleasepool {
                guard let data = try handle.read(upToCount: bufferSize), !data.isEmpty else { return false }
                hasher.update(data: data)
                return true
            }
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies that a downloaded file matches the expected SHA-256 checksum.
    /// An empty or malformed checksum never matches, so it fails verification.
    public static func verifySHA256(fileURL: URL, expectedChecksum: String) throws {
        let cleanExpected = expectedChecksum.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let calculated = try computeSHA256(for: fileURL).lowercased()
        guard calculated == cleanExpected else {
            throw UpdateVerificationError.checksumMismatch(expected: cleanExpected, actual: calculated)
        }
    }

    /// Validates an extracted .app bundle.
    /// Supports two modes:
    /// 1. Developer ID signed release (`expectedTeamID` != nil):
    ///    - SHA-256 (pre-checked)
    ///    - Bundle ID match
    ///    - Valid code signature via Security.framework
    ///    - Matching Team ID
    /// 2. Open-source / ad-hoc release (`expectedTeamID` == nil):
    ///    - SHA-256 (pre-checked)
    ///    - Bundle ID match
    ///    - Architecture compatibility
    ///    - Code signature checked if present, but ad-hoc or unsigned builds are permitted if `allowAdHoc` is true.
    ///      A present but broken signature is always rejected.
    /// Both modes require a launchable main executable and, when `expectedVersion`
    /// is given, a matching `CFBundleShortVersionString`.
    public static func verifyAppBundle(
        bundleURL: URL,
        expectedBundleID: String = siphonBundleID,
        expectedTeamID: String? = nil,
        allowAdHoc: Bool = true,
        expectedVersion: String? = nil
    ) throws {
        guard FileManager.default.fileExists(atPath: bundleURL.path),
              let bundleValues = try? bundleURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              bundleValues.isDirectory == true,
              bundleValues.isSymbolicLink != true else {
            throw UpdateVerificationError.bundleNotFound(bundleURL)
        }

        // A symlinked component would let files outside the bundle pass the checks below.
        for component in ["Contents", "Contents/Info.plist", "Contents/MacOS"] {
            let path = bundleURL.appendingPathComponent(component).path
            // attributesOfItem does not follow a final symlink; a missing item fails the checks below.
            let type = try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType
            guard type != .typeSymbolicLink else {
                throw UpdateVerificationError.verificationFailed("App bundle has a symbolic link at \(component)")
            }
        }

        // 1. Read Info.plist from disk rather than Bundle(url:), which returns the
        // cached Bundle.main after an in-place atomic swap of the running app.
        let infoPlistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let infoPlist = try? NSDictionary(contentsOf: infoPlistURL, error: ()) as? [String: Any] else {
            throw UpdateVerificationError.bundleNotFound(bundleURL)
        }
        let actualBundleID = infoPlist["CFBundleIdentifier"] as? String
        guard bundleIDsMatch(actualBundleID, expectedBundleID) else {
            throw UpdateVerificationError.invalidBundleIdentifier(expected: expectedBundleID, actual: actualBundleID)
        }

        if let expectedVersion, !expectedVersion.isEmpty {
            let actualVersion = infoPlist["CFBundleShortVersionString"] as? String
            guard let actualVersion, strippedVersionPrefix(actualVersion) == strippedVersionPrefix(expectedVersion) else {
                throw UpdateVerificationError.verificationFailed(
                    "App version \(actualVersion ?? "nil") does not match release version \(expectedVersion)"
                )
            }
        }

        // 2. Verify the main executable exists and runs on this architecture.
        // A bundle without one would replace a working install with an app that cannot launch.
        guard let executableName = infoPlist["CFBundleExecutable"] as? String,
              !executableName.isEmpty,
              !executableName.contains("/"),
              executableName != ".",
              executableName != ".." else {
            throw UpdateVerificationError.verificationFailed("App bundle has no executable main binary")
        }
        // The path is built from the directory listing, never from the Info.plist string.
        let macOSURL = bundleURL.appendingPathComponent("Contents/MacOS")
        guard let diskName = (try? FileManager.default.contentsOfDirectory(atPath: macOSURL.path))?
            .first(where: { $0 == executableName }) else {
            throw UpdateVerificationError.verificationFailed("App bundle has no executable main binary")
        }
        let executableURL = macOSURL.appendingPathComponent(diskName)
        guard executableURL.standardizedFileURL.path.hasPrefix(bundleURL.standardizedFileURL.path + "/"),
              let values = try? executableURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw UpdateVerificationError.verificationFailed("App bundle has no executable main binary")
        }
        guard let archs = CFBundleCopyExecutableArchitecturesForURL(executableURL as CFURL) as? [NSNumber] else {
            throw UpdateVerificationError.verificationFailed("App executable is not a Mach-O binary")
        }
        let arm64Arch = NSNumber(value: NSBundleExecutableArchitectureARM64)
        let x8664Arch = NSNumber(value: NSBundleExecutableArchitectureX86_64)
        #if arch(arm64)
        guard archs.contains(arm64Arch) else {
            throw UpdateVerificationError.architectureMismatch(expected: "arm64")
        }
        #else
        guard archs.contains(x8664Arch) else {
            throw UpdateVerificationError.architectureMismatch(expected: "x86_64")
        }
        #endif

        // 3. Security.framework code signing verification
        let appCFURL = bundleURL as CFURL
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(appCFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            throw UpdateVerificationError.codeSignatureInvalid(createStatus, "Failed to create SecStaticCode")
        }

        let validityStatus = SecStaticCodeCheckValidity(code, SecCSFlags(), nil)

        // Check Team ID if expected
        if let expectedTeamID = expectedTeamID {
            guard validityStatus == errSecSuccess else {
                throw UpdateVerificationError.codeSignatureInvalid(validityStatus, "SecStaticCodeCheckValidity failed for signed release")
            }

            var infoCF: CFDictionary?
            let infoStatus = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF)
            guard infoStatus == errSecSuccess, let info = infoCF as? [String: Any] else {
                throw UpdateVerificationError.verificationFailed("Could not read code signing information")
            }

            let actualTeamID = info[kSecCodeInfoTeamIdentifier as String] as? String
            guard actualTeamID == expectedTeamID else {
                throw UpdateVerificationError.teamIDMismatch(expected: expectedTeamID, actual: actualTeamID)
            }
        } else {
            // Open-source / ad-hoc mode. An ad-hoc signature validates as
            // errSecSuccess. Only a missing bundle signature may pass: none at
            // all, or just the linker's executable signature. A modified or
            // damaged signature never replaces the app.
            if validityStatus != errSecSuccess {
                if allowAdHoc && [errSecCSUnsigned, errSecCSResourcesNotFound].contains(validityStatus) {
                    Task { @MainActor in
                        LoggerService.shared.log("App bundle has no bundle signature (\(validityStatus)); accepted under ad-hoc open-source mode.", level: .info)
                    }
                } else {
                    throw UpdateVerificationError.codeSignatureInvalid(validityStatus, "Code signature invalid and ad-hoc builds not allowed")
                }
            }
        }
    }
}

public enum ManifestVerificationError: LocalizedError, Sendable {
    case invalidSignature
    case versionMismatch(expected: String, actual: String)
    case assetNotFound(String)
    case invalidChecksum(String)
    case manifestNotFound
    case signatureNotFound
    case malformedManifest(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSignature:
            return LanguageService.s("update_err_manifest_signature")
        case .versionMismatch(let expected, let actual):
            return String(format: LanguageService.s("update_err_manifest_version"), actual, expected)
        case .assetNotFound(let asset):
            return String(format: LanguageService.s("update_err_manifest_asset"), asset)
        case .invalidChecksum(let checksum):
            return String(format: LanguageService.s("update_err_manifest_checksum"), checksum)
        case .manifestNotFound:
            return LanguageService.s("update_err_manifest_missing")
        case .signatureNotFound:
            return LanguageService.s("update_err_manifest_sig_missing")
        case .malformedManifest(let reason):
            return String(format: LanguageService.s("update_err_manifest_malformed"), reason)
        }
    }
}

public struct ReleaseManifest: Codable, Equatable, Sendable {
    public let version: String
    public let assets: [String: String]

    public init(version: String, assets: [String: String]) {
        self.version = version
        self.assets = assets
    }

    private struct ManifestAssetItem: Codable {
        let name: String
        let sha256: String
    }

    enum CodingKeys: String, CodingKey {
        case version
        case assets
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decode(String.self, forKey: .version)

        if let dict = try? container.decode([String: String].self, forKey: .assets) {
            self.assets = dict
        } else if let array = try? container.decode([ManifestAssetItem].self, forKey: .assets) {
            var map: [String: String] = [:]
            for item in array {
                map[item.name] = item.sha256
            }
            self.assets = map
        } else {
            throw DecodingError.dataCorruptedError(forKey: .assets, in: container, debugDescription: "Expected dictionary or array for assets")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(assets, forKey: .assets)
    }
}

public struct UpdateManifestVerifier: Sendable {
    /// Pinned Ed25519 public key for Siphon release manifest verification.
    /// The corresponding private key is held offline outside GitHub Actions.
    public static let defaultPublicKeyBase64 = "Sl4wa+tCiG0Vwt9a4UMzubzrEvt1cedRakeaYMnDHX8="

    public static let defaultPublicKey: Curve25519.Signing.PublicKey = {
        guard let data = Data(base64Encoded: defaultPublicKeyBase64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: data) else {
            fatalError("Invalid hardcoded Ed25519 release public key")
        }
        return key
    }()

    public let publicKey: Curve25519.Signing.PublicKey

    public init(publicKey: Curve25519.Signing.PublicKey = defaultPublicKey) {
        self.publicKey = publicKey
    }

    public static func parseSignatureData(_ signatureData: Data) throws -> Data {
        if signatureData.count == 64 {
            return signatureData
        }

        if let string = String(data: signatureData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if let decoded = Data(base64Encoded: string), decoded.count == 64 {
                return decoded
            }
            if string.count == 128 && string.allSatisfy(\.isHexDigit) {
                var data = Data(capacity: 64)
                var index = string.startIndex
                while index < string.endIndex {
                    let next = string.index(index, offsetBy: 2)
                    if let byte = UInt8(string[index..<next], radix: 16) {
                        data.append(byte)
                    } else {
                        break
                    }
                    index = next
                }
                if data.count == 64 {
                    return data
                }
            }
        }

        throw ManifestVerificationError.invalidSignature
    }

    public static func decodeManifest(_ data: Data) throws -> ReleaseManifest {
        do {
            return try JSONDecoder().decode(ReleaseManifest.self, from: data)
        } catch {
            throw ManifestVerificationError.malformedManifest(error.localizedDescription)
        }
    }

    public func verify(
        manifestData: Data,
        signatureData: Data,
        expectedVersion: String,
        targetAssetName: String
    ) throws -> String {
        let rawSig = try Self.parseSignatureData(signatureData)

        guard publicKey.isValidSignature(rawSig, for: manifestData) else {
            throw ManifestVerificationError.invalidSignature
        }

        let manifest = try Self.decodeManifest(manifestData)

        let cleanExpected = UpdateVerifier.strippedVersionPrefix(expectedVersion)
        let cleanManifest = UpdateVerifier.strippedVersionPrefix(manifest.version)

        guard cleanExpected == cleanManifest else {
            throw ManifestVerificationError.versionMismatch(expected: cleanExpected, actual: cleanManifest)
        }

        let lowerTarget = targetAssetName.lowercased()
        guard let checksum = manifest.assets.first(where: { $0.key.lowercased() == lowerTarget })?.value else {
            throw ManifestVerificationError.assetNotFound(targetAssetName)
        }

        let cleanChecksum = checksum.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleanChecksum.count == 64,
              cleanChecksum.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            throw ManifestVerificationError.invalidChecksum(cleanChecksum)
        }

        return cleanChecksum
    }
}
