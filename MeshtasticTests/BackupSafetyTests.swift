//
//  BackupSafetyTests.swift
//  MeshtasticTests
//
//  A radio's chats are never cleared or written over without a copy that holds them.
//

import Testing
import Foundation
import CryptoKit
import Security
import SQLite3
import SwiftData
import MeshtasticProtobufs
@testable import Meshtastic

/// Real stores on disk, made the way the app makes them.
@MainActor
enum Stores {
	/// In the past: a copy's dates more than a day ahead of the clock don't count.
	static let start = Date(timeIntervalSince1970: 1_760_000_000)

	static func tempDir() throws -> URL {
		let url = FileManager.default.temporaryDirectory
			.appendingPathComponent("BackupSafety-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
		return url
	}

	static func openStore(at storeURL: URL) throws -> ModelContainer {
		try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		return try ModelContainer(
			for: schema,
			migrationPlan: MeshtasticMigrationPlan.self,
			configurations: ModelConfiguration(url: storeURL, allowsSave: true)
		)
	}

	/// A radio's record (when `nodeNum` isn't nil) and `count` messages saying `text`, the last
	/// sent at `sentAt`.
	static func fill(
		_ container: ModelContainer,
		nodeNum: Int64?,
		deviceId: Data? = nil,
		peripheralId: String? = nil,
		text: String,
		sentAt: Date,
		count: Int = 3
	) throws {
		let context = ModelContext(container)
		context.autosaveEnabled = false
		if let nodeNum {
			let info = MyInfoEntity()
			info.myNodeNum = nodeNum
			info.deviceId = deviceId
			info.peripheralId = peripheralId
			context.insert(info)
			let node = NodeInfoEntity()
			node.num = nodeNum
			context.insert(node)
		}
		for index in 0..<count {
			let message = MessageEntity()
			message.messageId = Int64.random(in: 1...Int64(Int32.max))
			message.messagePayload = "\(text) \(index)"
			message.messageTimestamp = Int32(sentAt.timeIntervalSince1970) - Int32(count - 1 - index)
			context.insert(message)
		}
		try context.save()
	}

	/// A backup's store, made elsewhere and copied in with its WAL as a backup copies the live
	/// store, so nothing has the copy open.
	static func makeCopy(
		at storeURL: URL,
		scratch: URL,
		nodeNum: Int64?,
		deviceId: Data? = nil,
		peripheralId: String? = nil,
		text: String,
		sentAt: Date,
		count: Int = 3
	) throws {
		let fm = FileManager.default
		let made = scratch.appendingPathComponent("Made-\(UUID().uuidString)/Meshtastic.store")
		let container = try openStore(at: made)
		try fill(container, nodeNum: nodeNum, deviceId: deviceId, peripheralId: peripheralId, text: text, sentAt: sentAt, count: count)
		try fm.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
		for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: made.path + suffix) {
			try fm.copyItem(atPath: made.path + suffix, toPath: storeURL.path + suffix)
		}
	}

	static func payloads(in container: ModelContainer) throws -> [String] {
		try ModelContext(container).fetch(FetchDescriptor<MessageEntity>()).compactMap(\.messagePayload)
	}

	static func sha256(_ url: URL) throws -> String {
		SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
	}

	/// Whether any of a backup folder's files holds the text.
	static func holds(_ text: String, in folder: URL) -> Bool {
		["Meshtastic.store", "Meshtastic.store-wal", "Meshtastic.store-shm"].contains { name in
			((try? Data(contentsOf: folder.appendingPathComponent(name))) ?? Data()).range(of: Data(text.utf8)) != nil
		}
	}

	static func writeIndex(_ entries: [BackupEntry], to folder: URL) throws {
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		var index = BackupIndex()
		for entry in entries {
			index.entries[entry.key] = entry
		}
		try JSONEncoder().encode(index).write(to: folder.appendingPathComponent("backup-index.json"))
	}

	static func names(in folder: URL) -> [String] {
		(try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
	}
}

// MARK: - H-36-11: the switch clears only once the outgoing radio has a checked copy

@Suite("A radio switch clears the store only after a checked copy", .serialized)
@MainActor
struct SwitchBackupTests {

	@Test func aSkippedBackupStopsTheClear() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let live = try Stores.openStore(at: dir.appendingPathComponent("Live/Meshtastic.store"))
		try Stores.fill(live, nodeNum: 4242, text: "OLD-RADIO", sentAt: Stores.start)
		// The copy can't be made: the store it copies from isn't there.
		let backupDir = dir.appendingPathComponent("Backups", isDirectory: true)
		let backups = NodeBackupManager(baseURL: backupDir, activeStoreURL: dir.appendingPathComponent("Nowhere/Meshtastic.store"))

		let refusal = await saveStoreBeforeClearing(
			currentNodeNum: 4242, targetNodeNum: 5151, preferredPeripheralId: "",
			context: ModelContext(live), backups: backups, nodeName: { _ in nil }
		)

		#expect(refusal?.isEmpty == false, "the switch is told to stop, with the reason")
		#expect(backups.listBackups().isEmpty)
		#expect(try Stores.payloads(in: live).filter { $0.hasPrefix("OLD-RADIO") }.count == 3, "the old radio's messages are still in the store")
		#expect(!Stores.names(in: backupDir).contains { $0.hasPrefix(".incoming-") }, "a failed copy leaves nothing behind")
	}

	@Test func aCopyThatDoesntHoldTheRadiosRecordIsNotEnough() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		let live = try Stores.openStore(at: liveURL)
		try Stores.fill(live, nodeNum: 4242, text: "OLD-RADIO", sentAt: Stores.start)
		let backups = NodeBackupManager(baseURL: dir.appendingPathComponent("Backups", isDirectory: true), activeStoreURL: liveURL)

		guard case .skipped = await backups.createBackup(forNode: 9999, deviceId: nil, nodeName: nil, verifyingRadioRecord: true) else {
			Issue.record("a copy without node 9999's record was taken for its backup")
			return
		}
		#expect(backups.listBackups().isEmpty)

		// The store's own radio: checked and kept.
		let refusal = await saveStoreBeforeClearing(
			currentNodeNum: 4242, targetNodeNum: 5151, preferredPeripheralId: "",
			context: ModelContext(live), backups: backups, nodeName: { _ in "Radio" }
		)
		#expect(refusal == nil)
		#expect(backups.listBackups().map(\.nodeNum) == [4242])
		await backups.waitForMaintenance()
	}

	@Test func withNoRadioInUseTheStoresOwnRadioIsBackedUp() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		let live = try Stores.openStore(at: liveURL)
		let deviceId = Data([0xAB, 0xCD, 0x01, 0x02])
		try Stores.fill(live, nodeNum: 4242, deviceId: deviceId, text: "OLD-RADIO", sentAt: Stores.start)
		let backups = NodeBackupManager(baseURL: dir.appendingPathComponent("Backups", isDirectory: true), activeStoreURL: liveURL)

		#expect(outgoingRadio(currentNodeNum: nil, preferredPeripheralId: "", in: ModelContext(live))
				== .radio(OutgoingRadio(nodeNum: 4242, deviceId: deviceId, hasRecord: true)))
		let refusal = await saveStoreBeforeClearing(
			currentNodeNum: nil, targetNodeNum: 5151, preferredPeripheralId: "",
			context: ModelContext(live), backups: backups, nodeName: { _ in nil }
		)
		#expect(refusal == nil)
		let entry = try #require(backups.listBackups().first)
		#expect(entry.nodeNum == 4242)
		#expect(entry.deviceId == BackupKey.forDevice(deviceId))
		await backups.waitForMaintenance()
	}

	@Test func whatCanAndCantBeCleared() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let backups = NodeBackupManager(baseURL: dir.appendingPathComponent("Backups", isDirectory: true),
										activeStoreURL: dir.appendingPathComponent("Nowhere/Meshtastic.store"))

		// An empty store has nothing to keep.
		let empty = try Stores.openStore(at: dir.appendingPathComponent("Empty/Meshtastic.store"))
		#expect(outgoingRadio(currentNodeNum: 4242, preferredPeripheralId: "", in: ModelContext(empty)) == .nothingToKeep)
		let emptyRefusal = await saveStoreBeforeClearing(
			currentNodeNum: nil, targetNodeNum: 5151, preferredPeripheralId: "",
			context: ModelContext(empty), backups: backups, nodeName: { _ in nil }
		)
		#expect(emptyRefusal == nil)

		// Messages with no radio's record and no radio in use: they aren't cleared.
		let orphaned = try Stores.openStore(at: dir.appendingPathComponent("Orphaned/Meshtastic.store"))
		try Stores.fill(orphaned, nodeNum: nil, text: "NO-RADIO", sentAt: Stores.start)
		#expect(outgoingRadio(currentNodeNum: nil, preferredPeripheralId: "", in: ModelContext(orphaned)) == .unknown)
		let refusal = await saveStoreBeforeClearing(
			currentNodeNum: nil, targetNodeNum: 5151, preferredPeripheralId: "",
			context: ModelContext(orphaned), backups: backups, nodeName: { _ in nil }
		)
		#expect(refusal != nil)
		// With a radio in use they're filed under it.
		#expect(outgoingRadio(currentNodeNum: 4242, preferredPeripheralId: "", in: ModelContext(orphaned))
				== .radio(OutgoingRadio(nodeNum: 4242, deviceId: nil, hasRecord: false)))
	}

	/// The radio whose data is in the store, over another link: nothing to clear, nothing to
	/// restore. Decided from the store's own record, not from which radio is connected.
	@Test func theStoresOwnRadioIsNotSwitched() throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let live = try Stores.openStore(at: dir.appendingPathComponent("Live/Meshtastic.store"))
		let bluetoothId = UUID()
		try Stores.fill(live, nodeNum: 4242, peripheralId: bluetoothId.uuidString, text: "MINE", sentAt: Stores.start)
		let context = ModelContext(live)
		let overWifi = Device(id: UUID(), name: "Radio", transportType: .tcp, identifier: "10.0.0.2:4403")
		let overBluetooth = Device(id: bluetoothId, name: "Radio", transportType: .ble, identifier: bluetoothId.uuidString)
		let samePortOtherRadio = Device(id: bluetoothId, name: "Port", transportType: .serial, identifier: "/dev/cu.usb")

		#expect(storeHoldsRadio(nodeNum: 4242, device: overWifi, in: context), "the same node over Wi-Fi")
		#expect(storeHoldsRadio(nodeNum: nil, device: overBluetooth, in: context), "the Bluetooth id the record was made over")
		#expect(!storeHoldsRadio(nodeNum: 5151, device: overWifi, in: context))
		#expect(!storeHoldsRadio(nodeNum: nil, device: overWifi, in: context), "unknown is never the same")
		#expect(!storeHoldsRadio(nodeNum: nil, device: samePortOtherRadio, in: context), "a port's id isn't a radio's")
	}

	/// Backup Management's restore of the radio's own backup puts an older copy in place of the
	/// store: a copy of the store is kept first, and the radio's backup isn't written over.
	@Test func restoringTheRadiosOwnBackupKeepsACopyFirst() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		let live = try Stores.openStore(at: liveURL)
		try Stores.fill(live, nodeNum: 4242, text: "FIRST", sentAt: Stores.start)
		let backupDir = dir.appendingPathComponent("Backups", isDirectory: true)
		let backups = NodeBackupManager(baseURL: backupDir, activeStoreURL: liveURL)
		guard case .success(let first) = await backups.createBackup(forNode: 4242, deviceId: nil, nodeName: nil, verifyingRadioRecord: true) else {
			Issue.record("the first backup failed")
			return
		}
		await backups.waitForMaintenance()
		let firstChecksum = try #require(backups.listBackups().first { $0.key == first.key }?.checksum)
		try Stores.fill(live, nodeNum: nil, text: "LATER", sentAt: Stores.start.addingTimeInterval(3600))

		let refusal = await saveStoreBeforeClearing(
			currentNodeNum: 4242, targetNodeNum: 4242, preferredPeripheralId: "",
			context: ModelContext(live), backups: backups, nodeName: { _ in nil }
		)
		await backups.waitForMaintenance()

		#expect(refusal == nil)
		let listed = backups.listBackups()
		let kept = try #require(listed.first { $0.keptAside == true })
		#expect(kept.nodeNum == 4242)
		#expect(Stores.holds("LATER", in: backupDir.appendingPathComponent(kept.backupPath)))
		let radios = try #require(listed.first { $0.key == first.key })
		#expect(radios.checksum == firstChecksum, "the radio's own backup is untouched")
		#expect(!Stores.holds("LATER", in: backupDir.appendingPathComponent(radios.backupPath)))

		// A switch restores the radio's backup, never the kept copy; Backup Management can.
		let restored = try Stores.openStore(at: dir.appendingPathComponent("Restored/Meshtastic.store"))
		guard case .success(let used) = await backups.restoreFromBackup(forNode: 4242, into: restored) else {
			Issue.record("restore failed")
			return
		}
		#expect(used.key == first.key)
		#expect(!(try Stores.payloads(in: restored)).contains { $0.hasPrefix("LATER") })
		let fromKept = try Stores.openStore(at: dir.appendingPathComponent("FromKept/Meshtastic.store"))
		guard case .success = await backups.restoreFromBackup(forNode: 4242, key: kept.key, into: fromKept) else {
			Issue.record("restoring the kept copy failed")
			return
		}
		#expect(try Stores.payloads(in: fromKept).contains { $0.hasPrefix("LATER") })
	}

	@Test func aCopyThatFailsLeavesThePreviousBackup() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		let live = try Stores.openStore(at: liveURL)
		try Stores.fill(live, nodeNum: 4242, text: "KEEP-ME", sentAt: Stores.start)
		let backupDir = dir.appendingPathComponent("Backups", isDirectory: true)
		let backups = NodeBackupManager(baseURL: backupDir, activeStoreURL: liveURL)
		guard case .success(let entry) = await backups.createBackup(forNode: 4242, deviceId: nil, nodeName: nil) else {
			Issue.record("the first backup failed")
			return
		}
		await backups.waitForMaintenance()
		let folder = backupDir.appendingPathComponent(entry.backupPath, isDirectory: true)
		let bytes = try Data(contentsOf: folder.appendingPathComponent("Meshtastic.store"))
		let listed = try #require(backups.listBackups().first)

		// The copy fails: no store to copy.
		let missing = NodeBackupManager(baseURL: backupDir, activeStoreURL: dir.appendingPathComponent("Nowhere/Meshtastic.store"))
		guard case .skipped = await missing.createBackup(forNode: 4242, deviceId: nil, nodeName: nil) else {
			Issue.record("a backup from a missing store succeeded")
			return
		}
		// The copy is made but doesn't hold the radio's record.
		let otherURL = dir.appendingPathComponent("Other/Meshtastic.store")
		try Stores.fill(try Stores.openStore(at: otherURL), nodeNum: 7777, text: "OTHER", sentAt: Stores.start)
		let wrong = NodeBackupManager(baseURL: backupDir, activeStoreURL: otherURL)
		guard case .skipped = await wrong.createBackup(forNode: 4242, deviceId: nil, nodeName: nil, verifyingRadioRecord: true) else {
			Issue.record("a copy without the radio's record was kept as its backup")
			return
		}

		#expect(try Data(contentsOf: folder.appendingPathComponent("Meshtastic.store")) == bytes)
		let reopened = NodeBackupManager(baseURL: backupDir)
		#expect(reopened.listBackups().map(\.checksum) == [listed.checksum])
		#expect(Stores.holds("KEEP-ME", in: folder))
		#expect(!Stores.names(in: backupDir).contains { $0.hasPrefix(".incoming-") || $0.hasPrefix(".replaced-") })
	}

	/// What a backup cut short leaves: a copy that never went in goes; the copy an earlier build
	/// moved aside for a moment is kept, as a copy of its own. The radio's own folder is untouched.
	@Test func anUnfinishedCopyIsClearedAtOpen() throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let backupDir = dir.appendingPathComponent("Backups", isDirectory: true)
		let fm = FileManager.default
		for name in [".incoming-1234", ".replaced-5678", "node-4242"] {
			let folder = backupDir.appendingPathComponent(name, isDirectory: true)
			try fm.createDirectory(at: folder, withIntermediateDirectories: true)
			try Data(name.utf8).write(to: folder.appendingPathComponent("Meshtastic.store"))
		}

		_ = NodeBackupManager(baseURL: backupDir)

		#expect(!fm.fileExists(atPath: backupDir.appendingPathComponent(".incoming-1234").path))
		#expect(!fm.fileExists(atPath: backupDir.appendingPathComponent(".replaced-5678").path))
		let kept = try #require(Stores.names(in: backupDir).first { $0.hasPrefix(BackupKey.keptPrefix) })
		#expect(try Data(contentsOf: backupDir.appendingPathComponent("\(kept)/Meshtastic.store")) == Data(".replaced-5678".utf8), "the old copy is kept")
		#expect(try Data(contentsOf: backupDir.appendingPathComponent("node-4242/Meshtastic.store")) == Data("node-4242".utf8))
	}
}

// MARK: - H-36-12 / H-36-13 / H-36-16 / H-36-19: which copy, and when it may go

@Suite("A radio's newest backup wins, and none is written over unread", .serialized)
@MainActor
struct BackupChoiceTests {

	/// Breaker-edge's scenario: Application Support has the radio's device-keyed backup with the
	/// newer chats; an old copy of the same radio is put back in Documents under its node number.
	@Test func theNewerBackupIsRestoredAndSurvivesTheNextSwitch() async throws {
		for trial in 1...8 {
			let dir = try Stores.tempDir()
			defer { try? FileManager.default.removeItem(at: dir) }
			let deviceId = Data([0x18, 0xF0, 0x62, 0xFC, 0x2C, 0x55, 0x25, 0xE3])
			let deviceKey = try #require(BackupKey.forDevice(deviceId))
			let appSupport = dir.appendingPathComponent("AppSupport", isDirectory: true)
			let documents = dir.appendingPathComponent("Documents", isDirectory: true)
			let newerStore = appSupport.appendingPathComponent("NodeBackups/\(deviceKey)/Meshtastic.store")
			try Stores.makeCopy(at: newerStore, scratch: dir, nodeNum: 4242, deviceId: deviceId,
								text: "NEWER-CHATS", sentAt: Stores.start.addingTimeInterval(3 * 86_400))
			try Stores.writeIndex([BackupEntry(nodeNum: 4242, deviceId: deviceKey, nodeName: "Radio", createdAt: Stores.start,
											   fileSize: 1, checksum: try Stores.sha256(newerStore), backupPath: deviceKey,
											   secretsCleared: true)],
								  to: appSupport.appendingPathComponent("NodeBackups", isDirectory: true))
			try Stores.makeCopy(at: documents.appendingPathComponent("NodeBackups/node-4242/Meshtastic.store"), scratch: dir,
								nodeNum: 4242, deviceId: deviceId, text: "OLDER-CHATS", sentAt: Stores.start)

			let base = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)
			let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
			let live = try Stores.openStore(at: liveURL)
			let backups = NodeBackupManager(baseURL: base, activeStoreURL: liveURL)
			await backups.waitForMaintenance()
			#expect(Set(backups.listBackups().map(\.backupPath)) == [deviceKey, "node-4242"], "trial \(trial): both listed")

			guard case .success(let used) = await backups.restoreFromBackup(forNode: 4242, into: live) else {
				Issue.record("trial \(trial): restore failed")
				return
			}
			#expect(used.backupPath == deviceKey, "trial \(trial): the newer one")
			let payloads = try Stores.payloads(in: live)
			#expect(payloads.contains { $0.hasPrefix("NEWER-CHATS") } && !payloads.contains { $0.hasPrefix("OLDER-CHATS") })

			// The next switch away from the radio.
			guard case .success = await backups.createBackup(forNode: 4242, deviceId: deviceId, nodeName: nil, verifyingRadioRecord: true) else {
				Issue.record("trial \(trial): the next backup failed")
				return
			}
			await backups.waitForMaintenance()
			#expect(Stores.holds("NEWER-CHATS", in: base.appendingPathComponent(deviceKey)), "trial \(trial): the newer chats are still on disk")
			#expect(!FileManager.default.fileExists(atPath: documents.appendingPathComponent("NodeBackups").path),
					"trial \(trial): nothing left in Documents to come back")
		}
	}

	/// Whichever way the newer copy is keyed, it's the one restored: the dates in the copies
	/// decide, not the key or the order they're listed in.
	@Test func theNewerWinsWhicheverWayItIsKeyed() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let deviceId = Data([0x0A, 0x0B, 0x0C, 0x0D])
		let deviceKey = try #require(BackupKey.forDevice(deviceId))
		let backupDir = dir.appendingPathComponent("Backups", isDirectory: true)
		try Stores.makeCopy(at: backupDir.appendingPathComponent("\(deviceKey)/Meshtastic.store"), scratch: dir,
							nodeNum: 4242, deviceId: deviceId, text: "OLDER-CHATS", sentAt: Stores.start)
		try Stores.makeCopy(at: backupDir.appendingPathComponent("node-4242/Meshtastic.store"), scratch: dir,
							nodeNum: 4242, deviceId: deviceId, text: "NEWER-CHATS", sentAt: Stores.start.addingTimeInterval(86_400))
		let backups = NodeBackupManager(baseURL: backupDir)
		await backups.waitForMaintenance()

		let live = try Stores.openStore(at: dir.appendingPathComponent("Live/Meshtastic.store"))
		guard case .success(let used) = await backups.restoreFromBackup(forNode: 4242, into: live) else {
			Issue.record("restore failed")
			return
		}
		#expect(used.backupPath == "node-4242")
		#expect(try Stores.payloads(in: live).contains { $0.hasPrefix("NEWER-CHATS") })

		// Connecting the radio leaves the newer one too; it goes once a backup takes its place.
		await backups.adoptLegacyBackups(deviceId: deviceId, nodeNum: 4242, peripheralId: nil)
		#expect(backups.listBackups().contains { $0.backupPath == "node-4242" })
	}

	/// A copy put back in Documents with the same name as a backup here comes in beside it, so a
	/// backup deleted here doesn't come back from Documents next launch.
	@Test func aCopyPutBackInDocumentsIsKeptBesideTheOneHere() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let deviceId = Data([0xAB, 0xCD])
		let appSupport = dir.appendingPathComponent("AppSupport", isDirectory: true)
		let documents = dir.appendingPathComponent("Documents", isDirectory: true)
		try Stores.makeCopy(at: appSupport.appendingPathComponent("NodeBackups/abcd/Meshtastic.store"), scratch: dir,
							nodeNum: 4242, deviceId: deviceId, text: "HERE", sentAt: Stores.start)
		try Stores.makeCopy(at: documents.appendingPathComponent("NodeBackups/abcd/Meshtastic.store"), scratch: dir,
							nodeNum: 4242, deviceId: deviceId, text: "PUT-BACK", sentAt: Stores.start.addingTimeInterval(-86_400))
		try Data("{}".utf8).write(to: documents.appendingPathComponent("NodeBackups/backup-index.json"))

		let base = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)

		#expect(!FileManager.default.fileExists(atPath: documents.appendingPathComponent("NodeBackups").path))
		let kept = Stores.names(in: base).filter { $0.hasPrefix(BackupKey.keptPrefix) }
		#expect(kept.count == 1)
		#expect(Stores.holds("PUT-BACK", in: base.appendingPathComponent(kept.first ?? "")))
		#expect(Stores.holds("HERE", in: base.appendingPathComponent("abcd")))

		let backups = NodeBackupManager(baseURL: base)
		await backups.waitForMaintenance()
		let keptEntry = try #require(backups.listBackups().first { $0.keptAside == true })
		#expect(keptEntry.nodeNum == 4242)
		#expect(backups.deleteBackup(forKey: "abcd"))
		_ = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)
		#expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("abcd").path), "it doesn't come back")
	}

	/// A device-id folder whose radio couldn't be read is listed under node 0. The radio's next
	/// backup keeps it rather than writing over it.
	@Test func aBackupWhoseRadioCantBeReadIsNotWrittenOver() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let backupDir = dir.appendingPathComponent("Backups", isDirectory: true)
		let unreadable = backupDir.appendingPathComponent("abcd", isDirectory: true)
		try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
		try Data("UNREADABLE-BUT-PRECIOUS".utf8).write(to: unreadable.appendingPathComponent("Meshtastic.store"))
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		try Stores.fill(try Stores.openStore(at: liveURL), nodeNum: 4242, deviceId: Data([0xAB, 0xCD]), text: "LIVE", sentAt: Stores.start)

		let backups = NodeBackupManager(baseURL: backupDir, activeStoreURL: liveURL)
		await backups.waitForMaintenance()
		#expect(backups.listBackups().map(\.nodeNum) == [0])

		guard case .success = await backups.createBackup(forNode: 4242, deviceId: Data([0xAB, 0xCD]), nodeName: nil, verifyingRadioRecord: true) else {
			Issue.record("the backup failed")
			return
		}
		await backups.waitForMaintenance()
		let kept = try #require(backups.listBackups().first { $0.keptAside == true })
		#expect(try Data(contentsOf: backupDir.appendingPathComponent("\(kept.backupPath)/Meshtastic.store")) == Data("UNREADABLE-BUT-PRECIOUS".utf8))
		#expect(Stores.holds("LIVE", in: unreadable))
	}

	/// A switch that couldn't restore a radio's backup starts the radio fresh. When the user
	/// switches away again, that fresh copy doesn't take the old one's place: the old one is kept.
	@Test func aBackupTheLiveStoreDidntComeFromIsKept() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let deviceId = Data([0x01, 0x23, 0x45, 0x67])
		let backupDir = dir.appendingPathComponent("Backups", isDirectory: true)
		let firstURL = dir.appendingPathComponent("First/Meshtastic.store")
		try Stores.fill(try Stores.openStore(at: firstURL), nodeNum: 4242, deviceId: deviceId, text: "FIRST-SESSION", sentAt: Stores.start)
		let first = NodeBackupManager(baseURL: backupDir, activeStoreURL: firstURL)
		guard case .success = await first.createBackup(forNode: 4242, deviceId: deviceId, nodeName: nil, verifyingRadioRecord: true) else {
			Issue.record("the first backup failed")
			return
		}
		await first.waitForMaintenance()
		// A switch empties the store and, not knowing the radio, restores nothing.
		first.liveStoreWasEmptied()

		let freshURL = dir.appendingPathComponent("Fresh/Meshtastic.store")
		try Stores.fill(try Stores.openStore(at: freshURL), nodeNum: 4242, deviceId: deviceId, text: "FRESH-SESSION", sentAt: Stores.start.addingTimeInterval(86_400))
		let fresh = NodeBackupManager(baseURL: backupDir, activeStoreURL: freshURL)
		guard case .success = await fresh.createBackup(forNode: 4242, deviceId: deviceId, nodeName: nil, verifyingRadioRecord: true) else {
			Issue.record("the next backup failed")
			return
		}
		await fresh.waitForMaintenance()

		let deviceKey = try #require(BackupKey.forDevice(deviceId))
		#expect(Stores.holds("FRESH-SESSION", in: backupDir.appendingPathComponent(deviceKey)))
		let kept = try #require(fresh.listBackups().first { $0.keptAside == true })
		#expect(Stores.holds("FIRST-SESSION", in: backupDir.appendingPathComponent(kept.backupPath)))
	}

	/// The node number comes from a read of the backups. Run while their first-launch rebuild (or
	/// a listing) is going, the read used to see a torn copy, or none, and the switch started the
	/// radio fresh.
	@Test func resolvingARadioWaitsForTheRebuild() async throws {
		for trial in 1...3 {
			let dir = try Stores.tempDir()
			defer { try? FileManager.default.removeItem(at: dir) }
			let backupDir = dir.appendingPathComponent("Backups", isDirectory: true)
			let listedStore = backupDir.appendingPathComponent("node-777/Meshtastic.store")
			try Stores.makeCopy(at: listedStore, scratch: dir, nodeNum: 777, peripheralId: "PERIPHERAL-R",
								text: String(repeating: "chat ", count: 40), sentAt: Stores.start, count: 1500)
			// Not rebuilt yet, so opening the index starts the rebuild.
			try Stores.writeIndex([BackupEntry(nodeNum: 777, nodeName: nil, createdAt: Stores.start, fileSize: 1,
											   checksum: try Stores.sha256(listedStore), backupPath: "node-777")], to: backupDir)
			// And one the index lost, which is being listed again.
			try Stores.makeCopy(at: backupDir.appendingPathComponent("node-888/Meshtastic.store"), scratch: dir,
								nodeNum: 888, peripheralId: "PERIPHERAL-S", text: "unlisted", sentAt: Stores.start)

			let backups = NodeBackupManager(baseURL: backupDir)
			async let rebuilt = backups.resolveNodeNum(forPeripheralId: "PERIPHERAL-R")
			async let relisted = backups.resolveNodeNum(forPeripheralId: "PERIPHERAL-S")
			let (first, second) = await (rebuilt, relisted)
			#expect(first == 777, "trial \(trial)")
			#expect(second == 888, "trial \(trial)")
			await backups.waitForMaintenance()
			#expect(backups.listBackups().allSatisfy { $0.secretsCleared == true })
		}
	}

	/// Device ids aren't all 16 bytes, and one can be all digits.
	@Test func deviceIdsOfAnyLengthAreBackups() async throws {
		#expect(BackupKey.isDeviceKey("abcd"))
		#expect(BackupKey.isDeviceKey("0102030405060708"))
		#expect(!BackupKey.isDeviceKey("ABCD"))
		#expect(!BackupKey.isDeviceKey("abc"))
		#expect(!BackupKey.isDeviceKey(""))
		#expect(!BackupKey.isDeviceKey("ab:d"))

		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let appSupport = dir.appendingPathComponent("AppSupport", isDirectory: true)
		let documents = dir.appendingPathComponent("Documents", isDirectory: true)
		let shortId = Data([0xAB, 0xCD])
		let digitsId = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
		try Stores.makeCopy(at: appSupport.appendingPathComponent("NodeBackups/abcd/Meshtastic.store"), scratch: dir,
							nodeNum: 1111, deviceId: shortId, text: "SHORT", sentAt: Stores.start)
		try Stores.makeCopy(at: appSupport.appendingPathComponent("NodeBackups/0102030405060708/Meshtastic.store"), scratch: dir,
							nodeNum: 2222, deviceId: digitsId, text: "DIGITS", sentAt: Stores.start)
		// A bare node number from before device ids, which is all digits too.
		try Stores.makeCopy(at: appSupport.appendingPathComponent("NodeBackups/3333/Meshtastic.store"), scratch: dir,
							nodeNum: 3333, text: "BARE", sentAt: Stores.start)
		// An empty NodeBackups folder in Documents: it must not replace the backups here.
		try FileManager.default.createDirectory(at: documents.appendingPathComponent("NodeBackups"), withIntermediateDirectories: true)

		let base = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)
		#expect(Set(Stores.names(in: base).filter { !$0.hasSuffix(".json") }).isSuperset(of: ["abcd", "0102030405060708", "3333"]))

		let backups = NodeBackupManager(baseURL: base)
		await backups.waitForMaintenance()
		let listed = backups.listBackups()
		let short = try #require(listed.first { $0.backupPath == "abcd" })
		#expect(short.deviceId == "abcd" && short.nodeNum == 1111)
		let digits = try #require(listed.first { $0.backupPath == "0102030405060708" })
		#expect(digits.deviceId == "0102030405060708" && digits.nodeNum == 2222, "read from the copy, not taken for a node number")
		let bare = try #require(listed.first { $0.backupPath == "3333" })
		#expect(bare.deviceId == nil && bare.nodeNum == 3333)
	}

	/// The app stopped after a backup was rebuilt and before its new checksum was saved. The copy
	/// is sound, so it's kept and restored.
	@Test func aBackupWhoseChecksumLagsIsKeptAndRestored() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let backupDir = dir.appendingPathComponent("Backups", isDirectory: true)
		let store = backupDir.appendingPathComponent("node-4242/Meshtastic.store")
		try Stores.makeCopy(at: store, scratch: dir, nodeNum: 4242, text: "STILL-HERE", sentAt: Stores.start)
		try Stores.writeIndex([BackupEntry(nodeNum: 4242, nodeName: nil, createdAt: Stores.start, fileSize: 1,
										   checksum: String(repeating: "0", count: 64), backupPath: "node-4242",
										   secretsCleared: true)], to: backupDir)

		let backups = NodeBackupManager(baseURL: backupDir)
		let live = try Stores.openStore(at: dir.appendingPathComponent("Live/Meshtastic.store"))
		guard case .success = await backups.restoreFromBackup(forNode: 4242, into: live) else {
			Issue.record("a sound backup wasn't restored")
			return
		}
		#expect(try Stores.payloads(in: live).contains { $0.hasPrefix("STILL-HERE") })
		#expect(backups.listBackups().first?.checksum == (try Stores.sha256(store)))
		#expect(FileManager.default.fileExists(atPath: store.path))
	}

	/// One that can't be read is set aside, never deleted.
	@Test func aDamagedBackupIsSetAsideNotDeleted() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let backupDir = dir.appendingPathComponent("Backups", isDirectory: true)
		let folder = backupDir.appendingPathComponent("node-4242", isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		try Data("DAMAGED-BYTES".utf8).write(to: folder.appendingPathComponent("Meshtastic.store"))
		try Stores.writeIndex([BackupEntry(nodeNum: 4242, nodeName: nil, createdAt: Stores.start, fileSize: 1,
										   checksum: String(repeating: "0", count: 64), backupPath: "node-4242",
										   secretsCleared: true)], to: backupDir)

		let backups = NodeBackupManager(baseURL: backupDir)
		guard case .skipped = await backups.restoreFromBackup(forNode: 4242, into: try Stores.openStore(at: dir.appendingPathComponent("Live/Meshtastic.store"))) else {
			Issue.record("a damaged backup was restored")
			return
		}
		#expect(!backups.hasBackup(forNode: 4242))
		let aside = try #require(Stores.names(in: backupDir).first { $0.hasPrefix("node-4242.damaged-") })
		#expect(try Data(contentsOf: backupDir.appendingPathComponent("\(aside)/Meshtastic.store")) == Data("DAMAGED-BYTES".utf8))
		#expect(NodeBackupManager(baseURL: backupDir).listBackups().isEmpty, "not listed again")
	}
}

// MARK: - H-36-14: the old store copies an upgrade keeps

@Suite("The old store copies kept on disk lose the radio secrets", .serialized)
struct KeptStoreSecretsTests {

	private func exec(_ sql: String, _ database: OpaquePointer?) throws {
		var message: UnsafeMutablePointer<CChar>?
		guard sqlite3_exec(database, sql, nil, nil, &message) == SQLITE_OK else {
			let text = message.map { String(cString: $0) } ?? "?"
			sqlite3_free(message)
			throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: text])
		}
	}

	/// A Core Data store as an upgrade keeps it: the secret columns full, and earlier versions of
	/// its pages in a WAL that was never folded in. Made with a connection still open, so the WAL
	/// is copied as it was.
	private func makeKeptCopy(at url: URL, marker: String, privateKeyColumn: Bool = true) throws {
		let made = url.deletingLastPathComponent().appendingPathComponent("made-\(UUID().uuidString).sqlite")
		var database: OpaquePointer?
		guard sqlite3_open(made.path, &database) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
		defer {
			sqlite3_close(database)
			for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: made.path + suffix) }
		}
		try exec("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;", database)
		try exec(privateKeyColumn
				 ? "CREATE TABLE ZSECURITYCONFIGENTITY (Z_PK INTEGER PRIMARY KEY, ZPRIVATEKEY BLOB, ZPUBLICKEY BLOB);"
				 : "CREATE TABLE ZSECURITYCONFIGENTITY (Z_PK INTEGER PRIMARY KEY, ZPUBLICKEY BLOB);", database)
		try exec("CREATE TABLE ZNETWORKCONFIGENTITY (Z_PK INTEGER PRIMARY KEY, ZWIFIPSK VARCHAR);", database)
		try exec("CREATE TABLE ZMQTTCONFIGENTITY (Z_PK INTEGER PRIMARY KEY, ZPASSWORD VARCHAR);", database)
		try exec("CREATE TABLE ZMESSAGEENTITY (Z_PK INTEGER PRIMARY KEY, ZMESSAGEPAYLOAD VARCHAR);", database)
		if privateKeyColumn {
			try exec("INSERT INTO ZSECURITYCONFIGENTITY (ZPRIVATEKEY) VALUES (CAST('\(marker)-KEY' AS BLOB));", database)
		}
		try exec("INSERT INTO ZNETWORKCONFIGENTITY (ZWIFIPSK) VALUES ('\(marker)-WIFI');", database)
		try exec("INSERT INTO ZMQTTCONFIGENTITY (ZPASSWORD) VALUES ('\(marker)-MQTT');", database)
		try exec("INSERT INTO ZMESSAGEENTITY (ZMESSAGEPAYLOAD) VALUES ('\(marker)-CHAT');", database)
		for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: made.path + suffix) {
			try FileManager.default.copyItem(atPath: made.path + suffix, toPath: url.path + suffix)
		}
	}

	private func anyFile(in folder: URL, holds text: String) -> Bool {
		((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).contains { name in
			((try? Data(contentsOf: folder.appendingPathComponent(name))) ?? Data()).range(of: Data(text.utf8)) != nil
		}
	}

	private func chat(in url: URL) -> String? {
		var database: OpaquePointer?
		guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
		defer { sqlite3_close(database) }
		var statement: OpaquePointer?
		defer { sqlite3_finalize(statement) }
		guard sqlite3_prepare_v2(database, "SELECT ZMESSAGEPAYLOAD FROM ZMESSAGEENTITY;", -1, &statement, nil) == SQLITE_OK,
			  sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
		return String(cString: text)
	}

	private func isExcludedFromBackup(_ url: URL) throws -> Bool {
		try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup ?? false
	}

	@Test func keptCopiesAreClearedAndStillOpen() async throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("KeptStores-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let suite = "pangea.tests.keptStores.\(UUID().uuidString)"
		let defaults = try #require(UserDefaults(suiteName: suite))
		defer { defaults.removePersistentDomain(forName: suite) }

		let kept = dir.appendingPathComponent("Meshtastic-coredata-backup.sqlite")
		let older = dir.appendingPathComponent("Meshtastic-coredata-backup.sqlite.1700000000")
		let broken = dir.appendingPathComponent("Meshtastic.store-broken-1700000001")
		let waiting = dir.appendingPathComponent("Meshtastic-coredata-legacy.sqlite")
		try makeKeptCopy(at: kept, marker: "KEPT")
		try makeKeptCopy(at: older, marker: "OLDER", privateKeyColumn: false)
		try makeKeptCopy(at: broken, marker: "BROKEN")
		try Data("not a database at all".utf8).write(to: dir.appendingPathComponent("Meshtastic.store-broken-1700000002"))
		try makeKeptCopy(at: waiting, marker: "WAITING")
		#expect(anyFile(in: dir, holds: "KEPT-WIFI"))

		await CoreDataMigrationService.clearSecretsFromKeptStores(in: [dir], defaults: defaults)

		for marker in ["KEPT", "OLDER", "BROKEN"] {
			for secret in ["KEY", "WIFI", "MQTT"] {
				#expect(!anyFile(in: dir, holds: "\(marker)-\(secret)"), "\(marker)-\(secret) is gone from every file")
			}
		}
		for copy in [kept, older, broken] {
			#expect(!FileManager.default.fileExists(atPath: copy.path + "-wal"))
			#expect(try !isExcludedFromBackup(copy))
		}
		#expect(chat(in: kept) == "KEPT-CHAT", "the chats are still there")
		#expect(chat(in: older) == "OLDER-CHAT")
		#expect(chat(in: broken) == "BROKEN-CHAT")
		#expect(anyFile(in: dir, holds: "WAITING-WIFI"), "the store waiting to be imported isn't touched")
		// One that can't be opened stays out of device backups instead.
		#expect(try isExcludedFromBackup(dir.appendingPathComponent("Meshtastic.store-broken-1700000002")))

		// Done once.
		let modified = try FileManager.default.attributesOfItem(atPath: kept.path)[.modificationDate] as? Date
		try await Task.sleep(for: .milliseconds(1100))
		await CoreDataMigrationService.clearSecretsFromKeptStores(in: [dir], defaults: defaults)
		#expect(try FileManager.default.attributesOfItem(atPath: kept.path)[.modificationDate] as? Date == modified)
	}
}

// MARK: - H-36-15: a password the phone lost isn't sent or exported empty

@Suite("A radio password this phone has no copy of isn't sent or exported empty", .serialized)
@MainActor
struct MissingRadioPasswordTests {

	private func freshContainer() throws -> ModelContainer {
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
	}

	/// What a restore onto a new phone leaves: the record that the radio has the password came
	/// across with UserDefaults, the Keychain item (this device only) didn't.
	private func dropKeychainItem(_ secret: RadioSecretStore.Secret, node: Int64, service: String) {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: "\(secret.rawValue).\(node)",
			kSecAttrSynchronizable as String: kCFBooleanFalse!
		]
		SecItemDelete(query as CFDictionary)
	}

	@Test func aMissingCopyIsToldApartFromNoPassword() throws {
		let suite = "pangea.tests.held.\(UUID().uuidString)"
		let service = "pangea.tests.secrets.\(UUID().uuidString)"
		let secrets = RadioSecretStore(service: service, defaultsSuite: suite)
		defer {
			secrets.deleteAll()
			UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
		}
		let context = ModelContext(try freshContainer())
		let node = NodeInfoEntity()
		node.num = 0x0D36_0015
		context.insert(node)
		let network = NetworkConfigEntity()
		node.networkConfig = network
		let mqtt = MQTTConfigEntity()
		mqtt.address = "broker.example.com"
		node.mqttConfig = mqtt
		try context.save()

		// The radio sends its settings with both passwords.
		network.setRadioWifiPassword("home wifi", nodeNum: node.num, secrets)
		mqtt.setRadioMqttPassword("broker pw", nodeNum: node.num, secrets)
		#expect(!secrets.isMissing(.wifiPassword, node: node.num))
		#expect(!node.isMissingRadioPasswords(secrets))

		// Restored onto a new phone: the Keychain copies didn't come.
		dropKeychainItem(.wifiPassword, node: node.num, service: service)
		dropKeychainItem(.mqttPassword, node: node.num, service: service)
		#expect(secrets.isMissing(.wifiPassword, node: node.num))
		#expect(secrets.isMissing(.mqttPassword, node: node.num))

		// The Network form loads what the entity reads: empty. Save is off until a password is typed.
		var networkConfig = Config.NetworkConfig()
		networkConfig.wifiPsk = network.radioWifiPassword(secrets) ?? ""
		#expect(networkConfig.wifiPsk.isEmpty)
		#expect(NetworkConfig.dropsWifiPassword(networkConfig, node: node, secrets: secrets))
		networkConfig.wifiPsk = "typed again"
		#expect(!NetworkConfig.dropsWifiPassword(networkConfig, node: node, secrets: secrets))

		// The same for MQTT.
		var mqttConfig = ModuleConfig.MQTTConfig()
		mqttConfig.address = "broker.example.com"
		mqttConfig.password = mqtt.radioMqttPassword(secrets) ?? ""
		#expect(MQTTConfig.dropsPassword(mqttConfig, node: node, secrets: secrets))
		mqttConfig.password = "typed again"
		#expect(!MQTTConfig.dropsPassword(mqttConfig, node: node, secrets: secrets))

		// Export refuses until the radio sends them again.
		#expect(node.isMissingRadioPasswords(secrets))
		network.setRadioWifiPassword("home wifi", nodeNum: node.num, secrets)
		#expect(node.isMissingRadioPasswords(secrets), "the MQTT one is still missing")
		mqtt.setRadioMqttPassword("broker pw", nodeNum: node.num, secrets)
		#expect(!node.isMissingRadioPasswords(secrets))

		// A radio with no password: nothing is missing, and an empty one may be sent.
		network.setRadioWifiPassword("", nodeNum: node.num, secrets)
		#expect(!secrets.isMissing(.wifiPassword, node: node.num))
		networkConfig.wifiPsk = ""
		#expect(!NetworkConfig.dropsWifiPassword(networkConfig, node: node, secrets: secrets))
	}

	@Test func theRecordGoesWithTheSecrets() throws {
		let suite = "pangea.tests.held.\(UUID().uuidString)"
		let service = "pangea.tests.secrets.\(UUID().uuidString)"
		let secrets = RadioSecretStore(service: service, defaultsSuite: suite)
		defer {
			secrets.deleteAll()
			UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
		}
		#expect(secrets.write(Data("a".utf8), .wifiPassword, node: 1))
		#expect(secrets.write(Data("b".utf8), .mqttPassword, node: 2))
		#expect(secrets.write(Data("c".utf8), .wifiPassword, node: 3))
		dropKeychainItem(.wifiPassword, node: 1, service: service)

		secrets.move(from: 1, to: 11)
		#expect(secrets.isMissing(.wifiPassword, node: 11), "a renumbered radio's record moves with it")
		#expect(!secrets.isMissing(.wifiPassword, node: 1))

		// No settings left for node 2 or 11: their records go. Node 3 keeps its.
		let context = ModelContext(try freshContainer())
		let three = NodeInfoEntity()
		three.num = 3
		context.insert(three)
		three.networkConfig = NetworkConfigEntity()
		try context.save()
		secrets.removeSecretsWithoutSettings(in: context)
		#expect(!secrets.isMissing(.wifiPassword, node: 11))
		dropKeychainItem(.wifiPassword, node: 3, service: service)
		#expect(secrets.isMissing(.wifiPassword, node: 3))

		// Forget and Clear App Data remove everything, the record too.
		secrets.deleteAll()
		#expect(!secrets.isMissing(.wifiPassword, node: 3))
	}
}

// MARK: - H-36-17: the card just received is in the order too

@Suite("A card past the limit goes in the same order as the rest")
@MainActor
struct IncomingCardCapTests {

	private func card(_ name: String) -> ProfileCard {
		ProfileCard(displayName: name, emoji: "", color: 0, photoVersion: 0)
	}

	/// Breaker-edge's repro: 500 people whose cards came privately, then a group card from a
	/// made-up number. The group card is the first to go, so the private card stays and still
	/// keeps a group from naming that person.
	@Test func aGroupCardPastTheLimitDoesNotPushOutAPrivateOne() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProfileCap-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let profiles = ProfileStore(folder: folder)
		let limit = ProfileStore.maxCardOnlyProfiles
		for num in 1...limit {
			profiles.receivedCard(card("P\(num)"), from: Int64(num), channel: nil, now: Stores.start.addingTimeInterval(Double(num)))
		}

		#expect(!profiles.receivedCard(card("Stranger"), from: 900_000, channel: 1, groupKey: "1:Hikers:ab",
									   now: Stores.start.addingTimeInterval(100_000)))
		#expect(profiles.contacts[900_000] == nil, "nothing is left of it")
		#expect(profiles.contacts.count == limit)
		#expect(profiles.contacts[1]?.cardSource == .direct)
		#expect(!profiles.receivedCard(card("Mallory as P1"), from: 1, channel: 1, groupKey: "1:Hikers:ab"))
		#expect(profiles.contacts[1]?.card?.displayName == "P1")
		#expect(ProfileStore(folder: folder).contacts[900_000] == nil, "and none is saved")

		// A private card past the limit is newer than every other, so the oldest goes instead.
		#expect(profiles.receivedCard(card("Newcomer"), from: 900_001, channel: nil, now: Stores.start.addingTimeInterval(200_000)))
		#expect(profiles.contacts[1] == nil && profiles.contacts[900_001] != nil)
	}
}
