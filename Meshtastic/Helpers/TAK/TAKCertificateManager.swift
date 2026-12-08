//
//  TAKCertificateManager.swift
//  Pangea
//
//  Created by niccellular 12/26/25
//

import CryptoKit
import Foundation
import OSLog
import Security

/// Keeps the local TAK server's certificates in the Keychain.
///
/// Pangea makes this install's own CA, server and client certificates on the device the first
/// time TAK is used (`TAKCertificateFactory`). Earlier versions shipped one CA, server and client
/// in the app, the same for every install with the password "meshtastic", so any app on the
/// device could connect; those are taken out of the Keychain when this loads.
///
/// People with their own TAK CA can still import a server identity (.p12), CA certificates
/// (.pem) and a client identity (.p12) for the data package. Once a CA is imported, only clients
/// from the imported CAs are accepted, so the generated client stops working.
final class TAKCertificateManager: @unchecked Sendable {

	static let shared = TAKCertificateManager()

	/// Prefix of every Keychain name used here, so tests can keep to their own.
	private let namespace: String
	/// One generation at a time: the server start and a data package can ask at once.
	private let generationLock = NSLock()
	/// Held while a new set is stored and while `eraseAll` runs, never while keys are being made:
	/// Clear App Data doesn't wait on a generation, and a generation can't store a set after it.
	private let storeLock = NSLock()
	/// How many times `eraseAll` has run (under `storeLock`).
	private var erasures = 0
	/// Adds a Keychain item (`SecItemAdd`); replaced only by tests, to make a store fail.
	private let keychainAdd: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus

	/// Readable after the first unlock, so the server can start while the phone is locked (a
	/// launch in the background); this device only, so the keys never move to another device,
	/// not even through a backup.
	private let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

	/// Made again this long before they expire, rather than handing out a nearly expired set, and
	/// early enough that someone who opens the app now and then gets the new data package to
	/// their TAK app before the old one stops working.
	static let renewalMargin: TimeInterval = 30 * 24 * 3600

	/// SHA-256 of the CA certificate earlier versions shipped in the app (CN=Meshtastic TAK CA).
	/// Its client certificate and key were public, so it must never be trusted again.
	static let retiredBundledCAFingerprints: Set<String> = [
		"16a6ee5147270bc5785ee7aab902a90ee56fb5213bd500a834f1fbceb73aa88c"
	]

	/// SHA-256 of the server and client certificates that CA signed, shipped with their keys and
	/// the password "meshtastic". Upstream Meshtastic still has them, so they can't be imported.
	static let retiredBundledLeafFingerprints: Set<String> = [
		"6575f2a3dbc0d95375c51428260f64a7a271276e56a4284cdc3e834106e130e4",
		"c57325d9bb1c963d89c4116146e187d4c01930287910ff6f1ef5542ae46c3ddb"
	]

	init(
		namespace: String = "com.meshtastic.tak",
		keychainAdd: @escaping @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = { SecItemAdd($0, $1) }
	) {
		self.namespace = namespace
		self.keychainAdd = keychainAdd
		removeRetiredBundledCertificates()
		keepEarlierImportsOnThisDevice()
	}

	// MARK: - Keychain names

	// The names for imported items are the ones earlier versions used, so imports carry over.
	private var service: String { namespace }
	private var customServerIdentityLabel: String { "\(namespace).server.identity.custom" }
	private var clientCALabel: String { "\(namespace).client.ca" }
	/// Where earlier versions kept the server identity loaded from the app bundle.
	private var retiredServerIdentityLabel: String { "\(namespace).server.identity" }
	private var generatedServerLabel: String { "\(namespace).generated.server" }

	private let generatedAccount = "tak.generated.certificates"
	private let customTruststoreAccount = "tak.custom.server.truststore"
	private let customClientP12Account = "tak.custom.client.p12.data"
	private let customClientPasswordAccount = "tak.custom.client.p12.password"
	/// Earlier versions kept the imported server .p12 itself, key and all, to put in data packages.
	private let retiredCustomServerP12Account = "tak.custom.server.p12.data"
	private let retiredCustomServerPasswordAccount = "tak.custom.server.p12.password"

	/// The generated set, less the server's key and certificate (kept as Keychain key and
	/// certificate items so they come back as a SecIdentity).
	private struct GeneratedRecord: Codable {
		var caCertificate: Data
		var serverCertificate: Data
		var clientPKCS12: Data
		var clientPassword: String
		var truststorePKCS12: Data
		var truststorePassword: String
		var createdAt: Date
		var expiresAt: Date
	}

	private struct TruststoreRecord: Codable {
		var pkcs12: Data
		var password: String
	}

	// MARK: - Generated certificates

	/// Makes this install's certificates when there are none yet, or when they're due for renewal
	/// (`generatedCertificatesNeedRenewal`). Takes a second or two when it makes them: call it off
	/// the main thread. The set in use is replaced only once the new one is stored.
	/// - Parameter eraseCount: `eraseCount` as read before the work started; if Clear App Data ran
	///   since, the new set is thrown away (`TAKCertificateError.erased`) instead of stored.
	/// - Returns: true when a new set was made, so data packages shared before stop working.
	@discardableResult
	func ensureGeneratedCertificates(now: Date = Date(), eraseCount: Int? = nil) throws -> Bool {
		generationLock.lock()
		defer { generationLock.unlock() }
		if let record = loadGeneratedRecord(),
		   !Self.needsRenewal(record, now: now),
		   identity(label: generatedServerLabel) != nil {
			return false
		}
		let generated = try TAKCertificateFactory.make(now: now)
		try storeLock.withLock {
			try checkNotErased(since: eraseCount)
			try storeGenerated(generated)
		}
		return true
	}

	/// Reset TAK Certificates: removes every TAK certificate, imported ones too, and makes a new
	/// set. TAK apps set up with an earlier data package can't connect until they get the new one.
	func resetCertificates(now: Date = Date(), eraseCount: Int? = nil) throws {
		generationLock.lock()
		defer { generationLock.unlock() }
		let generated = try TAKCertificateFactory.make(now: now)
		try storeLock.withLock {
			try checkNotErased(since: eraseCount)
			removeEverything()
			try storeGenerated(generated)
		}
		Logger.tak.info("TAK certificates reset")
	}

	/// Clear App Data: every TAK certificate, key and password Pangea kept, made or imported.
	/// Doesn't wait for a set still being made; that set is then thrown away, not stored.
	func eraseAll() {
		storeLock.withLock {
			erasures += 1
			removeEverything()
		}
		Logger.tak.info("TAK certificates erased")
	}

	/// How many times `eraseAll` has run. Read it before starting work that ends in a new set and
	/// pass it in, so a Clear App Data in the meantime isn't undone.
	var eraseCount: Int {
		storeLock.withLock { erasures }
	}

	private func checkNotErased(since eraseCount: Int?) throws {
		if let eraseCount, eraseCount != erasures {
			Logger.tak.info("TAK certificates were erased while new ones were made; not keeping them")
			throw TAKCertificateError.erased
		}
	}

	var hasGeneratedCertificates: Bool {
		loadGeneratedRecord() != nil && identity(label: generatedServerLabel) != nil
	}

	/// When this install's certificates expire; nil before they're made.
	var generatedCertificatesExpireAt: Date? {
		loadGeneratedRecord()?.expiresAt
	}

	/// Whether this install's set should be made again at `now`: it expires within `renewalMargin`,
	/// or it isn't valid yet because it was made while the clock was ahead. False before it's made.
	func generatedCertificatesNeedRenewal(now: Date = Date()) -> Bool {
		loadGeneratedRecord().map { Self.needsRenewal($0, now: now) } ?? false
	}

	/// Whether this install's set is there and valid at `now`, so a server can run on it.
	func hasUsableGeneratedCertificates(now: Date = Date()) -> Bool {
		guard let record = loadGeneratedRecord(), identity(label: generatedServerLabel) != nil else { return false }
		return Self.validFrom(record) <= now && now < record.expiresAt
	}

	private static func needsRenewal(_ record: GeneratedRecord, now: Date) -> Bool {
		record.expiresAt <= now.addingTimeInterval(renewalMargin) || validFrom(record) > now
	}

	/// The certificates' notBefore: they're made valid from an hour before they were made.
	private static func validFrom(_ record: GeneratedRecord) -> Date {
		record.createdAt.addingTimeInterval(-TAKCertificateFactory.backdate)
	}

	private func storeGenerated(_ generated: TAKGeneratedCertificates) throws {
		guard let serverCertificate = SecCertificateCreateWithData(nil, generated.serverCertificate as CFData) else {
			throw TAKCertificateError.invalidCertificate
		}
		// Stored beside the set in use, which goes only once this one is in place: a Keychain error
		// part way leaves the old set, still valid, rather than none.
		try replaceIdentity(labelled: generatedServerLabel, certificate: generated.serverCertificate, store: {
			// The key and certificate share a label; the Keychain pairs them into the server identity.
			try add([
				kSecClass as String: kSecClassKey,
				kSecValueRef as String: generated.serverPrivateKey,
				kSecAttrLabel as String: generatedServerLabel,
				kSecAttrApplicationTag as String: Data(generatedServerLabel.utf8),
				kSecAttrAccessible as String: accessibility
			])
			try add([
				kSecClass as String: kSecClassCertificate,
				kSecValueRef as String: serverCertificate,
				kSecAttrLabel as String: generatedServerLabel,
				kSecAttrAccessible as String: accessibility
			])
		}, then: {
			try storeRecord(GeneratedRecord(
				caCertificate: generated.caCertificate,
				serverCertificate: generated.serverCertificate,
				clientPKCS12: generated.clientPKCS12,
				clientPassword: generated.clientPassword,
				truststorePKCS12: generated.truststorePKCS12,
				truststorePassword: generated.truststorePassword,
				createdAt: generated.createdAt,
				expiresAt: generated.expiresAt
			), account: generatedAccount)
		})
		Logger.tak.info("Made new TAK certificates on this device")
	}

	private func deleteGenerated() {
		deleteItems(labelled: generatedServerLabel)
		deleteData(account: generatedAccount)
	}

	private func loadGeneratedRecord() -> GeneratedRecord? {
		loadRecord(GeneratedRecord.self, account: generatedAccount)
	}

	// MARK: - What the server uses

	/// The identity the server presents: an imported one if there is one, else this install's own.
	func getServerIdentity() -> SecIdentity? {
		identity(label: customServerIdentityLabel) ?? identity(label: generatedServerLabel)
	}

	func hasServerCertificate() -> Bool {
		getServerIdentity() != nil
	}

	/// The CAs a TAK app's certificate must chain to: the imported ones when there are any, else
	/// this install's own. Never both, so importing a CA retires the generated client. Throws when
	/// the Keychain can't say which CAs were imported, rather than falling back to this install's.
	func clientTrustAnchors() throws -> [SecCertificate] {
		let imported = try importedClientCAs()
		if !imported.isEmpty {
			return imported
		}
		guard let record = loadGeneratedRecord(),
			  let ca = SecCertificateCreateWithData(nil, record.caCertificate as CFData) else {
			return []
		}
		return [ca]
	}

	// MARK: - What the data package carries

	struct DataPackageCertificates {
		/// The certificates a TAK app checks the server against (no key), and their password.
		let truststore: Data
		let truststorePassword: String
		/// The identity a TAK app connects with, and its password.
		let client: Data
		let clientPassword: String
	}

	/// The truststore and client identity that match what the server presents and accepts.
	func dataPackageCertificates() throws -> DataPackageCertificates {
		let generated = loadGeneratedRecord()

		let truststore: TruststoreRecord
		if hasCustomServerCertificate() {
			guard let custom = customServerTruststore() else { throw TAKCertificateError.customServerTruststoreMissing }
			truststore = custom
		} else if let generated {
			truststore = TruststoreRecord(pkcs12: generated.truststorePKCS12, password: generated.truststorePassword)
		} else {
			throw TAKCertificateError.notGenerated
		}

		if try !importedClientCAs().isEmpty {
			// The server only takes clients from the imported CAs now.
			guard let client = loadData(account: customClientP12Account),
				  let password = loadData(account: customClientPasswordAccount).flatMap({ String(data: $0, encoding: .utf8) }) else {
				throw TAKCertificateError.customClientMissing
			}
			return DataPackageCertificates(truststore: truststore.pkcs12, truststorePassword: truststore.password, client: client, clientPassword: password)
		}
		guard let generated else { throw TAKCertificateError.notGenerated }
		return DataPackageCertificates(
			truststore: truststore.pkcs12, truststorePassword: truststore.password,
			client: generated.clientPKCS12, clientPassword: generated.clientPassword
		)
	}

	// MARK: - Status

	struct Status {
		/// When this install's certificates were made and when they expire; nil before the first use.
		let generatedAt: Date?
		let expiresAt: Date?
		/// The imported server certificate's name, when one is in use.
		let customServer: String?
		/// The imported CAs' names; while there are any, only their clients are accepted.
		let importedCAs: [String]
		let hasCustomClient: Bool
	}

	func status() -> Status {
		let record = loadGeneratedRecord()
		var customServer: String?
		if let identity = identity(label: customServerIdentityLabel) {
			var certificate: SecCertificate?
			SecIdentityCopyCertificate(identity, &certificate)
			customServer = certificate.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? "Certificate loaded"
		}
		return Status(
			generatedAt: record?.createdAt,
			expiresAt: record?.expiresAt,
			customServer: customServer,
			importedCAs: getClientCACertificateInfo(),
			hasCustomClient: hasCustomClientP12()
		)
	}

	// MARK: - Imported server identity (PKCS#12)

	func hasCustomServerCertificate() -> Bool {
		identity(label: customServerIdentityLabel) != nil
	}

	/// Uses a server identity from the user's own CA instead of this install's. The one in use
	/// until now is removed only once this one is stored and found, so a failed import leaves it.
	@discardableResult
	func importServerIdentity(from p12Data: Data, password: String) throws -> SecIdentity {
		let items = try importPKCS12(p12Data, password: password)
		guard let value = items.first?[kSecImportItemIdentity as String],
			  CFGetTypeID(value as CFTypeRef) == SecIdentityGetTypeID() else {
			throw TAKCertificateError.noIdentityFound
		}
		let identity = value as! SecIdentity // swiftlint:disable:this force_cast
		var key: SecKey?
		guard let certificate = Self.certificate(of: identity),
			  SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key else {
			throw TAKCertificateError.noIdentityFound
		}
		// What TAK apps need to trust it, without its key: the certificates that came with it.
		let chain = (items.first?[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
		try Self.refuseRetiredBundledCertificates([certificate] + chain)
		let truststore = try makeTruststore(from: chain)
		// The Keychain keeps one copy of a certificate whatever its label, so an accepted CA can't
		// also be the server's: it would stay a CA and the import would quietly do nothing.
		if try keychainLabel(of: certificate) == clientCALabel {
			throw TAKCertificateError.inUseAsAcceptedCA
		}

		try replaceIdentity(labelled: customServerIdentityLabel, certificate: SecCertificateCopyData(certificate) as Data, store: {
			// The key and certificate one at a time, as either may be there already: the same
			// identity imported again, or a new certificate for the key in use.
			for (itemClass, item) in [(kSecClassKey, key as AnyObject), (kSecClassCertificate, certificate as AnyObject)] {
				let status = keychainAdd([
					kSecClass as String: itemClass,
					kSecValueRef as String: item,
					kSecAttrLabel as String: customServerIdentityLabel,
					kSecAttrAccessible as String: accessibility
				] as CFDictionary, nil)
				guard status == errSecSuccess || status == errSecDuplicateItem else {
					Logger.tak.error("Failed to store a TAK server identity: \(status)")
					throw TAKCertificateError.keychainError(status)
				}
			}
		}, then: {
			try storeRecord(truststore, account: customTruststoreAccount)
		})
		deleteData(account: retiredCustomServerP12Account)
		deleteData(account: retiredCustomServerPasswordAccount)
		Logger.tak.info("Imported a TAK server certificate")
		return identity
	}

	/// Goes back to this install's own server certificate.
	func removeCustomServerCertificate() {
		deleteItems(labelled: customServerIdentityLabel)
		deleteData(account: customTruststoreAccount)
		deleteData(account: retiredCustomServerP12Account)
		deleteData(account: retiredCustomServerPasswordAccount)
	}

	/// The truststore for an imported server certificate. One imported before this version only
	/// left the .p12 itself; make the truststore from it once and drop that copy of the key.
	private func customServerTruststore() -> TruststoreRecord? {
		if let record = loadRecord(TruststoreRecord.self, account: customTruststoreAccount) {
			return record
		}
		guard let data = loadData(account: retiredCustomServerP12Account),
			  let password = loadData(account: retiredCustomServerPasswordAccount).flatMap({ String(data: $0, encoding: .utf8) }),
			  let items = try? importPKCS12(data, password: password),
			  let chain = items.first?[kSecImportItemCertChain as String] as? [SecCertificate],
			  let record = try? makeTruststore(from: chain) else {
			return nil
		}
		try? storeRecord(record, account: customTruststoreAccount)
		deleteData(account: retiredCustomServerP12Account)
		deleteData(account: retiredCustomServerPasswordAccount)
		return record
	}

	private func makeTruststore(from chain: [SecCertificate]) throws -> TruststoreRecord {
		guard !chain.isEmpty else { throw TAKCertificateError.invalidCertificate }
		let password = try PKCS12Encoder.randomPassword()
		let pkcs12 = try PKCS12Encoder.truststore(
			certificates: chain.map { SecCertificateCopyData($0) as Data },
			friendlyName: "TAK Server", password: password
		)
		return TruststoreRecord(pkcs12: pkcs12, password: password)
	}

	// MARK: - Imported client identity (PKCS#12)

	/// A client identity from the user's own CA, to put in data packages while that CA is imported.
	func importCustomClientP12(data: Data, password: String) throws {
		let items = try importPKCS12(data, password: password)
		guard let value = items.first?[kSecImportItemIdentity as String],
			  CFGetTypeID(value as CFTypeRef) == SecIdentityGetTypeID() else {
			throw TAKCertificateError.noIdentityFound
		}
		let identity = value as! SecIdentity // swiftlint:disable:this force_cast
		let chain = (items.first?[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
		try Self.refuseRetiredBundledCertificates(Self.certificate(of: identity).map { [$0] + chain } ?? chain)
		try storeData(data, account: customClientP12Account)
		try storeData(Data(password.utf8), account: customClientPasswordAccount)
		Logger.tak.info("Imported a TAK client certificate for the data package")
	}

	func hasCustomClientP12() -> Bool {
		loadData(account: customClientP12Account) != nil
	}

	func deleteCustomClientP12() {
		deleteData(account: customClientP12Account)
		deleteData(account: customClientPasswordAccount)
	}

	// MARK: - Imported client CAs (PEM)

	/// Adds the CA certificates in a PEM file. From then on only clients they signed can connect.
	/// The file goes in whole or not at all: every certificate is checked before any is stored,
	/// and a store that fails part way takes back the ones this file added before it.
	@discardableResult
	func importClientCACertificate(from pemData: Data) throws -> [SecCertificate] {
		let certificates = try Self.certificates(fromPEM: pemData)
		try Self.refuseRetiredBundledCertificates(certificates)
		let labels = try certificates.map { try keychainLabel(of: $0) }
		if labels.contains(where: { $0 == customServerIdentityLabel || $0 == generatedServerLabel }) {
			// One Keychain item can't be both; the server would lose its certificate.
			throw TAKCertificateError.inUseAsServerCertificate
		}
		var stored: [(certificate: SecCertificate, earlierLabel: String?)] = []
		do {
			for (certificate, label) in zip(certificates, labels) where label != clientCALabel {
				try storeClientCACertificate(certificate)
				stored.append((certificate, label))
			}
		} catch {
			for (certificate, earlierLabel) in stored.reversed() {
				let match = [kSecClass as String: kSecClassCertificate, kSecValueRef as String: certificate] as CFDictionary
				if let earlierLabel {
					SecItemUpdate(match, [kSecAttrLabel as String: earlierLabel] as CFDictionary)
				} else {
					SecItemDelete(match)
				}
			}
			throw error
		}
		Logger.tak.info("Imported \(certificates.count) TAK client CA certificate(s)")
		return certificates
	}

	/// Every certificate block in a PEM file.
	static func certificates(fromPEM pemData: Data) throws -> [SecCertificate] {
		guard let pem = String(data: pemData, encoding: .utf8) else {
			throw TAKCertificateError.invalidPEM
		}
		let begin = "-----BEGIN CERTIFICATE-----"
		let end = "-----END CERTIFICATE-----"
		var certificates: [SecCertificate] = []
		var remaining = pem[...]
		while let start = remaining.range(of: begin), let stop = remaining.range(of: end, range: start.upperBound..<remaining.endIndex) {
			let base64 = remaining[start.upperBound..<stop.lowerBound].filter { !$0.isWhitespace }
			guard let der = Data(base64Encoded: String(base64)),
				  let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
				throw TAKCertificateError.invalidPEM
			}
			certificates.append(certificate)
			remaining = remaining[stop.upperBound...]
		}
		guard !certificates.isEmpty else { throw TAKCertificateError.invalidPEM }
		return certificates
	}

	private func storeClientCACertificate(_ certificate: SecCertificate) throws {
		let status = keychainAdd([
			kSecClass as String: kSecClassCertificate,
			kSecValueRef as String: certificate,
			kSecAttrLabel as String: clientCALabel,
			kSecAttrAccessible as String: accessibility
		] as CFDictionary, nil)
		switch status {
		case errSecSuccess:
			return
		case errSecDuplicateItem:
			// The Keychain keeps one copy of a certificate whatever its label, so the copy that's
			// there has to become an accepted CA, or the import would quietly do nothing.
			try labelExistingCertificateAsClientCA(certificate)
		default:
			Logger.tak.error("Failed to store client CA certificate: \(status)")
			throw TAKCertificateError.keychainError(status)
		}
	}

	private func labelExistingCertificateAsClientCA(_ certificate: SecCertificate) throws {
		var result: CFTypeRef?
		let status = SecItemCopyMatching([
			kSecClass as String: kSecClassCertificate,
			kSecValueRef as String: certificate,
			kSecReturnAttributes as String: true
		] as CFDictionary, &result)
		guard status == errSecSuccess, let attributes = result as? [String: Any] else {
			Logger.tak.error("Failed to find a client CA certificate already in the Keychain: \(status)")
			throw TAKCertificateError.keychainError(status)
		}
		switch attributes[kSecAttrLabel as String] as? String {
		case clientCALabel:
			return
		case customServerIdentityLabel, generatedServerLabel:
			// One Keychain item can't be both; the server would lose its certificate.
			throw TAKCertificateError.inUseAsServerCertificate
		default:
			let update = SecItemUpdate([
				kSecClass as String: kSecClassCertificate,
				kSecValueRef as String: certificate
			] as CFDictionary, [
				kSecAttrLabel as String: clientCALabel,
				kSecAttrAccessible as String: accessibility
			] as CFDictionary)
			guard update == errSecSuccess else {
				Logger.tak.error("Failed to label a client CA certificate already in the Keychain: \(update)")
				throw TAKCertificateError.keychainError(update)
			}
		}
	}

	/// The imported client CAs (not this install's own; see `clientTrustAnchors`). Throws when the
	/// Keychain can't be read: that must never pass for "none imported".
	func importedClientCAs() throws -> [SecCertificate] {
		var items: CFTypeRef?
		let status = SecItemCopyMatching([
			kSecClass as String: kSecClassCertificate,
			kSecAttrLabel as String: clientCALabel,
			kSecReturnRef as String: true,
			kSecMatchLimit as String: kSecMatchLimitAll
		] as CFDictionary, &items)
		if status == errSecItemNotFound {
			return []
		}
		guard status == errSecSuccess else {
			Logger.tak.error("Failed to retrieve client CA certificates: \(status)")
			throw TAKCertificateError.keychainError(status)
		}
		return (items as? [SecCertificate]) ?? []
	}

	/// The imported client CAs, for showing them; none when the Keychain can't be read.
	func getClientCACertificates() -> [SecCertificate] {
		(try? importedClientCAs()) ?? []
	}

	func hasClientCACertificate() -> Bool {
		!getClientCACertificates().isEmpty
	}

	func deleteClientCACertificates() {
		SecItemDelete([kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: clientCALabel] as CFDictionary)
	}

	func getClientCACertificateInfo() -> [String] {
		getClientCACertificates().compactMap { SecCertificateCopySubjectSummary($0) as String? }
	}

	// MARK: - Retired bundled certificates

	static func isRetiredBundledCA(_ certificate: SecCertificate) -> Bool {
		retiredBundledCAFingerprints.contains(fingerprint(of: certificate))
	}

	/// The CA, server or client certificate earlier versions shipped.
	static func isRetiredBundledCertificate(_ certificate: SecCertificate) -> Bool {
		let fingerprint = fingerprint(of: certificate)
		return retiredBundledCAFingerprints.contains(fingerprint) || retiredBundledLeafFingerprints.contains(fingerprint)
	}

	/// Their keys are public, so none of them may be imported again, alone or with others.
	static func refuseRetiredBundledCertificates(_ certificates: [SecCertificate]) throws {
		guard !certificates.contains(where: isRetiredBundledCertificate) else {
			Logger.tak.warning("Refused a TAK certificate earlier versions shipped in the app")
			throw TAKCertificateError.retiredCertificate
		}
	}

	private static func fingerprint(of certificate: SecCertificate) -> String {
		SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02x", $0) }.joined()
	}

	private static func certificate(of identity: SecIdentity) -> SecCertificate? {
		var certificate: SecCertificate?
		SecIdentityCopyCertificate(identity, &certificate)
		return certificate
	}

	/// Earlier versions loaded the shipped server identity and CA into the Keychain, the CA
	/// under the same label as imported ones. Take both out, keeping any CA the user imported.
	private func removeRetiredBundledCertificates() {
		deleteItems(labelled: retiredServerIdentityLabel)
		let cas = getClientCACertificates()
		let kept = cas.filter { !Self.isRetiredBundledCA($0) }
		guard kept.count != cas.count else { return }
		deleteClientCACertificates()
		for ca in kept {
			try? storeClientCACertificate(ca)
		}
		Logger.tak.info("Removed the TAK certificate authority earlier versions shipped in the app")
	}

	/// Earlier versions stored imports readable after the first unlock but free to move to another
	/// device through an encrypted backup. Keep them to this device, like everything stored now.
	/// Runs at every launch until there's nothing left to change: before the first unlock after a
	/// restart the Keychain can't be changed.
	private func keepEarlierImportsOnThisDevice() {
		// The .p12 kept for an imported server certificate holds its key: make the key-free
		// truststore from it now, not at the next data package, and drop it.
		if loadData(account: retiredCustomServerP12Account) != nil {
			if hasCustomServerCertificate() {
				_ = customServerTruststore()
			}
			deleteData(account: retiredCustomServerP12Account)
			deleteData(account: retiredCustomServerPasswordAccount)
		}
		var queries: [[String: Any]] = [[
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service
		]]
		for label in [customServerIdentityLabel, clientCALabel] {
			for itemClass in [kSecClassCertificate, kSecClassKey] {
				queries.append([kSecClass as String: itemClass, kSecAttrLabel as String: label])
			}
		}
		let thisDeviceOnly = [kSecAttrAccessible as String: accessibility] as CFDictionary
		for query in queries {
			// AfterFirstUnlock is what earlier versions asked for; WhenUnlocked is the default.
			for earlier in [kSecAttrAccessibleAfterFirstUnlock, kSecAttrAccessibleWhenUnlocked] {
				var match = query
				match[kSecAttrAccessible as String] = earlier
				let status = SecItemUpdate(match as CFDictionary, thisDeviceOnly)
				if status != errSecSuccess && status != errSecItemNotFound {
					Logger.tak.warning("Couldn't keep an earlier TAK Keychain item to this device: \(status)")
				}
			}
		}
	}

	private func removeEverything() {
		deleteGenerated()
		removeCustomServerCertificate()
		deleteClientCACertificates()
		deleteCustomClientP12()
		deleteItems(labelled: retiredServerIdentityLabel)
	}

	// MARK: - Keychain

	private func importPKCS12(_ data: Data, password: String) throws -> [[String: Any]] {
		var options: [String: Any] = [kSecImportExportPassphrase as String: password]
		// On a Mac this would otherwise copy the key into the user's login keychain.
		if #available(iOS 18.0, macCatalyst 18.0, *) {
			options[kSecImportToMemoryOnly as String] = true
		}
		var items: CFArray?
		let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
		guard status == errSecSuccess else {
			Logger.tak.error("Failed to import PKCS#12: \(status)")
			throw TAKCertificateError.importFailed(status)
		}
		return (items as? [[String: Any]]) ?? []
	}

	private func identity(label: String) -> SecIdentity? {
		var item: CFTypeRef?
		let status = SecItemCopyMatching([
			kSecClass as String: kSecClassIdentity,
			kSecAttrLabel as String: label,
			kSecReturnRef as String: true
		] as CFDictionary, &item)
		guard status == errSecSuccess, let item, CFGetTypeID(item) == SecIdentityGetTypeID() else {
			if status != errSecSuccess && status != errSecItemNotFound {
				Logger.tak.warning("Failed to retrieve TAK identity: \(status)")
			}
			return nil
		}
		return (item as! SecIdentity) // swiftlint:disable:this force_cast
	}

	private func add(_ attributes: [String: Any]) throws {
		let status = keychainAdd(attributes as CFDictionary, nil)
		guard status == errSecSuccess else {
			Logger.tak.error("Failed to store a TAK Keychain item: \(status)")
			throw TAKCertificateError.keychainError(status)
		}
	}

	/// Puts a new identity under `label` in place of the one there, with no moment where neither
	/// works: `store` adds the new key and certificate beside the old ones, the identity for
	/// `certificate` must then be found under the label, `then` stores what goes with it, and only
	/// after all that are the old key and certificate removed. If any step fails, what `store`
	/// added is removed again and the old identity stays as it was.
	private func replaceIdentity(labelled label: String, certificate: Data, store: () throws -> Void, then: () throws -> Void) throws {
		let earlier = itemReferences(labelled: label)
		do {
			try store()
			guard let identity = identities(label: label).first(where: { Self.certificate(of: $0).map { SecCertificateCopyData($0) as Data } == certificate }) else {
				Logger.tak.error("A stored TAK identity wasn't found under its label")
				throw TAKCertificateError.noIdentityFound
			}
			try then()
			let kept = itemReferences(of: identity).map(\.reference)
			deleteItems(earlier.filter { !kept.contains($0.reference) })
		} catch {
			let unchanged = earlier.map(\.reference)
			deleteItems(itemReferences(labelled: label).filter { !unchanged.contains($0.reference) })
			throw error
		}
	}

	/// Every identity whose certificate has `label`.
	private func identities(label: String) -> [SecIdentity] {
		var items: CFTypeRef?
		let status = SecItemCopyMatching([
			kSecClass as String: kSecClassIdentity,
			kSecAttrLabel as String: label,
			kSecReturnRef as String: true,
			kSecMatchLimit as String: kSecMatchLimitAll
		] as CFDictionary, &items)
		guard status == errSecSuccess else { return [] }
		return (items as? [SecIdentity]) ?? []
	}

	/// A certificate or key item, by persistent reference.
	private struct ItemReference {
		let itemClass: CFString
		let reference: Data
	}

	/// The certificates and keys under `label`.
	private func itemReferences(labelled label: String) -> [ItemReference] {
		[kSecClassCertificate, kSecClassKey].flatMap { itemClass in
			itemReferences([kSecClass as String: itemClass, kSecAttrLabel as String: label], itemClass: itemClass)
		}
	}

	/// The certificate and key of an identity in the Keychain.
	private func itemReferences(of identity: SecIdentity) -> [ItemReference] {
		var references: [ItemReference] = []
		if let certificate = Self.certificate(of: identity) {
			references += itemReferences([kSecClass as String: kSecClassCertificate, kSecValueRef as String: certificate], itemClass: kSecClassCertificate)
		}
		var key: SecKey?
		if SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key {
			references += itemReferences([kSecClass as String: kSecClassKey, kSecValueRef as String: key], itemClass: kSecClassKey)
		}
		return references
	}

	private func itemReferences(_ query: [String: Any], itemClass: CFString) -> [ItemReference] {
		var search = query
		search[kSecReturnPersistentRef as String] = true
		search[kSecMatchLimit as String] = kSecMatchLimitAll
		var result: CFTypeRef?
		guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess else { return [] }
		return ((result as? [Data]) ?? []).map { ItemReference(itemClass: itemClass, reference: $0) }
	}

	private func deleteItems(_ references: [ItemReference]) {
		for item in references {
			SecItemDelete([kSecClass as String: item.itemClass, kSecValuePersistentRef as String: item.reference] as CFDictionary)
		}
	}

	/// The label of the Keychain's copy of `certificate` ("" for none); nil when it isn't there.
	private func keychainLabel(of certificate: SecCertificate) throws -> String? {
		var result: CFTypeRef?
		let status = SecItemCopyMatching([
			kSecClass as String: kSecClassCertificate,
			kSecValueRef as String: certificate,
			kSecReturnAttributes as String: true
		] as CFDictionary, &result)
		if status == errSecItemNotFound {
			return nil
		}
		guard status == errSecSuccess, let attributes = result as? [String: Any] else {
			Logger.tak.error("Failed to look up a TAK certificate in the Keychain: \(status)")
			throw TAKCertificateError.keychainError(status)
		}
		return attributes[kSecAttrLabel as String] as? String ?? ""
	}

	/// An identity, its certificate and its key.
	private func deleteItems(labelled label: String) {
		for itemClass in [kSecClassIdentity, kSecClassCertificate, kSecClassKey] {
			SecItemDelete([kSecClass as String: itemClass, kSecAttrLabel as String: label] as CFDictionary)
		}
	}

	/// Replaced in place when it's there already, so a failed write leaves the earlier value
	/// rather than nothing.
	private func storeData(_ data: Data, account: String) throws {
		let item: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account
		]
		let update = SecItemUpdate(item as CFDictionary, [
			kSecAttrAccessible as String: accessibility,
			kSecValueData as String: data
		] as CFDictionary)
		switch update {
		case errSecSuccess:
			return
		case errSecItemNotFound:
			try add(item.merging([
				kSecAttrAccessible as String: accessibility,
				kSecValueData as String: data
			]) { $1 })
		default:
			Logger.tak.error("Failed to update a TAK Keychain item: \(update)")
			throw TAKCertificateError.keychainError(update)
		}
	}

	private func loadData(account: String) -> Data? {
		var item: CFTypeRef?
		let status = SecItemCopyMatching([
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
			kSecReturnData as String: true
		] as CFDictionary, &item)
		guard status == errSecSuccess else { return nil }
		return item as? Data
	}

	private func deleteData(account: String) {
		SecItemDelete([
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account
		] as CFDictionary)
	}

	private func storeRecord<Record: Encodable>(_ record: Record, account: String) throws {
		try storeData(try PropertyListEncoder().encode(record), account: account)
	}

	private func loadRecord<Record: Decodable>(_ type: Record.Type, account: String) -> Record? {
		loadData(account: account).flatMap { try? PropertyListDecoder().decode(type, from: $0) }
	}
}

// MARK: - Certificate Errors

enum TAKCertificateError: LocalizedError {
	case importFailed(OSStatus)
	case noIdentityFound
	case invalidCertificate
	case invalidPEM
	case keychainError(OSStatus)
	case certificateExpired
	case certificateNotYetValid
	case notGenerated
	case customServerTruststoreMissing
	case customClientMissing
	case retiredCertificate
	case inUseAsServerCertificate
	case inUseAsAcceptedCA
	case erased

	var errorDescription: String? {
		switch self {
		case .importFailed(let status):
			return String(localized: "Couldn't import the .p12 file: \(securityErrorMessage(status))")
		case .noIdentityFound:
			return String(localized: "No certificate with its private key was found.")
		case .invalidCertificate:
			return String(localized: "This certificate couldn't be read.")
		case .invalidPEM:
			return String(localized: "This isn't a PEM certificate. Choose a .pem file with a certificate in it.")
		case .keychainError(let status):
			return String(localized: "Keychain error: \(securityErrorMessage(status))")
		case .certificateExpired:
			return String(localized: "This certificate has expired.")
		case .certificateNotYetValid:
			return String(localized: "This certificate isn't valid yet.")
		case .notGenerated:
			return String(localized: "The TAK certificates haven't been made yet. Turn on the TAK Server first.")
		case .customServerTruststoreMissing:
			return String(localized: "Import your server certificate (.p12) again, so the data package can carry what TAK apps need to trust it.")
		case .customClientMissing:
			return String(localized: "You've imported your own client CA, so the server only accepts its clients. Import a client .p12 signed by that CA to put in the data package.")
		case .retiredCertificate:
			return String(localized: "This is the TAK certificate earlier versions of Pangea and Meshtastic shipped in the app. Its private keys are public, so anyone could use it. Use Pangea's certificates or your own CA.")
		case .inUseAsServerCertificate:
			return String(localized: "This certificate is already the TAK server's certificate, so it can't also be an accepted CA. Import the CA that signed your TAK apps' client certificates.")
		case .inUseAsAcceptedCA:
			return String(localized: "This certificate is already an accepted CA, so it can't also be the TAK server's certificate. Import the server certificate your CA signed.")
		case .erased:
			return String(localized: "The TAK certificates were removed while new ones were being made.")
		}
	}

	private func securityErrorMessage(_ status: OSStatus) -> String {
		if let message = SecCopyErrorMessageString(status, nil) {
			return message as String
		}
		return String(localized: "Error code: \(status)")
	}
}
