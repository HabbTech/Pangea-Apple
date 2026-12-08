//
//  Persistence.swift
//  Pangea
//
//  Copyright(c) Garth Vander Houwen 11/28/21.
//

import SwiftData
import OSLog
import Foundation
import SQLite3
import UIKit

@MainActor
class PersistenceController {

	static let shared: PersistenceController = {
		let isTestEnvironment = NSClassFromString("XCTestCase") != nil || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
		return PersistenceController(inMemory: isTestEnvironment)
	}()

	static var preview: PersistenceController = {
		let result = PersistenceController(inMemory: true, storeName: "MeshtasticPreview")
		let context = result.container.mainContext
		for _ in 0..<10 {
			let newItem = NodeInfoEntity()
			newItem.lastHeard = Date()
			context.insert(newItem)
		}
		return result
	}()

	private(set) var container: ModelContainer
	/// Advances synchronously with each container replacement. Long-lived view tasks capture the
	/// generation they were mounted against and stop before touching a stale `ModelContext`.
	private(set) var containerGeneration = 0

	/// Remembered so the store can be reopened in a fresh container — see `recreateContainer()`.
	private let storeName: String
	private let inMemory: Bool

	var context: ModelContext {
		container.mainContext
	}

	/// True while `container` is a provisional, empty in-memory stand-in because the on-disk
	/// store was unreadable under data protection (the process launched in the background before
	/// the user's first unlock — Bluetooth state restoration does this after a phone reboot).
	/// The real store is untouched on disk and is reopened by `observeFirstUnlockToReopenStore()`.
	private(set) var isProvisionalPendingFirstUnlock = false

	/// Distinguishes "the store file is locked by data protection" from "the store file is corrupt".
	/// Before the first unlock, `open(2)` on a file protected with the default
	/// CompleteUntilFirstUserAuthentication class fails outright; a corrupt-but-unlocked file opens
	/// fine at the POSIX layer (its damage surfaces inside SQLite instead). Any exists-but-unopenable
	/// state is treated as locked: the cost of a false positive is one provisional in-memory session,
	/// while destructive "recovery" of a merely-locked store permanently deletes the user's data (#2243).
	nonisolated static func storeExistsButIsUnreadable(at url: URL) -> Bool {
		guard FileManager.default.fileExists(atPath: url.path) else { return false }
		let fd = open(url.path, O_RDONLY)
		if fd >= 0 {
			close(fd)
			return false
		}
		return true
	}

	/// Reopens the on-disk store once protected data becomes available (first unlock). The app is
	/// still backgrounded at that moment — the user unlocks the phone before they can foreground
	/// us — so nothing in the UI holds entities from the provisional container, and the scene
	/// re-reads `container` on its next body evaluation (the same eventual-consistency the
	/// data-clear flow's `recreateContainer()` relies on).
	private func observeFirstUnlockToReopenStore() {
		NotificationCenter.default.addObserver(
			forName: UIApplication.protectedDataDidBecomeAvailableNotification,
			object: nil,
			queue: .main
		) { [weak self] _ in
			MainActor.assumeIsolated {
				guard let self, self.isProvisionalPendingFirstUnlock else { return }
				Logger.data.info("💾 Protected data is now available — reopening the on-disk store in place of the provisional container")
				self.isProvisionalPendingFirstUnlock = false
				self.recreateContainer()
			}
		}
	}

	/// Reopen the (already-migrated) store in a brand-new `ModelContainer`, replacing `container`.
	///
	/// Used after a full data clear so every context — the main context and any actor contexts
	/// built from the container — starts with no stale object registrations. Without this, a
	/// long-lived context keeps the pre-clear objects registered; on reconnect SQLite reuses the
	/// freed rowids, so a fetch/relationship access returns a dead instance and SwiftData traps
	/// with "This model instance was destroyed by calling ModelContext.reset".
	///
	/// Invariant: any caller that can run while the UI is in the FOREGROUND must also bump
	/// `AppState.databaseResetID` after this returns. The swap advances `containerGeneration`,
	/// which makes guarded view tasks (e.g. the Nodes refresh loop) stop fetching; only the
	/// `.id(databaseResetID)` remount re-binds them to the new container. A foreground caller
	/// that forgets the bump gets a silently frozen list, not a crash. Background-only callers
	/// (the first-unlock store reopen) are exempt because their views mount after the swap.
	func recreateContainer() {
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let config = ModelConfiguration(
			storeName,
			schema: schema,
			isStoredInMemoryOnly: inMemory,
			allowsSave: true
		)
		do {
			// Mirror init()'s open logic: on-disk stores go through the migration plan so a
			// reopen behaves identically to launch if a schema migration ever applies here.
			let fresh: ModelContainer
			if inMemory {
				fresh = try ModelContainer(for: schema, configurations: config)
			} else {
				fresh = try ModelContainer(for: schema, migrationPlan: MeshtasticMigrationPlan.self, configurations: config)
			}
			fresh.mainContext.autosaveEnabled = false
			containerGeneration &+= 1
			container = fresh
			Logger.data.info("💾 SwiftData container recreated after data clear")
		} catch {
			Logger.data.error("💾 Failed to recreate SwiftData container: \(error.localizedDescription, privacy: .public)")
		}
	}

	/// Nuclear reset: delete the on-disk store files and reopen a brand-new, guaranteed-empty
	/// container. Used by the device-switch / cross-device reset paths as an escalation when the
	/// per-model `clearDatabase` fails part-way (e.g. a relationship constraint aborts the batch
	/// deletes) — proceeding on a half-cleared store is how one radio's nodes leak into another's
	/// session. POSIX unlink semantics make this safe with stragglers: any old context still
	/// holding the previous container writes to the unlinked inode, never into the new store.
	/// Not usable when data must be preserved (routes, favorites) — everything is erased.
	func destroyStoreAndRecreateContainer() {
		guard !inMemory else {
			recreateContainer()
			return
		}
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let config = ModelConfiguration(storeName, schema: schema, isStoredInMemoryOnly: false, allowsSave: true)
		// Park, don't unlink — a leaked previous container may still hold the store open
		// (see restoreStoreFromBackup); unlinking it live invalidates its fds and the broken
		// container traps on the next save notification in the process.
		Self.parkStoreFiles(at: config.url)
		recreateContainer()
		Logger.data.warning("💾 Store files destroyed and container recreated (escalated database reset)")
	}

	/// File-swap restore: replace the on-disk store with a copy of a backup and reopen the
	/// container on top of it. The switch path must not run SwiftData saves at all —
	/// observer bridges from previous containers survive any amount of view unmounting
	/// (registration lives until dealloc and the graph retains them), and a bulk restore
	/// save's synchronous NotificationCenter callout traps inside the stale bridge
	/// regardless of thread or of what is mounted (caught live in lldb at the restore's
	/// `save()`; the variant that leaves no crash report). Replacing the store file
	/// and reopening posts nothing. POSIX unlink semantics keep stragglers safe, as with
	/// the destroy path above; `recreateContainer()` runs the migration plan in place on
	/// the writable copy, which also covers backups written by older schemas.
	/// Rename the store files out of the way instead of deleting them — unlinking a store a
	/// leaked container still has open trips SQLite's vnode watch, which invalidates the open
	/// fds ("database integrity compromised by API violation: vnode unlinked while in use")
	/// and breaks that container and everything observing through it. (SQLite alarms on a
	/// rename too, but the destroy path is an already-broken escalation; parking at least
	/// preserves the bytes.) Parked files are orphans from this or previous sessions;
	/// `sweepParkedStoreFiles()` removes last session's on launch.
	private static func parkStoreFiles(at storeURL: URL) {
		let fm = FileManager.default
		let tag = ".parked-\(UUID().uuidString.prefix(8))"
		for suffix in ["", "-wal", "-shm"] {
			let src = URL(fileURLWithPath: storeURL.path + suffix)
			guard fm.fileExists(atPath: src.path) else { continue }
			let dst = URL(fileURLWithPath: storeURL.path + tag + suffix)
			do {
				try fm.moveItem(at: src, to: dst)
			} catch {
				Logger.data.error("💾 Failed to park store file \(src.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
				// Fall back to unlink rather than restoring on top of a stale file.
				try? fm.removeItem(at: src)
			}
		}
	}

	/// Remove parked store files left by previous sessions' node switches. Called once at
	/// launch, when nothing can still hold them open.
	private static func sweepParkedStoreFiles(near storeURL: URL) {
		let fm = FileManager.default
		let dir = storeURL.deletingLastPathComponent()
		let prefix = storeURL.lastPathComponent + ".parked-"
		guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
		for name in names where name.hasPrefix(prefix) {
			try? fm.removeItem(at: dir.appendingPathComponent(name))
		}
	}

	/// Removes the copies of a store that failed to open, which launch renames aside as
	/// `<store>-broken-<time>` (see init) with everything that was in it. Clear App Data.
	nonisolated static func removeBrokenStoreCopies(in folders: [URL], storeFileName: String = "Meshtastic.store") {
		let fm = FileManager.default
		let prefix = storeFileName + "-broken-"
		for folder in folders {
			let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
			for name in names where name.hasPrefix(prefix) {
				do {
					try fm.removeItem(at: folder.appendingPathComponent(name))
				} catch {
					Logger.data.error("💾 Couldn't remove \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
				}
			}
		}
	}

	/// Set when Clear App Data couldn't rebuild the store file; the next launch does it before
	/// the container opens.
	static let scrubStoreOnLaunchKey = "pangeaScrubStoreOnLaunch"
	/// Set when the store's WAL couldn't be emptied after the radio secrets left the store (see
	/// `clearStoreLog`); the next launch does it before the container opens.
	static let clearStoreLogOnLaunchKey = "pangeaClearStoreLogOnLaunch"

	/// After `RadioSecretStore.moveSecretsOutOfStore` has emptied the secret columns. The rows
	/// no longer hold the secrets, but the WAL keeps the earlier copies of those pages until it
	/// is emptied, and it goes into iCloud and computer backups with the store. If that can't
	/// be done now (a fetch holds the WAL open), the next launch does it first.
	func clearStoreLog() async {
		guard !inMemory, !isProvisionalPendingFirstUnlock else { return }
		let storeURL = ModelConfiguration(storeName, schema: Schema(versionedSchema: MeshtasticSchema.current), isStoredInMemoryOnly: false, allowsSave: true).url
		let cleared = await Task.detached(priority: .utility) {
			Self.checkpointStore(at: storeURL)
		}.value
		if cleared {
			UserDefaults.standard.removeObject(forKey: Self.clearStoreLogOnLaunchKey)
		} else {
			UserDefaults.standard.set(true, forKey: Self.clearStoreLogOnLaunchKey)
		}
	}

	/// Moves everything in the WAL into the store file and empties the WAL. True when it's
	/// empty, or when there is no file.
	nonisolated static func checkpointStore(at storeURL: URL, busyTimeoutMilliseconds: Int32 = 5000) -> Bool {
		guard FileManager.default.fileExists(atPath: storeURL.path) else { return true }
		var database: OpaquePointer?
		guard sqlite3_open_v2(storeURL.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let database else {
			sqlite3_close(database)
			Logger.data.error("💾 Couldn't open the store to empty its log")
			return false
		}
		defer { sqlite3_close(database) }
		sqlite3_busy_timeout(database, busyTimeoutMilliseconds)
		return truncateLog(of: database)
	}

	/// A TRUNCATE checkpoint that says whether it finished. `PRAGMA wal_checkpoint` returns OK
	/// even when a reader on another connection kept it from copying every frame, and only its
	/// result row, which `sqlite3_exec` throws away, says so. Then the WAL keeps what it held.
	nonisolated static func truncateLog(of database: OpaquePointer) -> Bool {
		// A connection opens the WAL only once it has read something. Before that the checkpoint
		// does nothing and reports the store as not being in WAL mode.
		guard sqlite3_exec(database, "SELECT count(*) FROM sqlite_master;", nil, nil, nil) == SQLITE_OK else {
			Logger.data.error("💾 Couldn't read the store to empty its log")
			return false
		}
		var logFrames: Int32 = 0
		var checkpointedFrames: Int32 = 0
		let result = sqlite3_wal_checkpoint_v2(database, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &checkpointedFrames)
		// Both are -1 for a store that isn't in WAL mode: nothing to empty. A reader that stops
		// it can leave every frame copied (the counts equal) with the WAL not yet emptied: BUSY.
		guard result == SQLITE_OK, logFrames == checkpointedFrames else {
			Logger.data.error("💾 Couldn't empty the store's log (\(result, privacy: .public): \(checkpointedFrames, privacy: .public) of \(logFrames, privacy: .public) frames)")
			return false
		}
		return true
	}

	/// After Clear App Data. Deleting rows leaves what was in them in the file's free pages and in
	/// old WAL frames until SQLite reuses them. VACUUM rebuilds the file from the rows that are
	/// left and truncating the WAL drops the old frames. It runs through a connection of its own
	/// beside the container's, which SQLite allows. If that can't get the database in time, the
	/// next launch does it before anything opens the store.
	func scrubDeletedData() async {
		guard !inMemory else { return }
		let storeURL = ModelConfiguration(storeName, schema: Schema(versionedSchema: MeshtasticSchema.current), isStoredInMemoryOnly: false, allowsSave: true).url
		let scrubbed = await Task.detached(priority: .userInitiated) {
			Self.vacuumStore(at: storeURL)
		}.value
		if scrubbed {
			UserDefaults.standard.removeObject(forKey: Self.scrubStoreOnLaunchKey)
		} else {
			UserDefaults.standard.set(true, forKey: Self.scrubStoreOnLaunchKey)
		}
	}

	/// Rebuilds a SQLite file without its free pages and empties its WAL. True when done, or when
	/// there is no file.
	nonisolated static func vacuumStore(at storeURL: URL, busyTimeoutMilliseconds: Int32 = 5000) -> Bool {
		guard FileManager.default.fileExists(atPath: storeURL.path) else { return true }
		var database: OpaquePointer?
		guard sqlite3_open_v2(storeURL.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let database else {
			sqlite3_close(database)
			Logger.data.error("💾 Couldn't open the store to rebuild it")
			return false
		}
		defer { sqlite3_close(database) }
		sqlite3_busy_timeout(database, busyTimeoutMilliseconds)
		// A checkpoint a reader kept from finishing leaves the deleted rows' pages in the file
		// and the WAL, so it counts as not done and the next launch tries again.
		guard truncateLog(of: database) else { return false }
		var errorMessage: UnsafeMutablePointer<CChar>?
		guard sqlite3_exec(database, "VACUUM;", nil, nil, &errorMessage) == SQLITE_OK else {
			let message = errorMessage.map { String(cString: $0) } ?? "unknown error"
			sqlite3_free(errorMessage)
			Logger.data.error("💾 Couldn't rebuild the store: \(message, privacy: .public)")
			return false
		}
		guard truncateLog(of: database) else { return false }
		Logger.data.info("💾 Rebuilt the store file after clearing it")
		return true
	}

	private static func removeStoreFiles(at storeURL: URL) {
		let fm = FileManager.default
		let storeFiles = [
			storeURL,
			URL(fileURLWithPath: storeURL.path + "-shm"),
			URL(fileURLWithPath: storeURL.path + "-wal")
		]

		for url in storeFiles where fm.fileExists(atPath: url.path) {
			do {
				try fm.removeItem(at: url)
			} catch {
				Logger.data.error("📈 [PerfSeed] Failed to remove existing store file \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
			}
		}
	}

	init(inMemory: Bool = false, storeName: String = "Meshtastic") {
		self.storeName = storeName
		self.inMemory = inMemory
		let isTestEnvironment = NSClassFromString("XCTestCase") != nil || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
		let schema = Schema(versionedSchema: MeshtasticSchema.current)

		let config = ModelConfiguration(
			storeName,
			schema: schema,
			isStoredInMemoryOnly: inMemory,
			allowsSave: true
		)

#if DEBUG
		if !inMemory && !isTestEnvironment && PerformanceSeedData.configuration?.resetStore == true {
			Self.removeStoreFiles(at: config.url)
		}
#endif

		// Clean up store files parked by previous sessions' node switches (renamed aside
		// instead of unlinked — see parkStoreFiles) and staged backup copies (never removed
		// while their container object lives — see stagedBackupContainer). Nothing can hold
		// either open at launch.
		if !inMemory {
			Self.sweepParkedStoreFiles(near: config.url)
			NodeBackupManager.sweepStagedBackupDirectories()
		}

		// Clear App Data couldn't rebuild the store last time (see scrubDeletedData). Nothing has
		// it open yet. Not while data protection still locks it; a later launch does it then.
		if !inMemory, UserDefaults.standard.bool(forKey: Self.scrubStoreOnLaunchKey),
		   !Self.storeExistsButIsUnreadable(at: config.url),
		   Self.vacuumStore(at: config.url) {
			UserDefaults.standard.removeObject(forKey: Self.scrubStoreOnLaunchKey)
		}
		// The same for the WAL the radio secrets' move left behind (see clearStoreLog).
		if !inMemory, UserDefaults.standard.bool(forKey: Self.clearStoreLogOnLaunchKey),
		   !Self.storeExistsButIsUnreadable(at: config.url),
		   Self.checkpointStore(at: config.url) {
			UserDefaults.standard.removeObject(forKey: Self.clearStoreLogOnLaunchKey)
		}
		let storeExisted = inMemory || FileManager.default.fileExists(atPath: config.url.path)

		// ── Step 0: guard Core Data store from being clobbered ───────────────
		// Both the App Store (Core Data) build and this (SwiftData) build use
		// "Meshtastic.sqlite".  If we let SwiftData open the file first it will
		// corrupt the Core Data content.  Rename it out of the way so SwiftData
		// creates a fresh store; migration reads from the renamed file below.
		if !inMemory && !isTestEnvironment {
			CoreDataMigrationService.prepareForMigration()
		}

		// ── Step 1: build the SwiftData container ────────────────────────────
		do {
			if inMemory {
				container = try ModelContainer(
					for: schema,
					configurations: config
				)
			} else {
				container = try ModelContainer(
					for: schema,
					migrationPlan: MeshtasticMigrationPlan.self,
					configurations: config
				)
			}
			container.mainContext.autosaveEnabled = false
			isNewStore = !storeExisted
			Logger.data.info("💾 SwiftData store initialized successfully")
		} catch {
			// The store could not be opened. Before treating that as corruption, rule out
			// data protection: launched in the background before the user's first unlock
			// (Bluetooth state restoration does this after a phone reboot), the store file
			// exists but is unreadable, and destroying it here is how a reboot cost users
			// their message history (#2243). A locked store is not a broken store — leave
			// it alone, run this session on a provisional in-memory container, and reopen
			// the real store once protected data becomes available.
			if !inMemory && Self.storeExistsButIsUnreadable(at: config.url) {
				Logger.data.critical("💾 SwiftData store exists but is unreadable — data protection lock (pre-first-unlock launch), not corruption. Leaving the store untouched and using a provisional in-memory container: \(error.localizedDescription, privacy: .public)")
				let memoryConfig = ModelConfiguration(
					storeName,
					schema: schema,
					isStoredInMemoryOnly: true,
					allowsSave: true
				)
				do {
					container = try ModelContainer(for: schema, configurations: memoryConfig)
					container.mainContext.autosaveEnabled = false
				} catch let memoryError {
					fatalError("💾 SwiftData in-memory fallback failed: \(memoryError.localizedDescription)")
				}
				isProvisionalPendingFirstUnlock = true
				observeFirstUnlockToReopenStore()
				// Skip the legacy Core Data migration too — its files are equally unreadable
				// right now, and the next post-unlock open runs the normal path.
				return
			}
			// A readable-but-unopenable store really is corrupt (e.g. a Core Data file
			// that prepareForMigration() did not rename, or a damaged store from a
			// previous build).  Log the error, rename the broken file so it is
			// preserved for diagnosis, and retry with a fresh empty store.
			// A fatalError here would leave users permanently unable to open
			// the app, so we recover instead and accept the data loss.
			Logger.data.critical("💾 SwiftData store failed to open, attempting recovery: \(error.localizedDescription, privacy: .public)")
			// Move the actual store files aside so the retry starts from a clean
			// slate. SwiftData names the store from `config.url` — for a named
			// configuration that is `<name>.store` with `-shm`/`-wal` siblings
			// (NOT `.sqlite`). Derive the paths from `config.url.lastPathComponent`
			// directly so we move the real files instead of a non-existent
			// `<name>.sqlite`, which previously left the broken store in place and
			// guaranteed the retry below failed.
			let fm = FileManager.default
			let storeURL = config.url
			let directory = storeURL.deletingLastPathComponent()
			let storeFileName = storeURL.lastPathComponent
			let suffix = "-broken-\(Int(Date().timeIntervalSince1970))"
			for sidecar in ["", "-shm", "-wal"] {
				let from = directory.appendingPathComponent(storeFileName + sidecar)
				let to = directory.appendingPathComponent(storeFileName + suffix + sidecar)
				try? fm.moveItem(at: from, to: to)
			}
			// The radio's backup is now the last good copy of its chats, and the empty store that
			// replaces this one mustn't take that backup's place at the next switch. The backup
			// index isn't open yet, so the new run is recorded when it is.
			UserDefaults.standard.set(true, forKey: NodeBackupManager.liveStoreReplacedKey)
			do {
				container = try ModelContainer(
					for: schema,
					migrationPlan: MeshtasticMigrationPlan.self,
					configurations: config
				)
				container.mainContext.autosaveEnabled = false
				Logger.data.warning("💾 SwiftData store recreated after recovery — local data has been reset on this device")
			} catch let recoveryError {
				// Last resort: never crash at launch. Fall back to an in-memory
				// container so the app remains usable (data not persisted this
				// session) instead of crash-looping on every launch.
				Logger.data.critical("💾 SwiftData store unrecoverable even after reset, falling back to in-memory: \(recoveryError.localizedDescription, privacy: .public)")
				let memoryConfig = ModelConfiguration(
					storeName,
					schema: schema,
					isStoredInMemoryOnly: true,
					allowsSave: true
				)
				do {
					container = try ModelContainer(for: schema, configurations: memoryConfig)
					container.mainContext.autosaveEnabled = false
				} catch let memoryError {
					// An in-memory store cannot fail for file reasons; if it does,
					// the schema itself is invalid and there is no safe recovery.
					fatalError("💾 SwiftData in-memory fallback failed: \(memoryError.localizedDescription)")
				}
			}
		}

		// ── Step 2: one-time Core Data → SwiftData migration ─────────────────
		// Runs only when upgrading from 2.7.12 (or earlier) which used Core Data.
		// Only detected here: the app runs the import off the main thread (LegacyStoreImport)
		// and holds the UI and the radio back until it has finished.
		guard !inMemory, !isTestEnvironment else { return }
		if CoreDataMigrationService.legacyStoreExists() {
			needsLegacyImport = true
		} else {
			Logger.data.debug("⬆️ CoreDataMigrationService: no legacy Core Data store found")
		}
	}

	/// A pre-SwiftData store is waiting to be imported (see `LegacyStoreImport`).
	private(set) var needsLegacyImport = false

	/// There was no store file before this launch: a fresh install (or the first launch after
	/// one that kept its chats in Core Data). Keychain items outlive the app, so whatever an
	/// earlier install left there belongs to nothing now (see `MeshtasticAppleApp.init`).
	private(set) var isNewStore = false

	@MainActor
	public func clearDatabase(includeRoutes: Bool = true) {
		// Delete + SAVE one model type at a time. A batch `delete(model:)` enqueues a deletion that is
		// committed on the next save and nullifies inverse relationships; reconciling MANY types'
		// deletions in a SINGLE trailing save tears down objects whose inverse targets were also
		// deleted in the same uncommitted batch and trips an internal SwiftData assertion (SIGTRAP).
		// Saving after each delete keeps every reconcile against already-committed, consistent state.
		// Mirrors MeshPackets.clearDatabase.
		do {
			// Sever tags AND images from the owning side before the batch deletes: batch-deleting
			// the images while a device still references them fails with "mandatory OTO nullify
			// inverse on DeviceHardwareImageEntity/device", aborting the whole clear.
			// Mirrors MeshPackets.clearDatabase.
			let hardwareDevices = try container.mainContext.fetch(FetchDescriptor<DeviceHardwareEntity>())
			for device in hardwareDevices {
				device.tags.removeAll()
				device.images.removeAll()
			}
			if container.mainContext.hasChanges {
				try container.mainContext.save()
			}

			// Delete entities that are on the inverse side of many-to-many
			// relationships first to avoid constraint trigger violations.
			try container.mainContext.delete(model: DeviceHardwareTagEntity.self)
			try container.mainContext.save()
			try container.mainContext.delete(model: DeviceHardwareImageEntity.self)
			try container.mainContext.save()
			// Clearing the image/link rows must also reset their refresh throttle so the next pass
			// restores them rather than skipping as "refreshed recently" (see MeshtasticAPI). Goes
			// through the throttle rather than writing the timestamp directly so an image/link pass
			// already in flight is superseded and cannot re-arm the throttle when it finishes.
			DeviceImageLinkThrottle.invalidate()

			for modelType in MeshtasticSchema.allModels {
				if !includeRoutes && (modelType == RouteEntity.self || modelType == LocationEntity.self) {
					continue
				}
				if modelType == DeviceHardwareTagEntity.self || modelType == DeviceHardwareImageEntity.self {
					continue // already deleted above
				}
				// This is the full app-data reset, so global rebuildable caches such as
				// EventFirmwareEntity are intentionally removed. Per-device clears preserve them.
				try container.mainContext.delete(model: modelType)
				try container.mainContext.save()
			}
			Logger.data.error("SwiftData database truncated. All app data has been erased.")
		} catch {
			Logger.data.error("Failed to clear SwiftData database: \(error.localizedDescription, privacy: .public)")
		}
	}
}
