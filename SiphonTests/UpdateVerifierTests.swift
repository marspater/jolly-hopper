//
//  UpdateVerifierTests.swift
//  SiphonTests
//

import XCTest
import Testing
import Foundation
import Security
import CryptoKit
import os
import Darwin
@testable import Siphon
@testable import SiphonCore

final class UpdateVerifierTests: XCTestCase {

    func testStaleUpdateCallbacksCannotFinishOrReportProgressForNewAttempt() async throws {
        let sessions = OSAllocatedUnfairLock(initialState: [URLSession]())
        let progress = OSAllocatedUnfairLock(initialState: [Double]())
        let firstCreated = expectation(description: "First session")
        let secondCreated = expectation(description: "Second session")
        let downloader = UpdateDownloader(sessionFactory: { delegate in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [HoldingUpdateURLProtocol.self]
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            let count = sessions.withLock { $0.append(session); return $0.count }
            if count == 1 { firstCreated.fulfill() } else { secondCreated.fulfill() }
            return session
        })
        defer {
            downloader.cancel()
            sessions.withLock { $0 }.forEach { $0.invalidateAndCancel() }
        }
        let url = URL(string: "https://github.com/marspater/jolly-hopper/releases/download/test/Siphon.dmg")!
        let first = Task { try await downloader.download(from: url) }
        await fulfillment(of: [firstCreated], timeout: 2)
        let oldSession = try XCTUnwrap(sessions.withLock { $0.first })
        let oldTask = try await activeDownloadTask(in: oldSession)
        downloader.cancel()
        _ = try? await first.value

        let second = Task {
            try await downloader.download(from: url) { value in progress.withLock { $0.append(value) } }
        }
        await fulfillment(of: [secondCreated], timeout: 2)
        let newSession = try XCTUnwrap(sessions.withLock { $0.last })
        let newTask = try await activeDownloadTask(in: newSession)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldFile = root.appendingPathComponent("old.dmg")
        let newFile = root.appendingPathComponent("new.dmg")
        try Data("old".utf8).write(to: oldFile)
        try Data("new".utf8).write(to: newFile)

        downloader.urlSession(oldSession, task: oldTask, didCompleteWithError: URLError(.cancelled))
        downloader.urlSession(oldSession, downloadTask: oldTask, didFinishDownloadingTo: oldFile)
        downloader.urlSession(oldSession, downloadTask: oldTask, didWriteData: 50, totalBytesWritten: 50, totalBytesExpectedToWrite: 100)
        downloader.urlSession(newSession, task: oldTask, didCompleteWithError: URLError(.cancelled))
        XCTAssertTrue(progress.withLock { $0.isEmpty })
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldFile.path))
        downloader.urlSession(newSession, downloadTask: newTask, didWriteData: 25, totalBytesWritten: 25, totalBytesExpectedToWrite: 100)
        XCTAssertEqual(progress.withLock { $0 }, [0.25])
        downloader.urlSession(newSession, downloadTask: newTask, didFinishDownloadingTo: newFile)
        downloader.urlSession(newSession, task: newTask, didCompleteWithError: nil)
        let staged = try await second.value
        defer { try? FileManager.default.removeItem(at: staged) }
        XCTAssertEqual(try String(contentsOf: staged, encoding: .utf8), "new")
    }

    private func activeDownloadTask(in session: URLSession) async throws -> URLSessionDownloadTask {
        for _ in 0..<200 {
            if let task = await session.allTasks.first as? URLSessionDownloadTask { return task }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "UpdateTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Download task did not start"])
    }

    func testComputeSHA256MatchesExpected() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let sampleFile = tempDir.appendingPathComponent("test_hash_\(UUID().uuidString).txt")
        let content = "The quick brown fox jumps over the lazy dog"
        try content.write(to: sampleFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: sampleFile) }

        let calculated = try UpdateVerifier.computeSHA256(for: sampleFile)
        // Known SHA-256 for "The quick brown fox jumps over the lazy dog"
        let expected = "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"
        XCTAssertEqual(calculated, expected)

        // verifySHA256 should pass
        XCTAssertNoThrow(try UpdateVerifier.verifySHA256(fileURL: sampleFile, expectedChecksum: expected))
        XCTAssertNoThrow(try UpdateVerifier.verifySHA256(fileURL: sampleFile, expectedChecksum: expected.uppercased()))
    }

    func testVerifySHA256ThrowsOnMismatch() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let sampleFile = tempDir.appendingPathComponent("test_hash_mismatch_\(UUID().uuidString).txt")
        try "sample data".write(to: sampleFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: sampleFile) }

        let wrongChecksum = "0000000000000000000000000000000000000000000000000000000000000000"
        for checksum in [wrongChecksum, "", "   ", "not-a-digest"] {
            XCTAssertThrowsError(try UpdateVerifier.verifySHA256(fileURL: sampleFile, expectedChecksum: checksum)) { error in
                guard case UpdateVerificationError.checksumMismatch = error else {
                    XCTFail("Expected checksumMismatch error, got \(error)")
                    return
                }
            }
        }
    }

    func testVerifyAppBundleRejectsMissingBundle() {
        let nonExistentURL = URL(fileURLWithPath: "/tmp/non_existent_app_\(UUID().uuidString).app")
        XCTAssertThrowsError(try UpdateVerifier.verifyAppBundle(bundleURL: nonExistentURL)) { error in
            guard case UpdateVerificationError.bundleNotFound = error else {
                XCTFail("Expected bundleNotFound, got \(error)")
                return
            }
        }
    }

    func testVerifyCurrentAppBundleSucceeds() throws {
        let currentBundle = Bundle.main.bundleURL
        // The current test host or app bundle exists
        if FileManager.default.fileExists(atPath: currentBundle.path) {
            let bundleID = Bundle.main.bundleIdentifier ?? "com.marspater.siphon"
            // The default expectation must accept the shipped app itself.
            do {
                try UpdateVerifier.verifyAppBundle(bundleURL: currentBundle, expectedTeamID: nil, allowAdHoc: true)
            } catch UpdateVerificationError.codeSignatureInvalid(errSecCSBadNestedCode, _) {
                throw XCTSkip("Signed test host: the injected test bundle invalidates its nested code")
            }
            XCTAssertNoThrow(
                try UpdateVerifier.verifyAppBundle(
                    bundleURL: currentBundle,
                    expectedBundleID: bundleID,
                    expectedTeamID: nil,
                    allowAdHoc: true
                )
            )
        }
    }

    /// A minimal unsigned bundle; `executable` nil leaves Contents/MacOS empty.
    private func makeFixtureApp(version: String = "1.0", executable: Data? = nil) throws -> URL {
        let fileManager = FileManager.default
        let app = fileManager.temporaryDirectory.appendingPathComponent("fixture_\(UUID().uuidString).app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try fileManager.createDirectory(at: macOS, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: app) }
        let info: [String: Any] = ["CFBundleIdentifier": UpdateVerifier.siphonBundleID, "CFBundleExecutable": "Siphon",
                                   "CFBundleShortVersionString": version, "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        if let executable {
            let binary = macOS.appendingPathComponent("Siphon")
            try executable.write(to: binary)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        }
        return app
    }

    private func assertRejected(_ app: URL, expectedVersion: String? = nil, _ message: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try UpdateVerifier.verifyAppBundle(bundleURL: app, allowAdHoc: true,
                                                                expectedVersion: expectedVersion),
                             message, file: file, line: line)
    }

    func testVerifyAppBundleRejectsBundlesThatCannotLaunch() throws {
        assertRejected(try makeFixtureApp(), "Missing executable")
        assertRejected(try makeFixtureApp(executable: Data("#!/bin/sh\n".utf8)), "Not a Mach-O executable")

        let symlinked = try makeFixtureApp()
        try FileManager.default.createSymbolicLink(at: symlinked.appendingPathComponent("Contents/MacOS/Siphon"),
                                                   withDestinationURL: try XCTUnwrap(Bundle.main.executableURL))
        assertRejected(symlinked, "Symlinked executable")

        let notExecutable = try makeFixtureApp(executable: try Data(contentsOf: try XCTUnwrap(Bundle.main.executableURL)))
        try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                              ofItemAtPath: notExecutable.appendingPathComponent("Contents/MacOS/Siphon").path)
        assertRejected(notExecutable, "Executable without execute permission")
    }

    func testVerifyAppBundleRejectsSymlinkedBundleComponents() throws {
        let fileManager = FileManager.default
        let executable = try Data(contentsOf: try XCTUnwrap(Bundle.main.executableURL))
        for component in ["Contents", "Contents/MacOS", "Contents/Info.plist"] {
            let app = try makeFixtureApp(executable: executable)
            let external = fileManager.temporaryDirectory.appendingPathComponent("external_\(UUID().uuidString)")
            addTeardownBlock { try? FileManager.default.removeItem(at: external) }
            let link = app.appendingPathComponent(component)
            try fileManager.moveItem(at: link, to: external)
            try fileManager.createSymbolicLink(at: link, withDestinationURL: external)

            XCTAssertThrowsError(try UpdateVerifier.verifyAppBundle(bundleURL: app, allowAdHoc: true), component) { error in
                XCTAssertTrue(error.localizedDescription.contains("symbolic link at \(component)"), "\(error)")
            }
        }
    }

    func testVerifyAppBundleRejectsVersionThatDiffersFromRelease() throws {
        XCTAssertThrowsError(try UpdateVerifier.verifyAppBundle(bundleURL: try makeFixtureApp(version: "5.4.5"),
                                                                expectedVersion: "v5.5.0")) { error in
            XCTAssertTrue(error.localizedDescription.contains("does not match release version"), "\(error)")
        }
        let current = Bundle.main.bundleURL
        let currentVersion = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        // The version check runs first, so reaching the signature check proves the version
        // passed. A signed test host fails that check: the injected test bundle invalidates its nested code.
        do {
            try UpdateVerifier.verifyAppBundle(bundleURL: current, expectedVersion: "v" + currentVersion)
        } catch UpdateVerificationError.codeSignatureInvalid(errSecCSBadNestedCode, _) {
            return
        }
    }

    func testVerifyAppBundleRejectsDamagedSignature() throws {
        let original = Bundle.main.bundleURL
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(original as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(), nil) == errSecSuccess else {
            throw XCTSkip("Test host is unsigned; there is no signature to damage")
        }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("damaged_\(UUID().uuidString).app")
        try FileManager.default.copyItem(at: original, to: copy) // APFS clone: cheap
        addTeardownBlock { try? FileManager.default.removeItem(at: copy) }
        let plist = copy.appendingPathComponent("Contents/Info.plist")
        var info = try XCTUnwrap(NSDictionary(contentsOf: plist) as? [String: Any])
        info["SiphonTamperMarker"] = true
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
        assertRejected(copy, "A damaged signature must never pass as ad-hoc")
    }

    func testRelaunchWaitsForTheOldProcessToExit() throws {
        let oldInstance = Process()
        oldInstance.executableURL = URL(fileURLWithPath: "/bin/sleep")
        oldInstance.arguments = ["0.6"]
        try oldInstance.run()
        let started = Date()
        let missingApp = FileManager.default.temporaryDirectory.appendingPathComponent("missing_\(UUID().uuidString).app")
        let relaunch = UpdateInstaller.relaunchProcess(appURL: missingApp, waitingFor: oldInstance.processIdentifier)
        relaunch.standardError = FileHandle.nullDevice
        try relaunch.run()
        relaunch.waitUntilExit()
        XCTAssertFalse(oldInstance.isRunning)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.5, "open must not run before the old instance exits")
    }

    func testAtomicSwapRollsBackWhenStagedAppCorrupt() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("test_updater_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Setup mock current app
        let currentApp = tempDir.appendingPathComponent("Current.app")
        try FileManager.default.createDirectory(at: currentApp, withIntermediateDirectories: true)
        let markerURL = currentApp.appendingPathComponent("version.txt")
        try "v1.0.0".write(to: markerURL, atomically: true, encoding: .utf8)

        // Setup mock corrupt staged app (missing required Info.plist / executable)
        let stagedApp = tempDir.appendingPathComponent("CorruptStaged.app")
        try FileManager.default.createDirectory(at: stagedApp, withIntermediateDirectories: true)
        try "bad".write(to: stagedApp.appendingPathComponent("bad.txt"), atomically: true, encoding: .utf8)

        // Attempt replaceAppBundle
        XCTAssertThrowsError(
            try UpdateInstaller.replaceAppBundle(
                currentAppURL: currentApp,
                stagedAppURL: stagedApp,
                fileManager: .default
            )
        )

        // Verify that currentApp was completely restored by rollback
        XCTAssertTrue(FileManager.default.fileExists(atPath: currentApp.path), "Current app must still exist after rollback")
        let restoredContent = try? String(contentsOf: markerURL, encoding: .utf8)
        XCTAssertEqual(restoredContent, "v1.0.0", "Current app content must be restored exactly")

        // Verify no leftover backup bundles in the directory
        let files = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []
        let backups = files.filter { $0.contains("Backup") }
        XCTAssertTrue(backups.isEmpty, "Temporary backup must be cleaned up after rollback")
    }

    private func makeReplacementFixtures() throws -> (current: URL, staged: URL) {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("updater_transaction_\(UUID().uuidString)")
        let current = root.appendingPathComponent("Current.app")
        let staged = root.appendingPathComponent("Staged.app")
        for (url, version) in [(current, "old"), (staged, "new")] {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(version.utf8).write(to: url.appendingPathComponent("version.txt"))
        }
        addTeardownBlock { try fileManager.removeItem(at: root) }
        return (current, staged)
    }

    private func fixtureVersion(_ app: URL) throws -> String {
        try String(contentsOf: app.appendingPathComponent("version.txt"), encoding: .utf8)
    }

    func testReplacementPreparesCompleteSiblingBeforeAtomicExchange() throws {
        let fixture = try makeReplacementFixtures()
        var verifiedPaths: [URL] = []
        var backup: URL?
        try UpdateInstaller.replaceVerifiedAppBundle(currentAppURL: fixture.current, stagedAppURL: fixture.staged,
            exchange: { current, replacement in
                XCTAssertEqual(try self.fixtureVersion(current), "old")
                XCTAssertEqual(try self.fixtureVersion(replacement), "new")
                XCTAssertEqual(current.deletingLastPathComponent(), replacement.deletingLastPathComponent())
                backup = replacement
                try UpdateInstaller.exchangeAppBundles(current, replacement)
                // An interruption here leaves both complete bundles present.
                XCTAssertEqual(try self.fixtureVersion(current), "new")
                XCTAssertEqual(try self.fixtureVersion(replacement), "old")
            }, verify: { verifiedPaths.append($0); XCTAssertEqual(try self.fixtureVersion($0), "new") })
        XCTAssertEqual(verifiedPaths.count, 2)
        XCTAssertEqual(verifiedPaths.last, fixture.current)
        XCTAssertEqual(try fixtureVersion(fixture.current), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(backup).path))
        XCTAssertEqual(try fixtureVersion(fixture.staged), "new", "Source staging must remain unchanged")
    }

    func testReplacementRetainsTheRunningBundleForRestartAndRecovery() throws {
        let fixture = try makeReplacementFixtures()
        var backup: URL?
        try UpdateInstaller.replaceVerifiedAppBundle(currentAppURL: fixture.current, stagedAppURL: fixture.staged,
            retainBackup: true, exchange: { current, replacement in
                backup = replacement
                try UpdateInstaller.exchangeAppBundles(current, replacement)
            }, verify: { _ in })
        XCTAssertEqual(try fixtureVersion(fixture.current), "new")
        XCTAssertEqual(try fixtureVersion(XCTUnwrap(backup)), "old")
    }

    func testBackupCleanupKeepsNewestAndExcludesUnrelatedFilesAndSymlinks() throws {
        let fixture = try makeReplacementFixtures()
        let fileManager = FileManager.default
        let root = fixture.current.deletingLastPathComponent()
        func configure(_ url: URL, identifier: String = "test.siphon", date: TimeInterval) throws {
            let contents = url.appendingPathComponent("Contents")
            try fileManager.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0)
            try info.write(to: contents.appendingPathComponent("Info.plist"))
            try fileManager.setAttributes([.modificationDate: Date(timeIntervalSince1970: date)], ofItemAtPath: url.path)
        }
        try configure(fixture.current, date: 0)
        var backups: [URL] = []
        for index in 1...3 {
            let backup = root.appendingPathComponent(".Siphon_Backup_\(UUID().uuidString).app")
            try configure(backup, date: TimeInterval(index))
            backups.append(backup)
        }
        let unrelated = root.appendingPathComponent(".Siphon_Backup_\(UUID().uuidString).app")
        try configure(unrelated, identifier: "test.other-app", date: 100)
        let malformedName = root.appendingPathComponent(".Siphon_Backup_notes.app")
        try configure(malformedName, date: 100)
        let regularFile = root.appendingPathComponent(".Siphon_Backup_\(UUID().uuidString).app")
        try Data("unrelated file".utf8).write(to: regularFile)
        let link = root.appendingPathComponent(".Siphon_Backup_\(UUID().uuidString).app")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: fixture.current)

        for _ in 0..<2 {
            try UpdateInstaller.pruneRecoveryBackups(nextTo: fixture.current)
            XCTAssertFalse(fileManager.fileExists(atPath: backups[0].path))
            XCTAssertFalse(fileManager.fileExists(atPath: backups[1].path))
            for preserved in [backups[2], fixture.current, fixture.staged, unrelated, malformedName, regularFile, link] {
                XCTAssertTrue(fileManager.fileExists(atPath: preserved.path), preserved.lastPathComponent)
            }
        }
    }

    func testBackupCleanupContinuesPastAnUndeletableBackup() throws {
        let fixture = try makeReplacementFixtures()
        let fileManager = FileManager.default
        let root = fixture.current.deletingLastPathComponent()
        func configure(_ url: URL, date: TimeInterval) throws {
            let contents = url.appendingPathComponent("Contents")
            try fileManager.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.siphon"], format: .xml, options: 0)
            try info.write(to: contents.appendingPathComponent("Info.plist"))
            try fileManager.setAttributes([.modificationDate: Date(timeIntervalSince1970: date)], ofItemAtPath: url.path)
        }
        try configure(fixture.current, date: 0)
        let stuck = root.appendingPathComponent(".Siphon_Backup_\(UUID().uuidString).app")
        let older = root.appendingPathComponent(".Siphon_Backup_\(UUID().uuidString).app")
        let newest = root.appendingPathComponent(".Siphon_Backup_\(UUID().uuidString).app")
        // Newest first: the undeletable backup comes before a removable one,
        // so a loop that stopped at the failure would leave `older` behind.
        try configure(stuck, date: 2)
        try configure(older, date: 1)
        try configure(newest, date: 3)
        let stuckContents = stuck.appendingPathComponent("Contents")
        try fileManager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: stuckContents.path)
        defer { try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stuckContents.path) }

        XCTAssertNoThrow(try UpdateInstaller.pruneRecoveryBackups(nextTo: fixture.current))
        XCTAssertTrue(fileManager.fileExists(atPath: stuck.path), "the failure setup did not block removal")
        XCTAssertFalse(fileManager.fileExists(atPath: older.path))
        XCTAssertTrue(fileManager.fileExists(atPath: newest.path))
    }

    func testBackupCleanupNeverDeletesTheRunningRecoveryBundle() throws {
        let fixture = try makeReplacementFixtures()
        let root = fixture.current.deletingLastPathComponent()
        let fileManager = FileManager.default
        let running = root.appendingPathComponent(".Siphon_Backup_\(UUID().uuidString).app")
        let newest = root.appendingPathComponent(".Siphon_Backup_\(UUID().uuidString).app")
        for (url, timestamp) in [(running, 1.0), (newest, 2.0)] {
            let contents = url.appendingPathComponent("Contents")
            try fileManager.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.siphon"], format: .xml, options: 0)
            try info.write(to: contents.appendingPathComponent("Info.plist"))
            try fileManager.setAttributes([.modificationDate: Date(timeIntervalSince1970: timestamp)], ofItemAtPath: url.path)
        }
        try UpdateInstaller.pruneRecoveryBackups(nextTo: running)
        XCTAssertTrue(fileManager.fileExists(atPath: running.path))
        XCTAssertTrue(fileManager.fileExists(atPath: newest.path))
    }

    func testInstallerAssetAcceptsEitherVersionPrefixWithoutChoosingOtherReleases() {
        let plain: [[String: Any]] = [["name": "Siphon-5.5.0.dmg"]]
        let prefixed: [[String: Any]] = [["name": "Siphon-v5.5.0.dmg"]]
        for tag in ["5.5.0", "v5.5.0", "V5.5.0"] {
            XCTAssertEqual(UpdateChecker.installerAsset(in: plain, tag: tag)?["name"] as? String, "Siphon-5.5.0.dmg")
            XCTAssertEqual(UpdateChecker.installerAsset(in: prefixed, tag: tag)?["name"] as? String, "Siphon-v5.5.0.dmg")
        }
        XCTAssertNil(UpdateChecker.installerAsset(in: plain + prefixed, tag: "5.6.0"))
    }

    func testReplacementRestoresOriginalWithAtomicRollback() throws {
        let fixture = try makeReplacementFixtures()
        var exchanges = 0
        XCTAssertThrowsError(try UpdateInstaller.replaceVerifiedAppBundle(currentAppURL: fixture.current, stagedAppURL: fixture.staged,
            exchange: { current, replacement in
                exchanges += 1
                try UpdateInstaller.exchangeAppBundles(current, replacement)
            }, verify: { url in
                if url == fixture.current { throw UpdateInstallError.verificationFailed("Injected post-swap failure") }
            }))
        XCTAssertEqual(exchanges, 2)
        XCTAssertEqual(try fixtureVersion(fixture.current), "old")
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.current.deletingLastPathComponent().path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".Siphon_Backup_") })
    }

    func testFailedAtomicExchangeLeavesOriginalInstalled() throws {
        let fixture = try makeReplacementFixtures()
        XCTAssertThrowsError(try UpdateInstaller.replaceVerifiedAppBundle(currentAppURL: fixture.current, stagedAppURL: fixture.staged,
            exchange: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP)) }, verify: { XCTAssertEqual(try self.fixtureVersion($0), "new") }))
        XCTAssertEqual(try fixtureVersion(fixture.current), "old")
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.current.deletingLastPathComponent().path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".Siphon_Backup_") })
    }

    func testFailedRollbackPreservesCompleteOriginalBackup() throws {
        let fixture = try makeReplacementFixtures()
        var exchanges = 0
        var backup: URL?
        XCTAssertThrowsError(try UpdateInstaller.replaceVerifiedAppBundle(currentAppURL: fixture.current, stagedAppURL: fixture.staged,
            exchange: { current, replacement in
                exchanges += 1
                backup = replacement
                if exchanges == 2 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) }
                try UpdateInstaller.exchangeAppBundles(current, replacement)
            }, verify: { url in
                if url == fixture.current { throw UpdateInstallError.verificationFailed("Injected post-swap failure") }
            })) { error in
                guard case UpdateInstallError.rollbackFailed = error else { XCTFail("Expected rollback failure, got \(error)"); return }
            }
        XCTAssertEqual(try fixtureVersion(fixture.current), "new")
        XCTAssertEqual(try fixtureVersion(try XCTUnwrap(backup)), "old")
    }

    @MainActor
    func testInstallationUsesReleaseSnapshotWhileManifestFetchIsSuspended() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let checksum = String(repeating: "a", count: 64)
        let root = "https://github.com/marspater/jolly-hopper/releases/download/v5.5.0/"
        let manifestURL = URL(string: root + "release-manifest.json")!
        let signatureURL = URL(string: root + "release-manifest.json.sig")!
        let manifest = try JSONEncoder().encode(ReleaseManifest(version: "5.5.0", assets: ["Siphon.dmg": checksum]))
        let signature = try key.signature(for: manifest)
        let gate = UpdateManifestFetchGate()
        let started = expectation(description: "Manifest fetch suspended")
        let fetched = OSAllocatedUnfairLock(initialState: [URL]())
        let packageDownloader = UpdateDownloader(sessionFactory: { delegate in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [OfflineUpdateURLProtocol.self]
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        })
        let checker = UpdateChecker(downloader: packageDownloader, manifestVerifier: UpdateManifestVerifier(publicKey: key.publicKey), fetchManifestData: { url in
            fetched.withLock { $0.append(url) }
            if url == manifestURL {
                started.fulfill()
                await gate.wait()
                return manifest
            }
            if url == signatureURL { return signature }
            throw URLError(.badURL)
        })
        // The optional unsigned checksum URL must not block a verified signed manifest.
        checker.configureUpdateSources(downloadURL: URL(string: root + "Siphon.dmg"), downloadAssetName: "Siphon.dmg",
            expectedChecksum: checksum, checksumURL: URL(string: "http://untrusted.example/checksums"),
            manifestURL: manifestURL, manifestSigURL: signatureURL, latestVersion: "5.5.0")
        let install = Task { await checker.downloadAndInstallUpdate() }
        await fulfillment(of: [started], timeout: 2)
        let nextChecksum = String(repeating: "b", count: 64)
        checker.configureUpdateSources(downloadURL: URL(string: root + "Next.dmg"), downloadAssetName: "Next.dmg",
            expectedChecksum: nextChecksum, latestVersion: "6.0.0")
        await checker.checkForUpdates()
        XCTAssertFalse(checker.isChecking, "Checks must not run during installation preparation")
        await gate.resume()
        await install.value
        XCTAssertEqual(fetched.withLock { $0 }, [manifestURL, signatureURL])
        XCTAssertTrue(checker.updateError?.contains(URLError(.notConnectedToInternet).localizedDescription) == true,
                      "The signed manifest must reach the injected package downloader without fetching the optional checksum URL")
        XCTAssertEqual(checker.releaseCandidate.checksum, nextChecksum, "Verification must not overwrite another release's digest")
        XCTAssertEqual(checker.latestVersion, "6.0.0")
    }

    func testIsTrustedGitHubURLStrictValidation() {
        // Valid URLs
        XCTAssertTrue(UpdateDownloader.isTrustedGitHubURL(URL(string: "https://github.com/marspater/jolly-hopper/releases/download/v1.0.0/Siphon.dmg")!))
        XCTAssertTrue(UpdateDownloader.isTrustedGitHubURL(URL(string: "https://api.github.com/repos/marspater/jolly-hopper/releases/latest")!))
        XCTAssertTrue(UpdateDownloader.isTrustedGitHubURL(URL(string: "https://raw.githubusercontent.com/marspater/jolly-hopper/main/README.md")!))
        // The asset CDN is trusted only as a redirect target, never as a starting URL.
        let cdnAsset = URL(string: "https://objects.githubusercontent.com/github-production-release-asset-2e65be/12345")!
        XCTAssertFalse(UpdateDownloader.isTrustedGitHubURL(cdnAsset))
        XCTAssertTrue(UpdateDownloader.isTrustedRedirectURL(cdnAsset))
        XCTAssertTrue(UpdateDownloader.isTrustedRedirectURL(URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/1")!))
        XCTAssertFalse(UpdateDownloader.isTrustedRedirectURL(URL(string: "http://objects.githubusercontent.com/x")!))
        XCTAssertFalse(UpdateDownloader.isTrustedRedirectURL(URL(string: "https://evil.example/Siphon.dmg")!))
        XCTAssertNil(UpdateDownloader.redirectRequestIfTrusted(URLRequest(url: URL(string: "https://evil.example/Siphon.dmg")!)))

        // Untrusted / Attack URLs
        XCTAssertFalse(UpdateDownloader.isTrustedGitHubURL(URL(string: "https://user:pass@github.com/marspater/jolly-hopper/releases/download/v1.0.0/Siphon.dmg")!), "Must reject URLs with userinfo credentials")
        XCTAssertFalse(UpdateDownloader.isTrustedRedirectURL(URL(string: "https://user:pass@objects.githubusercontent.com/github-production-release-asset/1")!), "Must reject redirect URLs with userinfo credentials")
        XCTAssertFalse(UpdateDownloader.isTrustedGitHubURL(URL(string: "https://github.com/attacker/malware/releases/download/v1/bad.dmg")!), "Must reject untrusted GitHub repository")
        XCTAssertFalse(UpdateDownloader.isTrustedGitHubURL(URL(string: "https://evil.github.com/marspater/jolly-hopper/bad.dmg")!), "Must reject untrusted subdomain")
        XCTAssertFalse(UpdateDownloader.isTrustedGitHubURL(URL(string: "http://github.com/marspater/jolly-hopper/releases/download/v1.0/Siphon.dmg")!), "Must reject insecure http")
        XCTAssertFalse(UpdateDownloader.isTrustedGitHubURL(URL(string: "https://github.com/marspater/jolly-hopper/../../attacker/repo/releases/download/v1/bad.dmg")!), "Must reject path traversal escaping repository")
        XCTAssertFalse(UpdateDownloader.isTrustedGitHubURL(URL(string: "https://api.github.com/repos/marspater/jolly-hopper/../../attacker/repo")!), "Must reject path traversal in API URLs")
        XCTAssertFalse(UpdateDownloader.isTrustedGitHubURL(URL(string: "https://raw.githubusercontent.com/marspater/jolly-hopper/../../attacker/repo/main/bad.txt")!), "Must reject path traversal in raw URLs")
    }

    func testUpdateStagingPreservesPackageExtension() {
        let tempDir = FileManager.default.temporaryDirectory

        let dmg = UpdateDownloader.stagedFileURL(
            for: URL(string: "https://github.com/marspater/jolly-hopper/releases/download/v1/Siphon-arm64.dmg")!,
            temporaryDirectory: tempDir
        )
        let zip = UpdateDownloader.stagedFileURL(
            for: URL(string: "https://github.com/marspater/jolly-hopper/releases/download/v1/Siphon.app.zip")!,
            temporaryDirectory: tempDir
        )

        XCTAssertEqual(dmg.pathExtension.lowercased(), "dmg")
        XCTAssertEqual(zip.pathExtension.lowercased(), "zip")
    }

    func testInstallerAssetFollowsReleaseNameContract() {
        func asset(_ name: String) -> [String: Any] { ["name": name, "browser_download_url": "https://github.com/\(name)"] }
        let release = [asset("Siphon-v5.5.0.dSYM.zip"), asset("helper.zip"), asset("Siphon-v5.5.0.zip"), asset("Siphon-v5.5.0.dmg")]

        XCTAssertEqual(UpdateChecker.installerAsset(in: release, tag: "v5.5.0")?["name"] as? String, "Siphon-v5.5.0.dmg")
        XCTAssertEqual(UpdateChecker.installerAsset(in: Array(release.prefix(3)), tag: "v5.5.0")?["name"] as? String, "Siphon-v5.5.0.zip")
        XCTAssertNil(UpdateChecker.installerAsset(in: Array(release.prefix(2)), tag: "v5.5.0"))
        XCTAssertNil(UpdateChecker.installerAsset(in: release, tag: "v5.6.0"), "An archive from another release is never picked")
    }

    func testChecksumParserRequiresMatchingAssetAndValidSHA256() {
        let hash = String(repeating: "a", count: 64)
        let manifest = """
        \(hash)  Siphon-arm64.dmg
        \(String(repeating: "b", count: 64))  Siphon-x86_64.dmg
        """

        XCTAssertEqual(
            UpdateDownloader.parseExpectedChecksum(
                from: manifest,
                targetAssetName: "Siphon-arm64.dmg",
                checksumFileName: "SHA256SUMS.txt"
            ),
            hash
        )

        XCTAssertNil(
            UpdateDownloader.parseExpectedChecksum(
                from: manifest,
                targetAssetName: "Missing.dmg",
                checksumFileName: "SHA256SUMS.txt"
            )
        )

        XCTAssertNil(
            UpdateDownloader.parseExpectedChecksum(
                from: "not-a-hash  Siphon-arm64.dmg",
                targetAssetName: "Siphon-arm64.dmg",
                checksumFileName: "SHA256SUMS.txt"
            )
        )
    }

    func testLocateAppBundleIgnoresSymlinkedApp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("update_locate_\(UUID().uuidString)")
        let external = FileManager.default.temporaryDirectory.appendingPathComponent("external_app_\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: external)
        }

        let symlink = root.appendingPathComponent("Siphon.app")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: external)

        let installer = UpdateInstaller()
        XCTAssertNil(installer.locateAppBundle(in: root), "Updater must not follow symlinked app bundles out of staging")
    }

    func testLocateAppBundleSelectsSiphonByBundleIdentifier() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("update_locate_id_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        func makeApp(_ name: String, bundleID: String) throws -> URL {
            let app = root.appendingPathComponent(name)
            let contents = app.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": bundleID],
                format: .xml,
                options: 0
            )
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
            return app
        }
        // Can be enumerated before Siphon.app, so a first-.app search may pick it.
        _ = try makeApp("Aaa Uninstaller.app", bundleID: "com.example.Uninstaller")
        // The identifier of the running app (PRODUCT_BUNDLE_IDENTIFIER of this configuration).
        let siphon = try makeApp("Siphon.app", bundleID: UpdateVerifier.siphonBundleID)

        let installer = UpdateInstaller()
        XCTAssertEqual(installer.locateAppBundle(in: root)?.lastPathComponent, siphon.lastPathComponent)
        XCTAssertNil(installer.locateAppBundle(in: root, bundleID: "com.example.Missing"))
    }

    func testInstallFailureKeepsCallerOwnedPackageButRemovesStagedDownload() async throws {
        let temp = FileManager.default.temporaryDirectory
        let callerFile = temp.appendingPathComponent("caller_\(UUID().uuidString).txt")
        let stagedFile = temp.appendingPathComponent("Siphon_Update_\(UUID().uuidString).txt")
        for url in [callerFile, stagedFile] { try Data("x".utf8).write(to: url) }
        defer { try? FileManager.default.removeItem(at: callerFile); try? FileManager.default.removeItem(at: stagedFile) }

        let lookalike = temp.appendingPathComponent("Siphon_Update_\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: lookalike)
        defer { try? FileManager.default.removeItem(at: lookalike) }

        for url in [callerFile, stagedFile, lookalike] {
            do {
                try await UpdateInstaller().install(packageURL: url, allowAdHoc: false, consumesPackage: url == stagedFile)
                XCTFail("Unsupported package type must throw")
            } catch {}
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: callerFile.path), "Caller-owned package must survive a failed install")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lookalike.path), "A Siphon_Update_ name alone must not grant ownership")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedFile.path), "Staged update download is consumed on failure")
    }

    func testUpdateDownloaderReportsHTTPErrorInsteadOfStagingTheBody() async throws {
        MockURLProtocol.requestHandler = { request in
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 404, httpVersion: nil, headerFields: nil))
            return (response, Data("Not Found".utf8))
        }
        defer { MockURLProtocol.requestHandler = nil }
        let downloader = UpdateDownloader(sessionFactory: { delegate in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        })
        let url = URL(string: "https://github.com/marspater/jolly-hopper/releases/download/v1.0.0/Siphon.dmg")!

        do {
            _ = try await downloader.download(from: url)
            XCTFail("An HTTP error body must not be staged as the update package")
        } catch UpdateDownloadError.downloadFailed(let message) {
            XCTAssertTrue(message.contains("HTTP 404"), message)
        }
    }

    func testUpdateDownloaderRejectsConcurrentCalls() async throws {
        let started = expectation(description: "First update started")
        let downloader = UpdateDownloader(sessionFactory: { delegate in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [HoldingUpdateURLProtocol.self]
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            started.fulfill()
            return session
        })
        defer { downloader.cancel() }
        let url = URL(string: "https://github.com/marspater/jolly-hopper/releases/download/v1.0.0/Siphon.dmg")!

        let task1 = Task {
            try await downloader.download(from: url)
        }

        await fulfillment(of: [started], timeout: 2)

        do {
            _ = try await downloader.download(from: url)
            XCTFail("Concurrent download call must throw error")
        } catch let error as UpdateDownloadError {
            if case .downloadFailed(let msg) = error {
                XCTAssertTrue(msg.contains("already in progress") || msg.contains("already active"))
            } else {
                XCTFail("Expected downloadFailed for concurrent download, got: \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        downloader.cancel()
        _ = try? await task1.value
    }

    // MARK: - Signed Release Manifest Tests (Finding 9 / Issue #354)

    func testEmbeddedReleasePublicKeyIsValid() {
        XCTAssertEqual(UpdateManifestVerifier.defaultPublicKey.rawRepresentation.count, 32)
    }

    func testUpdateManifestVerifierValidSignature() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let verifier = UpdateManifestVerifier(publicKey: privateKey.publicKey)
        let hash = "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"
        let manifest = """
        {
            "version": "5.5.0",
            "assets": {
                "Siphon-arm64.dmg": "\(hash)",
                "Siphon-x86_64.dmg": "\(String(repeating: "b", count: 64))"
            }
        }
        """
        let manifestData = Data(manifest.utf8)
        let signatureData = try privateKey.signature(for: manifestData)

        let verifiedChecksum = try verifier.verify(
            manifestData: manifestData,
            signatureData: signatureData,
            expectedVersion: "5.5.0",
            targetAssetName: "Siphon-arm64.dmg"
        )
        XCTAssertEqual(verifiedChecksum, hash)

        let verifiedLower = try verifier.verify(
            manifestData: manifestData,
            signatureData: signatureData,
            expectedVersion: "v5.5.0",
            targetAssetName: "siphon-arm64.dmg"
        )
        XCTAssertEqual(verifiedLower, hash)
    }

    func testUpdateManifestVerifierRejectsTamperedManifest() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let verifier = UpdateManifestVerifier(publicKey: privateKey.publicKey)
        let manifest = """
        {
            "version": "5.5.0",
            "assets": {
                "Siphon-arm64.dmg": "\(String(repeating: "a", count: 64))"
            }
        }
        """
        let manifestData = Data(manifest.utf8)
        let signatureData = try privateKey.signature(for: manifestData)

        var tamperedData = manifestData
        tamperedData[tamperedData.count - 5] ^= 0xFF

        XCTAssertThrowsError(
            try verifier.verify(
                manifestData: tamperedData,
                signatureData: signatureData,
                expectedVersion: "5.5.0",
                targetAssetName: "Siphon-arm64.dmg"
            )
        ) { error in
            guard case ManifestVerificationError.invalidSignature = error else {
                XCTFail("Expected invalidSignature, got \(error)")
                return
            }
        }
    }

    func testUpdateManifestVerifierRejectsForgedSignature() throws {
        let validKey = Curve25519.Signing.PrivateKey()
        let attackerKey = Curve25519.Signing.PrivateKey()
        let verifier = UpdateManifestVerifier(publicKey: validKey.publicKey)

        let manifestData = Data("{\"version\": \"5.5.0\", \"assets\": {\"Siphon.dmg\": \"\(String(repeating: "a", count: 64))\"}}".utf8)
        let forgedSignature = try attackerKey.signature(for: manifestData)

        XCTAssertThrowsError(
            try verifier.verify(
                manifestData: manifestData,
                signatureData: forgedSignature,
                expectedVersion: "5.5.0",
                targetAssetName: "Siphon.dmg"
            )
        ) { error in
            guard case ManifestVerificationError.invalidSignature = error else {
                XCTFail("Expected invalidSignature, got \(error)")
                return
            }
        }
    }

    func testUpdateManifestVerifierRejectsVersionMismatch() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let verifier = UpdateManifestVerifier(publicKey: privateKey.publicKey)
        let manifestData = Data("{\"version\": \"5.5.0\", \"assets\": {\"Siphon.dmg\": \"\(String(repeating: "a", count: 64))\"}}".utf8)
        let signatureData = try privateKey.signature(for: manifestData)

        XCTAssertThrowsError(
            try verifier.verify(
                manifestData: manifestData,
                signatureData: signatureData,
                expectedVersion: "5.5.1",
                targetAssetName: "Siphon.dmg"
            )
        ) { error in
            guard case ManifestVerificationError.versionMismatch(let expected, let actual) = error else {
                XCTFail("Expected versionMismatch, got \(error)")
                return
            }
            XCTAssertEqual(expected, "5.5.1")
            XCTAssertEqual(actual, "5.5.0")
        }
    }

    func testUpdateManifestVerifierRejectsMissingAsset() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let verifier = UpdateManifestVerifier(publicKey: privateKey.publicKey)
        let manifestData = Data("{\"version\": \"5.5.0\", \"assets\": {\"Siphon-x86_64.dmg\": \"\(String(repeating: "a", count: 64))\"}}".utf8)
        let signatureData = try privateKey.signature(for: manifestData)

        XCTAssertThrowsError(
            try verifier.verify(
                manifestData: manifestData,
                signatureData: signatureData,
                expectedVersion: "5.5.0",
                targetAssetName: "Siphon-arm64.dmg"
            )
        ) { error in
            guard case ManifestVerificationError.assetNotFound = error else {
                XCTFail("Expected assetNotFound, got \(error)")
                return
            }
        }
    }

    func testUpdateManifestVerifierRejectsMalformedChecksum() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let verifier = UpdateManifestVerifier(publicKey: privateKey.publicKey)
        let manifestData = Data("{\"version\": \"5.5.0\", \"assets\": {\"Siphon.dmg\": \"not-a-valid-sha256\"}}".utf8)
        let signatureData = try privateKey.signature(for: manifestData)

        XCTAssertThrowsError(
            try verifier.verify(
                manifestData: manifestData,
                signatureData: signatureData,
                expectedVersion: "5.5.0",
                targetAssetName: "Siphon.dmg"
            )
        ) { error in
            guard case ManifestVerificationError.invalidChecksum = error else {
                XCTFail("Expected invalidChecksum, got \(error)")
                return
            }
        }
    }

    func testUpdateManifestVerifierSupportsArrayAssetFormat() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let verifier = UpdateManifestVerifier(publicKey: privateKey.publicKey)
        let hash = "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"
        let manifest = """
        {
            "version": "5.5.0",
            "assets": [
                {
                    "name": "Siphon-arm64.dmg",
                    "sha256": "\(hash)"
                }
            ]
        }
        """
        let manifestData = Data(manifest.utf8)
        let signatureData = try privateKey.signature(for: manifestData)

        let verifiedChecksum = try verifier.verify(
            manifestData: manifestData,
            signatureData: signatureData,
            expectedVersion: "5.5.0",
            targetAssetName: "Siphon-arm64.dmg"
        )
        XCTAssertEqual(verifiedChecksum, hash)
    }

    func testUpdateManifestVerifierParsesBase64AndHexSignatures() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let verifier = UpdateManifestVerifier(publicKey: privateKey.publicKey)
        let hash = "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"
        let manifestData = Data("{\"version\": \"5.5.0\", \"assets\": {\"Siphon.dmg\": \"\(hash)\"}}".utf8)
        let rawSignature = try privateKey.signature(for: manifestData)

        // 1. Base64 signature
        let base64Sig = Data(rawSignature.base64EncodedString().utf8)
        let result1 = try verifier.verify(
            manifestData: manifestData,
            signatureData: base64Sig,
            expectedVersion: "5.5.0",
            targetAssetName: "Siphon.dmg"
        )
        XCTAssertEqual(result1, hash)

        // 2. Hex signature
        let hexString = rawSignature.map { String(format: "%02x", $0) }.joined()
        let hexSig = Data(hexString.utf8)
        let result2 = try verifier.verify(
            manifestData: manifestData,
            signatureData: hexSig,
            expectedVersion: "5.5.0",
            targetAssetName: "Siphon.dmg"
        )
        XCTAssertEqual(result2, hash)
    }

    @MainActor
    func testUpdateCheckerRequiresSignedManifestWhenConfigured() async {
        let checker = UpdateChecker(requireSignedManifest: true)
        let downloadURL = URL(string: "https://github.com/marspater/jolly-hopper/releases/download/v5.5.0/Siphon.dmg")!
        checker.configureUpdateSources(
            downloadURL: downloadURL,
            downloadAssetName: "Siphon.dmg",
            expectedChecksum: nil,
            checksumURL: nil,
            manifestURL: nil,
            manifestSigURL: nil,
            latestVersion: "5.5.0"
        )
        await checker.downloadAndInstallUpdate()
        XCTAssertNotNil(checker.updateError)
        XCTAssertTrue(checker.updateError?.contains("signed release manifest") == true)
    }

    @MainActor
    func testReleasesAfterCutoverRequireSignedManifestEvenWhenItIsMissing() async {
        XCTAssertFalse(UpdateChecker.releaseRequiresSignedManifest(UpdateChecker.lastUnsignedRelease))
        XCTAssertFalse(UpdateChecker.releaseRequiresSignedManifest("5.4.0"))
        XCTAssertTrue(UpdateChecker.releaseRequiresSignedManifest("5.4.6"))
        XCTAssertTrue(UpdateChecker.releaseRequiresSignedManifest("5.10.0"))

        // A newer release that simply leaves the manifest out must not fall back
        // to the unsigned checksum path.
        let checker = UpdateChecker()
        checker.configureUpdateSources(
            downloadURL: URL(string: "https://github.com/marspater/jolly-hopper/releases/download/v5.5.0/Siphon.dmg")!,
            downloadAssetName: "Siphon.dmg",
            expectedChecksum: "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592",
            checksumURL: nil,
            manifestURL: nil,
            manifestSigURL: nil,
            latestVersion: "5.5.0"
        )
        await checker.downloadAndInstallUpdate()
        XCTAssertTrue(checker.updateError?.contains("signed release manifest") == true)
    }

    @MainActor
    func testUpdateCheckerRejectsUntrustedManifestURL() async {
        let checker = UpdateChecker()
        let downloadURL = URL(string: "https://github.com/marspater/jolly-hopper/releases/download/v5.5.0/Siphon.dmg")!
        let untrustedManifest = URL(string: "http://malicious.com/manifest.json")!
        let untrustedSig = URL(string: "http://malicious.com/manifest.sig")!
        checker.configureUpdateSources(
            downloadURL: downloadURL,
            downloadAssetName: "Siphon.dmg",
            expectedChecksum: nil,
            checksumURL: nil,
            manifestURL: untrustedManifest,
            manifestSigURL: untrustedSig,
            latestVersion: "5.5.0"
        )
        await checker.downloadAndInstallUpdate()
        XCTAssertEqual(checker.updateError, UpdateDownloadError.invalidURL.localizedDescription)
    }

    @MainActor
    func testUpdateCheckerRejectsMismatchedManifestSignature() async throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let otherKey = Curve25519.Signing.PrivateKey()
        let verifier = UpdateManifestVerifier(publicKey: privateKey.publicKey)
        let checker = UpdateChecker(manifestVerifier: verifier)

        let downloadURL = URL(string: "https://github.com/marspater/jolly-hopper/releases/download/v5.5.0/Siphon.dmg")!
        let manifestURL = URL(string: "https://github.com/marspater/jolly-hopper/releases/download/v5.5.0/release-manifest.json")!
        let sigURL = URL(string: "https://github.com/marspater/jolly-hopper/releases/download/v5.5.0/release-manifest.json.sig")!

        let hash = "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"
        let manifestData = Data("{\"version\": \"5.5.0\", \"assets\": {\"Siphon.dmg\": \"\(hash)\"}}".utf8)
        let badSignatureData = try otherKey.signature(for: manifestData)

        URLProtocol.registerClass(MockURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(MockURLProtocol.self)
            MockURLProtocol.requestHandler = nil
        }

        MockURLProtocol.requestHandler = { request in
            guard let url = request.url else { throw URLError(.badURL) }
            if url == manifestURL {
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, manifestData)
            } else if url == sigURL {
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, badSignatureData)
            }
            throw URLError(.fileDoesNotExist)
        }

        checker.configureUpdateSources(
            downloadURL: downloadURL,
            downloadAssetName: "Siphon.dmg",
            expectedChecksum: nil,
            checksumURL: nil,
            manifestURL: manifestURL,
            manifestSigURL: sigURL,
            latestVersion: "5.5.0"
        )

        await checker.downloadAndInstallUpdate()
        XCTAssertNotNil(checker.updateError)
        XCTAssertTrue(checker.updateError?.contains("Signature verification failed") == true || checker.updateError?.contains("signature") == true)
    }

    func testStaleUpdateMountPointsMatchOnlyStagedImages() throws {
        let staged = "/var/folders/xx/T/Siphon_Update_"
        let info: [String: Any] = ["images": [
            ["image-path": "/private/var/folders/xx/T/Siphon_Update_\(UUID().uuidString).dmg",
             "system-entities": [["dev-entry": "/dev/disk9"], ["dev-entry": "/dev/disk9s1", "mount-point": "/Volumes/Siphon"]]],
            ["image-path": "/Users/me/Downloads/Other.dmg",
             "system-entities": [["dev-entry": "/dev/disk8s1", "mount-point": "/Volumes/Other"]]],
        ]]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        XCTAssertEqual(UpdateInstaller.staleUpdateMountPoints(hdiutilInfo: data, stagedPrefix: staged), ["/Volumes/Siphon"])
        XCTAssertEqual(UpdateInstaller.staleUpdateMountPoints(hdiutilInfo: Data("junk".utf8), stagedPrefix: staged), [])
    }

    func testVerifyAppBundleReadsUpdatedOnDiskMetadataAfterSwap() throws {
        let executableData = try Data(contentsOf: try XCTUnwrap(Bundle.main.executableURL))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("updater_cache_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        func buildApp(_ name: String, version: String) throws -> URL {
            let app = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            let info: [String: Any] = [
                "CFBundleIdentifier": UpdateVerifier.siphonBundleID,
                "CFBundleExecutable": "Siphon",
                "CFBundleShortVersionString": version,
                "CFBundlePackageType": "APPL"
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
            let bin = app.appendingPathComponent("Contents/MacOS/Siphon")
            try executableData.write(to: bin)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
            return app
        }

        let current = try buildApp("Current.app", version: "1.0.0")
        let staged = try buildApp("Staged.app", version: "2.0.0")

        // Warm Foundation's Bundle cache with v1.0.0 before swapping in v2.0.0 at the same URL.
        let cachedBundle = try XCTUnwrap(Bundle(url: current))
        XCTAssertEqual(cachedBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, "1.0.0")

        try UpdateInstaller.replaceAppBundle(
            currentAppURL: current,
            stagedAppURL: staged,
            allowAdHoc: true,
            expectedVersion: "2.0.0"
        )

        XCTAssertNoThrow(try UpdateVerifier.verifyAppBundle(bundleURL: current, allowAdHoc: true, expectedVersion: "2.0.0"))
        assertRejected(current, expectedVersion: "1.0.0", "Post-swap verification must read on-disk Info.plist rather than cached Bundle")

        let symlinkApp = root.appendingPathComponent("Symlink.app")
        try FileManager.default.createSymbolicLink(at: symlinkApp, withDestinationURL: staged)
        assertRejected(symlinkApp, "Symlinked .app bundle must be rejected")
    }
}

private final class OfflineUpdateURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

private final class HoldingUpdateURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { /* Delegate events are delivered explicitly by the test. */ }
    override func stopLoading() {}
}

private actor UpdateManifestFetchGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func resume() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

struct UpdateErrorLocalizationTests {
    @Test func everyUpdateErrorDescriptionComesFromItsKey() {
        let url = URL(fileURLWithPath: "/tmp/x")
        let cases: [(Error, String)] = [
            (UpdateDownloadError.invalidURL, "update_err_invalid_url"),
            (UpdateDownloadError.downloadFailed("boom"), "update_err_download_failed"),
            (UpdateInstallError.packageNotFound(url), "update_err_package_not_found"),
            (UpdateInstallError.rollbackFailed("boom"), "update_err_rollback_failed"),
            (UpdateVerificationError.codeSignatureInvalid(-67062, "boom"), "update_err_code_signature"),
            (UpdateVerificationError.teamIDMismatch(expected: "A", actual: nil), "update_err_team_id"),
            (ManifestVerificationError.versionMismatch(expected: "1", actual: "2"), "update_err_manifest_version"),
            (ManifestVerificationError.manifestNotFound, "update_err_manifest_missing"),
        ]
        for (error, key) in cases {
            let template = LanguageService.s(key)
            // s() falls back to the key's words, capitalized, when no translation exists.
            #expect(template != key.replacingOccurrences(of: "_", with: " ").capitalized, "missing translation for \(key)")
            #expect(error.localizedDescription.hasPrefix(template.components(separatedBy: "%").first ?? template), "\(key)")
        }
    }
}
