//
//  BackupContainmentTests.swift
//  MeshtasticTests
//
//  One rule decides whether a backup copy may be replaced: the copy that takes its place has to
//  be proven to hold everything in it. Everything else is kept aside.
//

import Testing
import Foundation
import SwiftData
@testable import Meshtastic

@MainActor
private enum Lineage {
	static let day: TimeInterval = 86_400

	/// A backup entry as the index records one.
	static func entry(
		nodeNum: Int64 = 4242, deviceId: String? = "abcd", path: String? = nil, kept: Bool = false,
		run: String? = "run-a", sequence: Int? = 1, checked: Bool? = true, createdAt: Date = Stores.start
	) -> BackupEntry {
		BackupEntry(nodeNum: nodeNum, deviceId: deviceId, nodeName: nil, createdAt: createdAt, fileSize: 1, checksum: "x",
					backupPath: path ?? (kept ? BackupKey.newKeptKey() : (deviceId ?? BackupKey.forNode(nodeNum))),
					secretsCleared: true, keptAside: kept ? true : nil, storeID: run, storeSequence: sequence, checked: checked)
	}

	/// Whether any file anywhere under the folder holds the text.
	static func anyFile(under folder: URL, holds text: String) -> Bool {
		guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { return false }
		for case let file as URL in files where ((try? Data(contentsOf: file)) ?? Data()).range(of: Data(text.utf8)) != nil {
			return true
		}
		return false
	}

	static func stagedDirectories() -> Set<String> {
		Set(((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
			.filter { $0.hasPrefix("staged-backup-") })
	}

	static func describe(_ result: NodeBackupResult) -> String {
		switch result {
		case .success(let entry): return "success(\(entry.backupPath))"
		case .skipped(let reason): return "skipped(\(reason))"
		case .noBackupFound: return "noBackupFound"
		}
	}
}

// MARK: - H-37-1: the rule

@Suite("A copy is replaced only by one proven to hold everything in it", .serialized)
@MainActor
struct BackupContainmentRuleTests {

	@Test func theRule() {
		let existing = Lineage.entry(run: "run-a", sequence: 1)
		#expect(NodeBackupManager.mayReplace(existing, with: Lineage.entry(run: "run-a", sequence: 2)), "later in the same run")
		#expect(NodeBackupManager.mayReplace(existing, with: Lineage.entry(run: "run-a", sequence: 1)), "the same position")
		#expect(!NodeBackupManager.mayReplace(existing, with: Lineage.entry(run: "run-a", sequence: 0)), "earlier in the run: the existing copy is newer")
		#expect(!NodeBackupManager.mayReplace(existing, with: Lineage.entry(run: "run-b", sequence: 9)), "another run")
		#expect(!NodeBackupManager.mayReplace(existing, with: Lineage.entry(run: nil, sequence: 9)), "no run recorded")
		#expect(!NodeBackupManager.mayReplace(Lineage.entry(run: nil), with: Lineage.entry(run: "run-a", sequence: 2)), "the existing copy's run isn't known")
		#expect(!NodeBackupManager.mayReplace(Lineage.entry(sequence: nil), with: Lineage.entry(run: "run-a", sequence: 2)), "the existing copy's position isn't known")
		#expect(!NodeBackupManager.mayReplace(existing, with: Lineage.entry(run: "run-a", sequence: 2, checked: nil)), "a copy that wasn't checked")
		#expect(!NodeBackupManager.mayReplace(existing, with: Lineage.entry(deviceId: "ef01", run: "run-a", sequence: 2)), "another radio")
		#expect(!NodeBackupManager.mayReplace(Lineage.entry(deviceId: nil), with: Lineage.entry(deviceId: "abcd", run: "run-a", sequence: 2)), "a node-number copy isn't proven to be a radio with a device id")
		#expect(NodeBackupManager.mayReplace(Lineage.entry(deviceId: nil), with: Lineage.entry(deviceId: nil, run: "run-a", sequence: 2)), "the same number where neither has a device id")
		#expect(!NodeBackupManager.mayReplace(Lineage.entry(nodeNum: 4242, deviceId: nil), with: Lineage.entry(nodeNum: 5151, deviceId: nil, run: "run-a", sequence: 2)))
		#expect(!NodeBackupManager.mayReplace(Lineage.entry(nodeNum: 0, deviceId: "abcd"), with: Lineage.entry(run: "run-a", sequence: 2)), "a copy whose radio couldn't be read")
		// A kept copy is held by a later copy of the same run (so the limit may remove it), never the other way round.
		#expect(NodeBackupManager.mayReplace(Lineage.entry(kept: true, run: "run-a", sequence: 2), with: Lineage.entry(run: "run-a", sequence: 3)))
		#expect(!NodeBackupManager.mayReplace(Lineage.entry(run: "run-a", sequence: 3), with: Lineage.entry(kept: true, run: "run-a", sequence: 2)))
	}

	/// (a) A `node-` copy and a device copy of one run, the newer dated ahead of the clock so a
	/// restore picks the older by date. After the next backup, the newer chats are still on disk.
	@Test func theOlderOfTwoCopiesOfOneRunIsRestoredAndTheNewerStays() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let deviceId = Data([0x0A, 0x0B, 0x0C, 0x0D])
		let deviceKey = try #require(BackupKey.forDevice(deviceId))
		let base = dir.appendingPathComponent("Backups", isDirectory: true)
		let now = Date()
		let older = base.appendingPathComponent("\(deviceKey)/Meshtastic.store")
		try Stores.makeCopy(at: older, scratch: dir, nodeNum: 4242, deviceId: deviceId, text: "SHARED", sentAt: now - 10 * Lineage.day)
		let newer = base.appendingPathComponent("node-4242/Meshtastic.store")
		try Stores.makeCopy(at: newer, scratch: dir, nodeNum: 4242, deviceId: deviceId, text: "NEWER-AHEAD", sentAt: now + 3 * Lineage.day)
		var index = BackupIndex()
		index.liveStoreID = "run-a"
		index.liveStoreSequence = 2
		for entry in [
			Lineage.entry(deviceId: deviceKey, path: deviceKey, run: "run-a", sequence: 1),
			Lineage.entry(deviceId: nil, path: "node-4242", run: "run-a", sequence: 2)
		] {
			var dated = entry
			dated.checksum = try Stores.sha256(base.appendingPathComponent("\(entry.backupPath)/Meshtastic.store"))
			index.entries[dated.key] = dated
		}
		try JSONEncoder().encode(index).write(to: base.appendingPathComponent("backup-index.json"))

		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		let live = try Stores.openStore(at: liveURL)
		let backups = NodeBackupManager(baseURL: base, activeStoreURL: liveURL)
		await backups.waitForMaintenance()
		guard case .success(let used) = await backups.restoreFromBackup(forNode: 4242, into: live) else {
			Issue.record("restore failed"); return
		}
		#expect(used.backupPath == deviceKey, "the date rule picks the device copy")
		#expect(used.storeSequence == 0 && used.storeID != "run-a", "the restored copy starts a new run")

		// More chats, then the next backup of this radio.
		try Stores.fill(live, nodeNum: nil, text: "AFTER", sentAt: now - Lineage.day)
		guard case .success(let next) = await backups.createBackup(forNode: 4242, deviceId: deviceId, nodeName: nil) else {
			Issue.record("the next backup failed"); return
		}
		await backups.waitForMaintenance()
		#expect(next.storeID == used.storeID && next.storeSequence == 1)
		#expect(Lineage.anyFile(under: base, holds: "NEWER-AHEAD"), "the newer copy's chats are still on disk")
		#expect(Stores.holds("AFTER", in: base.appendingPathComponent(deviceKey)), "the radio's folder has the new copy")
		#expect(backups.listBackups().filter { $0.nodeNum == 4242 }.count == 2, "the newer one is kept beside it, not deleted")
	}

	/// (b) No run recorded, or a lost index: no copy is held, and the existing copy is kept aside.
	@Test func noRunMeansNotHeld() async throws {
		// The index as the build before runs wrote it, and a store the radio filled fresh.
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let deviceId = Data([0xB1, 0xB2, 0xB3, 0xB4])
		let key = try #require(BackupKey.forDevice(deviceId))
		let base = dir.appendingPathComponent("Backups", isDirectory: true)
		let old = base.appendingPathComponent("\(key)/Meshtastic.store")
		try Stores.makeCopy(at: old, scratch: dir, nodeNum: 0xB1B1, deviceId: deviceId, text: "B-OLD-CHATS", sentAt: Stores.start)
		try Stores.writeIndex([BackupEntry(nodeNum: 0xB1B1, deviceId: key, nodeName: nil, createdAt: Stores.start, fileSize: 1,
										   checksum: try Stores.sha256(old), backupPath: key, secretsCleared: true)], to: base)
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		try Stores.fill(try Stores.openStore(at: liveURL), nodeNum: 0xB1B1, deviceId: deviceId, text: "B-FRESH-CHATS", sentAt: Stores.start.addingTimeInterval(Lineage.day))
		let manager = NodeBackupManager(baseURL: base, activeStoreURL: liveURL)
		guard case .success = await manager.createBackup(forNode: 0xB1B1, deviceId: deviceId, nodeName: nil) else {
			Issue.record("backup failed"); return
		}
		await manager.waitForMaintenance()
		#expect(Lineage.anyFile(under: base, holds: "B-OLD-CHATS"), "the first backup after the update keeps the earlier copy")
		#expect(manager.listBackups().contains { $0.keptAside == true && $0.nodeNum == 0xB1B1 })

		// e5: a backup, a clear, a fresh store, then the index is lost before the next backup.
		let dir2 = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir2) }
		let base2 = dir2.appendingPathComponent("Backups", isDirectory: true)
		let live2 = dir2.appendingPathComponent("Live/Meshtastic.store")
		try Stores.fill(try Stores.openStore(at: live2), nodeNum: 8181, deviceId: deviceId, text: "E5-OLD-CHATS", sentAt: Stores.start)
		let first = NodeBackupManager(baseURL: base2, activeStoreURL: live2)
		guard case .success = await first.createBackup(forNode: 8181, deviceId: deviceId, nodeName: nil) else {
			Issue.record("first backup failed"); return
		}
		await first.waitForMaintenance()
		first.liveStoreWasEmptied()
		for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: live2.path + suffix) }
		try Stores.fill(try Stores.openStore(at: live2), nodeNum: 8181, deviceId: deviceId, text: "E5-FRESH", sentAt: Stores.start.addingTimeInterval(60))
		try Data("{ not json".utf8).write(to: base2.appendingPathComponent("backup-index.json"))
		let relaunched = NodeBackupManager(baseURL: base2, activeStoreURL: live2)
		await relaunched.waitForMaintenance()
		guard case .success = await relaunched.createBackup(forNode: 8181, deviceId: deviceId, nodeName: nil) else {
			Issue.record("second backup failed"); return
		}
		await relaunched.waitForMaintenance()
		#expect(Lineage.anyFile(under: base2, holds: "E5-OLD-CHATS"), "a lost index doesn't make the old copy held")
	}

	/// (c) Every copy is checked: a damaged live store isn't taken for a copy, and the reason is
	/// in the user's words.
	@Test func anUncheckedCopyIsNeverKept() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		try Stores.makeCopy(at: liveURL, scratch: dir, nodeNum: 4242, deviceId: Data([0x42, 0x42]), text: String(repeating: "message body ", count: 20), sentAt: Stores.start, count: 1500)
		let base = dir.appendingPathComponent("Backups", isDirectory: true)
		let sound = NodeBackupManager(baseURL: base, activeStoreURL: liveURL)
		guard case .success(let good) = await sound.createBackup(forNode: 4242, deviceId: Data([0x42, 0x42]), nodeName: nil) else {
			Issue.record("the sound backup failed"); return
		}
		await sound.waitForMaintenance()
		let goodBytes = try Data(contentsOf: base.appendingPathComponent("\(good.backupPath)/Meshtastic.store"))

		// Damage pages in the middle of the live store (its WAL folded in first).
		try NodeBackupManager.runSQLiteCompaction(at: liveURL)
		let size = try FileManager.default.attributesOfItem(atPath: liveURL.path)[.size] as? Int ?? 0
		let handle = try FileHandle(forWritingTo: liveURL)
		try handle.seek(toOffset: UInt64(size / 2 / 4096 * 4096))
		try handle.write(contentsOf: Data(repeating: 0xA5, count: 4096 * 8))
		try handle.close()

		// Backup Now's call, with no verification asked for: still checked.
		let result = await sound.createBackup(forNode: 4242, deviceId: Data([0x42, 0x42]), nodeName: nil)
		await sound.waitForMaintenance()
		guard case .skipped(let reason) = result else {
			Issue.record("a damaged store was accepted as a copy: \(Lineage.describe(result))"); return
		}
		#expect(reason == NodeBackupManager.plainReason(for: BackupError.copyUnreadable))
		#expect(!reason.contains("SQLite") && !reason.contains("Error") && !reason.contains("code"))
		#expect(try Data(contentsOf: base.appendingPathComponent("\(good.backupPath)/Meshtastic.store")) == goodBytes, "the sound copy is untouched")
		#expect(!Stores.names(in: base).contains { $0.hasPrefix(".incoming-") })
	}

	/// (d) A `node-N` copy whose record is another radio's survives a backup and a connect of
	/// this radio, and isn't taken for this radio's.
	@Test func aNodeCopyOfAnotherRadioSurvivesThisRadio() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let mine = Data([0x11, 0x11]), other = Data([0x22, 0x22])
		let base = dir.appendingPathComponent("Backups", isDirectory: true)
		try Stores.makeCopy(at: base.appendingPathComponent("node-4242/Meshtastic.store"), scratch: dir,
							nodeNum: 4242, deviceId: other, peripheralId: "PER-X", text: "OTHER-RADIO", sentAt: Stores.start)
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		try Stores.fill(try Stores.openStore(at: liveURL), nodeNum: 4242, deviceId: mine, peripheralId: "PER-X", text: "MINE", sentAt: Stores.start.addingTimeInterval(60))
		let backups = NodeBackupManager(baseURL: base, activeStoreURL: liveURL)
		await backups.waitForMaintenance()

		// Connecting: the node copy isn't this radio's, so nothing is re-keyed onto this radio.
		await backups.adoptLegacyBackups(deviceId: mine, nodeNum: 4242, peripheralId: "PER-X")
		#expect(backups.listBackups().first { $0.backupPath == "node-4242" }?.deviceId == nil, "not re-keyed")
		#expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("1111").path))

		// A backup of this radio, then connecting again.
		guard case .success(let entry) = await backups.createBackup(forNode: 4242, deviceId: mine, nodeName: nil) else {
			Issue.record("backup failed"); return
		}
		await backups.waitForMaintenance()
		#expect(entry.backupPath == "1111")
		await backups.adoptLegacyBackups(deviceId: mine, nodeNum: 4242, peripheralId: "PER-X")
		await backups.waitForMaintenance()
		#expect(Lineage.anyFile(under: base, holds: "OTHER-RADIO"), "the other radio's chats are on disk")
		#expect(Stores.holds("MINE", in: base.appendingPathComponent("1111")))
	}

	/// (f) The folder an earlier build moved aside for a moment during a replacement is kept at
	/// the next open, and the copy that never went in goes.
	@Test func aStoppedReplacementKeepsTheOldCopy() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let base = dir.appendingPathComponent("Backups", isDirectory: true)
		try Stores.makeCopy(at: base.appendingPathComponent(".replaced-0001/Meshtastic.store"), scratch: dir, nodeNum: 4242, text: "OLD-COPY", sentAt: Stores.start)
		try Stores.makeCopy(at: base.appendingPathComponent(".incoming-0002/Meshtastic.store"), scratch: dir, nodeNum: 4242, text: "NEW-COPY", sentAt: Stores.start.addingTimeInterval(60))
		try Stores.writeIndex([Lineage.entry(deviceId: nil, path: "node-4242", run: nil, sequence: nil, checked: nil)], to: base)

		let backups = NodeBackupManager(baseURL: base)
		await backups.waitForMaintenance()

		#expect(Lineage.anyFile(under: base, holds: "OLD-COPY"), "the old copy is back as a kept copy")
		let kept = try #require(backups.listBackups().first { $0.keptAside == true })
		#expect(kept.nodeNum == 4242)
		#expect(!Stores.names(in: base).contains { $0.hasPrefix(".incoming-") || $0.hasPrefix(".replaced-") })
	}
}

// MARK: - H-37-2, H-37-3, H-37-10: restores and connects

@Suite("Restores and connects never lose the newer copy", .serialized)
@MainActor
struct BackupLineageTests {

	/// Verifier round 36: a kept copy restored by key, then the next backup of that radio.
	@Test func restoringAKeptCopyByKeyThenTheNextBackup() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let base = dir.appendingPathComponent("Backups", isDirectory: true)
		let radioB: Int64 = 0xB1B1
		let idB = Data([0xB1, 0xB2, 0xB3, 0xB4])
		let keyB = try #require(BackupKey.forDevice(idB))

		let l1URL = dir.appendingPathComponent("L1/Meshtastic.store")
		let l1 = try Stores.openStore(at: l1URL)
		try Stores.fill(l1, nodeNum: radioB, deviceId: idB, text: "B1-CHATS", sentAt: Stores.start)
		let m1 = NodeBackupManager(baseURL: base, activeStoreURL: l1URL)
		guard case .success = await m1.createBackup(forNode: radioB, deviceId: idB, nodeName: nil) else { Issue.record("first backup failed"); return }
		guard case .success(let kept) = await m1.keepCopyOfLiveStore(forNode: radioB, deviceId: idB, nodeName: nil, verifyingRadioRecord: true) else {
			Issue.record("kept copy failed"); return
		}
		try Stores.fill(l1, nodeNum: nil, text: "B2-NEWER-CHATS", sentAt: Stores.start.addingTimeInterval(3600))
		guard case .success = await m1.createBackup(forNode: radioB, deviceId: idB, nodeName: nil) else { Issue.record("second backup failed"); return }
		await m1.waitForMaintenance()
		m1.liveStoreWasEmptied()
		#expect(Stores.holds("B2-NEWER-CHATS", in: base.appendingPathComponent(keyB)))

		// On another radio now. Backup Management restores B's kept copy by its key.
		m1.liveStoreWasEmptied()
		let l2URL = dir.appendingPathComponent("L2/Meshtastic.store")
		let l2 = try Stores.openStore(at: l2URL)
		guard case .success = await m1.restoreFromBackup(forNode: radioB, key: kept.key, into: l2) else { Issue.record("restore failed"); return }
		await m1.waitForMaintenance()

		// The next backup of B: the reset when the other radio reconnects, or a switch.
		let m2 = NodeBackupManager(baseURL: base, activeStoreURL: l2URL)
		await m2.waitForMaintenance()
		guard case .success = await m2.createBackup(forNode: radioB, deviceId: idB, nodeName: nil) else { Issue.record("next backup failed"); return }
		await m2.waitForMaintenance()
		#expect(Lineage.anyFile(under: base, holds: "B2-NEWER-CHATS"), "the newer chats are still on disk")
	}

	/// Breaker round 36 e1, e2, e4, and an unreadable duplicate: connecting deletes nothing on
	/// the strength of dates. e3 (sane dates) is the control: its chats are on disk either way.
	@Test func aConnectNeverDeletesOnDatesAlone() async throws {
		let now = Date()
		let shapes: [(name: String, older: Date, newer: Date, unreadable: Bool)] = [
			("e1 ahead", now - 10 * Lineage.day, now + 3 * Lineage.day, false),
			("e2 clock set back", now + 2 * Lineage.day, now + 5 * Lineage.day, false),
			("e3 control", now - 10 * Lineage.day, now - 2 * Lineage.day, false),
			("e4 equal", now - 5 * Lineage.day, now - 5 * Lineage.day, false),
			("unreadable duplicate", now - 10 * Lineage.day, now - 2 * Lineage.day, true)
		]
		for shape in shapes {
			let dir = try Stores.tempDir()
			defer { try? FileManager.default.removeItem(at: dir) }
			let deviceId = Data([0x3A, 0x3B, 0x3C, 0x3D])
			let deviceKey = try #require(BackupKey.forDevice(deviceId))
			let base = dir.appendingPathComponent("Backups", isDirectory: true)
			try Stores.makeCopy(at: base.appendingPathComponent("\(deviceKey)/Meshtastic.store"), scratch: dir, nodeNum: 7171, deviceId: deviceId, text: "DEVICE-COPY", sentAt: shape.older)
			let nodeFolder = base.appendingPathComponent("node-7171", isDirectory: true)
			if shape.unreadable {
				try FileManager.default.createDirectory(at: nodeFolder, withIntermediateDirectories: true)
				try Data("UNREADABLE-DUPLICATE".utf8).write(to: nodeFolder.appendingPathComponent("Meshtastic.store"))
			} else {
				try Stores.makeCopy(at: nodeFolder.appendingPathComponent("Meshtastic.store"), scratch: dir, nodeNum: 7171, deviceId: deviceId, text: "ONLY-IN-NODE-COPY", sentAt: shape.newer)
			}
			let backups = NodeBackupManager(baseURL: base)
			await backups.waitForMaintenance()
			await backups.adoptLegacyBackups(deviceId: deviceId, nodeNum: 7171, peripheralId: nil)
			await backups.waitForMaintenance()
			let marker = shape.unreadable ? "UNREADABLE-DUPLICATE" : "ONLY-IN-NODE-COPY"
			#expect(Lineage.anyFile(under: base, holds: marker), "\(shape.name): the node copy's chats are on disk")
			#expect(Lineage.anyFile(under: base, holds: "DEVICE-COPY"), "\(shape.name)")
		}
	}

	/// The reset's restore for a radio that connects: by node number, or by device id for a
	/// renumbered radio. The live store then continues from that copy, so the radio's next
	/// backup takes its place rather than keeping it aside.
	@Test func theRestoredCopyIsReplacedByTheNextBackup() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let deviceId = Data([0xC1, 0xC2, 0xC3, 0xC4])
		let base = dir.appendingPathComponent("Backups", isDirectory: true)
		let firstURL = dir.appendingPathComponent("First/Meshtastic.store")
		try Stores.fill(try Stores.openStore(at: firstURL), nodeNum: 1000, deviceId: deviceId, text: "BEFORE-RENUMBER", sentAt: Stores.start)
		let first = NodeBackupManager(baseURL: base, activeStoreURL: firstURL)
		guard case .success = await first.createBackup(forNode: 1000, deviceId: deviceId, nodeName: nil) else { Issue.record("backup failed"); return }
		await first.waitForMaintenance()
		first.liveStoreWasEmptied()

		// The radio comes back under a new number: found by its device id.
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		let live = try Stores.openStore(at: liveURL)
		let manager = NodeBackupManager(baseURL: base, activeStoreURL: liveURL)
		guard case .success = await manager.restoreFromBackup(forNode: 2000, deviceId: deviceId, key: nil, into: live) else {
			Issue.record("the renumbered radio's backup wasn't found"); return
		}
		#expect(try Stores.payloads(in: live).contains { $0.hasPrefix("BEFORE-RENUMBER") })
		guard case .noBackupFound = await manager.restoreFromBackup(forNode: 2000, into: try Stores.openStore(at: dir.appendingPathComponent("X/Meshtastic.store"))) else {
			Issue.record("found by number alone"); return
		}

		// Its next switch-away replaces the copy; nothing is kept aside.
		try Stores.fill(live, nodeNum: 2000, deviceId: deviceId, text: "AFTER-RENUMBER", sentAt: Stores.start.addingTimeInterval(60))
		guard case .success = await manager.createBackup(forNode: 2000, deviceId: deviceId, nodeName: nil) else { Issue.record("next backup failed"); return }
		await manager.waitForMaintenance()
		let listed = manager.listBackups()
		#expect(listed.count == 1 && listed.first?.keptAside != true, "replaced, not kept aside: \(listed.map(\.backupPath))")
		#expect(Lineage.anyFile(under: base, holds: "AFTER-RENUMBER"))
	}

	/// A second my-node-info while the first decision is still running waits for it; the
	/// identity rule itself never takes a port or an address for a radio.
	@Test func whoTheRadioIs() {
		let store = [
			AccessoryManager.StoreRadio(nodeNum: 4242, deviceId: Data([0xAA]), peripheralId: "BLE-A"),
			AccessoryManager.StoreRadio(nodeNum: 5151, deviceId: nil, peripheralId: "BLE-B")
		]
		typealias Link = (peripheralId: String, transport: TransportType)
		#expect(AccessoryManager.identifyRadio(nodeNum: 4242, deviceId: Data([0x99]), link: Link("ANY", .serial), among: store) == .ownRadio, "the number is proof")
		#expect(AccessoryManager.identifyRadio(nodeNum: 7777, deviceId: Data([0xAA]), link: Link("PORT", .serial), among: store) == .renumbered(from: 4242), "the device id is proof over any link")
		#expect(AccessoryManager.identifyRadio(nodeNum: 7777, deviceId: Data(), link: Link("BLE-B", .ble), among: store) == .renumbered(from: 5151), "a Bluetooth id, where neither side has a device id")
		#expect(AccessoryManager.identifyRadio(nodeNum: 7777, deviceId: Data([0xBB]), link: Link("BLE-B", .ble), among: store) == .renumbered(from: 5151), "the record has no device id to say otherwise")
		#expect(AccessoryManager.identifyRadio(nodeNum: 7777, deviceId: Data([0xBB]), link: Link("BLE-A", .ble), among: store) == .different, "two device ids that differ are two radios")
		#expect(AccessoryManager.identifyRadio(nodeNum: 7777, deviceId: Data(), link: Link("BLE-A", .ble), among: store) == .renumbered(from: 4242), "a Bluetooth id, where this radio reports no device id to say otherwise")
		#expect(AccessoryManager.identifyRadio(nodeNum: 7777, deviceId: Data([0xBB]), link: Link("BLE-B", .serial), among: store) == .different, "a port isn't a radio")
		#expect(AccessoryManager.identifyRadio(nodeNum: 7777, deviceId: Data(), link: Link("BLE-B", .tcp), among: store) == .different, "nor is an address")
		#expect(AccessoryManager.identifyRadio(nodeNum: 7777, deviceId: Data(), link: nil, among: store) == .different)
		#expect(AccessoryManager.identifyRadio(nodeNum: 7777, deviceId: Data(), link: Link("BLE-A", .ble), among: []) == .different)
	}
}

// MARK: - H-37-4, H-37-6, H-37-13: folders

@Suite("Nothing set aside is deleted, and every copy of a radio can be reached or removed", .serialized)
@MainActor
struct BackupFolderTests {

	/// Verifier round 36 V-36-S2: a NodeBackups folder in Documents beside a folder here that
	/// holds only a copy set aside and an index that couldn't be read.
	@Test func aDocumentsFolderBesideOnlyADamagedCopy() throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let appSupport = dir.appendingPathComponent("AppSupport", isDirectory: true)
		let documents = dir.appendingPathComponent("Documents", isDirectory: true)
		let here = appSupport.appendingPathComponent("NodeBackups", isDirectory: true)
		try FileManager.default.createDirectory(at: here.appendingPathComponent("node-4242.damaged-1700000000"), withIntermediateDirectories: true)
		try Data("DAMAGED-BUT-MINE".utf8).write(to: here.appendingPathComponent("node-4242.damaged-1700000000/Meshtastic.store"))
		try Data("{}garbage".utf8).write(to: here.appendingPathComponent("backup-index.unreadable-1700000001.json"))
		try Stores.makeCopy(at: documents.appendingPathComponent("NodeBackups/node-5151/Meshtastic.store"), scratch: dir, nodeNum: 5151, text: "PUT-BACK", sentAt: Stores.start)

		let base = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)

		#expect(base == here)
		#expect(Lineage.anyFile(under: here, holds: "DAMAGED-BUT-MINE"), "the copy set aside is still on disk")
		#expect(FileManager.default.fileExists(atPath: here.appendingPathComponent("backup-index.unreadable-1700000001.json").path))
		#expect(Stores.holds("PUT-BACK", in: here.appendingPathComponent("node-5151")))
		#expect(!FileManager.default.fileExists(atPath: documents.appendingPathComponent("NodeBackups").path))

		// And an index with a run in it counts too.
		let dir2 = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir2) }
		let here2 = dir2.appendingPathComponent("AppSupport/NodeBackups", isDirectory: true)
		var index = BackupIndex()
		index.liveStoreID = "run-live"
		try FileManager.default.createDirectory(at: here2, withIntermediateDirectories: true)
		try JSONEncoder().encode(index).write(to: here2.appendingPathComponent("backup-index.json"))
		try Stores.makeCopy(at: dir2.appendingPathComponent("Documents/NodeBackups/node-5151/Meshtastic.store"), scratch: dir2, nodeNum: 5151, text: "PUT-BACK", sentAt: Stores.start)
		_ = NodeBackupManager.resolveBackupBaseURL(documents: dir2.appendingPathComponent("Documents"), appSupport: dir2.appendingPathComponent("AppSupport"))
		let kept = try JSONDecoder().decode(BackupIndex.self, from: Data(contentsOf: here2.appendingPathComponent("backup-index.json")))
		#expect(kept.liveStoreID == "run-live", "the live run isn't lost")
		#expect(Stores.holds("PUT-BACK", in: here2.appendingPathComponent("node-5151")))
	}

	/// A copy put back in Documents with the same name as the one here, newer by what's in it: it
	/// is the radio's backup, the one here the kept copy, and the live store doesn't hold it.
	@Test func aNewerCopyPutBackInDocumentsWins() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let deviceId = Data([0xAB, 0xCD])
		let appSupport = dir.appendingPathComponent("AppSupport", isDirectory: true)
		let documents = dir.appendingPathComponent("Documents", isDirectory: true)
		let hereStore = appSupport.appendingPathComponent("NodeBackups/abcd/Meshtastic.store")
		try Stores.makeCopy(at: hereStore, scratch: dir, nodeNum: 4242, deviceId: deviceId, text: "HERE-OLDER", sentAt: Stores.start)
		var index = BackupIndex()
		index.liveStoreID = "run-a"
		index.liveStoreSequence = 1
		var entry = Lineage.entry(deviceId: "abcd", path: "abcd", run: "run-a", sequence: 1)
		entry.checksum = try Stores.sha256(hereStore)
		index.entries[entry.key] = entry
		try JSONEncoder().encode(index).write(to: appSupport.appendingPathComponent("NodeBackups/backup-index.json"))
		try Stores.makeCopy(at: documents.appendingPathComponent("NodeBackups/abcd/Meshtastic.store"), scratch: dir,
							nodeNum: 4242, deviceId: deviceId, text: "PUT-BACK-NEWER", sentAt: Stores.start.addingTimeInterval(5 * Lineage.day))

		let base = NodeBackupManager.resolveBackupBaseURL(documents: documents, appSupport: appSupport)
		let live = try Stores.openStore(at: dir.appendingPathComponent("Live/Meshtastic.store"))
		let backups = NodeBackupManager(baseURL: base, activeStoreURL: dir.appendingPathComponent("Live/Meshtastic.store"))
		await backups.waitForMaintenance()

		#expect(Stores.holds("PUT-BACK-NEWER", in: base.appendingPathComponent("abcd")))
		#expect(Lineage.anyFile(under: base, holds: "HERE-OLDER"), "the one here is kept")
		let listed = backups.listBackups()
		let radios = try #require(listed.first { $0.backupPath == "abcd" })
		#expect(radios.storeID == nil, "the live store didn't come from the copy put back")
		#expect(listed.contains { $0.keptAside == true && $0.nodeNum == 4242 })
		guard case .success(let used) = await backups.restoreFromBackup(forNode: 4242, into: live) else { Issue.record("restore failed"); return }
		#expect(used.backupPath == "abcd")
		#expect(try Stores.payloads(in: live).contains { $0.hasPrefix("PUT-BACK-NEWER") })
	}

	/// Forget removes the radio's listed copies and the ones set aside as damaged; another radio's
	/// stay. A folder whose key is already another's is listed as a kept copy, so it can be seen.
	@Test func forgetRemovesEveryCopyOfTheRadio() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let base = dir.appendingPathComponent("Backups", isDirectory: true)
		let fm = FileManager.default
		for name in ["node-4242.damaged-1", "abcd.damaged-2", "node-5151.damaged-3"] {
			try fm.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true)
			try Data(name.utf8).write(to: base.appendingPathComponent("\(name)/Meshtastic.store"))
		}
		try Stores.makeCopy(at: base.appendingPathComponent("abcd/Meshtastic.store"), scratch: dir, nodeNum: 4242, deviceId: Data([0xAB, 0xCD]), text: "MINE", sentAt: Stores.start)
		try Stores.makeCopy(at: base.appendingPathComponent("node-5151/Meshtastic.store"), scratch: dir, nodeNum: 5151, text: "OTHERS", sentAt: Stores.start)
		// An unlisted folder whose key is taken: the legacy folder "1234" is listed under key "abcd".
		try Stores.makeCopy(at: base.appendingPathComponent("1234/Meshtastic.store"), scratch: dir, nodeNum: 4242, deviceId: Data([0xAB, 0xCD]), text: "LEGACY-FOLDER", sentAt: Stores.start.addingTimeInterval(60))
		var legacy = Lineage.entry(deviceId: "abcd", path: "1234", run: nil, sequence: nil, checked: nil)
		legacy.checksum = try Stores.sha256(base.appendingPathComponent("1234/Meshtastic.store"))
		try Stores.writeIndex([legacy], to: base)

		let backups = NodeBackupManager(baseURL: base)
		await backups.waitForMaintenance()
		let listed = backups.listBackups()
		#expect(listed.contains { $0.keptAside == true && $0.nodeNum == 4242 }, "the folder in the key's way is a kept copy: \(listed.map(\.backupPath))")
		#expect(Lineage.anyFile(under: base, holds: "MINE"))

		backups.deleteBackups(forNode: 4242, deviceKey: "abcd")

		#expect(backups.listBackups().map(\.nodeNum) == [5151])
		#expect(!Lineage.anyFile(under: base, holds: "MINE") && !Lineage.anyFile(under: base, holds: "LEGACY-FOLDER"))
		#expect(!fm.fileExists(atPath: base.appendingPathComponent("node-4242.damaged-1").path))
		#expect(!fm.fileExists(atPath: base.appendingPathComponent("abcd.damaged-2").path))
		#expect(fm.fileExists(atPath: base.appendingPathComponent("node-5151.damaged-3").path), "the other radio's stays")
		#expect(Stores.holds("OTHERS", in: base.appendingPathComponent("node-5151")))
	}
}

// MARK: - H-37-7, H-37-8, H-37-12, H-37-14: checks, the limit, new runs, reasons

@Suite("Checks stage nothing, the limit keeps what nothing holds, and every clear starts a run", .serialized)
@MainActor
struct BackupHousekeepingTests {

	/// Reading a copy stages nothing in tmp and changes nothing in the copy, with or without
	/// SQLite's own check, and reads a copy that still has its WAL.
	@Test func readingACopyStagesNothing() throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let store = dir.appendingPathComponent("Copy/Meshtastic.store")
		try Stores.makeCopy(at: store, scratch: dir, nodeNum: 4242, deviceId: Data([0xAB, 0xCD]), peripheralId: "PER-A", text: "WAL-COPY", sentAt: Stores.start)
		#expect(FileManager.default.fileExists(atPath: store.path + "-wal"), "the copy has its WAL, as a fresh backup does")
		let before = (try Data(contentsOf: store), try Data(contentsOf: URL(fileURLWithPath: store.path + "-wal")))
		let staged = Lineage.stagedDirectories()

		let contents = try #require(NodeBackupManager.readBackup(at: store, checked: true))
		let unchecked = try #require(NodeBackupManager.readBackup(at: store))

		#expect(Lineage.stagedDirectories() == staged, "nothing staged")
		#expect(contents.radios.map(\.nodeNum) == [4242])
		#expect(contents.radios.first?.deviceId == Data([0xAB, 0xCD]) && contents.radios.first?.peripheralId == "PER-A")
		#expect(contents.lastSaved == Stores.start && unchecked.lastSaved == Stores.start)
		#expect(try Data(contentsOf: store) == before.0 && (try Data(contentsOf: URL(fileURLWithPath: store.path + "-wal"))) == before.1, "the copy is unchanged")
		#expect(NodeBackupManager.readBackup(at: dir.appendingPathComponent("Nowhere/Meshtastic.store")) == nil)
		try Data("not a store".utf8).write(to: dir.appendingPathComponent("garbage.store"))
		#expect(NodeBackupManager.readBackup(at: dir.appendingPathComponent("garbage.store")) == nil)
	}

	/// The space check counts the store's own size, and the refusal is the plain sentence.
	@Test func theSpaceCheckIsRealAndPlain() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		try Stores.fill(try Stores.openStore(at: liveURL), nodeNum: 4242, text: "LIVE", sentAt: Stores.start)
		let backups = NodeBackupManager(baseURL: dir.appendingPathComponent("Backups", isDirectory: true), activeStoreURL: liveURL)
		// Room for the margin, but not for the store as well.
		backups.availableSpaceOverride = 50 * 1024 * 1024 + 1
		guard case .skipped(let reason) = await backups.createBackup(forNode: 4242, deviceId: nil, nodeName: nil) else {
			Issue.record("a backup was made without room for it"); return
		}
		#expect(reason == NodeBackupManager.notEnoughSpaceReason)
		backups.availableSpaceOverride = nil
		guard case .success = await backups.createBackup(forNode: 4242, deviceId: nil, nodeName: nil) else {
			Issue.record("the backup failed with room for it"); return
		}
		await backups.waitForMaintenance()

		// The system's out-of-space error reads as the same plain sentence.
		#expect(NodeBackupManager.plainReason(for: CocoaError(.fileWriteOutOfSpace)) == NodeBackupManager.notEnoughSpaceReason)
		let posix = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue,
							userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
		#expect(NodeBackupManager.plainReason(for: posix) == NodeBackupManager.notEnoughSpaceReason)
		for reason in [NodeBackupManager.plainReason(for: CocoaError(.fileNoSuchFile)), NodeBackupManager.plainReason(for: nil)] {
			#expect(!reason.contains("NSCocoa") && !reason.contains("file") && !reason.contains("Error"), "\(reason)")
		}
		#expect(AccessoryManager.isRefusal(BackupError.notSaved("why")))
		#expect(!AccessoryManager.isRefusal(AccessoryError.tooManyRetries))
		#expect(!AccessoryManager.isRefusal(nil))
	}

	/// Past the limit, only a copy another copy is proven to hold goes: a radio's only backup and
	/// an unheld kept copy stay however many there are.
	@Test func theLimitDeletesOnlyHeldCopies() async throws {
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let base = dir.appendingPathComponent("Backups", isDirectory: true)
		let deviceId = Data([0xD1, 0xD2])
		// The limit's worth of other radios' only backups, from before runs were recorded.
		var others: [BackupEntry] = []
		for n in 1...NodeBackupManager.maximumBackupCount {
			let folder = base.appendingPathComponent("node-\(n)", isDirectory: true)
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			try Data("ONLY-COPY-\(n)".utf8).write(to: folder.appendingPathComponent("Meshtastic.store"))
			others.append(Lineage.entry(nodeNum: Int64(n), deviceId: nil, path: "node-\(n)", run: nil, sequence: nil, checked: nil,
										createdAt: Stores.start.addingTimeInterval(Double(n))))
		}
		try Stores.writeIndex(others, to: base)
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		let live = try Stores.openStore(at: liveURL)
		try Stores.fill(live, nodeNum: 4242, deviceId: deviceId, text: "MINE-1", sentAt: Stores.start)
		let backups = NodeBackupManager(baseURL: base, activeStoreURL: liveURL)
		await backups.waitForMaintenance()

		// 101 copies, none held by another: everything stays.
		guard case .success = await backups.createBackup(forNode: 4242, deviceId: deviceId, nodeName: nil) else { Issue.record("backup failed"); return }
		await backups.waitForMaintenance()
		#expect(backups.listBackups().count == NodeBackupManager.maximumBackupCount + 1)
		#expect(Lineage.anyFile(under: base, holds: "ONLY-COPY-1"), "the oldest radio's only backup stays")

		// A kept copy of this radio, then more chats and a new backup: the kept copy is held by
		// the new one (same radio, same run, earlier), so it is the one the limit removes.
		guard case .success(let kept) = await backups.keepCopyOfLiveStore(forNode: 4242, deviceId: deviceId, nodeName: nil, verifyingRadioRecord: true) else {
			Issue.record("kept copy failed"); return
		}
		await backups.waitForMaintenance()
		#expect(backups.listBackups().count == NodeBackupManager.maximumBackupCount + 2)
		try Stores.fill(live, nodeNum: nil, text: "MINE-2", sentAt: Stores.start.addingTimeInterval(60))
		guard case .success = await backups.createBackup(forNode: 4242, deviceId: deviceId, nodeName: nil) else { Issue.record("backup failed"); return }
		await backups.waitForMaintenance()
		let listed = backups.listBackups()
		#expect(!listed.contains { $0.key == kept.key }, "the held kept copy went")
		#expect(listed.count == NodeBackupManager.maximumBackupCount + 1, "and nothing else did")
		#expect(Lineage.anyFile(under: base, holds: "ONLY-COPY-1"))
		#expect(Stores.holds("MINE-2", in: base.appendingPathComponent("d1d2")))
	}

	/// Reset NodeDB, Factory Reset and a store that wouldn't open: each starts a new run, even
	/// when the index can't record it at the time, so the next backup keeps the earlier copy.
	@Test func everyClearStartsARun() async throws {
		let suite = "pangea.tests.backups.\(UUID().uuidString)"
		let defaults = try #require(UserDefaults(suiteName: suite))
		defer { defaults.removePersistentDomain(forName: suite) }
		let dir = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let fm = FileManager.default
		let base = dir.appendingPathComponent("Backups", isDirectory: true)
		let deviceId = Data([0xE1, 0xE2])
		let liveURL = dir.appendingPathComponent("Live/Meshtastic.store")
		try Stores.fill(try Stores.openStore(at: liveURL), nodeNum: 4242, deviceId: deviceId, text: "BEFORE-RESET", sentAt: Stores.start)
		let backups = NodeBackupManager(baseURL: base, activeStoreURL: liveURL, defaults: defaults)
		guard case .success = await backups.createBackup(forNode: 4242, deviceId: deviceId, nodeName: nil) else { Issue.record("backup failed"); return }
		await backups.waitForMaintenance()

		// Reset NodeDB while the index is locked: remembered, and started once it can be read.
		let indexURL = base.appendingPathComponent("backup-index.json")
		try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: indexURL.path)
		try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: liveURL.path)
		defer {
			try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: indexURL.path)
			try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: liveURL.path)
		}
		try #require((try? Data(contentsOf: indexURL)) == nil, "the test can only shut the file when not run as root")
		let locked = NodeBackupManager(baseURL: base, activeStoreURL: liveURL, defaults: defaults)
		locked.liveStoreWasEmptied()
		#expect(defaults.bool(forKey: NodeBackupManager.liveStoreReplacedKey), "remembered across a relaunch")
		try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: indexURL.path)
		try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: liveURL.path)
		// The store the radio fills after the reset.
		for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: liveURL.path + suffix) }
		try Stores.fill(try Stores.openStore(at: liveURL), nodeNum: 4242, deviceId: deviceId, text: "AFTER-RESET", sentAt: Stores.start.addingTimeInterval(60))
		guard case .success = await locked.createBackup(forNode: 4242, deviceId: deviceId, nodeName: nil) else { Issue.record("backup after the reset failed"); return }
		await locked.waitForMaintenance()
		#expect(Lineage.anyFile(under: base, holds: "BEFORE-RESET"), "the earlier copy is kept aside")
		#expect(!defaults.bool(forKey: NodeBackupManager.liveStoreReplacedKey))

		// A store that wouldn't open at launch: the flag is set before the manager exists.
		let dir2 = try Stores.tempDir()
		defer { try? FileManager.default.removeItem(at: dir2) }
		let base2 = dir2.appendingPathComponent("Backups", isDirectory: true)
		let live2 = dir2.appendingPathComponent("Live/Meshtastic.store")
		try Stores.fill(try Stores.openStore(at: live2), nodeNum: 4242, deviceId: deviceId, text: "LAST-GOOD", sentAt: Stores.start)
		let before = NodeBackupManager(baseURL: base2, activeStoreURL: live2, defaults: defaults)
		guard case .success = await before.createBackup(forNode: 4242, deviceId: deviceId, nodeName: nil) else { Issue.record("backup failed"); return }
		await before.waitForMaintenance()
		defaults.set(true, forKey: NodeBackupManager.liveStoreReplacedKey)
		for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: live2.path + suffix) }
		try Stores.fill(try Stores.openStore(at: live2), nodeNum: 4242, deviceId: deviceId, text: "EMPTY-THEN-FILLED", sentAt: Stores.start.addingTimeInterval(60))
		let recovered = NodeBackupManager(baseURL: base2, activeStoreURL: live2, defaults: defaults)
		#expect(!defaults.bool(forKey: NodeBackupManager.liveStoreReplacedKey), "recorded at open")
		guard case .success = await recovered.createBackup(forNode: 4242, deviceId: deviceId, nodeName: nil) else { Issue.record("backup failed"); return }
		await recovered.waitForMaintenance()
		#expect(Lineage.anyFile(under: base2, holds: "LAST-GOOD"), "the last good copy is kept aside")
		#expect(recovered.listBackups().contains { $0.keptAside == true })
	}
}

// MARK: - H-37-15: the held record

@Suite("The record of which radios have which secret survives concurrent writes")
struct HeldRecordTests {

	@Test func threeHundredWritesAreAllRecorded() {
		let suite = "pangea.tests.held.\(UUID().uuidString)"
		let service = "pangea.tests.secrets.\(UUID().uuidString)"
		let secrets = RadioSecretStore(service: service, defaultsSuite: suite)
		defer {
			secrets.deleteAll()
			UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
		}
		DispatchQueue.concurrentPerform(iterations: 300) { index in
			secrets.write(Data("pw\(index)".utf8), .wifiPassword, node: Int64(10_000 + index))
		}
		let held = UserDefaults(suiteName: suite)?.stringArray(forKey: "\(RadioSecretStore.heldSecretsKey).\(service)") ?? []
		#expect(held.count == 300)
		#expect(secrets.storedItems().count == 300)
	}
}
