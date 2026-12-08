//
//  BackupModels.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2025.
//

import Foundation

/// Identifies a backup, both as its index key and as its directory name.
///
/// Node numbers change when a radio upgrades to 2.8, so they cannot key a backup that has to survive
/// the upgrade — each renumber orphans the previous backup and starts a new one. `MyNodeInfo.device_id`
/// is the radio's hardware identifier and does not change, so it is the key wherever we have one. A
/// radio that reports no device id keeps the old node-number key and behaves as it always has.
enum BackupKey {
	/// Marks a key that is still a node number, so the two forms can be told apart on sight and in
	/// the backup folder listing.
	static let nodeNumberPrefix = "node-"

	/// The key for a radio that reported a device id. Nil for an empty id, which is what firmware
	/// sends when it has none, so callers fall through to `forNode`.
	static func forDevice(_ deviceId: Data?) -> String? {
		guard let deviceId, !deviceId.isEmpty else { return nil }
		return deviceId.map { String(format: "%02x", $0) }.joined()
	}

	static func forNode(_ nodeNum: Int64) -> String {
		"\(nodeNumberPrefix)\(nodeNum)"
	}

	/// Whether this key is still waiting to be re-keyed to a device id.
	///
	/// The suffix has to parse as a node number. The backup folder is visible in Files, so anything
	/// the user drops in there could otherwise look like one of ours and be swept as an orphan.
	static func isNodeNumberKey(_ key: String) -> Bool {
		guard key.hasPrefix(nodeNumberPrefix) else { return false }
		return Int64(key.dropFirst(nodeNumberPrefix.count)) != nil
	}

	/// Whether this is a key `forDevice` makes: lowercase hex, two digits to a byte, whatever
	/// length the radio's id is.
	static func isDeviceKey(_ key: String) -> Bool {
		!key.isEmpty && key.count.isMultiple(of: 2) && key.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
	}

	/// Marks the folder of a copy kept beside a radio's backup (see `BackupEntry.keptAside`).
	static let keptPrefix = "kept-"

	/// A new, unique key for a kept copy: when it was set aside, and a few random characters.
	static func newKeptKey(now: Date = .now) -> String {
		"\(keptPrefix)\(Int(now.timeIntervalSince1970))-\(UUID().uuidString.prefix(8).lowercased())"
	}

	static func isKeptKey(_ key: String) -> Bool {
		guard key.hasPrefix(keptPrefix), key.count > keptPrefix.count else { return false }
		return key.dropFirst(keptPrefix.count).allSatisfy { $0 == "-" || ($0.isASCII && ($0.isNumber || $0.isLowercase)) }
	}
}

/// Represents a single node's backup snapshot metadata.
struct BackupEntry: Codable, Sendable {
	/// Unique node identifier (from `NodeInfoEntity.num`)
	let nodeNum: Int64
	/// Lowercase hex of the radio's `MyNodeInfo.device_id`, once we have connected to it and learned
	/// one. Nil for backups taken before this was recorded, and for radios that report no device id.
	var deviceId: String?
	/// Human-readable node display name at time of backup
	var nodeName: String?
	/// Timestamp when backup was created
	var createdAt: Date
	/// Total size of backup files in bytes
	var fileSize: Int64
	/// SHA-256 hex digest of the `.sqlite` file
	var checksum: String
	/// Relative path from `NodeBackups/` to backup directory
	var backupPath: String
	/// The copy has been rebuilt as one file without the radio secrets (see
	/// `NodeBackupManager.compactBackupSnapshot`). Nil for one that hasn't been yet: a backup
	/// taken before this was kept, or one whose rebuild didn't finish.
	var secretsCleared: Bool?
	/// A copy kept beside the radio's backup rather than replacing or replaced by it: the live
	/// store as it was before Backup Management restored that radio's own backup over it, a
	/// backup the live store didn't come from (see `storeID`) when a new one was taken, or a
	/// copy of the same name put back in Documents. Never restored on its own, only from Backup
	/// Management, and never deleted for another copy. Nil for an ordinary backup.
	var keptAside: Bool?
	/// Which run of the live store the copy was taken from. A switch that empties the live
	/// store starts a new run, and so does a restore: the copy brought back is moved onto the
	/// new run as its start, so what's taken from the store after it carries on from it, and
	/// every other copy of the old run holds what the store doesn't. Nil for one taken before
	/// this was recorded, or listed again from its folder.
	var storeID: String?
	/// Where in its run the copy was taken: the first copy of a run is 1, the next 2, and so on;
	/// a copy a restore brought back is 0. Within one run a later copy holds everything an
	/// earlier one does, so this is what "not newer" means (see `NodeBackupManager.mayReplace`).
	/// Nil for one taken before this was recorded.
	var storeSequence: Int?
	/// The copy passed SQLite's own check when it was made, so what it holds can be read back.
	/// Nil for one made before this was recorded, or listed again from its folder.
	var checked: Bool?

	/// Where this entry belongs in the index. A kept copy has its own folder for a key, so it
	/// sits beside the radio's backup instead of taking its place.
	var key: String {
		keptAside == true ? backupPath : (deviceId ?? BackupKey.forNode(nodeNum))
	}
}

/// Top-level container for all backup metadata, stored as JSON.
struct BackupIndex: Codable, Sendable {
	/// Version 1 keyed entries by node number. Version 2 keys them by device id where one is known,
	/// and by node number otherwise, so the two forms coexist for as long as it takes to reconnect to
	/// every radio.
	static let currentVersion = 2

	/// Schema version of the index format
	var version: Int = currentVersion
	/// Map of backup key to metadata. Treat the key as opaque; use `BackupKey` to build one.
	var entries: [String: BackupEntry] = [:]
	/// Timestamp of last index modification
	var lastModified: Date = .now
	/// The run the live store is on now (see `BackupEntry.storeID`). Nil until the first
	/// backup, restore or clear after this was added.
	var liveStoreID: String?
	/// How far along that run the live store is: the sequence of the last copy taken from it, or
	/// of the copy restored into it (see `BackupEntry.storeSequence`).
	var liveStoreSequence: Int?

	init() {}

	init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		lastModified = try container.decodeIfPresent(Date.self, forKey: .lastModified) ?? .now
		liveStoreID = try container.decodeIfPresent(String.self, forKey: .liveStoreID)
		liveStoreSequence = try container.decodeIfPresent(Int.self, forKey: .liveStoreSequence)

		if let keyed = try? container.decode([String: BackupEntry].self, forKey: .entries) {
			entries = keyed
		} else {
			// Version 1. A dictionary with a non-String key encodes as a flat [key, value, key, value]
			// array rather than an object, so it has to be decoded in that shape before re-keying.
			// This is the whole of the format migration: no files are opened, renamed or deleted.
			// Entries move to their device id later, one radio at a time, as each is reconnected.
			let legacy = try container.decode([Int64: BackupEntry].self, forKey: .entries)
			entries = Dictionary(
				uniqueKeysWithValues: legacy.map { (BackupKey.forNode($0.key), $0.value) }
			)
		}

		version = Self.currentVersion
	}
}

/// Represents the outcome of a backup or restore operation.
enum NodeBackupResult: Sendable {
	/// Operation completed successfully
	case success(BackupEntry)
	/// Operation was skipped (no data, failed after retry, insufficient storage)
	case skipped(reason: String)
	/// No existing backup for the target node
	case noBackupFound
}
