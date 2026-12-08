//
//  RadioSecretStore.swift
//  Pangea
//
//  The radio secrets the app keeps a copy of, held in the Keychain instead of the store.
//

import Foundation
import OSLog
import Security
import SwiftData

/// The radio's private key, its Wi-Fi password and its MQTT password, kept in the Keychain on this
/// device only.
///
/// The store is a plain SQLite file. It goes into iCloud and computer backups, and onto a new
/// phone restored from one. These secrets are in it only because the radio sends them with its
/// settings, so the copy here can go wherever the store goes without them: the radio sends them
/// again on every connect. A Keychain item that is this-device-only stays out of backups, and
/// after-first-unlock keeps it readable with the phone locked, which a background reconnect and
/// the MQTT proxy need.
///
/// Each value is filed under the node it belongs to. The matching store column is left empty
/// once a value is here. The column is still read first, since it is only filled when the
/// Keychain couldn't take the value (see `SecurityConfigEntity.setRadioPrivateKey`), and then
/// it is the newer of the two.
///
/// Channel keys stay in the store: groups, invites and the Messages extension all read them
/// from there.
final class RadioSecretStore: Sendable {

	enum Secret: String, CaseIterable, Sendable {
		case privateKey
		case wifiPassword
		case mqttPassword
	}

	static let shared = RadioSecretStore()

	/// The Keychain service every item here is filed under. Clear App Data removes all of it.
	static let defaultService = (Bundle.main.bundleIdentifier ?? "gvh.PangeaClient") + ".radio-secrets"

	/// Which radios have which secret, in UserDefaults: names only ("wifiPassword.<node>"), never
	/// a value. The Keychain items stay on this phone, but UserDefaults come along when a phone
	/// is restored from a backup, so after one this still knows a radio has a Wi-Fi or MQTT
	/// password the phone no longer has a copy of. Without it "the phone lost its copy" and
	/// "the radio has none" read the same, and a form or an export would give the radio an
	/// empty one (see `isMissing`).
	static let heldSecretsKey = "pangeaRadioSecretsHeld"

	let service: String
	/// Where `heldSecretsKey` is kept: standard, or a suite of a test's own.
	private let defaultsSuite: String?
	/// Settings arrive on the packet actor while Forget, a renumber and the launch tidy-up write
	/// on the main actor, and each write of the record is a read, a change and a write back.
	private let heldLock = NSLock()

	init(service: String = RadioSecretStore.defaultService, defaultsSuite: String? = nil) {
		self.service = service
		self.defaultsSuite = defaultsSuite
	}

	private func account(_ secret: Secret, node: Int64) -> String {
		"\(secret.rawValue).\(node)"
	}

	private var defaults: UserDefaults {
		defaultsSuite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
	}

	/// A store under another service (a test's) keeps its own record.
	private var heldKey: String {
		service == Self.defaultService ? Self.heldSecretsKey : "\(Self.heldSecretsKey).\(service)"
	}

	private var heldAccounts: Set<String> {
		get { Set(defaults.stringArray(forKey: heldKey) ?? []) }
		set {
			if newValue.isEmpty {
				defaults.removeObject(forKey: heldKey)
			} else {
				defaults.set(newValue.sorted(), forKey: heldKey)
			}
		}
	}

	/// Changes the record in one step under the lock; `change` gets the record as it is and
	/// returns it as it should be.
	private func updateHeld(_ change: (inout Set<String>) -> Void) {
		heldLock.withLock {
			var accounts = heldAccounts
			change(&accounts)
			if accounts != heldAccounts {
				heldAccounts = accounts
			}
		}
	}

	private func setHeld(_ held: Bool, _ secret: Secret, node: Int64) {
		let key = account(secret, node: node)
		updateHeld { accounts in
			if held {
				accounts.insert(key)
			} else {
				accounts.remove(key)
			}
		}
	}

	/// The radio has this secret, as it last sent its settings, but the Keychain no longer holds
	/// this phone's copy: after a restore onto a new phone, or once the copy was removed (Forget,
	/// a reinstall) before the radio sent its settings again. Sending its settings now would send
	/// an empty one. The radio sends it again when it next connects.
	func isMissing(_ secret: Secret, node: Int64) -> Bool {
		heldAccounts.contains(account(secret, node: node)) && read(secret, node: node) == nil
	}

	private func baseQuery(account: String? = nil) -> [String: Any] {
		var query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrSynchronizable as String: kCFBooleanFalse!
		]
		if let account {
			query[kSecAttrAccount as String] = account
		}
		return query
	}

	func read(_ secret: Secret, node: Int64) -> Data? {
		var query = baseQuery(account: account(secret, node: node))
		query[kSecReturnData as String] = kCFBooleanTrue!
		query[kSecMatchLimit as String] = kSecMatchLimitOne
		var item: CFTypeRef?
		guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
		return item as? Data
	}

	/// Saves a value, or removes it when empty.
	/// - Returns: whether the Keychain now holds exactly `value`. False while the Keychain is
	///   unavailable (before the first unlock after a restart).
	@discardableResult
	func write(_ value: Data, _ secret: Secret, node: Int64) -> Bool {
		let key = account(secret, node: node)
		// What the radio has, whether or not the Keychain takes it.
		setHeld(!value.isEmpty, secret, node: node)
		guard !value.isEmpty else {
			let status = SecItemDelete(baseQuery(account: key) as CFDictionary)
			return status == errSecSuccess || status == errSecItemNotFound
		}
		let update: [String: Any] = [
			kSecValueData as String: value,
			kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
		]
		var status = SecItemUpdate(baseQuery(account: key) as CFDictionary, update as CFDictionary)
		if status == errSecItemNotFound {
			var add = baseQuery(account: key)
			add.merge(update) { _, new in new }
			status = SecItemAdd(add as CFDictionary, nil)
		}
		guard status == errSecSuccess else {
			Logger.data.error("🔐 [Secrets] Couldn't save the \(secret.rawValue, privacy: .public) for \(node.toHex(), privacy: .public) to the Keychain: \(status, privacy: .public)")
			return false
		}
		return true
	}

	/// Removes everything kept for a node, as when its radio is forgotten.
	func delete(node: Int64) {
		for secret in Secret.allCases {
			SecItemDelete(baseQuery(account: account(secret, node: node)) as CFDictionary)
			setHeld(false, secret, node: node)
		}
	}

	/// Removes everything, for Clear App Data, Forget, and a new install. The record of which
	/// radios have which secret goes too: the radio's settings go with the store, and the next
	/// ones it sends say again.
	/// - Returns: false if something couldn't be removed.
	@discardableResult
	func deleteAll() -> Bool {
		updateHeld { $0 = [] }
		let status = SecItemDelete(baseQuery() as CFDictionary)
		return status == errSecSuccess || status == errSecItemNotFound
	}

	/// A radio that now reports a different node number keeps its secrets (see `NodeRenumber`).
	/// One already filed under the new number is newer and stays.
	func move(from oldNum: Int64, to newNum: Int64) {
		guard oldNum != newNum else { return }
		for secret in Secret.allCases {
			// The record moves in one step, so nothing written meanwhile is lost.
			updateHeld { accounts in
				guard accounts.remove(account(secret, node: oldNum)) != nil else { return }
				accounts.insert(account(secret, node: newNum))
			}
			guard let value = read(secret, node: oldNum) else { continue }
			if read(secret, node: newNum) != nil || write(value, secret, node: newNum) {
				SecItemDelete(baseQuery(account: account(secret, node: oldNum)) as CFDictionary)
			}
		}
	}

	/// Moves the secrets a store from before this change still holds into the Keychain, and
	/// empties their columns. Run at launch; a no-op once done.
	///
	/// A value leaves the store only after the Keychain has read it back unchanged, so a
	/// Keychain that can't take it (locked, or failing) leaves it where it was for next time.
	/// Settings no node owns any more (the node was deleted) are emptied: nothing can show or
	/// use them.
	/// - Parameter context: one of its own, not the main context: a save that fails is rolled
	///   back, and that would take the main context's unsaved changes with it.
	/// - Returns: how many values were moved or emptied.
	@discardableResult
	func moveSecretsOutOfStore(in context: ModelContext) -> Int {
		var changed = 0

		func take(_ value: Data, _ secret: Secret, node: Int64?) -> Bool {
			guard !value.isEmpty, let node else { return true }
			return write(value, secret, node: node) && read(secret, node: node) == value
		}

		let securityConfigs = (try? context.fetch(FetchDescriptor<SecurityConfigEntity>(predicate: #Predicate { $0.privateKey != nil }))) ?? []
		for config in securityConfigs {
			guard let key = config.privateKey, take(key, .privateKey, node: config.securityConfigNode?.num) else { continue }
			config.privateKey = nil
			changed += 1
		}
		let networkConfigs = (try? context.fetch(FetchDescriptor<NetworkConfigEntity>(predicate: #Predicate { $0.wifiPsk != nil }))) ?? []
		for config in networkConfigs {
			guard let password = config.wifiPsk, take(Data(password.utf8), .wifiPassword, node: config.networkConfigNode?.num) else { continue }
			config.wifiPsk = nil
			changed += 1
		}
		let mqttConfigs = (try? context.fetch(FetchDescriptor<MQTTConfigEntity>(predicate: #Predicate { $0.password != nil }))) ?? []
		for config in mqttConfigs {
			guard let password = config.password, take(Data(password.utf8), .mqttPassword, node: config.mqttConfigNode?.num) else { continue }
			config.password = nil
			changed += 1
		}

		guard changed > 0 else { return 0 }
		do {
			try context.save()
			Logger.data.info("🔐 [Secrets] Moved \(changed, privacy: .public) radio secret(s) from the store to the Keychain")
		} catch {
			// Everything written to the Keychain is still there, and the store keeps its copy
			// until a later launch empties it.
			context.rollback()
			Logger.data.error("🔐 [Secrets] Couldn't empty the moved secrets from the store: \(error.localizedDescription, privacy: .public)")
			return 0
		}
		return changed
	}

	/// Removes what's kept for nodes the store holds no settings for: a node deleted from the
	/// list, a radio whose chats were cleared, a remote node whose settings went with them. The
	/// store's copy of those settings is gone, so nothing reads these, and a radio sends its own
	/// again with its settings when it next connects. Run at launch, after the move above.
	/// - Parameter kept: the paired radio, whose settings may be on their way into the store
	///   right now. Nil for none.
	/// - Returns: how many were removed. Nothing is when the store or the Keychain can't be read.
	@discardableResult
	func removeSecretsWithoutSettings(in context: ModelContext, keeping kept: Int64? = nil) -> Int {
		let owners: [Secret: Set<Int64>]
		do {
			owners = [
				.privateKey: Set(try context.fetch(FetchDescriptor<SecurityConfigEntity>()).compactMap { $0.securityConfigNode?.num }),
				.wifiPassword: Set(try context.fetch(FetchDescriptor<NetworkConfigEntity>()).compactMap { $0.networkConfigNode?.num }),
				.mqttPassword: Set(try context.fetch(FetchDescriptor<MQTTConfigEntity>()).compactMap { $0.mqttConfigNode?.num })
			]
		} catch {
			Logger.data.error("🔐 [Secrets] Couldn't read the radio settings to tidy the Keychain: \(error.localizedDescription, privacy: .public)")
			return 0
		}
		var removed = 0
		let stored = storedItems()
		for (secret, node) in stored where node != kept && owners[secret]?.contains(node) != true {
			let status = SecItemDelete(baseQuery(account: account(secret, node: node)) as CFDictionary)
			if status == errSecSuccess { removed += 1 }
		}
		// The record of which radios have which secret follows: one kept is held (an item from a
		// build before the record was kept has none yet), and one with no settings left isn't,
		// with or without its item.
		updateHeld { held in
			for (secret, node) in stored where node == kept || owners[secret]?.contains(node) == true {
				held.insert(account(secret, node: node))
			}
			held = held.filter { name in
				guard let dot = name.lastIndex(of: "."),
					  let secret = Secret(rawValue: String(name[..<dot])),
					  let node = Int64(name[name.index(after: dot)...]) else { return false }
				return node == kept || owners[secret]?.contains(node) == true
			}
		}
		if removed > 0 {
			Logger.data.info("🔐 [Secrets] Removed \(removed, privacy: .public) radio secret(s) the store has no settings for")
		}
		return removed
	}

	/// Every item kept here, by what it is and whose. Empty when the Keychain can't be read.
	func storedItems() -> [(Secret, Int64)] {
		var query = baseQuery()
		query[kSecReturnAttributes as String] = kCFBooleanTrue!
		query[kSecMatchLimit as String] = kSecMatchLimitAll
		var items: CFTypeRef?
		guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess else { return [] }
		return ((items as? [[String: Any]]) ?? []).compactMap { item in
			// "<secret>.<node>", as `account` writes it.
			guard let account = item[kSecAttrAccount as String] as? String,
				  let dot = account.lastIndex(of: "."),
				  let secret = Secret(rawValue: String(account[..<dot])),
				  let node = Int64(account[account.index(after: dot)...]) else { return nil }
			return (secret, node)
		}
	}
}

// MARK: - Entity accessors

/// Each secret is read through these instead of its column: the column is empty once the value
/// is in the Keychain. A value the Keychain couldn't take stays in the column, so it is read
/// first; when the Keychain holds the value, the column is empty.
extension SecurityConfigEntity {
	func radioPrivateKey(_ secrets: RadioSecretStore = .shared) -> Data? {
		if let privateKey { return privateKey }
		guard let num = securityConfigNode?.num else { return nil }
		return secrets.read(.privateKey, node: num)
	}

	func setRadioPrivateKey(_ key: Data, nodeNum: Int64, _ secrets: RadioSecretStore = .shared) {
		privateKey = secrets.write(key, .privateKey, node: nodeNum) ? nil : key
	}
}

extension NetworkConfigEntity {
	func radioWifiPassword(_ secrets: RadioSecretStore = .shared) -> String? {
		if let wifiPsk { return wifiPsk }
		guard let num = networkConfigNode?.num, let data = secrets.read(.wifiPassword, node: num) else { return nil }
		return String(data: data, encoding: .utf8)
	}

	/// The radio has a Wi-Fi password and this phone has no copy of it (see `RadioSecretStore.isMissing`).
	func isMissingRadioWifiPassword(_ secrets: RadioSecretStore = .shared) -> Bool {
		guard wifiPsk == nil, let num = networkConfigNode?.num else { return false }
		return secrets.isMissing(.wifiPassword, node: num)
	}

	func setRadioWifiPassword(_ password: String, nodeNum: Int64, _ secrets: RadioSecretStore = .shared) {
		wifiPsk = secrets.write(Data(password.utf8), .wifiPassword, node: nodeNum) ? nil : password
	}
}

extension MQTTConfigEntity {
	func radioMqttPassword(_ secrets: RadioSecretStore = .shared) -> String? {
		if let password { return password }
		guard let num = mqttConfigNode?.num, let data = secrets.read(.mqttPassword, node: num) else { return nil }
		return String(data: data, encoding: .utf8)
	}

	/// The radio has an MQTT password and this phone has no copy of it (see `RadioSecretStore.isMissing`).
	func isMissingRadioMqttPassword(_ secrets: RadioSecretStore = .shared) -> Bool {
		guard password == nil, let num = mqttConfigNode?.num else { return false }
		return secrets.isMissing(.mqttPassword, node: num)
	}

	func setRadioMqttPassword(_ password: String, nodeNum: Int64, _ secrets: RadioSecretStore = .shared) {
		self.password = secrets.write(Data(password.utf8), .mqttPassword, node: nodeNum) ? nil : password
	}
}
