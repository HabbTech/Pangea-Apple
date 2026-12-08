//
//  NodeBackupManagerTests.swift
//  MeshtasticTests
//
//  Copyright(c) Meshtastic 2025.
//

import Testing
import Foundation
import CryptoKit
import SwiftData
@testable import Meshtastic

@Suite("NodeBackupManager Tests")
struct NodeBackupManagerTests {

	// MARK: - Helpers

	/// Creates a temporary directory for test isolation.
	private func makeTempDir() throws -> URL {
		let tmp = FileManager.default.temporaryDirectory
			.appendingPathComponent("NodeBackupTests-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
		return tmp
	}

	/// Creates a fake SQLite database file in the given directory.
	private func createFakeDatabase(at directory: URL, content: String = "fake-sqlite-data") throws -> URL {
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		let sqliteURL = directory.appendingPathComponent("Meshtastic.store")
		try Data(content.utf8).write(to: sqliteURL)
		return sqliteURL
	}

	/// Cleans up temporary directory.
	private func cleanup(_ url: URL) {
		try? FileManager.default.removeItem(at: url)
	}

	private func sha256(_ url: URL) throws -> String {
		CryptoKit.SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
	}

	private func makeContainer(inMemory: Bool = true, storeURL: URL? = nil) throws -> ModelContainer {
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let config: ModelConfiguration
		if let storeURL {
			config = ModelConfiguration(url: storeURL, allowsSave: true)
			return try ModelContainer(
				for: schema,
				migrationPlan: MeshtasticMigrationPlan.self,
				configurations: config
			)
		}

		config = ModelConfiguration(
			"NodeBackupManagerTests-\(UUID().uuidString)",
			schema: schema,
			isStoredInMemoryOnly: inMemory,
			allowsSave: true
		)
		return try ModelContainer(
			for: schema,
			migrationPlan: MeshtasticMigrationPlan.self,
			configurations: config
		)
	}

	private func writeIndex(entry: BackupEntry, to backupDir: URL) throws {
		var index = BackupIndex()
		index.entries[entry.key] = entry
		let indexData = try JSONEncoder().encode(index)
		try indexData.write(to: backupDir.appendingPathComponent("backup-index.json"))
	}

	// MARK: - T010: createBackup Success Case

	@Test("createBackup creates file copy and updates index")
	@MainActor
	func testCreateBackupSuccess() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }

		// Setup: a real store with this radio's record (every copy is checked), and point the
		// manager at it, so the test never touches the live Application Support store other
		// suites open and replace.
		let storeURL = tempDir.appendingPathComponent("ActiveDB/Meshtastic.store")
		try makeStoreWithSecrets(at: storeURL, scratch: tempDir, nodeNum: 12345, marker: "T010")

		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		let manager = NodeBackupManager(baseURL: backupDir, activeStoreURL: storeURL)

		// Act
		let result = await manager.createBackup(forNode: 12345, deviceId: nil, nodeName: "TestNode")

		// Assert — no tolerance for .skipped: the source store is guaranteed to exist now, so a
		// skip is a real failure rather than a test-environment shrug.
		switch result {
		case .success(let entry):
			#expect(entry.nodeNum == 12345)
			#expect(entry.nodeName == "TestNode")
			#expect(entry.fileSize > 0)
			#expect(entry.checksum.count == 64) // SHA-256 hex digest
			#expect(manager.hasBackup(forNode: 12345))
		case .skipped(let reason):
			Issue.record("createBackup skipped with a guaranteed source store: \(reason)")
		case .noBackupFound:
			Issue.record("createBackup should never return .noBackupFound")
		}
	}

	// MARK: - T011: createBackup Overwrite Case

	@Test("createBackup replaces existing backup")
	@MainActor
	func testCreateBackupOverwrite() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }

		let storeURL = tempDir.appendingPathComponent("ActiveDB/Meshtastic.store")
		try makeStoreWithSecrets(at: storeURL, scratch: tempDir, nodeNum: 99999, marker: "T011")
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		let manager = NodeBackupManager(baseURL: backupDir, activeStoreURL: storeURL)

		// First backup — must succeed, or the overwrite below is never actually exercised.
		let result1 = await manager.createBackup(forNode: 99999, deviceId: nil, nodeName: "NodeV1")
		guard case .success = result1 else {
			Issue.record("first backup did not succeed: \(result1)")
			return
		}

		// Second backup (overwrite)
		let result2 = await manager.createBackup(forNode: 99999, deviceId: nil, nodeName: "NodeV2")

		// Exactly one backup for this node, carrying the second name. With a guaranteed source
		// store there is nothing to hedge: both saves succeed or the test should fail.
		let nodeBackups = manager.listBackups().filter { $0.nodeNum == 99999 }
		#expect(nodeBackups.count == 1)
		guard case .success(let entry) = result2 else {
			Issue.record("second backup did not succeed: \(result2)")
			return
		}
		#expect(entry.nodeName == "NodeV2")
	}

	// MARK: - T012: createBackup Failure and Retry

	@Test("createBackup retries once on failure then skips")
	@MainActor
	func testCreateBackupRetryLogic() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }

		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		// A source path that is guaranteed missing, so the failure is deterministic instead of
		// depending on whether the test host happens to have a live store.
		let missingStore = tempDir.appendingPathComponent("Nowhere", isDirectory: true)
			.appendingPathComponent("Meshtastic.store")
		let manager = NodeBackupManager(baseURL: backupDir, activeStoreURL: missingStore)

		let result = await manager.createBackup(forNode: 77777, deviceId: nil, nodeName: "FailNode")

		switch result {
		case .skipped(let reason):
			// In the user's words, not the system's.
			#expect(reason == NodeBackupManager.plainReason(for: nil))
			#expect(!reason.contains("No such file"))
		case .success:
			Issue.record("createBackup succeeded with a missing source store")
		case .noBackupFound:
			Issue.record("createBackup should never return .noBackupFound")
		}
	}

	// MARK: - T016: restoreFromBackup Success Case

	@Test("restoreFromBackup imports entities when valid backup exists")
	@MainActor
	func testRestoreFromBackupSuccess() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }

		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		let nodeNum: Int64 = 55555
		let nodeDirName = "\(nodeNum)"
		let nodeBackupPath = backupDir.appendingPathComponent(nodeDirName, isDirectory: true)
		try FileManager.default.createDirectory(at: nodeBackupPath, withIntermediateDirectories: true)

		let backupStoreURL = nodeBackupPath.appendingPathComponent("Meshtastic.store")
		let backupContainer = try makeContainer(inMemory: false, storeURL: backupStoreURL)
		let backupContext = ModelContext(backupContainer)
		backupContext.autosaveEnabled = false

		let node = NodeInfoEntity()
		node.num = nodeNum
		node.bleName = "Test BLE"
		backupContext.insert(node)

		let user = UserEntity()
		user.num = nodeNum
		user.longName = "RestoredNode"
		user.shortName = "RN"
		user.userNode = node
		backupContext.insert(user)
		try backupContext.save()

		// Compute real checksum
		let data = try Data(contentsOf: backupStoreURL)
		let digest = CryptoKit.SHA256.hash(data: data)
		let checksum = digest.map { String(format: "%02x", $0) }.joined()

		// Manually inject index entry (simulating a previous backup)
		let entry = BackupEntry(
			nodeNum: nodeNum,
			nodeName: "RestoredNode",
			createdAt: .now,
			fileSize: Int64(data.count),
			checksum: checksum,
			backupPath: nodeDirName
		)
		try writeIndex(entry: entry, to: backupDir)

		// Recreate manager to pick up the index
		let manager2 = NodeBackupManager(baseURL: backupDir)
		#expect(manager2.hasBackup(forNode: nodeNum))

		let liveStoreURL = tempDir.appendingPathComponent("Live.store")
		let liveContainer = try makeContainer(inMemory: false, storeURL: liveStoreURL)

		let result = await manager2.restoreFromBackup(forNode: nodeNum, into: liveContainer)
		switch result {
		case .success:
			let liveContext = ModelContext(liveContainer)
			let restoredNodes = try liveContext.fetch(FetchDescriptor<NodeInfoEntity>())
			let restoredUsers = try liveContext.fetch(FetchDescriptor<UserEntity>())
			#expect(restoredNodes.count == 1)
			#expect(restoredNodes.first?.num == nodeNum)
			#expect(restoredUsers.count == 1)
			#expect(restoredUsers.first?.longName == "RestoredNode")
		case .skipped(let reason):
			Issue.record("Expected restoreFromBackup to succeed, got skipped: \(reason)")
		case .noBackupFound:
			Issue.record("Should have found the backup we just created")
		}
	}

	// MARK: - T017: restoreFromBackup Checksum Mismatch

	@Test("restoreFromBackup detects corrupt backup via checksum mismatch")
	@MainActor
	func testRestoreFromBackupChecksumMismatch() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }

		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)

		// Create backup file with wrong checksum in index
		let nodeNum: Int64 = 44444
		let nodeDirName = "\(nodeNum)"
		let nodeBackupPath = backupDir.appendingPathComponent(nodeDirName, isDirectory: true)
		try FileManager.default.createDirectory(at: nodeBackupPath, withIntermediateDirectories: true)

		let sqliteFile = nodeBackupPath.appendingPathComponent("Meshtastic.store")
		try Data("some data".utf8).write(to: sqliteFile)

		// Write index with intentionally wrong checksum
		let entry = BackupEntry(
			nodeNum: nodeNum,
			nodeName: "CorruptNode",
			createdAt: .now,
			fileSize: 9,
			checksum: "0000000000000000000000000000000000000000000000000000000000000000",
			backupPath: nodeDirName
		)
		try writeIndex(entry: entry, to: backupDir)

		let manager = NodeBackupManager(baseURL: backupDir)
		let liveContainer = try makeContainer()
		let result = await manager.restoreFromBackup(forNode: nodeNum, into: liveContainer)

		// Should skip due to checksum mismatch and set the corrupt backup aside (T028)
		switch result {
		case .skipped(let reason):
			#expect(reason.contains("couldn't be read"))
			#expect(!manager.hasBackup(forNode: nodeNum))
		case .noBackupFound:
			Issue.record("Checksum mismatch should report a skipped restore before removing the backup entry")
		case .success:
			Issue.record("Should not succeed with mismatched checksum")
		}
	}

	// MARK: - T018: restoreFromBackup No Backup Exists

	@Test("restoreFromBackup returns .noBackupFound when no backup exists")
	@MainActor
	func testRestoreFromBackupNoBackupFound() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }

		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		let manager = NodeBackupManager(baseURL: backupDir)
		let liveContainer = try makeContainer()

		let result = await manager.restoreFromBackup(forNode: 11111, into: liveContainer)

		switch result {
		case .noBackupFound:
			break // Expected
		default:
			Issue.record("Expected .noBackupFound, got \(result)")
		}
	}

	// MARK: - T032: Non-blocking UI (SC-004)

	@Test("Backup operations do not execute on main thread for file I/O")
	@MainActor
	func testBackupDoesNotBlockMainThread() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }

		let storeURL = tempDir.appendingPathComponent("ActiveDB/Meshtastic.store")
		try makeStoreWithSecrets(at: storeURL, scratch: tempDir, nodeNum: 88888, marker: "T032")
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		let manager = NodeBackupManager(baseURL: backupDir, activeStoreURL: storeURL)

		// The manager is @MainActor-isolated, but file I/O runs via Task.detached
		// We verify that calling createBackup is async (doesn't synchronously block)
		let startTime = Date()
		_ = await manager.createBackup(forNode: 88888, deviceId: nil, nodeName: "AsyncTest")
		let elapsed = Date().timeIntervalSince(startTime)

		// The operation should complete quickly (< 5s per SC-001)
		// and not hang (which would indicate main thread blocking)
		#expect(elapsed < 5.0)
	}

	// MARK: - Additional: Delete and List

	@Test("deleteBackup removes backup and frees storage")
	@MainActor
	func testDeleteBackup() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }

		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)

		// Create a backup file manually
		let nodeNum: Int64 = 33333
		let nodeDirName = "\(nodeNum)"
		let nodeBackupPath = backupDir.appendingPathComponent(nodeDirName, isDirectory: true)
		try FileManager.default.createDirectory(at: nodeBackupPath, withIntermediateDirectories: true)
		let sqliteFile = nodeBackupPath.appendingPathComponent("Meshtastic.store")
		try Data("data".utf8).write(to: sqliteFile)

		// Write index
		let entry = BackupEntry(nodeNum: nodeNum, nodeName: "DeleteMe", createdAt: .now, fileSize: 4, checksum: "abc", backupPath: nodeDirName)
		var index = BackupIndex()
		index.entries[entry.key] = entry
		let indexData = try JSONEncoder().encode(index)
		try indexData.write(to: backupDir.appendingPathComponent("backup-index.json"))

		let manager = NodeBackupManager(baseURL: backupDir)
		#expect(manager.hasBackup(forNode: nodeNum))

		let deleted = manager.deleteBackup(forKey: BackupKey.forNode(nodeNum))
		#expect(deleted)
		#expect(!manager.hasBackup(forNode: nodeNum))
	}

	@Test("listBackups returns entries sorted by most recent first")
	@MainActor
	func testListBackups() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }

		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)

		// Create index with multiple entries
		var index = BackupIndex()
		index.entries[BackupKey.forNode(1)] = BackupEntry(nodeNum: 1, deviceId: nil, nodeName: "Old", createdAt: Date(timeIntervalSince1970: 1000), fileSize: 100, checksum: "aaa", backupPath: "1")
		index.entries[BackupKey.forNode(2)] = BackupEntry(nodeNum: 2, deviceId: nil, nodeName: "New", createdAt: Date(timeIntervalSince1970: 2000), fileSize: 200, checksum: "bbb", backupPath: "2")
		index.entries[BackupKey.forNode(3)] = BackupEntry(nodeNum: 3, deviceId: nil, nodeName: "Mid", createdAt: Date(timeIntervalSince1970: 1500), fileSize: 150, checksum: "ccc", backupPath: "3")

		// Create directories so validation doesn't remove them
		for n in 1...3 {
			let dir = backupDir.appendingPathComponent("\(n)", isDirectory: true)
			try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
			try Data("data".utf8).write(to: dir.appendingPathComponent("Meshtastic.store"))
		}

		let indexData = try JSONEncoder().encode(index)
		try indexData.write(to: backupDir.appendingPathComponent("backup-index.json"))

		let manager = NodeBackupManager(baseURL: backupDir)
		let backups = manager.listBackups()

		#expect(backups.count == 3)
		#expect(backups[0].nodeNum == 2) // Most recent
		#expect(backups[1].nodeNum == 3) // Middle
		#expect(backups[2].nodeNum == 1) // Oldest
	}

	@Test("totalBackupSize sums all entries")
	@MainActor
	func testTotalBackupSize() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }

		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)

		var index = BackupIndex()
		index.entries[BackupKey.forNode(1)] = BackupEntry(nodeNum: 1, deviceId: nil, nodeName: "A", createdAt: .now, fileSize: 1000, checksum: "a", backupPath: "1")
		index.entries[BackupKey.forNode(2)] = BackupEntry(nodeNum: 2, deviceId: nil, nodeName: "B", createdAt: .now, fileSize: 2000, checksum: "b", backupPath: "2")

		// Create directories so validation doesn't remove them
		for n in 1...2 {
			let dir = backupDir.appendingPathComponent("\(n)", isDirectory: true)
			try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
			try Data("data".utf8).write(to: dir.appendingPathComponent("Meshtastic.store"))
		}

		let indexData = try JSONEncoder().encode(index)
		try indexData.write(to: backupDir.appendingPathComponent("backup-index.json"))

		let manager = NodeBackupManager(baseURL: backupDir)
		#expect(manager.totalBackupSize == 3000)
	}

	// MARK: - Backup location resolution / migration (out of the Files-visible Documents folder)

	private func isExcludedFromBackup(_ url: URL) throws -> Bool {
		try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
	}

	@Test("Fresh install resolves to Application Support, in device backups")
	func resolveLocationFreshInstall() throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let documents = tempDir.appendingPathComponent("Documents", isDirectory: true)
		let appSupport = tempDir.appendingPathComponent("AppSupport", isDirectory: true)

		let resolved = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)

		#expect(resolved == appSupport.appendingPathComponent("NodeBackups", isDirectory: true))
		#expect(FileManager.default.fileExists(atPath: resolved.path))
		#expect(try !isExcludedFromBackup(resolved), "the only copy of another radio's chats comes across to a new phone")
		#expect(!FileManager.default.fileExists(atPath: documents.appendingPathComponent("NodeBackups").path), "nothing is made in Documents")
	}

	@Test("Backups in Documents move wholesale into Application Support, index and all")
	@MainActor
	func resolveLocationMigratesOutOfDocuments() throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let documents = tempDir.appendingPathComponent("Documents", isDirectory: true)
		let appSupport = tempDir.appendingPathComponent("AppSupport", isDirectory: true)
		// Seed the Documents folder with a node backup + index, as the 2.7.24-based releases did.
		let visible = documents.appendingPathComponent("NodeBackups", isDirectory: true)
		let nodeDir = visible.appendingPathComponent("1234", isDirectory: true)
		try FileManager.default.createDirectory(at: nodeDir, withIntermediateDirectories: true)
		try Data("visible-backup".utf8).write(to: nodeDir.appendingPathComponent("Meshtastic.store"))
		let entry = BackupEntry(nodeNum: 1234, nodeName: "Old", createdAt: .now, fileSize: 14, checksum: "abc", backupPath: "1234")
		try writeIndex(entry: entry, to: visible)

		let resolved = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)

		let expected = appSupport.appendingPathComponent("NodeBackups", isDirectory: true)
		#expect(resolved == expected)
		#expect(try Data(contentsOf: expected.appendingPathComponent("1234/Meshtastic.store")) == Data("visible-backup".utf8))
		#expect(!FileManager.default.fileExists(atPath: visible.path), "no copy is left in Documents")
		#expect(try !isExcludedFromBackup(expected))
		// The manager reads the moved index as it was.
		let manager = NodeBackupManager(baseURL: resolved)
		#expect(manager.listBackups().map(\.nodeNum) == [1234])
		#expect(manager.hasBackup(forNode: 1234))

		// Done once: the next launch finds nothing to move and keeps the backups.
		let again = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)
		#expect(again == expected)
		#expect(FileManager.default.fileExists(atPath: expected.appendingPathComponent("1234/Meshtastic.store").path))
	}

	@Test("A stale Application Support folder with nothing in it is replaced by the Documents one; anything in it stays")
	func resolveLocationStaleFolderWithoutBackups() throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let documents = tempDir.appendingPathComponent("Documents", isDirectory: true)
		let appSupport = tempDir.appendingPathComponent("AppSupport", isDirectory: true)
		let visible = documents.appendingPathComponent("NodeBackups", isDirectory: true)
		let stale = appSupport.appendingPathComponent("NodeBackups", isDirectory: true)
		try FileManager.default.createDirectory(at: visible.appendingPathComponent("5678"), withIntermediateDirectories: true)
		try Data("current".utf8).write(to: visible.appendingPathComponent("5678/Meshtastic.store"))
		// Empty folders and an index with nothing in it: nothing worth keeping.
		try FileManager.default.createDirectory(at: stale.appendingPathComponent("node-1"), withIntermediateDirectories: true)
		try writeIndex(entries: [], to: stale)

		var resolved = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)

		#expect(resolved == stale)
		#expect(try Data(contentsOf: stale.appendingPathComponent("5678/Meshtastic.store")) == Data("current".utf8))
		#expect(!FileManager.default.fileExists(atPath: stale.appendingPathComponent("node-1").path))
		#expect(!FileManager.default.fileExists(atPath: visible.path))

		// A file that isn't ours in the folder here: it isn't removed for the one in Documents.
		try Data("stale".utf8).write(to: stale.appendingPathComponent("orphan.store"))
		try FileManager.default.createDirectory(at: visible.appendingPathComponent("9999"), withIntermediateDirectories: true)
		try Data("another".utf8).write(to: visible.appendingPathComponent("9999/Meshtastic.store"))
		resolved = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)

		#expect(resolved == stale)
		#expect(try Data(contentsOf: stale.appendingPathComponent("orphan.store")) == Data("stale".utf8))
		#expect(try Data(contentsOf: stale.appendingPathComponent("9999/Meshtastic.store")) == Data("another".utf8), "the backup still comes across")
		#expect(!FileManager.default.fileExists(atPath: visible.path))
	}

	/// A NodeBackups folder turning up in Documents after the move (a copy put back through Files,
	/// or one made by hand) used to replace every current backup. Now what's missing here comes in
	/// as it is, a copy of a backup here comes in beside it, kept aside, and nothing is deleted on
	/// either side. Nothing is left in Documents to come back once a backup here is deleted.
	@Test("A NodeBackups folder that turns up in Documents never replaces the current backups")
	@MainActor
	func resolveLocationKeepsCurrentBackups() throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let documents = tempDir.appendingPathComponent("Documents", isDirectory: true)
		let appSupport = tempDir.appendingPathComponent("AppSupport", isDirectory: true)
		let current = appSupport.appendingPathComponent("NodeBackups", isDirectory: true)
		let currentStore = try createFakeDatabase(at: current.appendingPathComponent("node-5678", isDirectory: true), content: "current")
		let entry = BackupEntry(nodeNum: 5678, nodeName: "Current", createdAt: .now, fileSize: 7,
								checksum: try sha256(currentStore), backupPath: "node-5678")
		try writeIndex(entry: entry, to: current)
		let visible = documents.appendingPathComponent("NodeBackups", isDirectory: true)
		try FileManager.default.createDirectory(at: visible, withIntermediateDirectories: true)

		// An empty one is enough.
		var resolved = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)
		#expect(resolved == current)
		#expect(try Data(contentsOf: currentStore) == Data("current".utf8))
		#expect(NodeBackupManager(baseURL: resolved).listBackups().map(\.nodeNum) == [5678])

		// One with an older copy of the same radio, and a radio this phone has no backup of.
		_ = try createFakeDatabase(at: visible.appendingPathComponent("node-5678", isDirectory: true), content: "older")
		_ = try createFakeDatabase(at: visible.appendingPathComponent("node-1111", isDirectory: true), content: "only-in-files")
		resolved = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)

		#expect(resolved == current)
		#expect(try Data(contentsOf: currentStore) == Data("current".utf8), "the backup in use stays")
		#expect(try Data(contentsOf: current.appendingPathComponent("node-1111/Meshtastic.store")) == Data("only-in-files".utf8))
		let kept = try #require(try FileManager.default.contentsOfDirectory(atPath: current.path).first { $0.hasPrefix(BackupKey.keptPrefix) })
		#expect(try Data(contentsOf: current.appendingPathComponent("\(kept)/Meshtastic.store")) == Data("older".utf8), "and nothing of theirs is deleted")
		#expect(!FileManager.default.fileExists(atPath: visible.path))
	}

	@Test("A user file named NodeBackups in Documents is left alone")
	func resolveLocationIgnoresAUserFile() throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let documents = tempDir.appendingPathComponent("Documents", isDirectory: true)
		let appSupport = tempDir.appendingPathComponent("AppSupport", isDirectory: true)
		try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
		// Documents is user-writable: someone saved a FILE with the folder's name.
		let squatter = documents.appendingPathComponent("NodeBackups")
		try Data("not a folder".utf8).write(to: squatter)
		let backups = appSupport.appendingPathComponent("NodeBackups", isDirectory: true)
		let nodeDir = backups.appendingPathComponent("5678", isDirectory: true)
		try FileManager.default.createDirectory(at: nodeDir, withIntermediateDirectories: true)
		try Data("precious-backup".utf8).write(to: nodeDir.appendingPathComponent("Meshtastic.store"))

		let resolved = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)

		#expect(resolved == backups)
		#expect(try Data(contentsOf: squatter) == Data("not a folder".utf8))
		#expect(try Data(contentsOf: nodeDir.appendingPathComponent("Meshtastic.store")) == Data("precious-backup".utf8))
	}

	/// A real store with this radio's record and its secrets in their columns, as a store from
	/// before they moved to the Keychain has them. Saved a few times, so the WAL holds copies too.
	/// Made in `scratch` and copied to `storeURL` with its WAL, as a backup copies the live store,
	/// so nothing has the copy open.
	@MainActor
	private func makeStoreWithSecrets(at storeURL: URL, scratch: URL, nodeNum: Int64, deviceId: Data? = nil, marker: String) throws {
		let fm = FileManager.default
		let made = scratch.appendingPathComponent("Made-\(UUID().uuidString)/Meshtastic.store")
		try fm.createDirectory(at: made.deletingLastPathComponent(), withIntermediateDirectories: true)
		try fillStoreWithSecrets(at: made, nodeNum: nodeNum, deviceId: deviceId, marker: marker)
		try fm.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
		for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: made.path + suffix) {
			try fm.copyItem(atPath: made.path + suffix, toPath: storeURL.path + suffix)
		}
	}

	@MainActor
	private func fillStoreWithSecrets(at storeURL: URL, nodeNum: Int64, deviceId: Data?, marker: String) throws {
		let container = try makeContainer(inMemory: false, storeURL: storeURL)
		let context = ModelContext(container)
		context.autosaveEnabled = false
		let myInfo = MyInfoEntity()
		myInfo.myNodeNum = nodeNum
		myInfo.deviceId = deviceId
		context.insert(myInfo)
		let node = NodeInfoEntity()
		node.num = nodeNum
		context.insert(node)
		let security = SecurityConfigEntity()
		security.privateKey = Data("\(marker)-PRIVATE-KEY".utf8)
		security.publicKey = Data(repeating: 0x5B, count: 32)
		node.securityConfig = security
		let network = NetworkConfigEntity()
		network.wifiPsk = "\(marker)-WIFI"
		node.networkConfig = network
		let mqtt = MQTTConfigEntity()
		mqtt.password = "\(marker)-MQTT"
		node.mqttConfig = mqtt
		try context.save()
		for hour in 1...3 {
			node.lastHeard = Date(timeIntervalSince1970: 1_800_000_000 + Double(hour) * 3600)
			try context.save()
		}
	}

	/// Whether any of a backup's files holds the text.
	private func backupHolds(_ text: String, in folder: URL) -> Bool {
		["Meshtastic.store", "Meshtastic.store-wal", "Meshtastic.store-shm"].contains { name in
			((try? Data(contentsOf: folder.appendingPathComponent(name))) ?? Data()).range(of: Data(text.utf8)) != nil
		}
	}

	/// Backups go into iCloud and computer backups again: after Pair a Different Radio one is the
	/// only copy of the other radio's chats. The radio secrets don't go with them.
	@Test("A new backup is in device backups, as one file without the radio secrets")
	@MainActor
	func newBackupHasNoSecrets() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let resolved = NodeBackupManager.resolveBackupBaseURL(
			documents: tempDir.appendingPathComponent("Documents", isDirectory: true),
			appSupport: tempDir.appendingPathComponent("AppSupport", isDirectory: true)
		)
		let sourceStore = tempDir.appendingPathComponent("Live/Meshtastic.store")
		try makeStoreWithSecrets(at: sourceStore, scratch: tempDir, nodeNum: 4321, marker: "LIVE-7f3a")
		let manager = NodeBackupManager(baseURL: resolved, activeStoreURL: sourceStore)

		let result = await manager.createBackup(forNode: 4321, deviceId: nil, nodeName: "Radio")
		await manager.waitForMaintenance()

		guard case .success(let created) = result else {
			Issue.record("createBackup didn't succeed: \(result)")
			return
		}
		let entry = try #require(manager.listBackups().first { $0.key == created.key })
		let folder = resolved.appendingPathComponent(entry.backupPath, isDirectory: true)
		let store = folder.appendingPathComponent("Meshtastic.store")
		#expect(store.path.hasPrefix(tempDir.appendingPathComponent("AppSupport").path))
		#expect(try !isExcludedFromBackup(resolved))
		#expect(try !isExcludedFromBackup(folder))
		for secret in ["LIVE-7f3a-PRIVATE-KEY", "LIVE-7f3a-WIFI", "LIVE-7f3a-MQTT"] {
			#expect(!backupHolds(secret, in: folder), "\(secret) isn't in the copy")
		}
		#expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Meshtastic.store-wal").path))
		#expect(entry.secretsCleared == true)
		#expect(entry.checksum == (try sha256(store)), "the index follows the rebuilt file")
		#expect(backupHolds("LIVE-7f3a-PRIVATE-KEY", in: sourceStore.deletingLastPathComponent()), "the live store is left alone")

		// And it still restores.
		let restored = await manager.restoreFromBackup(forNode: 4321, into: try makeContainer())
		guard case .success = restored else {
			Issue.record("restore after the rebuild failed: \(restored)")
			return
		}
	}

	/// Backups taken before the secrets were taken out of copies are rebuilt the first time
	/// the index is opened, and their entries follow.
	@Test("An older backup still holding the radio secrets is rebuilt without them")
	@MainActor
	func olderBackupIsCleaned() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		let folder = backupDir.appendingPathComponent("node-2468", isDirectory: true)
		let store = folder.appendingPathComponent("Meshtastic.store")
		try makeStoreWithSecrets(at: store, scratch: tempDir, nodeNum: 2468, marker: "OLD-91c2")
		let entry = BackupEntry(nodeNum: 2468, nodeName: "Old", createdAt: .now, fileSize: 1,
								checksum: try sha256(store), backupPath: "node-2468")
		try writeIndex(entry: entry, to: backupDir)
		#expect(backupHolds("OLD-91c2-PRIVATE-KEY", in: folder))

		let manager = NodeBackupManager(baseURL: backupDir)
		await manager.waitForMaintenance()

		#expect(!backupHolds("OLD-91c2-PRIVATE-KEY", in: folder))
		#expect(!backupHolds("OLD-91c2-WIFI", in: folder))
		#expect(!backupHolds("OLD-91c2-MQTT", in: folder))
		let cleaned = try #require(manager.listBackups().first)
		#expect(cleaned.secretsCleared == true)
		#expect(cleaned.checksum == (try sha256(store)))
		// Saved: the next launch doesn't do it again.
		#expect(NodeBackupManager(baseURL: backupDir).listBackups().first?.secretsCleared == true)
	}

	// MARK: - An index that can't be read

	/// Before the first unlock after a restart the index and the live store are both shut, while
	/// folders can still be listed and deleted. The backups the index lists used to look like
	/// strays then, and were deleted.
	@Test("A locked index leaves every backup alone until it can be read")
	@MainActor
	func lockedIndexLeavesBackupsAlone() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let fm = FileManager.default
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		let store = try createFakeDatabase(at: backupDir.appendingPathComponent("node-4242", isDirectory: true), content: "precious")
		let entry = BackupEntry(nodeNum: 4242, nodeName: "Radio", createdAt: .now, fileSize: 8,
								checksum: try sha256(store), backupPath: "node-4242")
		try writeIndex(entry: entry, to: backupDir)
		let indexURL = backupDir.appendingPathComponent("backup-index.json")
		let indexBytes = try Data(contentsOf: indexURL)
		let liveStore = try createFakeDatabase(at: tempDir.appendingPathComponent("Live", isDirectory: true))
		// Shut, as data protection shuts them.
		try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: indexURL.path)
		try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: liveStore.path)
		defer {
			try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: indexURL.path)
			try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: liveStore.path)
		}
		try #require((try? Data(contentsOf: indexURL)) == nil, "the test can only shut the file when not run as root")

		let manager = NodeBackupManager(baseURL: backupDir, activeStoreURL: liveStore)
		#expect(manager.listBackups().isEmpty)
		#expect(!manager.hasBackup(forNode: 4242))
		guard case .skipped = await manager.createBackup(forNode: 4242, deviceId: nil, nodeName: "Radio") else {
			Issue.record("a backup was made while the index was locked")
			return
		}
		await manager.waitForMaintenance()
		#expect(try Data(contentsOf: store) == Data("precious".utf8), "the backup is still there")

		// Unlocked: the same manager reads it, and nothing was written over it meanwhile.
		try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: indexURL.path)
		try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: liveStore.path)
		#expect(try Data(contentsOf: indexURL) == indexBytes)
		#expect(manager.listBackups().map(\.nodeNum) == [4242])
		#expect(fm.fileExists(atPath: store.path))
	}

	/// An index this build can't read, with the live store open (so not a locked phone): damaged,
	/// or written by another version. It's kept, and every backup is listed again from its folder.
	@Test("An index that can't be decoded is kept, and its backups are listed again")
	@MainActor
	func undecodableIndexBackupsAreListedAgain() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		let byNumber = backupDir.appendingPathComponent("node-4242/Meshtastic.store")
		try makeStoreWithSecrets(at: byNumber, scratch: tempDir, nodeNum: 4242, marker: "A")
		let deviceId = Data((0..<16).map { UInt8($0 * 7) })
		let deviceKey = try #require(BackupKey.forDevice(deviceId))
		let byDevice = backupDir.appendingPathComponent("\(deviceKey)/Meshtastic.store")
		try makeStoreWithSecrets(at: byDevice, scratch: tempDir, nodeNum: 5151, deviceId: deviceId, marker: "B")
		try Data("{}garbage".utf8).write(to: backupDir.appendingPathComponent("backup-index.json"))

		let manager = NodeBackupManager(baseURL: backupDir, activeStoreURL: try createFakeDatabase(at: tempDir.appendingPathComponent("Live", isDirectory: true)))
		await manager.waitForMaintenance()

		#expect(FileManager.default.fileExists(atPath: byNumber.path))
		#expect(FileManager.default.fileExists(atPath: byDevice.path))
		let names = try FileManager.default.contentsOfDirectory(atPath: backupDir.path)
		#expect(names.contains { $0.hasPrefix("backup-index.unreadable-") }, "the old index is kept")
		let listed = manager.listBackups()
		#expect(Set(listed.map(\.nodeNum)) == [4242, 5151])
		#expect(listed.first { $0.nodeNum == 5151 }?.deviceId == deviceKey, "the node number read from the copy itself")
		#expect(listed.allSatisfy { $0.secretsCleared == true })

		// Restorable, and listed on the next launch too.
		let restored = await manager.restoreFromBackup(forNode: 5151, into: try makeContainer())
		guard case .success = restored else {
			Issue.record("a backup listed again didn't restore: \(restored)")
			return
		}
		#expect(Set(NodeBackupManager(baseURL: backupDir).listBackups().map(\.nodeNum)) == [4242, 5151])
	}

	/// The index is there and reads fine but doesn't list a folder: a backup that stopped before
	/// its entry was saved. It's listed, not deleted. One of ours with no store in it goes.
	@Test("A backup folder the index doesn't list is listed, not deleted")
	@MainActor
	func unlistedBackupIsListed() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		try writeIndex(entries: [], to: backupDir)
		let store = try createFakeDatabase(at: backupDir.appendingPathComponent("node-7777", isDirectory: true), content: "unlisted")
		let empty = backupDir.appendingPathComponent("node-8888", isDirectory: true)
		try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
		let notOurs = backupDir.appendingPathComponent("notes", isDirectory: true)
		try FileManager.default.createDirectory(at: notOurs, withIntermediateDirectories: true)

		let manager = NodeBackupManager(baseURL: backupDir)
		await manager.waitForMaintenance()

		#expect(manager.listBackups().map(\.nodeNum) == [7777])
		#expect(manager.listBackups().first?.checksum == (try sha256(store)))
		#expect(try Data(contentsOf: store) == Data("unlisted".utf8))
		#expect(!FileManager.default.fileExists(atPath: empty.path))
		#expect(FileManager.default.fileExists(atPath: notOurs.path))
	}

	// MARK: - Keying backups by device id

	private func makeBackup(
		in backupDir: URL,
		dirName: String,
		nodeNum: Int64,
		peripheralId: String?,
		createdAt: Date,
		makeContainer: (URL) throws -> ModelContainer
	) throws -> BackupEntry {
		let dir = backupDir.appendingPathComponent(dirName, isDirectory: true)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

		let storeURL = dir.appendingPathComponent("Meshtastic.store")
		let container = try makeContainer(storeURL)
		let context = ModelContext(container)
		context.autosaveEnabled = false
		let myInfo = MyInfoEntity()
		myInfo.myNodeNum = nodeNum
		myInfo.peripheralId = peripheralId
		context.insert(myInfo)
		try context.save()

		let data = try Data(contentsOf: storeURL)
		return BackupEntry(
			nodeNum: nodeNum,
			deviceId: nil,
			nodeName: "Node \(nodeNum)",
			createdAt: createdAt,
			fileSize: Int64(data.count),
			checksum: "unused",
			backupPath: dirName
		)
	}

	private func writeIndex(entries: [BackupEntry], to backupDir: URL) throws {
		try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
		var index = BackupIndex()
		for entry in entries {
			index.entries[entry.key] = entry
		}
		let data = try JSONEncoder().encode(index)
		try data.write(to: backupDir.appendingPathComponent("backup-index.json"))
	}

	@Test("BackupKey uses the device id when there is one and the node number otherwise")
	func testBackupKeyDerivation() {
		#expect(BackupKey.forDevice(Data([0x18, 0xF0, 0x62])) == "18f062")
		#expect(BackupKey.forDevice(Data()) == nil)
		#expect(BackupKey.forDevice(nil) == nil)
		#expect(BackupKey.forNode(1_373_366_617) == "node-1373366617")
		#expect(BackupKey.isNodeNumberKey("node-1373366617"))
		#expect(!BackupKey.isNodeNumberKey("18f062fc2c5525e37635701f8442a5a4"))
	}

	@Test("a version 1 index decodes to node-number keys without touching any files")
	func testVersionOneIndexDecodes() throws {
		// Version 1 keyed by Int64, which Swift encodes as a flat [key, value] array rather than an
		// object, so this is the shape the decoder has to recognize.
		let json = """
		{"version":1,"lastModified":768000000,"entries":[1373366617,{"nodeNum":1373366617,\
		"nodeName":"cebc","createdAt":768000000,"fileSize":120,"checksum":"abc","backupPath":"1373366617"}]}
		"""
		let index = try JSONDecoder().decode(BackupIndex.self, from: Data(json.utf8))

		#expect(index.version == BackupIndex.currentVersion)
		#expect(index.entries.count == 1)
		#expect(index.entries["node-1373366617"]?.nodeNum == 1_373_366_617)
		#expect(index.entries["node-1373366617"]?.deviceId == nil)
	}

	@Test("adopting a radio re-keys the backup filed under its current node number")
	@MainActor
	func testAdoptRekeysByNodeNum() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)

		let entry = try makeBackup(
			in: backupDir, dirName: "node-4242", nodeNum: 4242, peripheralId: "PERIPHERAL-A",
			createdAt: .now, makeContainer: { try makeContainer(inMemory: false, storeURL: $0) }
		)
		try writeIndex(entries: [entry], to: backupDir)

		let manager = NodeBackupManager(baseURL: backupDir)
		let deviceId = Data([0xAB, 0xCD])
		await manager.adoptLegacyBackups(deviceId: deviceId, nodeNum: 4242, peripheralId: "PERIPHERAL-A")

		let backups = manager.listBackups()
		#expect(backups.count == 1)
		#expect(backups.first?.deviceId == "abcd")
		#expect(backups.first?.backupPath == "abcd")
		#expect(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("abcd").path))
		#expect(!FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("node-4242").path))
	}

	@Test("adopting a renumbered radio re-keys the newest backup and leaves the rest, none proven held")
	@MainActor
	func testAdoptCollapsesRenumberDuplicates() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)

		// One radio, three node numbers — what a pair of 2.8 upgrades leaves behind. Only the last is
		// findable by the number the radio reports now; the others are found by peripheral id.
		let old = try makeBackup(
			in: backupDir, dirName: "node-1373366617", nodeNum: 1_373_366_617, peripheralId: "PERIPHERAL-A",
			createdAt: Date(timeIntervalSince1970: 1000), makeContainer: { try makeContainer(inMemory: false, storeURL: $0) }
		)
		let middle = try makeBackup(
			in: backupDir, dirName: "node-1658900156", nodeNum: 1_658_900_156, peripheralId: "PERIPHERAL-A",
			createdAt: Date(timeIntervalSince1970: 2000), makeContainer: { try makeContainer(inMemory: false, storeURL: $0) }
		)
		let newest = try makeBackup(
			in: backupDir, dirName: "node-3177266887", nodeNum: 3_177_266_887, peripheralId: "PERIPHERAL-A",
			createdAt: Date(timeIntervalSince1970: 3000), makeContainer: { try makeContainer(inMemory: false, storeURL: $0) }
		)
		// A different radio, which must be left alone.
		let other = try makeBackup(
			in: backupDir, dirName: "node-999", nodeNum: 999, peripheralId: "PERIPHERAL-B",
			createdAt: Date(timeIntervalSince1970: 4000), makeContainer: { try makeContainer(inMemory: false, storeURL: $0) }
		)
		try writeIndex(entries: [old, middle, newest, other], to: backupDir)

		let manager = NodeBackupManager(baseURL: backupDir)
		await manager.adoptLegacyBackups(
			deviceId: Data([0x18, 0xF0]), nodeNum: 3_177_266_887, peripheralId: "PERIPHERAL-A"
		)

		let backups = manager.listBackups()
		let adopted = backups.first { $0.deviceId == "18f0" }
		#expect(adopted?.nodeNum == 3_177_266_887)
		#expect(adopted?.createdAt == Date(timeIntervalSince1970: 3000))

		// The copies from earlier numbers stay: nothing proves the newest holds everything in
		// them (they come from before runs were recorded), and a date alone never deletes a copy.
		let fm = FileManager.default
		#expect(fm.fileExists(atPath: backupDir.appendingPathComponent("18f0").path))
		#expect(fm.fileExists(atPath: backupDir.appendingPathComponent("node-1373366617").path))
		#expect(fm.fileExists(atPath: backupDir.appendingPathComponent("node-1658900156").path))
		#expect(!fm.fileExists(atPath: backupDir.appendingPathComponent("node-3177266887").path))
		#expect(backups.count == 4)
		// The other radio is untouched and still keyed by node number.
		#expect(fm.fileExists(atPath: backupDir.appendingPathComponent("node-999").path))
		#expect(backups.contains { $0.nodeNum == 999 && $0.deviceId == nil })
	}

	@Test("a radio reporting no device id is left keyed by node number")
	@MainActor
	func testAdoptIgnoresRadioWithoutDeviceId() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)

		let entry = try makeBackup(
			in: backupDir, dirName: "node-4242", nodeNum: 4242, peripheralId: "PERIPHERAL-A",
			createdAt: .now, makeContainer: { try makeContainer(inMemory: false, storeURL: $0) }
		)
		try writeIndex(entries: [entry], to: backupDir)

		let manager = NodeBackupManager(baseURL: backupDir)
		await manager.adoptLegacyBackups(deviceId: Data(), nodeNum: 4242, peripheralId: "PERIPHERAL-A")

		#expect(manager.listBackups().first?.deviceId == nil)
		#expect(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("node-4242").path))
	}

	@Test("re-keyed directories survive the orphan sweep")
	@MainActor
	func testRekeyedDirectorySurvivesSweep() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)

		let entry = try makeBackup(
			in: backupDir, dirName: "node-4242", nodeNum: 4242, peripheralId: "PERIPHERAL-A",
			createdAt: .now, makeContainer: { try makeContainer(inMemory: false, storeURL: $0) }
		)
		try writeIndex(entries: [entry], to: backupDir)

		let manager = NodeBackupManager(baseURL: backupDir)
		await manager.adoptLegacyBackups(deviceId: Data([0xAB, 0xCD]), nodeNum: 4242, peripheralId: "PERIPHERAL-A")

		// The sweep used to parse directory names as node numbers, which would have deleted this one.
		let reopened = NodeBackupManager(baseURL: backupDir)
		#expect(reopened.listBackups().count == 1)
		#expect(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("abcd").path))
	}


	// MARK: - Review fixes

	@Test("a node- key needs a real node number, so user folders are not swept")
	func testNodeKeyRequiresNumber() {
		#expect(BackupKey.isNodeNumberKey("node-1373366617"))
		// The backup folder shows up in Files, so anything can land in it.
		#expect(!BackupKey.isNodeNumberKey("node-notes"))
		#expect(!BackupKey.isNodeNumberKey("node-"))
		#expect(!BackupKey.isNodeNumberKey("notes"))
	}

	@Test("a recorded backup path has to be a plain folder name")
	func testBackupPathMustBePlain() {
		// backup-index.json is user-writable, so a hand-edited path could walk out of the folder.
		#expect(NodeBackupManager.isPlainBackupPath("18f062fc2c5525e37635701f8442a5a4"))
		#expect(NodeBackupManager.isPlainBackupPath("node-1373366617"))
		#expect(!NodeBackupManager.isPlainBackupPath(".."))
		#expect(!NodeBackupManager.isPlainBackupPath("."))
		#expect(!NodeBackupManager.isPlainBackupPath(""))
		#expect(!NodeBackupManager.isPlainBackupPath("../../Library/Application Support"))
		#expect(!NodeBackupManager.isPlainBackupPath("/tmp/elsewhere"))
		#expect(!NodeBackupManager.isPlainBackupPath("nested/path"))
	}

	@Test("a backup with no device id joins the one already keyed by device")
	@MainActor
	func testBackupReusesKnownDeviceId() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)
		let storeURL = tempDir.appendingPathComponent("ActiveDB/Meshtastic.store")
		try makeStoreWithSecrets(at: storeURL, scratch: tempDir, nodeNum: 4242, deviceId: Data([0xAB, 0xCD]), marker: "REUSE")

		let manager = NodeBackupManager(baseURL: backupDir, activeStoreURL: storeURL)
		_ = await manager.createBackup(forNode: 4242, deviceId: Data([0xAB, 0xCD]), nodeName: "First")

		// The caller resolves the device id from the store, which can come back nil part way through
		// a connect or a radio switch. The copy's own record says which radio it is, so that must
		// not sit a second backup beside the first.
		_ = await manager.createBackup(forNode: 4242, deviceId: nil, nodeName: "Second")

		let backups = manager.listBackups()
		#expect(backups.count == 1)
		#expect(backups.first?.deviceId == "abcd")
		#expect(backups.first?.nodeName == "Second")
	}

	@Test("a failed re-key leaves every backup alone")
	@MainActor
	func testFailedAdoptionKeepsDuplicates() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)

		let older = try makeBackup(
			in: backupDir, dirName: "node-1000", nodeNum: 1000, peripheralId: "PERIPHERAL-A",
			createdAt: Date(timeIntervalSince1970: 1000), makeContainer: { try makeContainer(inMemory: false, storeURL: $0) }
		)
		let newer = try makeBackup(
			in: backupDir, dirName: "node-2000", nodeNum: 2000, peripheralId: "PERIPHERAL-A",
			createdAt: Date(timeIntervalSince1970: 2000), makeContainer: { try makeContainer(inMemory: false, storeURL: $0) }
		)
		try writeIndex(entries: [older, newer], to: backupDir)

		let manager = NodeBackupManager(baseURL: backupDir)
		// Pull the survivor's directory out from under the move. Duplicates used to be deleted
		// before the move ran, so a failure here destroyed them and re-keyed nothing.
		try FileManager.default.removeItem(at: backupDir.appendingPathComponent("node-2000"))

		await manager.adoptLegacyBackups(deviceId: Data([0x18, 0xF0]), nodeNum: 2000, peripheralId: "PERIPHERAL-A")

		// The copy from the earlier number is still listed and on disk, under whichever key it
		// ended up with. Nothing is deleted for a copy that couldn't be moved.
		let earlier = try #require(manager.listBackups().first { $0.nodeNum == 1000 })
		#expect(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("\(earlier.backupPath)/Meshtastic.store").path))
	}


	@Test("connecting leaves a duplicate beside a device-keyed backup unless the latter is proven to hold it")
	@MainActor
	func testConnectClearsStrayNodeKeyedBackup() async throws {
		let tempDir = try makeTempDir()
		defer { cleanup(tempDir) }
		let backupDir = tempDir.appendingPathComponent("Backups", isDirectory: true)

		// The state my phone was actually in: one backup keyed by device id, and a second for the
		// same radio keyed by node number, written while the device id lookup was returning nil.
		var keyed = try makeBackup(
			in: backupDir, dirName: "abcd", nodeNum: 4242, peripheralId: "PERIPHERAL-A",
			createdAt: Date(timeIntervalSince1970: 2000), makeContainer: { try makeContainer(inMemory: false, storeURL: $0) }
		)
		keyed.deviceId = "abcd"
		let stray = try makeBackup(
			in: backupDir, dirName: "node-4242", nodeNum: 4242, peripheralId: "PERIPHERAL-A",
			createdAt: Date(timeIntervalSince1970: 1000), makeContainer: { try makeContainer(inMemory: false, storeURL: $0) }
		)
		try writeIndex(entries: [keyed, stray], to: backupDir)

		let manager = NodeBackupManager(baseURL: backupDir)
		#expect(manager.listBackups().count == 2)

		await manager.adoptLegacyBackups(deviceId: Data([0xAB, 0xCD]), nodeNum: 4242, peripheralId: "PERIPHERAL-A")

		// Neither copy records a run, so nothing proves the device-keyed one holds the other:
		// the duplicate stays where it is, and a restore picks the newer of the two by what's in them.
		let backups = manager.listBackups()
		#expect(backups.count == 2)
		#expect(backups.contains { $0.deviceId == "abcd" })
		#expect(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("node-4242").path))
	}

}
