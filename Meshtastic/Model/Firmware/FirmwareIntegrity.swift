//
//  FirmwareIntegrity.swift
//  Pangea
//

import Foundation
import CryptoKit
import OSLog

/// Remembers the SHA-256 of every firmware file this app downloaded. The firmware folder is
/// Documents, which the Files app and Finder file sharing can write to, so a file with the
/// right name proves nothing. A file counts as downloaded only when its bytes still match the
/// digest taken when the app fetched it; the digests live in UserDefaults, which neither can
/// reach.
///
/// Upstream publishes no digests or signatures for release firmware, so this cannot prove a
/// download is genuine. It only proves the file is the one this app fetched over HTTPS.
struct FirmwareIntegrity: Sendable {

	enum IntegrityError: Error, LocalizedError {
		case notDownloadedByApp

		var errorDescription: String? {
			String(localized: "This firmware file was not downloaded by Pangea, or it has changed since. Download it again from the firmware list.")
		}
	}

	static let shared = FirmwareIntegrity()
	static let defaultsKey = "firmwareDownloadDigests"

	/// UserDefaults suite holding the digests; nil is the standard defaults.
	let suiteName: String?
	/// The folder whose firmware files need a digest. A file elsewhere was picked by the
	/// user with the document picker, and that choice is theirs.
	let storageURL: URL

	init(suiteName: String? = nil, storageURL: URL = FirmwareFile.localFirmwareStorageURL) {
		self.suiteName = suiteName
		self.storageURL = storageURL
	}

	private var defaults: UserDefaults {
		suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
	}

	private var digests: [String: String] {
		defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
	}

	// MARK: - Hashing

	static func sha256Hex(of data: Data) -> String {
		hex(Data(SHA256.hash(data: data)))
	}

	/// Streams the file so a large image is never held in memory just to hash it.
	static func sha256Hex(ofFileAt url: URL) throws -> String {
		let handle = try FileHandle(forReadingFrom: url)
		defer { try? handle.close() }
		var hasher = SHA256()
		while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
			hasher.update(data: chunk)
		}
		return hex(Data(hasher.finalize()))
	}

	static func hex(_ digest: Data) -> String {
		digest.map { String(format: "%02x", $0) }.joined()
	}

	// MARK: - Records

	/// Remember `digest` as the bytes the app downloaded under `fileName`.
	func record(digest: String, forFileName fileName: String) {
		var all = digests
		all[fileName] = digest
		defaults.set(all, forKey: Self.defaultsKey)
	}

	func forget(fileName: String) {
		var all = digests
		guard all.removeValue(forKey: fileName) != nil else { return }
		defaults.set(all, forKey: Self.defaultsKey)
	}

	func recordedDigest(forFileName fileName: String) -> String? {
		digests[fileName]
	}

	/// True only when the app downloaded this file and its bytes have not changed since.
	/// A file with no record, or one that cannot be read, is not trusted.
	/// - Parameter usingCache: Listing the firmware folder reuses the last answer for a file whose
	///   size, modification date and file number haven't changed, so a refresh doesn't hash every
	///   file again. The check just before installing passes false and always hashes.
	func isTrusted(_ url: URL, usingCache: Bool = true) -> Bool {
		guard let expected = recordedDigest(forFileName: url.lastPathComponent) else { return false }
		let key = usingCache ? Self.cacheKey(for: url, expected: expected) : nil
		if let key, let known = Self.trustCache.value(for: key) { return known }
		guard let actual = try? Self.sha256Hex(ofFileAt: url) else { return false }
		let trusted = actual == expected
		if let key { Self.trustCache.set(trusted, for: key) }
		return trusted
	}

	private static let trustCache = TrustCache()

	private static func cacheKey(for url: URL, expected: String) -> String? {
		guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
			  let size = attributes[.size] as? NSNumber,
			  let modified = attributes[.modificationDate] as? Date,
			  let fileNumber = attributes[.systemFileNumber] as? NSNumber else { return nil }
		return "\(url.standardizedFileURL.path)|\(size)|\(modified.timeIntervalSinceReferenceDate)|\(fileNumber)|\(expected)"
	}

	/// Answers from earlier hashes in this run of the app.
	private final class TrustCache: @unchecked Sendable {
		private let lock = NSLock()
		private var values: [String: Bool] = [:]

		func value(for key: String) -> Bool? {
			lock.withLock { values[key] }
		}

		func set(_ value: Bool, for key: String) {
			lock.withLock { values[key] = value }
		}
	}

	// MARK: - Before flashing

	/// Whether `url` sits directly in the firmware folder, where only app downloads count.
	func requiresRecord(_ url: URL) -> Bool {
		let folder = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
		let store = storageURL.standardizedFileURL.resolvingSymlinksInPath().path
		return folder == store
	}

	/// Check the exact bytes about to be flashed. Throws when the file sits in the firmware
	/// folder and the bytes are not the ones the app downloaded.
	func checkBeforeFlash(data: Data, from url: URL) throws {
		try checkBeforeFlash(digestHex: Self.sha256Hex(of: data), from: url)
	}

	/// Same check for callers that already hashed the bytes they will send.
	func checkBeforeFlash(digest: Data, from url: URL) throws {
		try checkBeforeFlash(digestHex: Self.hex(digest), from: url)
	}

	private func checkBeforeFlash(digestHex: String, from url: URL) throws {
		guard requiresRecord(url) else { return }
		guard let expected = recordedDigest(forFileName: url.lastPathComponent), expected == digestHex else {
			Logger.services.error("Firmware \(url.lastPathComponent, privacy: .public) does not match the digest recorded at download; refusing to flash")
			throw IntegrityError.notDownloadedByApp
		}
	}
}
