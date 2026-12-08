//
//  NodeBackupManager.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2025.
//

import Foundation
import CryptoKit
import OSLog
import SQLite3
import SwiftData

/// Core backup/restore service for node database snapshots.
///
/// `NodeBackupManager` is `@MainActor`-isolated for state consistency.
/// File I/O operations run on a background thread via `Task.detached` with `.userInitiated` priority.
@MainActor
final class NodeBackupManager: NodeBackupManaging {

	// MARK: - Singleton

	static let shared = NodeBackupManager()

	// MARK: - Constants

	private static let indexFileName = "backup-index.json"
	private static let storeFileName = "Meshtastic.store"
	private static let walFileName = "Meshtastic.store-wal"
	private static let shmFileName = "Meshtastic.store-shm"
	static let maximumBackupCount = 100
	/// Free space a backup needs over and above the size of the copy itself (50 MB).
	private static let minimumFreeDiskSpace: Int64 = 50 * 1024 * 1024
	/// A new copy is written in a folder of this name beside the radio's, and takes that one's
	/// place only once it is complete and checked (see `performBackup`).
	private static let incomingPrefix = ".incoming-"
	/// Where an earlier build put the old copy for a moment on a volume that couldn't swap two
	/// folders in one step. Nothing writes these now; one found at open is kept (see
	/// `sweepUnfinishedCopies`).
	private static let replacedPrefix = ".replaced-"
	/// A copy that failed its check is renamed with this between its name and a time stamp.
	private static let damagedInfix = ".damaged-"
	/// Written in a folder a newer copy put back in Documents has taken (see `moveLeftoverBackups`).
	private static let putBackMarker = ".put-back"
	/// Set in UserDefaults when the live store was replaced where the index couldn't record a new
	/// run: a store that wouldn't open and was set aside at launch, or a clear while the index was
	/// locked. The next time the index is read, the run starts then (see `liveStoreWasEmptied`).
	static let liveStoreReplacedKey = "pangeaLiveStoreReplaced"

	// MARK: - Properties

	private var backupIndex: BackupIndex
	private let backupBaseURL: URL
	/// Test-only redirect for the store `createBackup` copies from. Nil in production.
	private var activeStoreURLOverride: URL?
	/// Test-only stand-in for the free space on the volume. Nil in production.
	var availableSpaceOverride: Int64?
	private let defaults: UserDefaults
	private let fileManager = FileManager.default
	/// The index file is there but locked. Before the first unlock after a restart its file
	/// protection keeps it shut, while listing and deleting folders still work, and Bluetooth
	/// state restoration starts the app in just that state. Meanwhile nothing is checked, listed,
	/// swept or saved, and each use tries the file again (`indexIsReadable`).
	private var indexIsUnreadable = false
	/// Work on backup files that carries on after the call that started it: rebuilding copies
	/// without their WAL and the radio secrets, and listing folders the index had lost. One piece
	/// at a time. Anything that checks a backup against its checksum, or moves or replaces its
	/// files, waits for it first (`waitForMaintenance`): a rebuild changes the file before the
	/// index has its new checksum, and a mismatch deletes the backup.
	private var maintenance: Task<Void, Never>?
	/// The live store was emptied while the index couldn't be read: a new run starts as soon
	/// as it can be (see `liveStoreWasEmptied`).
	private var newRunPending = false

	// MARK: - Initialization

	private init() {
		backupBaseURL = Self.resolveBackupBaseURL()
		activeStoreURLOverride = nil
		defaults = .standard

		// Ensure backup directory exists
		try? FileManager.default.createDirectory(at: backupBaseURL, withIntermediateDirectories: true)
		Self.sweepUnfinishedCopies(in: backupBaseURL)

		backupIndex = BackupIndex()
		openIndex()
	}

	/// Backups live in Application Support, which the Files app and Finder file sharing can't see.
	/// Each one is a full copy of the store: chats, positions and channel keys. Releases based on
	/// Meshtastic 2.7.24 kept them in Documents so they could be copied off the phone, which also
	/// let anyone with the phone unlocked, or a computer it trusts, copy them off. The first launch after updating
	/// moves that folder back here wholesale (the backup index stores paths relative to the folder,
	/// so the move keeps every entry). If the move fails, the Documents folder keeps working for
	/// this launch so no backup is orphaned, and the move is tried again on the next one.
	///
	/// A NodeBackups folder in Documents next to one here that has anything in it is one somebody
	/// put there, a copy taken off the phone and put back, say. It never replaces what's here:
	/// those it has that this folder doesn't move across, and one with the same name as a folder
	/// here comes across as a copy kept beside it, unless it is the newer of the two by what's in
	/// it, when the one here is the copy kept (see `moveLeftoverBackups`). None stays there, or
	/// it would come back once the one here was deleted. The folder here goes only when it holds
	/// nothing at all: a copy set aside for failing its check, an index that couldn't be read,
	/// or an index that records the live store's run all count.
	private nonisolated static func resolveBackupBaseURL() -> URL {
		let fm = FileManager.default
		return resolveBackupBaseURL(
			documents: fm.urls(for: .documentDirectory, in: .userDomainMask).first!,
			appSupport: fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
		)
	}

	/// Testable core of the location resolution/migration — see `resolveBackupBaseURL()`.
	nonisolated static func resolveBackupBaseURL(documents: URL, appSupport: URL) -> URL {
		let fm = FileManager.default
		let privateURL = appSupport.appendingPathComponent("NodeBackups", isDirectory: true)
		let filesURL = documents.appendingPathComponent("NodeBackups", isDirectory: true)

		// Documents is user-writable through the Files app, so only a folder there is ours: a
		// file someone saved under that name is left alone.
		var filesIsDir: ObjCBool = false
		let filesFolderExists = fm.fileExists(atPath: filesURL.path, isDirectory: &filesIsDir) && filesIsDir.boolValue

		if filesFolderExists {
			if !holdsNothing(privateURL) {
				// Listed when the index is next checked (see validateIndexConsistency).
				moveBackups(from: filesURL, missingFrom: privateURL)
				moveLeftoverBackups(from: filesURL, into: privateURL)
			} else {
				do {
					// Empty folders and an index with nothing in it at most.
					if fm.fileExists(atPath: privateURL.path) {
						try fm.removeItem(at: privateURL)
					}
					try fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
					try fm.moveItem(at: filesURL, to: privateURL)
					Logger.data.info("💾 [Backup] Moved node backups out of the Files-visible Documents folder into Application Support")
				} catch {
					Logger.data.error("💾 [Backup] Couldn't move node backups out of Documents, trying again next launch: \(error.localizedDescription, privacy: .public)")
					return filesURL
				}
			}
		}
		try? fm.createDirectory(at: privateURL, withIntermediateDirectories: true)
		protectBackupFolder(privateURL)
		return privateURL
	}

	/// Whether a folder holds nothing worth keeping: it doesn't exist, or has only empty folders
	/// in it and an index that lists no backup and records no run. Anything else (a backup, a
	/// copy set aside, an index that couldn't be read, a run) means it stays.
	nonisolated private static func holdsNothing(_ folder: URL) -> Bool {
		let fm = FileManager.default
		guard fm.fileExists(atPath: folder.path) else { return true }
		guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return false }
		return names.allSatisfy { name in
			let item = folder.appendingPathComponent(name)
			if name == indexFileName {
				guard case .loaded(let index) = readIndex(at: item) else { return false }
				return index.entries.isEmpty && index.liveStoreID == nil
			}
			var isDirectory: ObjCBool = false
			guard fm.fileExists(atPath: item.path, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
			return ((try? fm.contentsOfDirectory(atPath: item.path)) ?? []).isEmpty
		}
	}

	/// Moves each backup folder `source` has and `destination` doesn't. Nothing is replaced or deleted.
	nonisolated private static func moveBackups(from source: URL, missingFrom destination: URL) {
		let fm = FileManager.default
		let names = (try? fm.contentsOfDirectory(atPath: source.path)) ?? []
		for name in names where isBackupDirectoryName(name) {
			let folder = source.appendingPathComponent(name, isDirectory: true)
			// Only a folder with a backup in it: anything else of that name is somebody's own.
			guard fm.fileExists(atPath: folder.appendingPathComponent(storeFileName).path) else { continue }
			let target = destination.appendingPathComponent(name, isDirectory: true)
			guard !fm.fileExists(atPath: target.path) else { continue }
			do {
				try fm.moveItem(at: folder, to: target)
				Logger.backup.info("Moved backup \(name, privacy: .public) in from the NodeBackups folder in Documents")
			} catch {
				Logger.backup.error("Couldn't move backup \(name, privacy: .public) in from Documents: \(error.localizedDescription, privacy: .public)")
			}
		}
	}

	/// What `moveBackups` left in Documents has a folder of the same name here. One of the two
	/// comes across as a copy kept beside the other (see `BackupEntry.keptAside`), listed when
	/// the index is next checked: nothing is lost, and nothing is left there to come back after
	/// the one here is deleted. The newest by what's in it is the radio's backup, as a restore
	/// would choose it: when that is the one put back, it takes the folder, and the one here is
	/// the copy kept. A marker says so, and the index entry for the folder is then made again
	/// from the copy (see `validateIndexConsistency`), with no run: the live store didn't come
	/// from it. The old index there goes too, and the folder once it's empty.
	nonisolated private static func moveLeftoverBackups(from source: URL, into destination: URL) {
		let fm = FileManager.default
		let names = (try? fm.contentsOfDirectory(atPath: source.path)) ?? []
		for name in names where isBackupDirectoryName(name) {
			let folder = source.appendingPathComponent(name, isDirectory: true)
			guard fm.fileExists(atPath: folder.appendingPathComponent(storeFileName).path) else { continue }
			let here = destination.appendingPathComponent(name, isDirectory: true)
			let kept = destination.appendingPathComponent(BackupKey.newKeptKey(), isDirectory: true)
			do {
				if isNewer(folder, than: here) {
					try fm.moveItem(at: here, to: kept)
					do {
						try fm.moveItem(at: folder, to: here)
					} catch {
						try? fm.moveItem(at: kept, to: here)
						throw error
					}
					try? Data().write(to: here.appendingPathComponent(putBackMarker))
					Logger.backup.info("A newer copy of \(name, privacy: .public) was put back in Documents; it is the backup now, and the one here is kept as \(kept.lastPathComponent, privacy: .public)")
				} else {
					try fm.moveItem(at: folder, to: kept)
					Logger.backup.info("Moved backup \(name, privacy: .public) in from Documents beside the one here, as \(kept.lastPathComponent, privacy: .public)")
				}
			} catch {
				Logger.backup.error("Couldn't move backup \(name, privacy: .public) in from Documents: \(error.localizedDescription, privacy: .public)")
			}
		}
		try? fm.removeItem(at: source.appendingPathComponent(indexFileName))
		if let left = try? fm.contentsOfDirectory(atPath: source.path), left.isEmpty {
			try? fm.removeItem(at: source)
		}
	}

	/// Whether the copy in one folder was last added to after the copy in another, by what's in
	/// them (see `BackupContents.lastSaved`). False unless both say when, and they differ.
	nonisolated private static func isNewer(_ folder: URL, than other: URL) -> Bool {
		guard let date = readBackup(at: folder.appendingPathComponent(storeFileName))?.lastSaved,
			  let otherDate = readBackup(at: other.appendingPathComponent(storeFileName))?.lastSaved else { return false }
		return date > otherDate
	}

	/// What a backup that stopped part way leaves. A copy that was still being written goes: the
	/// radio's own folder is untouched until a copy is complete, and the index has no record of
	/// it. An old copy an earlier build moved out of the way for a moment is kept, as a copy of
	/// its own (listed from what's in it when the index is next checked): the copy that was to
	/// take its place may never have gone in. Run before the index opens, when no backup can be
	/// under way.
	nonisolated private static func sweepUnfinishedCopies(in baseURL: URL) {
		let fm = FileManager.default
		let names = (try? fm.contentsOfDirectory(atPath: baseURL.path)) ?? []
		for name in names where name.hasPrefix(incomingPrefix) {
			try? fm.removeItem(at: baseURL.appendingPathComponent(name, isDirectory: true))
		}
		for name in names where name.hasPrefix(replacedPrefix) {
			let folder = baseURL.appendingPathComponent(name, isDirectory: true)
			if fm.fileExists(atPath: folder.appendingPathComponent(storeFileName).path) {
				let kept = BackupKey.newKeptKey()
				try? fm.moveItem(at: folder, to: baseURL.appendingPathComponent(kept, isDirectory: true))
				Logger.backup.warning("Kept the copy a backup had moved aside, \(name, privacy: .public), as \(kept, privacy: .public)")
			} else {
				try? fm.removeItem(at: folder)
			}
		}
	}

	/// Sets a backup folder's file protection on it and everything in it (new files take the
	/// folder's), and keeps it in the phone's iCloud and computer backups.
	///
	/// After Pair a Different Radio, a backup is the only copy of the other radio's chats, so it
	/// has to come across to a new phone with the rest of the app's data. The radio secrets don't
	/// come with it: `compactBackupSnapshot` takes them out of every copy. A build that kept the
	/// folder out of device backups set the flag this clears.
	///
	/// The class is the live store's, complete until first unlock, rather than complete: a backup
	/// is taken while connecting, which can happen in the background with the phone locked (a
	/// renumbered radio, or a different radio on the same pairing). Under complete protection that
	/// copy would fail, and the cross-device reset would then clear the store with nothing kept.
	/// A stronger class here would also protect nothing the live store doesn't hold already.
	nonisolated static func protectBackupFolder(_ folder: URL) {
		let fm = FileManager.default
		var values = URLResourceValues()
		values.isExcludedFromBackup = false
		var folderURL = folder
		do {
			try folderURL.setResourceValues(values)
		} catch {
			Logger.backup.error("Couldn't include the backup folder in device backups: \(error.localizedDescription, privacy: .public)")
		}
		let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
		try? fm.setAttributes(protection, ofItemAtPath: folder.path)
		guard let items = fm.enumerator(at: folder, includingPropertiesForKeys: nil) else { return }
		for case let item as URL in items {
			try? fm.setAttributes(protection, ofItemAtPath: item.path)
		}
	}

	/// Initializer for testing with a custom base URL.
	///
	/// `activeStoreURL` points `createBackup` at a store the test owns. Without it the manager reads
	/// the live Application Support store, which the schema-history tests open and replace through
	/// the real `PersistenceController` — so a full parallel run could catch it mid-manipulation and
	/// fail tests that pass in isolation.
	init(baseURL: URL, activeStoreURL: URL? = nil, defaults: UserDefaults = .standard) {
		backupBaseURL = baseURL
		self.activeStoreURLOverride = activeStoreURL
		self.defaults = defaults
		try? FileManager.default.createDirectory(at: backupBaseURL, withIntermediateDirectories: true)
		Self.sweepUnfinishedCopies(in: backupBaseURL)
		backupIndex = BackupIndex()
		openIndex()
	}

	// MARK: - Index Management

	private enum IndexFile {
		case loaded(BackupIndex)
		case missing
		/// There, but it couldn't be read (see `indexIsUnreadable`).
		case unreadable
		/// Read, but not an index this build understands: damaged, or written by another version.
		case undecodable
	}

	nonisolated private static func readIndex(at indexURL: URL) -> IndexFile {
		guard FileManager.default.fileExists(atPath: indexURL.path) else { return .missing }
		guard let data = try? Data(contentsOf: indexURL) else { return .unreadable }
		guard let index = try? JSONDecoder().decode(BackupIndex.self, from: data) else { return .undecodable }
		return .loaded(index)
	}

	/// Reads the index and brings it in line with the folder. An index that couldn't be read is
	/// never taken for an empty one: every backup it lists would look like a stray.
	private func openIndex() {
		let indexURL = backupBaseURL.appendingPathComponent(Self.indexFileName)
		switch Self.readIndex(at: indexURL) {
		case .loaded(let index):
			backupIndex = index
		case .missing:
			backupIndex = BackupIndex()
		case .unreadable:
			// The live store has the same protection. Shut too, the phone hasn't been unlocked since
			// it started: wait for it. Open, the index itself is broken: as one that can't be decoded.
			if PersistenceController.storeExistsButIsUnreadable(at: activeDatabaseURL()) {
				if !indexIsUnreadable {
					Logger.backup.warning("The backup index can't be read yet; leaving every backup alone until it can")
				}
				indexIsUnreadable = true
				return
			}
			fallthrough
		case .undecodable:
			// Kept beside the new one rather than written over. The backups it listed are listed
			// again from their folders.
			let aside = backupBaseURL.appendingPathComponent("backup-index.unreadable-\(Int(Date().timeIntervalSince1970)).json")
			do {
				try fileManager.moveItem(at: indexURL, to: aside)
				Logger.backup.error("The backup index couldn't be read; kept it as \(aside.lastPathComponent, privacy: .public)")
			} catch {
				Logger.backup.error("The backup index couldn't be read or set aside; leaving every backup alone: \(error.localizedDescription, privacy: .public)")
				indexIsUnreadable = true
				return
			}
			backupIndex = BackupIndex()
		}
		indexIsUnreadable = false
		validateIndexConsistency()
		// The live store was emptied or replaced while no index could record it (see
		// `liveStoreWasEmptied`): from here on, what goes into the store is a new run.
		if newRunPending || defaults.bool(forKey: Self.liveStoreReplacedKey) {
			startNewRun()
			Logger.backup.warning("The live store was emptied or replaced while the backup index couldn't be read; started a new run now")
		}
	}

	/// Tries an index that couldn't be read again. False while it still can't be.
	private func indexIsReadable() -> Bool {
		if indexIsUnreadable { openIndex() }
		return !indexIsUnreadable
	}

	/// Waits for the backup work already started (see `maintenance`), and for any queued meanwhile.
	func waitForMaintenance() async {
		while let current = maintenance {
			await current.value
			if maintenance == current {
				maintenance = nil
			}
		}
	}

	private func enqueueMaintenance(_ work: @escaping @MainActor () async -> Void) {
		let previous = maintenance
		maintenance = Task { @MainActor in
			await previous?.value
			await work()
		}
	}

	/// Runs `work` as the next piece of backup work and hands back what it returns: no rebuild,
	/// listing or other backup starts on the files while it runs. Never call it from inside such
	/// work, which would wait for itself.
	private func runInMaintenance<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
		await withCheckedContinuation { continuation in
			enqueueMaintenance {
				continuation.resume(returning: await work())
			}
		}
	}

	private func saveIndex() {
		// Never over a file that couldn't be read: it may list every backup there is.
		guard !indexIsUnreadable else { return }
		let indexURL = backupBaseURL.appendingPathComponent(Self.indexFileName)
		backupIndex.lastModified = .now
		guard let data = try? JSONEncoder().encode(backupIndex) else {
			Logger.backup.error("Failed to encode backup index")
			return
		}
		do {
			try data.write(to: indexURL, options: .atomic)
		} catch {
			Logger.backup.error("Failed to save backup index: \(error.localizedDescription, privacy: .public)")
		}
	}

	// MARK: - T029: Index Consistency Validation

	/// Brings the index in line with the folder when it's opened. Entries whose backup is gone are
	/// dropped. A backup folder the index doesn't list is listed from what's in it, never deleted:
	/// the index that listed it may have been lost (unreadable, or damaged), and the folder may be
	/// the only copy of a radio's chats. One of ours with no store in it is what a backup that
	/// stopped early leaves, and goes. Copies not yet rebuilt without the radio secrets are rebuilt.
	private func validateIndexConsistency() {
		var modified = false
		for (key, entry) in backupIndex.entries {
			guard let nodeDir = backupDirectory(for: entry) else { continue }
			let sqliteFile = nodeDir.appendingPathComponent(Self.storeFileName)
			if !fileManager.fileExists(atPath: sqliteFile.path) {
				Logger.backup.warning("Orphaned index entry for \(key, privacy: .public) — backup file missing, removing entry")
				backupIndex.entries.removeValue(forKey: key)
				modified = true
			} else if fileManager.fileExists(atPath: nodeDir.appendingPathComponent(Self.putBackMarker).path) {
				// A newer copy put back in Documents took this folder (see `moveLeftoverBackups`),
				// so the entry describes the copy that was here before. Dropped, and the folder is
				// listed again below from what's in it now, with no run.
				try? fileManager.removeItem(at: nodeDir.appendingPathComponent(Self.putBackMarker))
				backupIndex.entries.removeValue(forKey: key)
				modified = true
			}
		}

		// Match on the paths the index actually references rather than on the directory name: names
		// are node numbers on older installs and device ids once a radio has been reconnected.
		let referencedPaths = Set(backupIndex.entries.values.map(\.backupPath))
		var unlisted: [String] = []
		if let contents = try? fileManager.contentsOfDirectory(at: backupBaseURL, includingPropertiesForKeys: nil) {
			for item in contents {
				let name = item.lastPathComponent
				guard name != Self.indexFileName, !referencedPaths.contains(name), Self.isBackupDirectoryName(name) else { continue }
				if fileManager.fileExists(atPath: item.appendingPathComponent(Self.storeFileName).path) {
					unlisted.append(name)
				} else {
					Logger.backup.warning("Backup directory \(name, privacy: .public) has no store in it — removing")
					try? fileManager.removeItem(at: item)
				}
			}
		}

		if modified {
			saveIndex()
		}
		if !unlisted.isEmpty {
			enqueueMaintenance { await self.listUnlistedBackups(unlisted) }
		}
		let uncleaned = backupIndex.entries.values.filter { $0.secretsCleared != true }
		if !uncleaned.isEmpty {
			enqueueMaintenance { await self.cleanBackups(uncleaned) }
		}
	}

	/// Lists backups found in the folder with no entry, from what's in them (see `entry(forFolder:in:)`),
	/// then rebuilds them without the radio secrets. One whose key is already another folder's is
	/// listed as a copy kept beside it, in a folder of its own, so it can be seen and restored.
	private func listUnlistedBackups(_ names: [String]) async {
		let baseURL = backupBaseURL
		let found = await Task.detached(priority: .utility) {
			names.compactMap { Self.entry(forFolder: $0, in: baseURL) }
		}.value
		var listed: [BackupEntry] = []
		for var entry in found {
			// Deleted or erased while this ran.
			guard !backupIndex.entries.values.contains(where: { $0.backupPath == entry.backupPath }),
				  let dir = backupDirectory(for: entry),
				  fileManager.fileExists(atPath: dir.appendingPathComponent(Self.storeFileName).path) else { continue }
			if backupIndex.entries[entry.key] != nil {
				let keptKey = BackupKey.newKeptKey()
				guard (try? fileManager.moveItem(at: dir, to: backupBaseURL.appendingPathComponent(keptKey, isDirectory: true))) != nil else { continue }
				Logger.backup.warning("Backup folder \(entry.backupPath, privacy: .public) has the key of another; kept it aside as \(keptKey, privacy: .public)")
				entry.keptAside = true
				entry.backupPath = keptKey
			}
			backupIndex.entries[entry.key] = entry
			listed.append(entry)
		}
		guard !listed.isEmpty else { return }
		saveIndex()
		Logger.backup.warning("Listed \(listed.count) backup(s) the index didn't")
		await cleanBackups(listed)
	}

	/// An entry for a backup folder the index doesn't list, from what's in it. A `node-` folder is
	/// that node's. A folder named by device id is the radio's in the copy whose device id that
	/// is, or the only radio in it (node number 0 when that can't be read: such a copy is never
	/// written over, see `mayReplace`). A name of digits alone is a device id when the copy's
	/// own radio has it for one, and otherwise a bare node number, as builds before device ids
	/// named them. A kept copy is the only radio's in it. The time is the store file's, and only
	/// for the list: which copy a restore uses goes by what's in them (`newest(of:)`). Nil when
	/// the store can't be read.
	nonisolated private static func entry(forFolder name: String, in baseURL: URL) -> BackupEntry? {
		let fm = FileManager.default
		let folder = baseURL.appendingPathComponent(name, isDirectory: true)
		let store = folder.appendingPathComponent(storeFileName)
		guard let checksum = try? computeChecksumSync(for: store) else { return nil }
		let fileSize = [storeFileName, walFileName, shmFileName].reduce(Int64(0)) { total, file in
			total + (((try? fm.attributesOfItem(atPath: folder.appendingPathComponent(file).path))?[.size] as? Int64) ?? 0)
		}
		let createdAt = ((try? fm.attributesOfItem(atPath: store.path))?[.modificationDate] as? Date) ?? .now
		var deviceId: String?
		var nodeNum: Int64 = 0
		var keptAside: Bool?
		if BackupKey.isNodeNumberKey(name), let number = Int64(name.dropFirst(BackupKey.nodeNumberPrefix.count)) {
			nodeNum = number
		} else {
			let radios = readBackup(at: store)?.radios ?? []
			let named = radios.first { BackupKey.forDevice($0.deviceId) == name }
			let only = radios.count == 1 ? radios.first : nil
			if BackupKey.isKeptKey(name) {
				keptAside = true
				nodeNum = only?.nodeNum ?? 0
				deviceId = BackupKey.forDevice(only?.deviceId)
			} else if let number = Int64(name), named == nil, (0...Int64(UInt32.max)).contains(number) {
				// Node numbers are 32-bit, so longer digits can only be a device id.
				nodeNum = number
			} else {
				deviceId = name
				nodeNum = (named ?? only)?.nodeNum ?? 0
			}
		}
		return BackupEntry(nodeNum: nodeNum, deviceId: deviceId, nodeName: nil, createdAt: createdAt,
						   fileSize: fileSize, checksum: checksum, backupPath: name, keptAside: keptAside)
	}

	/// Whether a directory in the backup folder is one of ours, so the index check leaves anything
	/// else alone. Covers the bare node numbers written before this change, the `node-` form, a
	/// device id of any length a radio reports, and a kept copy.
	nonisolated private static func isBackupDirectoryName(_ name: String) -> Bool {
		Int64(name) != nil
			|| BackupKey.isNodeNumberKey(name)
			|| BackupKey.isDeviceKey(name)
			|| BackupKey.isKeptKey(name)
	}

	// MARK: - T006: SHA-256 Checksum

	/// The directory an entry lives in, or nil when its recorded path is not a plain folder name.
	///
	/// `backup-index.json` sat in Documents, visible in Files, in earlier releases, and is moved
	/// from there as it was. A hand-edited `backupPath` could carry `..` components or an absolute
	/// path, and every delete, move and read here would follow it out of the backup folder. Paths
	/// we write are always a single component.
	private func backupDirectory(for entry: BackupEntry) -> URL? {
		guard Self.isPlainBackupPath(entry.backupPath) else {
			Logger.backup.error("Refusing to use backup path \(entry.backupPath, privacy: .public) — not a plain folder name")
			return nil
		}
		return backupBaseURL.appendingPathComponent(entry.backupPath, isDirectory: true)
	}

	nonisolated static func isPlainBackupPath(_ path: String) -> Bool {
		!path.isEmpty
		&& path != "."
		&& path != ".."
		&& !path.contains("/")
		&& !path.contains("\\")
	}

	/// Computes SHA-256 checksum of the file at the given URL.
	private func computeChecksum(for fileURL: URL) async throws -> String {
		try await Task.detached(priority: .userInitiated) {
			let data = try Data(contentsOf: fileURL)
			let digest = SHA256.hash(data: data)
			return digest.map { String(format: "%02x", $0) }.joined()
		}.value
	}

	// MARK: - T026: Disk Space Check

	/// Whether there is room for a copy of the live store: its size with its WAL, and a margin.
	private func hasSufficientDiskSpace() -> Bool {
		let needed = Self.sizeOfStore(at: activeDatabaseURL()) + Self.minimumFreeDiskSpace
		if let availableSpaceOverride {
			return availableSpaceOverride > needed
		}
		do {
			let values = try backupBaseURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
			if let available = values.volumeAvailableCapacityForImportantUsage {
				return available > needed
			}
		} catch {
			Logger.backup.warning("Could not determine available disk space: \(error.localizedDescription, privacy: .public)")
		}
		// If we can't determine space, proceed with backup attempt
		return true
	}

	/// The store file with its `-wal` and `-shm`, in bytes.
	nonisolated private static func sizeOfStore(at storeURL: URL) -> Int64 {
		let fm = FileManager.default
		return ["", "-wal", "-shm"].reduce(Int64(0)) { total, suffix in
			total + (((try? fm.attributesOfItem(atPath: storeURL.path + suffix))?[.size] as? Int64) ?? 0)
		}
	}

	// MARK: - T007: Create Backup

	/// - Parameter deviceId: The radio's `MyNodeInfo.device_id`, which keys the backup. Node numbers
	///   change when a radio upgrades to 2.8, so a backup keyed on one is orphaned by the upgrade.
	///   Pass nil for a radio that reports none and the backup keeps the old node-number key.
	///
	/// Every copy is checked: it opens, passes SQLite's own check and holds this radio's own record
	/// (`MyInfoEntity`). A copy that doesn't isn't kept, and can't take another copy's place.
	func createBackup(forNode nodeNum: Int64, deviceId: Data?, nodeName: String?) async -> NodeBackupResult {
		await makeBackup(forNode: nodeNum, deviceId: deviceId, nodeName: nodeName, verifyingRadioRecord: true, keptAside: false)
	}

	/// - Parameter verifyingRadioRecord: off only for a store that has messages but no record of
	///   the radio they came from (see `OutgoingRadio.hasRecord`). The copy is still checked: it
	///   has to open and pass SQLite's own check.
	func createBackup(forNode nodeNum: Int64, deviceId: Data?, nodeName: String?, verifyingRadioRecord: Bool) async -> NodeBackupResult {
		await makeBackup(forNode: nodeNum, deviceId: deviceId, nodeName: nodeName, verifyingRadioRecord: verifyingRadioRecord, keptAside: false)
	}

	/// A copy of the live store kept beside the radio's backup (see `BackupEntry.keptAside`).
	/// Backup Management takes one before it restores the radio's own backup, which puts an older
	/// copy in place of what's in the live store.
	func keepCopyOfLiveStore(forNode nodeNum: Int64, deviceId: Data?, nodeName: String?, verifyingRadioRecord: Bool) async -> NodeBackupResult {
		await makeBackup(forNode: nodeNum, deviceId: deviceId, nodeName: nodeName, verifyingRadioRecord: verifyingRadioRecord, keptAside: true)
	}

	private func makeBackup(forNode nodeNum: Int64, deviceId: Data?, nodeName: String?, verifyingRadioRecord: Bool, keptAside: Bool) async -> NodeBackupResult {
		Logger.backup.info("Creating backup for node \(nodeNum)")

		// The store is under the same protection as the index, so it couldn't be copied either.
		guard indexIsReadable() else {
			return .skipped(reason: String(localized: "Backups can't be made until the phone has been unlocked."))
		}

		// T026: Check disk space
		guard hasSufficientDiskSpace() else {
			Logger.backup.warning("Insufficient disk space for backup of node \(nodeNum)")
			return .skipped(reason: Self.notEnoughSpaceReason)
		}

		// As a piece of backup work: it replaces this radio's folder, which a rebuild may be working on.
		return await runInMaintenance {
			// Retry-once logic (FR-004)
			for attempt in 1...2 {
				do {
					let entry = try await self.performBackup(
						forNode: nodeNum, deviceId: deviceId, nodeName: nodeName,
						verifyingRadioRecord: verifyingRadioRecord, keptAside: keptAside
					)
					Logger.backup.info("Backup created for node \(nodeNum): \(entry.fileSize) bytes, checksum: \(entry.checksum, privacy: .public)")
					return .success(entry)
				} catch {
					if attempt == 1 {
						Logger.backup.warning("Backup attempt 1 failed for node \(nodeNum), retrying: \(error.localizedDescription, privacy: .public)")
					} else {
						Logger.backup.error("Backup failed after retry for node \(nodeNum): \(error.localizedDescription, privacy: .public)")
						return .skipped(reason: Self.plainReason(for: error))
					}
				}
			}
			return .skipped(reason: Self.plainReason(for: nil))
		}
	}

	nonisolated static var notEnoughSpaceReason: String {
		String(localized: "There isn't enough free space on this phone. Free up some space and try again.")
	}

	/// Why a copy couldn't be made, in the user's words: the reason is shown as it is, on its own
	/// in Backup Management and after a sentence saying what was left alone. The system's own
	/// wording stays in the log.
	nonisolated static func plainReason(for error: Error?) -> String {
		if let error = error as? BackupError {
			switch error {
			case .copyUnreadable:
				return String(localized: "The copy couldn't be read back, so it wasn't kept.")
			case .insufficientStorage:
				return notEnoughSpaceReason
			case .checksumMismatch, .fileNotFound, .notSaved:
				break
			}
		}
		if let error = error as? CocoaError, error.code == .fileWriteOutOfSpace || error.code == .fileWriteVolumeReadOnly {
			return notEnoughSpaceReason
		}
		if let error = error as? POSIXError, error.code == .ENOSPC {
			return notEnoughSpaceReason
		}
		if let underlying = error.map({ $0 as NSError })?.userInfo[NSUnderlyingErrorKey] as? NSError,
		   underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(ENOSPC) {
			return notEnoughSpaceReason
		}
		return String(localized: "The copy couldn't be made. Try again.")
	}

	private func performBackup(forNode nodeNum: Int64, deviceId: Data?, nodeName: String?, verifyingRadioRecord: Bool, keptAside: Bool) async throws -> BackupEntry {
		// Where this copy sits in the live store's run (see `BackupEntry.storeSequence`): the next
		// place in the run it is on, or the first of a new run when none was recorded yet.
		let run = backupIndex.liveStoreID ?? Self.newStoreID()
		let position = (backupIndex.liveStoreID == nil ? 0 : (backupIndex.liveStoreSequence ?? 0)) + 1

		// The new copy is written beside the old one, which stays where it is until this one is
		// complete and checked. Deleting the old one first meant a copy that then failed left
		// the radio with no backup at all.
		let incomingDir = backupBaseURL.appendingPathComponent(Self.incomingPrefix + UUID().uuidString, isDirectory: true)
		let sourceURL = self.activeDatabaseURL()
		var deviceKey = BackupKey.forDevice(deviceId)
		let entry: BackupEntry
		do {
			guard fileManager.fileExists(atPath: sourceURL.path) else { throw BackupError.fileNotFound }
			try fileManager.createDirectory(at: incomingDir, withIntermediateDirectories: true)

			// Copy files on background thread
			let fileSize = try await Task.detached(priority: .userInitiated) { [fileManager] in
				var totalSize: Int64 = 0

				// Copy .store
				let sqliteSrc = sourceURL
				let sqliteDst = incomingDir.appendingPathComponent(Self.storeFileName)
				if fileManager.fileExists(atPath: sqliteSrc.path) {
					try fileManager.copyItem(at: sqliteSrc, to: sqliteDst)
					let attrs = try fileManager.attributesOfItem(atPath: sqliteDst.path)
					totalSize += (attrs[.size] as? Int64) ?? 0
				}

				// Copy .sqlite-wal if present
				let walSrc = sourceURL.deletingLastPathComponent().appendingPathComponent(Self.walFileName)
				let walDst = incomingDir.appendingPathComponent(Self.walFileName)
				if fileManager.fileExists(atPath: walSrc.path) {
					try fileManager.copyItem(at: walSrc, to: walDst)
					let attrs = try fileManager.attributesOfItem(atPath: walDst.path)
					totalSize += (attrs[.size] as? Int64) ?? 0
				}

				// Copy .sqlite-shm if present
				let shmSrc = sourceURL.deletingLastPathComponent().appendingPathComponent(Self.shmFileName)
				let shmDst = incomingDir.appendingPathComponent(Self.shmFileName)
				if fileManager.fileExists(atPath: shmSrc.path) {
					try fileManager.copyItem(at: shmSrc, to: shmDst)
					let attrs = try fileManager.attributesOfItem(atPath: shmDst.path)
					totalSize += (attrs[.size] as? Int64) ?? 0
				}

				return totalSize
			}.value

			// The copies can carry the source files' protection class; give them the folder's.
			Self.protectBackupFolder(incomingDir)

			// Checked where it is, before anything is done with it: it opens and passes SQLite's
			// own check, and holds this radio's record when the caller needs that. The record
			// also says which radio the copy is of when the caller couldn't: a copy is never
			// filed under a radio taken from its node number alone.
			let storeCopy = incomingDir.appendingPathComponent(Self.storeFileName)
			let contents = await Task.detached(priority: .userInitiated) {
				Self.readBackup(at: storeCopy, checked: true)
			}.value
			guard let contents else { throw BackupError.copyUnreadable }
			let record = contents.radios.first { $0.nodeNum == nodeNum }
			if verifyingRadioRecord, record == nil {
				throw BackupError.copyUnreadable
			}
			if deviceKey == nil, let record {
				deviceKey = BackupKey.forDevice(record.deviceId)
			}

			// Compute checksum
			let checksum = try await computeChecksum(for: storeCopy)

			entry = BackupEntry(
				nodeNum: nodeNum,
				deviceId: deviceKey,
				nodeName: nodeName,
				createdAt: .now,
				fileSize: fileSize,
				checksum: checksum,
				backupPath: keptAside ? BackupKey.newKeptKey() : (deviceKey ?? BackupKey.forNode(nodeNum)),
				keptAside: keptAside ? true : nil,
				storeID: run,
				storeSequence: position,
				checked: true
			)
			try await placeCopy(incomingDir, as: entry)
		} catch {
			try? fileManager.removeItem(at: incomingDir)
			throw error
		}

		// The live store and this copy are now at the same place in the same run.
		backupIndex.liveStoreID = run
		backupIndex.liveStoreSequence = position
		backupIndex.entries[entry.key] = entry

		// A radio backed up under its node number before we knew its device id leaves an entry behind
		// once it is keyed by device. It goes only when this copy is proven to hold everything in it
		// (see `mayReplace`); otherwise it's kept aside. Anything filed under an *earlier* node number
		// is dealt with by adoptLegacyBackups on connect.
		let nodeKey = BackupKey.forNode(nodeNum)
		if deviceKey != nil, !keptAside, let stale = backupIndex.entries[nodeKey] {
			if Self.mayReplace(stale, with: entry) {
				removeBackup(forKey: nodeKey, reason: "superseded by the device id backup")
			} else {
				try? keepAside(stale, key: nodeKey)
			}
		}

		enforceBackupLimit(keeping: entry.key)
		saveIndex()
		scheduleBackupCompaction(for: entry)

		return entry
	}

	/// Puts a finished copy in its folder. A copy already there goes only if the new one is proven
	/// to hold everything in it (`mayReplace`), and only by the two swapping places in one step;
	/// otherwise it's kept beside the new one, as is a folder the index doesn't list. Either way
	/// one of them is always in place.
	private func placeCopy(_ incoming: URL, as entry: BackupEntry) async throws {
		let folderName = entry.backupPath
		let destination = backupBaseURL.appendingPathComponent(folderName, isDirectory: true)
		let inFolder = backupIndex.entries.first { $0.value.keptAside != true && $0.value.backupPath == folderName }
		// The same key in a folder named the old way (a bare node number).
		let elsewhere = backupIndex.entries.filter { $0.key == entry.key && $0.value.backupPath != folderName && $0.value.keptAside != true }

		if fileManager.fileExists(atPath: destination.path) {
			if let inFolder, Self.mayReplace(inFolder.value, with: entry), Self.swapFolders(destination, with: incoming) {
				backupIndex.entries.removeValue(forKey: inFolder.key)
			} else {
				let keptKey = BackupKey.newKeptKey()
				let keptDir = backupBaseURL.appendingPathComponent(keptKey, isDirectory: true)
				try fileManager.moveItem(at: destination, to: keptDir)
				do {
					try fileManager.moveItem(at: incoming, to: destination)
				} catch {
					try? fileManager.moveItem(at: keptDir, to: destination)
					throw error
				}
				if let inFolder {
					listAsKept(inFolder.value, previousKey: inFolder.key, keptKey: keptKey)
				} else {
					// Not one the index lists, so what's in it isn't known: listed from the copy.
					let baseURL = backupBaseURL
					let found = await Task.detached(priority: .userInitiated) {
						Self.entry(forFolder: keptKey, in: baseURL)
					}.value
					if let found {
						backupIndex.entries[found.key] = found
					}
					Logger.backup.warning("Kept an unlisted backup folder \(folderName, privacy: .public) aside as \(keptKey, privacy: .public)")
				}
			}
		} else {
			try fileManager.moveItem(at: incoming, to: destination)
			if let inFolder {
				backupIndex.entries.removeValue(forKey: inFolder.key)
			}
		}

		for (key, other) in elsewhere {
			if Self.mayReplace(other, with: entry) {
				removeBackup(forKey: key, reason: "superseded by \(folderName)")
			} else {
				try? keepAside(other, key: key)
			}
		}
	}

	/// The one rule for whether a copy may go for another: `replacement` has to be proven to hold
	/// everything in `existing`. That takes all of these, and anything unknown fails it:
	/// - the two are the same radio: the same device id, or the same node number where neither
	///   has a device id. Never a link's id, and never the node number of a radio that has one.
	/// - `replacement` was checked when it was made, so what it holds can be read back.
	/// - both were taken from the same run of the live store (see `BackupEntry.storeID`), and
	///   `existing` is not the later of the two in it (see `BackupEntry.storeSequence`).
	/// A copy that fails this is kept aside, never deleted or written over.
	nonisolated static func mayReplace(_ existing: BackupEntry, with replacement: BackupEntry) -> Bool {
		guard existing.nodeNum != 0, replacement.nodeNum != 0 else { return false }
		guard isSameRadio(existing, replacement) else { return false }
		guard replacement.checked == true else { return false }
		guard let run = existing.storeID, let replacementRun = replacement.storeID, run == replacementRun else { return false }
		guard let position = existing.storeSequence, let replacementPosition = replacement.storeSequence else { return false }
		return position <= replacementPosition
	}

	/// Whether two copies are of one radio, by what each is filed under (see `mayReplace`).
	nonisolated static func isSameRadio(_ lhs: BackupEntry, _ rhs: BackupEntry) -> Bool {
		if let device = lhs.deviceId, let other = rhs.deviceId {
			return device == other
		}
		return lhs.deviceId == nil && rhs.deviceId == nil && lhs.nodeNum == rhs.nodeNum
	}

	nonisolated private static func newStoreID() -> String {
		UUID().uuidString.lowercased()
	}

	/// Moves a listed backup to a folder of its own and lists it as kept (see `BackupEntry.keptAside`),
	/// so that nothing writes over it or deletes it for another copy.
	private func keepAside(_ entry: BackupEntry, key: String) throws {
		guard let dir = backupDirectory(for: entry) else { throw BackupError.fileNotFound }
		let keptKey = BackupKey.newKeptKey()
		try fileManager.moveItem(at: dir, to: backupBaseURL.appendingPathComponent(keptKey, isDirectory: true))
		listAsKept(entry, previousKey: key, keptKey: keptKey)
	}

	private func listAsKept(_ entry: BackupEntry, previousKey: String, keptKey: String) {
		var kept = entry
		kept.keptAside = true
		kept.backupPath = keptKey
		backupIndex.entries.removeValue(forKey: previousKey)
		backupIndex.entries[keptKey] = kept
		saveIndex()
		Logger.backup.warning("Kept backup \(previousKey, privacy: .public) of node \(entry.nodeNum) aside as \(keptKey, privacy: .public): nothing is proven to hold everything in it")
	}

	/// Puts `incoming` in the place of `destination` in one step: the two swap places, so there is
	/// never a moment with neither, and the old copy, now at `incoming`, goes. False, with nothing
	/// moved, on a volume that can't swap; the caller keeps the old copy aside then.
	nonisolated private static func swapFolders(_ destination: URL, with incoming: URL) -> Bool {
		guard renamex_np(incoming.path, destination.path, UInt32(RENAME_SWAP)) == 0 else { return false }
		try? FileManager.default.removeItem(at: incoming)
		return true
	}

	/// The live store was emptied or replaced: a switch's clear, the reset for a different radio,
	/// Forget, Reset NodeDB, a store that wouldn't open. What goes into it from now on is a new
	/// run (see `BackupEntry.storeID`), so no copy taken before counts as held by it. While the
	/// index can't be read, the new run is remembered and started as soon as it can be, and
	/// across a relaunch meanwhile (see `liveStoreReplacedKey`).
	func liveStoreWasEmptied() {
		guard indexIsReadable() else {
			newRunPending = true
			defaults.set(true, forKey: Self.liveStoreReplacedKey)
			return
		}
		startNewRun()
	}

	private func startNewRun() {
		backupIndex.liveStoreID = Self.newStoreID()
		backupIndex.liveStoreSequence = 0
		newRunPending = false
		defaults.removeObject(forKey: Self.liveStoreReplacedKey)
		saveIndex()
	}

	private func scheduleBackupCompaction(for entry: BackupEntry) {
		enqueueMaintenance { await self.cleanBackups([entry]) }
	}

	/// Rebuilds each copy without its WAL and the radio secrets (see `compactBackupSnapshot`),
	/// one at a time, and records the new size and checksum.
	private func cleanBackups(_ entries: [BackupEntry]) async {
		for entry in entries {
			do {
				let compactedEntry = try await Task.detached(priority: .utility) { [backupBaseURL] in
					try Self.compactBackupSnapshot(entry, backupBaseURL: backupBaseURL)
				}.value
				// Replaced, moved or deleted meanwhile: whatever took its place gets its own.
				guard var current = backupIndex.entries[entry.key],
					  current.createdAt == entry.createdAt, current.backupPath == entry.backupPath else { continue }
				// Only what the rebuild changed: the entry may have moved on meanwhile (a restore
				// puts the copy it brought back on a new run).
				current.secretsCleared = compactedEntry.secretsCleared
				current.fileSize = compactedEntry.fileSize
				current.checksum = compactedEntry.checksum
				backupIndex.entries[entry.key] = current
				saveIndex()
				Logger.backup.info("Compacted backup for node \(entry.nodeNum) to \(compactedEntry.fileSize) bytes")
			} catch {
				Logger.backup.warning("Failed to compact backup for node \(entry.nodeNum): \(error.localizedDescription, privacy: .public)")
			}
		}
	}

	/// Where the store keeps the radio secrets that live in the Keychain now (`RadioSecretStore`),
	/// as SwiftData names the tables and columns.
	nonisolated static let radioSecretColumns = [
		(table: "ZSECURITYCONFIGENTITY", column: "ZPRIVATEKEY"),
		(table: "ZNETWORKCONFIGENTITY", column: "ZWIFIPSK"),
		(table: "ZMQTTCONFIGENTITY", column: "ZPASSWORD")
	]

	/// Rebuilds a backup copy as a single file without the radio secrets. The copy is taken with
	/// the live store's WAL, which holds earlier versions of its pages, and holds the secret
	/// columns as the live store had them: empty since they moved to the Keychain, but not in a
	/// copy taken before. Backups go into iCloud and computer backups, so neither may stay in
	/// one. Nothing is lost: a restore doesn't read these columns (see `NodeBackupManager+Import`),
	/// and a radio sends its own again when it connects.
	nonisolated private static func compactBackupSnapshot(_ entry: BackupEntry, backupBaseURL: URL) throws -> BackupEntry {
		let fileManager = FileManager.default
		let backupDir = backupBaseURL.appendingPathComponent(entry.backupPath, isDirectory: true)
		let storeURL = backupDir.appendingPathComponent(storeFileName)
		let walURL = backupDir.appendingPathComponent(walFileName)
		let shmURL = backupDir.appendingPathComponent(shmFileName)

		guard fileManager.fileExists(atPath: storeURL.path) else {
			throw BackupError.fileNotFound
		}

		let checksumBefore = try computeChecksumSync(for: storeURL)
		var compactedEntry = entry
		do {
			try runSQLiteCompaction(at: storeURL)
			try removeBackupSidecarIfPresent(at: walURL, fileManager: fileManager)
			try removeBackupSidecarIfPresent(at: shmURL, fileManager: fileManager)
			compactedEntry.secretsCleared = true
		} catch {
			// The checkpoint may have changed the file before the rest failed. The entry has to
			// follow it, or the next restore takes the backup for damaged and deletes it. The
			// rest is tried again at the next launch.
			guard (try? computeChecksumSync(for: storeURL)) != checksumBefore else { throw error }
			Logger.backup.warning("Backup for node \(entry.nodeNum) was only partly compacted: \(error.localizedDescription, privacy: .public)")
		}

		let attrs = try fileManager.attributesOfItem(atPath: storeURL.path)
		let compactedSize = (attrs[.size] as? Int64) ?? entry.fileSize
		let compactedChecksum = try computeChecksumSync(for: storeURL)

		compactedEntry.fileSize = compactedSize
		compactedEntry.checksum = compactedChecksum
		return compactedEntry
	}

	nonisolated private static func removeBackupSidecarIfPresent(at fileURL: URL, fileManager: FileManager) throws {
		guard fileManager.fileExists(atPath: fileURL.path) else {
			return
		}

		try fileManager.removeItem(at: fileURL)
	}

	/// Also clears the copies of the old Core Data store an upgrade keeps (see
	/// `CoreDataMigrationService.clearSecretsFromKeptStores`), which have the same columns.
	nonisolated static func runSQLiteCompaction(at storeURL: URL) throws {
		var database: OpaquePointer?
		let openFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
		guard sqlite3_open_v2(storeURL.path, &database, openFlags, nil) == SQLITE_OK, let database else {
			let message = database.flatMap { sqlite3_errmsg($0).map { String(cString: $0) } } ?? "Unable to open backup database"
			sqlite3_close(database)
			throw AccessoryError.appError(message)
		}
		defer {
			sqlite3_close(database)
		}

		try executeSQLite("PRAGMA wal_checkpoint(TRUNCATE);", database: database)
		try leaveWALMode(database)
		for (table, column) in radioSecretColumns where hasColumn(column, in: table, database: database) {
			try executeSQLite("UPDATE \(table) SET \(column) = NULL WHERE \(column) IS NOT NULL;", database: database)
		}
		// Rebuilt from the rows that are left, so the old values aren't in its free space either.
		try executeSQLite("VACUUM;", database: database)
	}

	/// Takes a copy out of WAL mode, so it is one file. SQLite keeps the mode it had while another
	/// connection has the file open, and says so only in the row it returns: then nothing more
	/// is done to it, and its WAL, which that connection may still need, isn't deleted.
	nonisolated private static func leaveWALMode(_ database: OpaquePointer) throws {
		var statement: OpaquePointer?
		defer { sqlite3_finalize(statement) }
		guard sqlite3_prepare_v2(database, "PRAGMA journal_mode=DELETE;", -1, &statement, nil) == SQLITE_OK,
			  sqlite3_step(statement) == SQLITE_ROW,
			  let mode = sqlite3_column_text(statement, 0),
			  String(cString: mode).lowercased() == "delete" else {
			throw AccessoryError.appError("The backup copy is open elsewhere")
		}
	}

	/// False for a table or column a copy from an older schema doesn't have.
	nonisolated private static func hasColumn(_ column: String, in table: String, database: OpaquePointer) -> Bool {
		var statement: OpaquePointer?
		defer { sqlite3_finalize(statement) }
		return sqlite3_prepare_v2(database, "SELECT \(column) FROM \(table) LIMIT 0;", -1, &statement, nil) == SQLITE_OK
	}

	nonisolated private static func executeSQLite(_ sql: String, database: OpaquePointer) throws {
		var errorMessage: UnsafeMutablePointer<CChar>?
		guard sqlite3_exec(database, sql, nil, nil, &errorMessage) == SQLITE_OK else {
			let message = errorMessage.map { String(cString: $0) } ?? "SQLite command failed"
			sqlite3_free(errorMessage)
			throw AccessoryError.appError(message)
		}
	}

	nonisolated private static func computeChecksumSync(for fileURL: URL) throws -> String {
		let data = try Data(contentsOf: fileURL)
		let digest = SHA256.hash(data: data)
		return digest.map { String(format: "%02x", $0) }.joined()
	}

	/// Past the limit, the oldest copies go, but only those a radio's backup is proven to hold
	/// everything of (see `mayReplace`): a radio's only backup, or a kept copy that is the only
	/// copy of some chats, stays however old. A kept copy never counts as holding another: it
	/// isn't what a switch restores. When nothing qualifies, everything stays.
	private func enforceBackupLimit(keeping key: String) {
		var overflow = backupIndex.entries.count - Self.maximumBackupCount
		guard overflow > 0 else { return }

		let oldestFirst = backupIndex.entries
			.filter { $0.key != key }
			.sorted { $0.value.createdAt < $1.value.createdAt }
		for (candidateKey, candidate) in oldestFirst where overflow > 0 {
			let held = backupIndex.entries.contains { other in
				other.key != candidateKey && other.value.keptAside != true && Self.mayReplace(candidate, with: other.value)
			}
			guard held else { continue }
			removeBackup(forKey: candidateKey, reason: "over the limit of \(Self.maximumBackupCount), and another copy holds everything in it")
			overflow -= 1
		}
		if overflow > 0 {
			Logger.backup.warning("\(overflow) backup(s) over the limit of \(Self.maximumBackupCount), none of them held by another copy; keeping them all")
		}
	}

	/// Deletes a backup's directory and its index entry. Returns whether there was one to remove.
	@discardableResult
	private func removeBackup(forKey key: String, reason: String) -> Bool {
		guard let entry = backupIndex.entries[key] else { return false }
		if let dir = backupDirectory(for: entry) {
			try? fileManager.removeItem(at: dir)
		}
		backupIndex.entries.removeValue(forKey: key)
		Logger.backup.info("Removed backup for node \(entry.nodeNum) (\(entry.fileSize) bytes): \(reason, privacy: .public)")
		return true
	}

	// MARK: - T009: Query Methods

	func hasBackup(forNode nodeNum: Int64) -> Bool {
		guard indexIsReadable() else { return false }
		// The caller knows a node number, which may be keyed either way depending on whether we have
		// connected to that radio since it started reporting a device id.
		return backupIndex.entries.values.contains { $0.nodeNum == nodeNum }
	}

	func listBackups() -> [BackupEntry] {
		guard indexIsReadable() else { return [] }
		return Array(backupIndex.entries.values).sorted { $0.createdAt > $1.createdAt }
	}

	/// The newest of these copies by when each was last added to, as what's in it says (see
	/// `BackupContents.lastSaved`). File dates don't count: a copy put back through Files, or
	/// listed again from its folder, has a file date that says nothing about its chats. A
	/// device-keyed copy wins a tie, then the later date in the index. Reads the copies, so it
	/// runs as backup work (see `runInMaintenance`).
	private func newest(of candidates: [BackupEntry]) async -> BackupEntry? {
		guard candidates.count > 1 else { return candidates.first }
		let baseURL = backupBaseURL
		let dated: [(entry: BackupEntry, lastSaved: Date?)] = await Task.detached(priority: .userInitiated) {
			candidates.map { entry in
				guard Self.isPlainBackupPath(entry.backupPath) else { return (entry, nil) }
				let store = baseURL
					.appendingPathComponent(entry.backupPath, isDirectory: true)
					.appendingPathComponent(Self.storeFileName)
				return (entry, Self.readBackup(at: store)?.lastSaved)
			}
		}.value
		return dated.max { lhs, rhs in Self.isOlder(lhs, than: rhs) }?.entry
	}

	nonisolated private static func isOlder(_ lhs: (entry: BackupEntry, lastSaved: Date?), than rhs: (entry: BackupEntry, lastSaved: Date?)) -> Bool {
		let left = lhs.lastSaved ?? .distantPast
		let right = rhs.lastSaved ?? .distantPast
		if left != right { return left < right }
		let leftByDevice = lhs.entry.deviceId != nil
		let rightByDevice = rhs.entry.deviceId != nil
		if leftByDevice != rightByDevice { return rightByDevice }
		if lhs.entry.createdAt != rhs.entry.createdAt { return lhs.entry.createdAt < rhs.entry.createdAt }
		return lhs.entry.backupPath < rhs.entry.backupPath
	}

	/// Index keys whose backup was taken from the given Bluetooth peripheral, read from the copies
	/// themselves, leaving out any that is another radio's: a record with a device id of its own
	/// that isn't `deviceId` (see `BackupRadio.couldBe`). Only searches entries still keyed by
	/// node number, since anything already keyed by device id has been identified.
	private func legacyKeys(forPeripheralId peripheralId: String, deviceId: Data) async -> [String] {
		let candidates = backupIndex.entries
			.filter { BackupKey.isNodeNumberKey($0.key) }
			.map { ($0.key, $0.value.backupPath) }
		guard !candidates.isEmpty else { return [] }

		let baseURL = backupBaseURL
		return await Task.detached(priority: .userInitiated) {
			let fileManager = FileManager.default
			var matches: [String] = []

			for (key, backupPath) in candidates {
				let storeURL = baseURL
					.appendingPathComponent(backupPath, isDirectory: true)
					.appendingPathComponent(Self.storeFileName)
				guard fileManager.fileExists(atPath: storeURL.path) else { continue }
				guard let contents = Self.readBackup(at: storeURL) else {
					Logger.backup.warning("Could not read backup \(key, privacy: .public) while matching a peripheral")
					continue
				}
				if contents.radios.contains(where: { $0.peripheralId == peripheralId && $0.couldBe(deviceId: deviceId) }) {
					matches.append(key)
				}
			}
			return matches
		}.value
	}

	/// Resolves a node number for a Bluetooth peripheral identifier by inspecting existing backups.
	/// This is used during radio switching when the selected `Device` has not populated `num` yet.
	/// Only for Bluetooth: a serial port or an address names a link, not a radio, and another
	/// radio can be on the same one.
	///
	/// Read as a piece of backup work (see `runInMaintenance`): a rebuild running meanwhile
	/// rewrites the file under the read, and a listing adds backups the read would miss. Either
	/// way the radio would be taken for one with no backup and start its chats fresh. A copy that
	/// still can't be read is tried once more.
	func resolveNodeNum(forPeripheralId peripheralId: String) async -> Int64? {
		guard indexIsReadable() else { return nil }
		return await runInMaintenance {
			// Ordinary backups first, newest first; a kept copy names the same radio.
			let entries = self.backupIndex.entries.values.sorted { lhs, rhs in
				if (lhs.keptAside == true) != (rhs.keptAside == true) { return rhs.keptAside == true }
				return lhs.createdAt > rhs.createdAt
			}
			guard !entries.isEmpty else { return nil }
			let baseURL = self.backupBaseURL
			return await Task.detached(priority: .userInitiated) {
				let fileManager = FileManager.default
				var unread: [URL] = []

				func match(_ storeURL: URL) -> Int64?? {
					guard let contents = Self.readBackup(at: storeURL) else { return nil }
					return .some(contents.radios.first { $0.peripheralId == peripheralId }?.nodeNum)
				}
				for entry in entries where Self.isPlainBackupPath(entry.backupPath) {
					let storeURL = baseURL
						.appendingPathComponent(entry.backupPath, isDirectory: true)
						.appendingPathComponent(Self.storeFileName)
					guard fileManager.fileExists(atPath: storeURL.path) else { continue }
					guard let found = match(storeURL) else {
						Logger.backup.error("💾 Failed to read backup while resolving peripheral \(peripheralId, privacy: .public)")
						unread.append(storeURL)
						continue
					}
					if let nodeNum = found {
						return nodeNum
					}
				}
				for storeURL in unread {
					if let found = match(storeURL), let nodeNum = found {
						return nodeNum
					}
				}
				return nil
			}.value
		}
	}

	// MARK: - Re-keying backups to the device id

	/// Moves this radio's backup from a node-number key onto its device id.
	///
	/// Called on connect, when the device id and node number are known, with the peripheral id
	/// when the link is Bluetooth (a serial port or an address doesn't name a radio). Node
	/// numbers change on the 2.8 upgrade, so a backup keyed on one is orphaned by the upgrade and a
	/// fresh one starts alongside it. Re-keying happens a radio at a time rather than as one pass over
	/// every backup, so nothing expensive or destructive runs at launch and radios that are never
	/// reconnected keep working exactly as they do now.
	///
	/// Matching on the current node number is free but only finds a backup taken since the last
	/// renumber. Backups filed under *earlier* node numbers are found by peripheral id, which means
	/// reading them, so that only runs when the cheap match fails.
	func adoptLegacyBackups(deviceId: Data?, nodeNum: Int64, peripheralId: String?) async {
		guard let deviceKey = BackupKey.forDevice(deviceId), indexIsReadable() else { return }
		let nodeKey = BackupKey.forNode(nodeNum)
		// Already re-keyed — the common path on every connect after the first. Still worth looking for
		// a node-number entry for the same radio: a backup taken while the device id lookup was
		// coming back nil left one sitting beside the device-keyed backup, and one put back in
		// Documents is listed beside it. It goes only when the device-keyed copy is proven to hold
		// everything in it (see `mayReplace`). Otherwise it stays where it is: a restore picks the
		// newest of the two by what's in them, and the next backup of this radio keeps it aside.
		if backupIndex.entries[deviceKey] != nil {
			guard backupIndex.entries[nodeKey] != nil else { return }
			await runInMaintenance {
				guard let deviceEntry = self.backupIndex.entries[deviceKey],
					  let duplicate = self.backupIndex.entries[nodeKey] else { return }
				guard Self.mayReplace(duplicate, with: deviceEntry) else {
					Logger.backup.info("Leaving \(nodeKey, privacy: .public) beside \(deviceKey, privacy: .public): nothing is proven to hold everything in it")
					return
				}
				self.removeBackup(forKey: nodeKey, reason: "held by \(deviceKey)")
				self.saveIndex()
			}
			return
		}

		// Only here, where folders move: the common path above stays quick on every connect. As
		// backup work, since it reads copies and moves their folders.
		await runInMaintenance {
			await self.rekeyLegacyBackups(deviceKey: deviceKey, deviceId: deviceId ?? Data(), nodeNum: nodeNum, peripheralId: peripheralId)
		}
	}

	private func rekeyLegacyBackups(deviceKey: String, deviceId: Data, nodeNum: Int64, peripheralId: String?) async {
		guard backupIndex.entries[deviceKey] == nil else { return }
		var candidateKeys: [String] = []
		let nodeKey = BackupKey.forNode(nodeNum)
		if let byNumber = backupIndex.entries[nodeKey], await isThisRadios(byNumber, nodeNum: nodeNum, deviceId: deviceId) {
			candidateKeys.append(nodeKey)
		}
		if let peripheralId {
			for key in await legacyKeys(forPeripheralId: peripheralId, deviceId: deviceId) where !candidateKeys.contains(key) {
				candidateKeys.append(key)
			}
		}

		let candidates = candidateKeys.compactMap { key in backupIndex.entries[key].map { (key, $0) } }
		// The newest by what's in it, not by the index's date (see `newest(of:)`).
		guard let newestCopy = await newest(of: candidates.map(\.1)),
			  let (survivingKey, surviving) = candidates.first(where: { $0.1.backupPath == newestCopy.backupPath }) else {
			return
		}

		guard let oldDir = backupDirectory(for: surviving) else { return }
		let newDir = backupBaseURL.appendingPathComponent(deviceKey, isDirectory: true)
		if fileManager.fileExists(atPath: newDir.path) {
			// A folder the index doesn't list: what's in it isn't known, so it's kept, not deleted.
			let keptKey = BackupKey.newKeptKey()
			do {
				try fileManager.moveItem(at: newDir, to: backupBaseURL.appendingPathComponent(keptKey, isDirectory: true))
			} catch {
				Logger.backup.error("Could not move an unlisted folder out of \(deviceKey, privacy: .public)'s way, leaving the backups alone: \(error.localizedDescription, privacy: .public)")
				return
			}
			let baseURL = backupBaseURL
			if let found = await Task.detached(priority: .userInitiated, operation: { Self.entry(forFolder: keptKey, in: baseURL) }).value {
				backupIndex.entries[found.key] = found
			}
		}

		// The survivor moves first. Deleting the duplicates before this meant a transient move
		// failure destroyed them and re-keyed nothing, turning a retryable hiccup into permanent
		// backup loss. Nothing is deleted until the one we are keeping is safely in place.
		do {
			try fileManager.moveItem(at: oldDir, to: newDir)
		} catch {
			Logger.backup.error("Could not move backup \(survivingKey, privacy: .public) to its device id, leaving it and its duplicates alone: \(error.localizedDescription, privacy: .public)")
			saveIndex()
			return
		}

		var adopted = surviving
		adopted.deviceId = deviceKey
		adopted.backupPath = deviceKey
		backupIndex.entries.removeValue(forKey: survivingKey)
		backupIndex.entries[deviceKey] = adopted

		// The others go only when the survivor is proven to hold everything in them (see
		// `mayReplace`). Otherwise they stay as they are: a copy from an earlier number is never
		// deleted for a newer one on the strength of a date.
		var dropped = 0
		for (key, other) in candidates where key != survivingKey {
			guard Self.mayReplace(other, with: adopted) else { continue }
			removeBackup(forKey: key, reason: "held by \(deviceKey)")
			dropped += 1
		}
		saveIndex()

		Logger.backup.info("Re-keyed the backup for node \(surviving.nodeNum) onto its device id, dropping \(dropped) duplicate(s) it holds and leaving \(candidates.count - 1 - dropped)")
	}

	/// Whether a copy filed under this node number is this radio's: its record of the radio has
	/// no device id, or has this one. Another radio once had the number otherwise.
	private func isThisRadios(_ entry: BackupEntry, nodeNum: Int64, deviceId: Data) async -> Bool {
		guard let dir = backupDirectory(for: entry) else { return false }
		let storeURL = dir.appendingPathComponent(Self.storeFileName)
		let contents = await Task.detached(priority: .userInitiated) { Self.readBackup(at: storeURL) }.value
		guard let record = contents?.radios.first(where: { $0.nodeNum == nodeNum }) else { return false }
		return record.couldBe(deviceId: deviceId)
	}

	@discardableResult
	func deleteBackup(forKey key: String) -> Bool {
		guard indexIsReadable(), removeBackup(forKey: key, reason: "deleted by the user") else { return false }
		saveIndex()
		return true
	}

	/// For Forget: every copy of a radio, whether or not it is listed. Listed copies, kept ones
	/// included, are matched by node number or device id. A copy set aside for failing its check
	/// (see `validateBackupIntegrity`) isn't listed, and is matched by the key in its name.
	func deleteBackups(forNode nodeNum: Int64, deviceKey: String?) {
		guard indexIsReadable() else { return }
		for entry in backupIndex.entries.values where entry.nodeNum == nodeNum || (deviceKey != nil && entry.deviceId == deviceKey) {
			removeBackup(forKey: entry.key, reason: "the radio was forgotten")
		}
		let keys = [BackupKey.forNode(nodeNum), String(nodeNum), deviceKey].compactMap { $0 }
		let names = (try? fileManager.contentsOfDirectory(atPath: backupBaseURL.path)) ?? []
		for name in names where keys.contains(where: { name.hasPrefix($0 + Self.damagedInfix) }) {
			try? fileManager.removeItem(at: backupBaseURL.appendingPathComponent(name, isDirectory: true))
			Logger.backup.info("Removed the damaged copy \(name, privacy: .public): the radio was forgotten")
		}
		saveIndex()
	}

	/// Both places backups have been kept: Application Support, and Documents in releases based on
	/// Meshtastic 2.7.24.
	nonisolated static var backupFolders: [URL] {
		let fm = FileManager.default
		return [
			fm.urls(for: .documentDirectory, in: .userDomainMask)[0],
			fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
		].map { $0.appendingPathComponent("NodeBackups", isDirectory: true) }
	}

	/// For Clear App Data: every backup, in the index or not, and the other backup folder, which
	/// `resolveBackupBaseURL` leaves on disk when it couldn't move or remove it. A file squatting
	/// on one of the folder names isn't a backup folder and stays.
	func eraseAll(otherFolders: [URL] = NodeBackupManager.backupFolders) {
		backupIndex.entries.removeAll()
		// Everything goes, so an index that couldn't be read has nothing left to protect.
		indexIsUnreadable = false
		let contents = (try? fileManager.contentsOfDirectory(at: backupBaseURL, includingPropertiesForKeys: nil)) ?? []
		for item in contents {
			do {
				try fileManager.removeItem(at: item)
			} catch {
				Logger.backup.error("Couldn't remove \(item.lastPathComponent, privacy: .public) while erasing backups: \(error.localizedDescription, privacy: .public)")
			}
		}
		for folder in otherFolders where folder.standardizedFileURL != backupBaseURL.standardizedFileURL {
			var isDirectory: ObjCBool = false
			guard fileManager.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
			do {
				try fileManager.removeItem(at: folder)
			} catch {
				Logger.backup.error("Couldn't remove the old backup folder: \(error.localizedDescription, privacy: .public)")
			}
		}
		saveIndex()
	}

	var totalBackupSize: Int64 {
		guard indexIsReadable() else { return 0 }
		return backupIndex.entries.values.reduce(0) { $0 + $1.fileSize }
	}

	// MARK: - Helpers

	/// Returns the URL to the active SQLite database file.
	private func activeDatabaseURL() -> URL {
		if let activeStoreURLOverride { return activeStoreURLOverride }
		let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
		return appSupport.appendingPathComponent("Meshtastic.store")
	}

	// MARK: - Full Database Restore via Import

	/// Restores a full backup by importing all entities from the backup SQLite into the live container.
	///
	/// Call this AFTER `clearDatabase()` has emptied the live database. Opens the backup as a
	/// read-only ModelContainer and copies all entities (nodes, users, messages, positions,
	/// telemetry, waypoints, channels, etc.) into the live context with relationships intact.
	///
	/// This avoids SQLite file swaps and container recreation entirely — the live container
	/// stays open and valid throughout.
	///
	/// - Parameters:
	///   - nodeNum: The node number whose backup to restore
	///   - container: The live ModelContainer to import into
	/// - Returns: Result indicating success, skip, or no backup found
	func restoreFromBackup(forNode nodeNum: Int64, into container: ModelContainer) async -> NodeBackupResult {
		await restoreFromBackup(forNode: nodeNum, deviceId: nil, key: nil, into: container)
	}

	/// - Parameters:
	///   - deviceId: the radio's `MyNodeInfo.device_id`, when known. A renumbered radio's backup
	///     is filed under its device id and an earlier node number, so this is what finds it.
	///   - key: one particular backup, as Backup Management restores; nil for this radio's
	///     newest (see `newest(of:)`). A kept copy is only ever restored by its key.
	func restoreFromBackup(forNode nodeNum: Int64, deviceId: Data? = nil, key: String?, into container: ModelContainer) async -> NodeBackupResult {
		Logger.backup.info("💾 Restoring full backup for node \(nodeNum)")

		guard indexIsReadable() else {
			return .skipped(reason: String(localized: "Backups can't be read until the phone has been unlocked."))
		}
		// As a piece of backup work: a rebuild in progress changes the file before the index has
		// its new checksum, and a listing in progress may be adding this radio's newer copy.
		return await runInMaintenance {
			await self.performRestore(forNode: nodeNum, deviceId: deviceId, key: key, into: container)
		}
	}

	private func performRestore(forNode nodeNum: Int64, deviceId: Data?, key: String?, into container: ModelContainer) async -> NodeBackupResult {
		let chosen: BackupEntry?
		if let key {
			chosen = backupIndex.entries[key]
		} else {
			// Looked up by node number or device id rather than by key: a backup for this radio may
			// still be keyed by node number, or already re-keyed onto its device id, under this
			// number or an earlier one. Where it has more than one (an old copy put back, a folder
			// listed again), the newest wins, never the first found.
			let deviceKey = BackupKey.forDevice(deviceId)
			chosen = await newest(of: backupIndex.entries.values.filter {
				$0.keptAside != true && ($0.nodeNum == nodeNum || (deviceKey != nil && $0.deviceId == deviceKey))
			})
		}
		guard var entry = chosen else {
			Logger.backup.debug("💾 No backup found for node \(nodeNum)")
			return .noBackupFound
		}

		guard let nodeBackupDir = backupDirectory(for: entry) else {
			return .skipped(reason: Self.backupMissingReason)
		}
		let backupStoreURL = nodeBackupDir.appendingPathComponent(Self.storeFileName)

		guard fileManager.fileExists(atPath: backupStoreURL.path) else {
			Logger.backup.error("💾 Backup store file missing for node \(nodeNum)")
			return .skipped(reason: Self.backupMissingReason)
		}

		do {
			entry = try await validateBackupIntegrity(entry: entry, backupStoreURL: backupStoreURL)
		} catch {
			Logger.backup.error("💾 Backup integrity check failed for node \(nodeNum): \(error.localizedDescription, privacy: .public)")
			return .skipped(reason: String(localized: "This backup couldn't be read, so nothing was restored. It has been set aside."))
		}

		do {
			// The import runs on the MainActor through the LIVE container's mainContext. Two
			// invariants, both learned from live lldb catches of the switch-crash cluster:
			// 1. `container` must be the same object the UI has always been bound to — a save
			//    into a replaced container is processed by the previous container's immortal
			//    observer bridge (they unregister on dealloc, never on unmount) and traps.
			// 2. The backup opens through a staged temp copy — a pending schema migration
			//    cannot run on a read-only store, and that failure used to abort the restore
			//    and bounce the switch back to the previous device.
			try await MainActor.run {
				let schema = Schema(versionedSchema: MeshtasticSchema.current)
				let backupContainer = try Self.stagedBackupContainer(for: backupStoreURL, schema: schema)
				let backupContext = ModelContext(backupContainer)
				backupContext.autosaveEnabled = false

				let liveContext = container.mainContext
				let hadAutosave = liveContext.autosaveEnabled
				liveContext.autosaveEnabled = false
				defer { liveContext.autosaveEnabled = hadAutosave }

				// Import in dependency order
				let nodesByNum = try Self.importNodes(from: backupContext, into: liveContext)
				let usersByNum = try Self.importUsers(from: backupContext, into: liveContext, nodesByNum: nodesByNum)
				let myInfosByNodeNum = try Self.importMyInfo(from: backupContext, into: liveContext, nodesByNum: nodesByNum)
				try Self.importChannels(from: backupContext, into: liveContext, myInfosByNodeNum: myInfosByNodeNum)
				try Self.importMetadata(from: backupContext, into: liveContext, nodesByNum: nodesByNum)
				try Self.importPositions(from: backupContext, into: liveContext, nodesByNum: nodesByNum)
				try Self.importTelemetry(from: backupContext, into: liveContext, nodesByNum: nodesByNum)
				try Self.importMessages(from: backupContext, into: liveContext, usersByNum: usersByNum)
				try Self.importWaypoints(from: backupContext, into: liveContext)
				try Self.importTraceRoutes(from: backupContext, into: liveContext, nodesByNum: nodesByNum)
				try Self.importPaxCounters(from: backupContext, into: liveContext, nodesByNum: nodesByNum)

				try liveContext.save()
				Logger.backup.info("💾 Full restore complete for node \(nodeNum)")
			}
		} catch {
			Logger.backup.error("💾 Full restore failed for node \(nodeNum): \(error.localizedDescription, privacy: .public)")
			return .skipped(reason: String(localized: "This backup couldn't be restored."))
		}

		// The live store holds this copy and nothing else, so the two start a new run together, the
		// copy as its first position (see `BackupEntry.storeID`). The next backup of this radio
		// then takes this copy's place, and every other copy of the run this one was on, newer ones
		// and kept ones among them, holds what the live store doesn't and is kept.
		let storeID = Self.newStoreID()
		if var listed = backupIndex.entries[entry.key] {
			listed.storeID = storeID
			listed.storeSequence = 0
			backupIndex.entries[entry.key] = listed
			entry = listed
		}
		backupIndex.liveStoreID = storeID
		backupIndex.liveStoreSequence = 0
		saveIndex()
		return .success(entry)
	}

	nonisolated static var backupMissingReason: String {
		String(localized: "The backup's file is missing, so nothing was restored.")
	}

	/// Checks a backup against its checksum before it's restored. A mismatch alone doesn't make a
	/// copy damaged: the index can lag the file, as when the app stopped after a rebuild of the
	/// copy and before its new checksum was saved. So the copy itself is checked (it opens, passes
	/// SQLite's own check and holds a radio's record): a sound one is kept and restored, with the
	/// checksum taken from the file. Only one that fails is set aside, renamed and not deleted.
	/// - Returns: the entry as it now stands.
	private func validateBackupIntegrity(entry: BackupEntry, backupStoreURL: URL) async throws -> BackupEntry {
		let currentChecksum = try await computeChecksum(for: backupStoreURL)
		guard currentChecksum != entry.checksum else { return entry }

		let contents = await Task.detached(priority: .userInitiated) {
			Self.readBackup(at: backupStoreURL, checked: true)
		}.value
		if let contents, !contents.radios.isEmpty {
			Logger.backup.warning("Checksum mismatch for node \(entry.nodeNum), but the copy is sound; keeping it with the checksum of the file")
			var adopted = entry
			adopted.checksum = currentChecksum
			let folder = backupStoreURL.deletingLastPathComponent()
			adopted.fileSize = [Self.storeFileName, Self.walFileName, Self.shmFileName].reduce(Int64(0)) { total, file in
				total + (((try? fileManager.attributesOfItem(atPath: folder.appendingPathComponent(file).path))?[.size] as? Int64) ?? 0)
			}
			backupIndex.entries[entry.key] = adopted
			saveIndex()
			return adopted
		}

		Logger.backup.error("Checksum mismatch for node \(entry.nodeNum) and the copy can't be read; setting it aside")
		if let folder = backupDirectory(for: entry) {
			var aside = backupBaseURL.appendingPathComponent("\(entry.backupPath)\(Self.damagedInfix)\(Int(Date().timeIntervalSince1970))", isDirectory: true)
			do {
				try fileManager.moveItem(at: folder, to: aside)
				// Kept for anyone who wants to try to read it, but not shown anywhere and not taken
				// along to a new phone; Forget removes it with the radio's other copies.
				var values = URLResourceValues()
				values.isExcludedFromBackup = true
				try? aside.setResourceValues(values)
			} catch {
				Logger.backup.error("Couldn't set the damaged backup aside, leaving it where it is: \(error.localizedDescription, privacy: .public)")
			}
		}
		backupIndex.entries.removeValue(forKey: entry.key)
		saveIndex()
		throw BackupError.checksumMismatch
	}
}

// MARK: - Errors

enum BackupError: Error, LocalizedError {
	case checksumMismatch
	case fileNotFound
	case insufficientStorage
	/// The copy just made didn't open, failed SQLite's own check, or didn't hold the radio's record.
	case copyUnreadable
	/// A radio's data wasn't saved, so what would have replaced it was stopped. The message says
	/// what happened and why, in the user's words.
	case notSaved(String)

	var errorDescription: String? {
		switch self {
		case .checksumMismatch:
			return "Backup file integrity check failed"
		case .fileNotFound:
			return "Backup file not found"
		case .insufficientStorage:
			return "Insufficient storage for backup"
		case .copyUnreadable:
			return "The copy couldn't be read back"
		case .notSaved(let message):
			return message
		}
	}
}

// MARK: - Reading backup copies

extension NodeBackupManager {

	/// Opens a backup store for the restore's import through a disposable staged copy.
	///
	/// Backups must never be mutated — but SwiftData cannot open a store read-only when a
	/// schema migration is pending ("Cannot migrate store in-place: … attempt to write a
	/// readonly database"), which is exactly what aborted node-switch restores after a schema
	/// advance and bounced the switch back to the previous device. Copying the store (plus
	/// WAL/SHM sidecars) into a temp directory and opening the copy writable lets the
	/// migration run against the disposable copy while the real backup stays byte-identical.
	///
	/// The staged directory is deliberately NOT removed when the caller finishes: the
	/// `ModelContainer` object outlives the call (SwiftData keeps internal observers alive
	/// until dealloc), and unlinking a live container's store trips SQLite's vnode watch —
	/// it invalidates the open fds ("vnode unlinked while in use") and the broken container
	/// can then trap on a later notification callout. Temp staging dirs are swept at next
	/// launch (`sweepStagedBackupDirectories`), and the OS purges tmp/ anyway. A copy that
	/// fails part way leaves nothing: nothing has it open yet. Every other read of a copy
	/// (`readBackup`) goes through SQLite where the copy is, and stages nothing.
	nonisolated static func stagedBackupContainer(
		for backupStoreURL: URL,
		schema: Schema
	) throws -> ModelContainer {
		let fm = FileManager.default
		let stageDir = fm.temporaryDirectory
			.appendingPathComponent("staged-backup-\(UUID().uuidString)", isDirectory: true)
		try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
		let stagedStoreURL = stageDir.appendingPathComponent(backupStoreURL.lastPathComponent)
		do {
			for sidecar in ["", "-wal", "-shm"] {
				let from = URL(fileURLWithPath: backupStoreURL.path + sidecar)
				guard fm.fileExists(atPath: from.path) else { continue }
				try fm.copyItem(at: from, to: URL(fileURLWithPath: stagedStoreURL.path + sidecar))
			}
			// Writable so a pending lightweight migration can run — against the copy only.
			let config = ModelConfiguration(url: stagedStoreURL, allowsSave: true)
			return try ModelContainer(for: schema, configurations: config)
		} catch {
			// Nothing holds the copy open when the copy or the container failed.
			try? fm.removeItem(at: stageDir)
			throw error
		}
	}

	/// SQLite's own check of an open database's structure.
	nonisolated private static func passesQuickCheck(_ database: OpaquePointer) -> Bool {
		var statement: OpaquePointer?
		defer { sqlite3_finalize(statement) }
		guard sqlite3_prepare_v2(database, "PRAGMA quick_check;", -1, &statement, nil) == SQLITE_OK,
			  sqlite3_step(statement) == SQLITE_ROW,
			  let result = sqlite3_column_text(statement, 0) else { return false }
		return String(cString: result) == "ok"
	}

	/// A radio a backup has a record of (`MyInfoEntity`).
	struct BackupRadio: Sendable {
		let nodeNum: Int64
		let deviceId: Data?
		/// The link the record came over: a Bluetooth peripheral's id, or the hash of a serial
		/// port or an address, which doesn't name a radio.
		let peripheralId: String?

		/// Whether this record could be of the radio with `deviceId`: it is, or one side has no
		/// device id to say. Two device ids that differ are two radios, whatever link they share.
		func couldBe(deviceId other: Data) -> Bool {
			guard let deviceId, !deviceId.isEmpty, !other.isEmpty else { return true }
			return deviceId == other
		}
	}

	/// What a backup copy holds that choosing between copies goes by.
	struct BackupContents: Sendable {
		/// The radios it has a record of: the one it was taken from, and any an earlier build let
		/// in beside it.
		var radios: [BackupRadio]
		/// When it was last added to, by what's in it: its newest message, or the last time a node
		/// in it was heard, whichever is later. Times more than a day ahead of the phone's clock
		/// come from a radio with its clock wrong and don't count. Nil when it has neither.
		var lastSaved: Date?
	}

	/// Reads a backup where it is, through a read-only SQLite connection: nothing is copied, and
	/// nothing in the copy changes. Nil when the copy can't be opened or isn't a store of ours
	/// (or, `checked`, fails SQLite's own check).
	nonisolated static func readBackup(at storeURL: URL, checked: Bool = false, now: Date = .now) -> BackupContents? {
		var database: OpaquePointer?
		guard sqlite3_open_v2(storeURL.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let database else {
			sqlite3_close(database)
			return nil
		}
		defer { sqlite3_close(database) }
		if checked, !passesQuickCheck(database) {
			return nil
		}
		guard hasColumn("ZMYNODENUM", in: "ZMYINFOENTITY", database: database) else { return nil }
		// Columns a copy from an older schema may not have read as NULL.
		let deviceColumn = hasColumn("ZDEVICEID", in: "ZMYINFOENTITY", database: database) ? "ZDEVICEID" : "NULL"
		let peripheralColumn = hasColumn("ZPERIPHERALID", in: "ZMYINFOENTITY", database: database) ? "ZPERIPHERALID" : "NULL"

		var radios: [BackupRadio] = []
		var statement: OpaquePointer?
		guard sqlite3_prepare_v2(database, "SELECT ZMYNODENUM, \(deviceColumn), \(peripheralColumn) FROM ZMYINFOENTITY;", -1, &statement, nil) == SQLITE_OK else {
			return nil
		}
		while sqlite3_step(statement) == SQLITE_ROW {
			var deviceId: Data?
			if sqlite3_column_type(statement, 1) == SQLITE_BLOB, let bytes = sqlite3_column_blob(statement, 1) {
				deviceId = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
			}
			let peripheralId = sqlite3_column_text(statement, 2).map { String(cString: $0) }
			radios.append(BackupRadio(nodeNum: sqlite3_column_int64(statement, 0), deviceId: deviceId, peripheralId: peripheralId))
		}
		sqlite3_finalize(statement)

		// Dates are kept as SQLite keeps them for the store: message times in seconds since 1970,
		// and `lastHeard` in seconds since 2001, the reference date.
		let latest = now.addingTimeInterval(24 * 60 * 60)
		var dates: [Date] = []
		if hasColumn("ZMESSAGETIMESTAMP", in: "ZMESSAGEENTITY", database: database),
		   let seconds = scalar("SELECT MAX(ZMESSAGETIMESTAMP) FROM ZMESSAGEENTITY WHERE ZMESSAGETIMESTAMP > 0 AND ZMESSAGETIMESTAMP <= \(Int64(latest.timeIntervalSince1970));", database: database) {
			dates.append(Date(timeIntervalSince1970: seconds))
		}
		if hasColumn("ZLASTHEARD", in: "ZNODEINFOENTITY", database: database),
		   let reference = scalar("SELECT MAX(ZLASTHEARD) FROM ZNODEINFOENTITY WHERE ZLASTHEARD <= \(latest.timeIntervalSinceReferenceDate);", database: database) {
			dates.append(Date(timeIntervalSinceReferenceDate: reference))
		}
		return BackupContents(radios: radios, lastSaved: dates.max())
	}

	/// One number from a query, or nil for no row, NULL, or a query that doesn't run.
	nonisolated private static func scalar(_ sql: String, database: OpaquePointer) -> Double? {
		var statement: OpaquePointer?
		defer { sqlite3_finalize(statement) }
		guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
			  sqlite3_step(statement) == SQLITE_ROW,
			  sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
		return sqlite3_column_double(statement, 0)
	}

	/// Remove staging directories left by previous sessions (never removed live — see
	/// `stagedBackupContainer`). Called once at launch, when nothing can hold them open.
	nonisolated static func sweepStagedBackupDirectories() {
		let fm = FileManager.default
		let tmp = fm.temporaryDirectory
		guard let names = try? fm.contentsOfDirectory(atPath: tmp.path) else { return }
		for name in names where name.hasPrefix("staged-backup-") {
			try? fm.removeItem(at: tmp.appendingPathComponent(name))
		}
	}
}
