//
//  StoragePrivacyTests.swift
//  MeshtasticTests
//
//  What the app keeps, where, and for how long: message ids per sender, radio secrets in the
//  Keychain, what Clear App Data leaves in the store file, what goes to Siri, and the limits on
//  stores the mesh can grow.
//

import Testing
import Foundation
import Security
import SQLite3
import SwiftData
import MeshtasticProtobufs
#if canImport(Intents)
import Intents
#endif
@testable import Meshtastic

/// An in-memory store per test, so the rows one test seeds never meet another's.
@MainActor
private func freshContainer() throws -> ModelContainer {
	try ModelContainer(
		for: Schema(MeshtasticSchema.allModels),
		configurations: ModelConfiguration(isStoredInMemoryOnly: true)
	)
}

@MainActor
@discardableResult
private func seedNode(_ num: Int64, longName: String, in context: ModelContext) throws -> NodeInfoEntity {
	let node = NodeInfoEntity()
	node.id = num
	node.num = num
	context.insert(node)
	let user = UserEntity()
	user.num = num
	user.userId = num.toHex()
	user.longName = longName
	user.shortName = String(longName.prefix(4))
	context.insert(user)
	node.user = user
	try context.save()
	return node
}

// MARK: - Message ids are per sender

@Suite("A packet id from another sender doesn't stand in for a message", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct MessageIdPerSenderTests {

	private static let myNum: Int64 = 0x0D21_0001
	private static let aliceNum: Int64 = 0x0D21_0002
	private static let malloryNum: Int64 = 0x0D21_0003

	private func broadcast(id: UInt32, from: Int64, text: String) -> MeshPacket {
		var packet = MeshPacket()
		packet.id = id
		packet.from = UInt32(from)
		packet.to = Constants.maximumNodeNum
		packet.channel = 0
		packet.decoded.portnum = .textMessageApp
		packet.decoded.payload = Data(text.utf8)
		return packet
	}

	private func setUp() async throws -> (MeshPackets, ModelContainer) {
		let container = try freshContainer()
		let context = ModelContext(container)
		try seedNode(Self.myNum, longName: "Me", in: context)
		try seedNode(Self.aliceNum, longName: "Alice", in: context)
		try seedNode(Self.malloryNum, longName: "Mallory", in: context)
		let mesh = MeshPackets(modelContainer: container)
		// Nothing reaches the real notification center.
		await mesh.replaceNotificationScheduler { @MainActor @Sendable _ in }
		return (mesh, container)
	}

	private func receive(_ packet: MeshPacket, on mesh: MeshPackets) async {
		await mesh.textMessageAppPacket(packet: packet, wantRangeTestPackets: false, connectedNode: Self.myNum, appState: nil)
	}

	private func messages(in container: ModelContainer) throws -> [MessageEntity] {
		try ModelContext(container).fetch(FetchDescriptor<MessageEntity>(sortBy: [SortDescriptor(\.messageId)]))
	}

	@Test func aForgedCopyHeardFirstDoesNotDropTheRealMessage() async throws {
		let (mesh, container) = try await setUp()
		let id: UInt32 = 0x0D21_1001

		await receive(broadcast(id: id, from: Self.malloryNum, text: "decoy"), on: mesh)
		await receive(broadcast(id: id, from: Self.aliceNum, text: "meet at the bridge"), on: mesh)

		let stored = try messages(in: container)
		#expect(stored.count == 2)
		let alice = try #require(stored.first { $0.fromUser?.num == Self.aliceNum })
		#expect(alice.messagePayload == "meet at the bridge")
		#expect(alice.messageId == MessageEntity.collisionMessageId(packetId: Int64(id), from: Self.aliceNum))
		#expect(alice.packetId == id, "a reply to it goes out with the on-air id")
		let mallory = try #require(stored.first { $0.fromUser?.num == Self.malloryNum })
		#expect(mallory.messagePayload == "decoy")
		#expect(mallory.messageId == Int64(id))
	}

	@Test func aForgedCopyHeardSecondDoesNotOverwriteTheRealMessage() async throws {
		let (mesh, container) = try await setUp()
		let id: UInt32 = 0x0D21_1002

		await receive(broadcast(id: id, from: Self.aliceNum, text: "meet at the bridge"), on: mesh)
		await receive(broadcast(id: id, from: Self.malloryNum, text: "meet at the pier"), on: mesh)

		let stored = try messages(in: container)
		#expect(stored.count == 2)
		let original = try #require(stored.first { $0.messageId == Int64(id) })
		#expect(original.fromUser?.num == Self.aliceNum)
		#expect(original.messagePayload == "meet at the bridge")
	}

	@Test func theSameMessageAgainIsStillDropped() async throws {
		let (mesh, container) = try await setUp()
		let id: UInt32 = 0x0D21_1003

		await receive(broadcast(id: id, from: Self.aliceNum, text: "once"), on: mesh)
		await receive(broadcast(id: id, from: Self.aliceNum, text: "once"), on: mesh)
		#expect(try messages(in: container).count == 1)

		// And one kept under its collision id is matched again too.
		await receive(broadcast(id: id, from: Self.malloryNum, text: "decoy"), on: mesh)
		await receive(broadcast(id: id, from: Self.malloryNum, text: "decoy"), on: mesh)
		#expect(try messages(in: container).count == 2)
	}

	@Test func storageIdRules() {
		let id: Int64 = 0x1234_5678
		let alice: Int64 = 0x0A0B_0C0D
		let collision = MessageEntity.collisionMessageId(packetId: id, from: alice)
		#expect(collision != id)
		#expect(UInt32(truncatingIfNeeded: collision) == UInt32(id))
		#expect(collision > Int64(UInt32.max) || collision < 0, "out of reach of any on-air id")
		// A sender above 0x7FFFFFFF makes it negative; the bottom half is still the on-air id.
		let high = MessageEntity.collisionMessageId(packetId: id, from: 0xFFFF_FFF0)
		#expect(high < 0)
		#expect(UInt32(truncatingIfNeeded: high) == UInt32(id))

		#expect(MessageEntity.receivedMessageStorageId(packetId: id, from: alice, stored: []) == id)
		#expect(MessageEntity.receivedMessageStorageId(packetId: id, from: alice, stored: [(id, alice)]) == nil)
		#expect(MessageEntity.receivedMessageStorageId(packetId: id, from: alice, stored: [(id, nil)]) == nil, "an unknown sender counts as the same, as before")
		#expect(MessageEntity.receivedMessageStorageId(packetId: id, from: alice, stored: [(id, 7)]) == collision)
		#expect(MessageEntity.receivedMessageStorageId(packetId: id, from: alice, stored: [(id, 7), (collision, alice)]) == nil)
		// Node 0 has no collision id of its own, so it never lands on another sender's row.
		#expect(MessageEntity.receivedMessageStorageId(packetId: id, from: 0, stored: [(id, 7)]) == nil)
		#expect(MessageEntity.receivedMessageStorageId(packetId: id, from: 0, stored: []) == id)
	}

	/// The store-and-forward history request lists ids as on-air ids; a collision id used to trap there.
	@Test func storeAndForwardIdsReadCollisionIdsAsOnAirIds() throws {
		let container = try freshContainer()
		let context = ModelContext(container)
		let message = MessageEntity()
		context.insert(message)
		message.messageId = MessageEntity.collisionMessageId(packetId: 0x0D21_1004, from: 0xFFFF_FFF0)
		message.messageTimestamp = Int32(Date().timeIntervalSince1970)
		try context.save()

		#expect(getStoreAndForwardMessageIds(seconds: 60, context: context) == [0x0D21_1004])
	}
}

/// Records what reaches the radio.
private actor RecordingConnection: Connection {
	let type: TransportType = .ble
	var isConnected: Bool = true
	private(set) var sent: [ToRadio] = []
	func send(_ data: ToRadio) async throws { sent.append(data) }
	func connect() async throws -> AsyncStream<ConnectionEvent> { AsyncStream { $0.finish() } }
	func disconnect(withError: Error?, shouldReconnect: Bool) async throws {}
	func drainPendingPackets() async throws {}
	func startDrainPendingPackets() throws {}
	func appDidEnterBackground() {}
	func appDidBecomeActive() {}
}

/// A manager on its own in-memory store, connected to a recording link as node `myNum`.
/// Returns the container too: the manager's context doesn't keep it alive.
@MainActor
private func recordingManager(myNum: Int64, connection: RecordingConnection) throws -> (AccessoryManager, ModelContainer) {
	let container = try freshContainer()
	let manager = AccessoryManager(transports: [])
	// The init takes over the shared MQTT delegate; hand it back to the app's manager.
	MqttClientProxyManager.shared.delegate = AccessoryManager.shared
	manager.context = container.mainContext
	let device = Device(id: UUID(), name: "Test Radio", transportType: .ble, identifier: "storage-privacy-test",
						connectionState: .connected, num: myNum)
	manager.activeConnection = (device: device, connection: connection)
	manager.activeDeviceNum = myNum
	manager.isConnected = true
	return (manager, container)
}

@Suite("A reply keeps its link to a message kept under a collision id", .serialized)
@MainActor
struct CollisionReplyTests {

	/// A sender with the top bit set, as about half of all node numbers have, gives a negative id.
	@Test func aReactionToANegativeIdIsStoredAgainstIt() async throws {
		let myNum: Int64 = 0x0D23_0001
		let connection = RecordingConnection()
		let (manager, container) = try recordingManager(myNum: myNum, connection: connection)
		defer { withExtendedLifetime(container) {} }
		try seedNode(myNum, longName: "Me", in: manager.context)
		let target = MessageEntity.collisionMessageId(packetId: 0x0D23_1001, from: 0x9A00_0002)
		#expect(target < 0)

		// Channel 5: no group there, so nothing else is sent after it.
		try await manager.sendMessage(message: "👍", toUserNum: 0, channel: 5, isEmoji: true, replyID: target)

		let stored = try manager.context.fetch(FetchDescriptor<MessageEntity>())
		let reaction = try #require(stored.first)
		#expect(reaction.replyID == target, "the reaction shows under the message it answers")
		#expect(reaction.isEmoji)
		// On the air it carries that message's own id, the bottom half.
		var replyIDs: [UInt32] = []
		for _ in 0..<50 {
			replyIDs = await connection.sent.compactMap { $0.packet.decoded.portnum == .textMessageApp ? $0.packet.decoded.replyID : nil }
			if !replyIDs.isEmpty { break }
			try await Task.sleep(for: .milliseconds(20))
		}
		#expect(replyIDs == [0x0D23_1001])
	}
}

// MARK: - Radio secrets

@Suite("Radio secrets are kept in the Keychain", .serialized)
@MainActor
struct RadioSecretStoreTests {

	private func scratchStore() -> RadioSecretStore {
		RadioSecretStore(service: "pangea.tests.secrets.\(UUID().uuidString)")
	}

	@Test func writeReadAndDelete() {
		let secrets = scratchStore()
		defer { secrets.deleteAll() }
		let key = Data(repeating: 0x42, count: 32)

		#expect(secrets.write(key, .privateKey, node: 7))
		#expect(secrets.read(.privateKey, node: 7) == key)
		#expect(secrets.read(.privateKey, node: 8) == nil)
		#expect(secrets.read(.wifiPassword, node: 7) == nil)

		// Overwrites in place.
		#expect(secrets.write(Data([1]), .privateKey, node: 7))
		#expect(secrets.read(.privateKey, node: 7) == Data([1]))

		// Empty removes.
		#expect(secrets.write(Data(), .privateKey, node: 7))
		#expect(secrets.read(.privateKey, node: 7) == nil)

		#expect(secrets.write(Data([2]), .mqttPassword, node: 9))
		secrets.delete(node: 9)
		#expect(secrets.read(.mqttPassword, node: 9) == nil)

		#expect(secrets.write(Data([3]), .wifiPassword, node: 10))
		#expect(secrets.deleteAll())
		#expect(secrets.read(.wifiPassword, node: 10) == nil)
	}

	@Test func renumberingMovesTheSecrets() {
		let secrets = scratchStore()
		defer { secrets.deleteAll() }
		#expect(secrets.write(Data([1]), .privateKey, node: 100))
		#expect(secrets.write(Data([2]), .wifiPassword, node: 100))
		#expect(secrets.write(Data([9]), .wifiPassword, node: 200))

		secrets.move(from: 100, to: 200)

		#expect(secrets.read(.privateKey, node: 200) == Data([1]))
		#expect(secrets.read(.wifiPassword, node: 200) == Data([9]), "one already under the new number is newer")
		#expect(secrets.read(.privateKey, node: 100) == nil)
		#expect(secrets.read(.wifiPassword, node: 100) == nil)
	}

	/// A store written before this change: every secret moves to the Keychain, the columns empty,
	/// and reading through the accessors gives the same values as before.
	@Test func secretsInAnOldStoreMoveToTheKeychain() throws {
		let secrets = scratchStore()
		defer { secrets.deleteAll() }
		let container = try freshContainer()
		let context = ModelContext(container)
		let node = try seedNode(0x0D22_0001, longName: "Radio", in: context)
		let privateKey = Data(repeating: 0xAB, count: 32)
		let security = SecurityConfigEntity()
		security.privateKey = privateKey
		security.publicKey = Data(repeating: 0xCD, count: 32)
		node.securityConfig = security
		let network = NetworkConfigEntity()
		network.wifiPsk = "wifi secret"
		node.networkConfig = network
		let mqtt = MQTTConfigEntity()
		mqtt.password = "mqtt secret"
		node.mqttConfig = mqtt
		// A node deleted long ago left its settings behind.
		let orphan = SecurityConfigEntity()
		orphan.privateKey = Data(repeating: 0xEE, count: 32)
		context.insert(orphan)
		// A radio that sent no key.
		let other = try seedNode(0x0D22_0002, longName: "Other", in: context)
		let empty = SecurityConfigEntity()
		empty.privateKey = Data()
		other.securityConfig = empty
		try context.save()

		#expect(security.radioPrivateKey(secrets) == privateKey, "read from the column until it has moved")

		let moved = secrets.moveSecretsOutOfStore(in: context)

		#expect(moved == 5)
		#expect(security.privateKey == nil)
		#expect(network.wifiPsk == nil)
		#expect(mqtt.password == nil)
		#expect(orphan.privateKey == nil)
		#expect(empty.privateKey == nil)
		#expect(security.publicKey == Data(repeating: 0xCD, count: 32), "the public key stays")
		#expect(security.radioPrivateKey(secrets) == privateKey)
		#expect(network.radioWifiPassword(secrets) == "wifi secret")
		#expect(mqtt.radioMqttPassword(secrets) == "mqtt secret")
		#expect(empty.radioPrivateKey(secrets) == nil)

		// What the store file now holds after a save, read back fresh.
		let reread = try ModelContext(container).fetch(FetchDescriptor<SecurityConfigEntity>())
		#expect(reread.allSatisfy { $0.privateKey == nil })

		// Done once: a second run changes nothing.
		#expect(secrets.moveSecretsOutOfStore(in: context) == 0)
		#expect(security.radioPrivateKey(secrets) == privateKey)
	}

	/// A value the Keychain couldn't take stays in its column, and the column is the newer one.
	@Test func theColumnIsReadFirst() throws {
		let secrets = scratchStore()
		defer { secrets.deleteAll() }
		let container = try freshContainer()
		let context = ModelContext(container)
		let node = try seedNode(0x0D22_0003, longName: "Radio", in: context)
		let security = SecurityConfigEntity()
		node.securityConfig = security
		try context.save()
		#expect(secrets.write(Data([1]), .privateKey, node: node.num))

		security.privateKey = Data([2])
		#expect(security.radioPrivateKey(secrets) == Data([2]))

		security.setRadioPrivateKey(Data([3]), nodeNum: node.num, secrets)
		#expect(security.privateKey == nil)
		#expect(security.radioPrivateKey(secrets) == Data([3]))
	}

	/// The radio's settings as they arrive: the secrets go to the Keychain, not the store, and the
	/// forms and export still read them.
	@Test func configFromTheRadioKeepsSecretsOutOfTheStore() async throws {
		let container = try freshContainer()
		let nodeNum = Int64.random(in: 0x0D30_0000..<0x0D3F_FFFF)
		defer { RadioSecretStore.shared.delete(node: nodeNum) }
		try seedNode(nodeNum, longName: "Radio", in: ModelContext(container))
		let mesh = MeshPackets(modelContainer: container)

		var security = Config.SecurityConfig()
		security.privateKey = Data(repeating: 0x5A, count: 32)
		security.publicKey = Data(repeating: 0x5B, count: 32)
		await mesh.upsertSecurityConfigPacket(config: security, nodeNum: nodeNum)
		var network = Config.NetworkConfig()
		network.wifiSsid = "home"
		network.wifiPsk = "wifi secret"
		await mesh.upsertNetworkConfigPacket(config: network, nodeNum: nodeNum)
		var mqtt = ModuleConfig.MQTTConfig()
		mqtt.username = "me"
		mqtt.password = "mqtt secret"
		await mesh.upsertMqttModuleConfigPacket(config: mqtt, nodeNum: nodeNum)
		// Again, through the update branch.
		security.privateKey = Data(repeating: 0x6A, count: 32)
		await mesh.upsertSecurityConfigPacket(config: security, nodeNum: nodeNum)

		let node = try #require(try ModelContext(container).fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == nodeNum })).first)
		let storedSecurity = try #require(node.securityConfig)
		#expect(storedSecurity.privateKey == nil)
		#expect(storedSecurity.publicKey == security.publicKey)
		#expect(node.networkConfig?.wifiPsk == nil)
		#expect(node.networkConfig?.wifiSsid == "home")
		#expect(node.mqttConfig?.password == nil)
		#expect(node.mqttConfig?.username == "me")

		#expect(Config.SecurityConfig(entity: storedSecurity).privateKey == security.privateKey)
		#expect(storedSecurity.protoConfig.privateKey == security.privateKey, "export")
		#expect(try Config.NetworkConfig(entity: #require(node.networkConfig)).wifiPsk == "wifi secret")
		#expect(node.networkConfig?.protoConfig.wifiPsk == "wifi secret")
		#expect(try ModuleConfig.MQTTConfig(entity: #require(node.mqttConfig)).password == "mqtt secret")
		#expect(node.mqttConfig?.protoConfig.password == "mqtt secret")
	}

	/// After the move, neither the store file nor its WAL holds the old values, which go into
	/// device backups with the store.
	@Test func movedSecretsLeaveNothingInTheFileOrItsLog() throws {
		let secrets = scratchStore()
		defer { secrets.deleteAll() }
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SecretsLog-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let storeURL = folder.appendingPathComponent("Meshtastic.store")
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let container = try ModelContainer(for: schema, configurations: ModelConfiguration(url: storeURL, allowsSave: true))
		let context = ModelContext(container)
		let node = try seedNode(0x0D24_0001, longName: "Radio", in: context)
		let markers = ["PRIVATE-KEY-MARKER-0123456789abc", "WIFI-MARKER-7f3a", "MQTT-MARKER-7f3a"]
		let security = SecurityConfigEntity()
		security.privateKey = Data(markers[0].utf8)
		node.securityConfig = security
		let network = NetworkConfigEntity()
		network.wifiPsk = markers[1]
		node.networkConfig = network
		let mqtt = MQTTConfigEntity()
		mqtt.password = markers[2]
		node.mqttConfig = mqtt
		try context.save()
		// The radio's key was written on every connect: several copies of the page.
		for hour in 1...5 {
			node.lastHeard = Date(timeIntervalSince1970: 1_800_000_000 + Double(hour) * 3600)
			try context.save()
		}
		func onDisk(_ marker: String) -> Bool {
			[storeURL.path, storeURL.path + "-wal"].contains { path in
				((try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data()).range(of: Data(marker.utf8)) != nil
			}
		}
		#expect(markers.allSatisfy(onDisk), "in the file or its WAL before")

		#expect(secrets.moveSecretsOutOfStore(in: ModelContext(container)) == 3)
		#expect(PersistenceController.checkpointStore(at: storeURL))

		for marker in markers {
			#expect(!onDisk(marker), "\(marker) is gone from the file and its WAL")
		}
		#expect(secrets.read(.privateKey, node: node.num) == Data(markers[0].utf8), "the Keychain has it")
	}

	/// What's kept for a node the store has no settings for goes at launch; what a node's settings
	/// row owns, and the paired radio's, stay.
	@Test func secretsWithNoSettingsInTheStoreAreRemoved() throws {
		let secrets = scratchStore()
		defer { secrets.deleteAll() }
		let context = ModelContext(try freshContainer())
		let owner = try seedNode(0x0D25_0001, longName: "Radio", in: context)
		owner.securityConfig = SecurityConfigEntity()
		owner.mqttConfig = MQTTConfigEntity()
		// Settings whose node was deleted from the list.
		let deletedNode: Int64 = 0x0D25_0002
		context.insert(SecurityConfigEntity())
		let paired: Int64 = 0x0D25_0003
		try context.save()
		#expect(secrets.write(Data([1]), .privateKey, node: owner.num))
		#expect(secrets.write(Data([2]), .mqttPassword, node: owner.num))
		#expect(secrets.write(Data([3]), .wifiPassword, node: owner.num), "no network settings for it")
		#expect(secrets.write(Data([4]), .privateKey, node: deletedNode))
		#expect(secrets.write(Data([5]), .privateKey, node: paired), "its settings may be on their way")
		#expect(secrets.storedItems().count == 5)

		#expect(secrets.removeSecretsWithoutSettings(in: context, keeping: paired) == 2)

		#expect(secrets.read(.privateKey, node: owner.num) == Data([1]))
		#expect(secrets.read(.mqttPassword, node: owner.num) == Data([2]))
		#expect(secrets.read(.wifiPassword, node: owner.num) == nil)
		#expect(secrets.read(.privateKey, node: deletedNode) == nil)
		#expect(secrets.read(.privateKey, node: paired) == Data([5]))
		#expect(secrets.removeSecretsWithoutSettings(in: context, keeping: paired) == 0)
	}

	/// The phone's copy of the private key can go missing (a Keychain error, a restored phone
	/// before the radio has sent it). A Security config without it is never sent: the radio would
	/// make itself a new key pair.
	@Test func aSecurityConfigWithoutThePrivateKeyIsNeverSent() async throws {
		let publicKey = Data(repeating: 0x5B, count: 32)
		var config = Config.SecurityConfig()
		#expect(!config.dropsPrivateKey(), "a radio with no keys has nothing to lose")
		#expect(config.dropsPrivateKey(knownPublicKey: publicKey))
		config.publicKey = publicKey
		#expect(config.dropsPrivateKey())
		config.privateKey = Data(count: 32)
		#expect(config.dropsPrivateKey(), "all zeros isn't a key")
		config.privateKey = Data(repeating: 0x5A, count: 31)
		#expect(config.dropsPrivateKey())
		config.privateKey = Data(repeating: 0x5A, count: 32)
		#expect(!config.dropsPrivateKey())

		// The store's copy with nothing in the Keychain: what the form and an import start from.
		let myNum = Int64.random(in: 0x0D40_0000..<0x0D4F_FFFF)
		let connection = RecordingConnection()
		let (manager, container) = try recordingManager(myNum: myNum, connection: connection)
		defer { withExtendedLifetime(container) {} }
		let node = try seedNode(myNum, longName: "Radio", in: manager.context)
		let security = SecurityConfigEntity()
		security.publicKey = publicKey
		node.securityConfig = security
		try manager.context.save()
		let loaded = Config.SecurityConfig(entity: security)
		#expect(loaded.privateKey.isEmpty)
		#expect(loaded.dropsPrivateKey())
		#expect(security.protoConfig.dropsPrivateKey(), "export refuses it too")

		let me = try #require(node.user)
		await #expect(throws: AccessoryError.self) {
			_ = try await manager.saveSecurityConfig(config: loaded, fromUser: me, toUser: me)
		}
		// Even with the public key left out, the node's own is known.
		var bare = loaded
		bare.publicKey = Data()
		me.publicKey = publicKey
		await #expect(throws: AccessoryError.self) {
			_ = try await manager.saveSecurityConfig(config: bare, fromUser: me, toUser: me)
		}
		#expect(await connection.sent.isEmpty, "nothing reached the radio")
	}

	/// The docs translation uploader, since removed, kept a GitHub token in the Keychain.
	@Test func theRemovedUploadersTokenIsDeleted() {
		#expect(KeychainHelper.retiredTranslationsService == "com.meshtastic.translations")
		let service = "pangea.tests.retired.\(UUID().uuidString)"
		// As the uploader saved it: no accessibility class, not synced.
		let item: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: "github-token",
			kSecValueData as String: Data("token".utf8)
		]
		#expect(SecItemAdd(item as CFDictionary, nil) == errSecSuccess)
		#expect(KeychainHelper.standard.read(key: "github-token", service: service, synchronizable: false) == "token")

		#expect(KeychainHelper.standard.deleteAll(service: service))

		#expect(KeychainHelper.standard.read(key: "github-token", service: service, synchronizable: false) == nil)
		#expect(KeychainHelper.standard.deleteAll(service: service), "nothing there is fine too")
	}
}

// MARK: - Clear App Data

@Suite("Clear App Data leaves nothing in the store file")
struct StoreScrubTests {

	private func scratchFolder() throws -> URL {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("StoreScrub-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		return folder
	}

	private func exec(_ db: OpaquePointer?, _ sql: String) {
		#expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(sql)")
	}

	private func fileBytes(_ url: URL) -> Data {
		(try? Data(contentsOf: url)) ?? Data()
	}

	/// Deleted rows' text is gone from the file and its WAL, with another connection open on it as
	/// the container's is, and the rows that are left are still there.
	@Test func vacuumRemovesDeletedRowsFromTheFile() throws {
		let folder = try scratchFolder()
		defer { try? FileManager.default.removeItem(at: folder) }
		let storeURL = folder.appendingPathComponent("Meshtastic.store")
		let marker = "SECRET-MARKER-7f3a"

		var db: OpaquePointer?
		#expect(sqlite3_open(storeURL.path, &db) == SQLITE_OK)
		defer { sqlite3_close(db) }
		exec(db, "PRAGMA journal_mode=WAL;")
		exec(db, "PRAGMA secure_delete=OFF;")
		exec(db, "CREATE TABLE ZMESSAGE (Z_PK INTEGER PRIMARY KEY, ZTEXT TEXT);")
		exec(db, "BEGIN;")
		for index in 0..<200 {
			exec(db, "INSERT INTO ZMESSAGE (ZTEXT) VALUES ('\(marker) \(index) \(String(repeating: "x", count: 200))');")
		}
		exec(db, "INSERT INTO ZMESSAGE (ZTEXT) VALUES ('kept');")
		exec(db, "COMMIT;")
		exec(db, "PRAGMA wal_checkpoint(TRUNCATE);")
		exec(db, "DELETE FROM ZMESSAGE WHERE ZTEXT LIKE 'SECRET%';")
		#expect(fileBytes(storeURL).range(of: Data(marker.utf8)) != nil || fileBytes(URL(fileURLWithPath: storeURL.path + "-wal")).range(of: Data(marker.utf8)) != nil, "the deleted text is still in the file before")

		#expect(PersistenceController.vacuumStore(at: storeURL))

		#expect(fileBytes(storeURL).range(of: Data(marker.utf8)) == nil)
		#expect(fileBytes(URL(fileURLWithPath: storeURL.path + "-wal")).range(of: Data(marker.utf8)) == nil)
		var statement: OpaquePointer?
		#expect(sqlite3_prepare_v2(db, "SELECT ZTEXT FROM ZMESSAGE;", -1, &statement, nil) == SQLITE_OK)
		defer { sqlite3_finalize(statement) }
		#expect(sqlite3_step(statement) == SQLITE_ROW)
		#expect(String(cString: sqlite3_column_text(statement, 0)) == "kept")
		#expect(sqlite3_step(statement) == SQLITE_DONE)
	}

	/// A fetch on the container's connection holding the WAL open stops the checkpoint short.
	/// `PRAGMA wal_checkpoint` still says OK then, so this used to count as done, and the launch
	/// retry was dropped with the deleted text still in the file and its WAL.
	@Test func aReaderHoldingTheStoreLeavesTheScrubForNextLaunch() throws {
		let folder = try scratchFolder()
		defer { try? FileManager.default.removeItem(at: folder) }
		let storeURL = folder.appendingPathComponent("Meshtastic.store")
		let walURL = URL(fileURLWithPath: storeURL.path + "-wal")
		let marker = "SECRET-MARKER-91c2"

		var db: OpaquePointer?
		#expect(sqlite3_open(storeURL.path, &db) == SQLITE_OK)
		defer { sqlite3_close(db) }
		exec(db, "PRAGMA journal_mode=WAL;")
		exec(db, "PRAGMA secure_delete=OFF;")
		exec(db, "CREATE TABLE ZMESSAGE (Z_PK INTEGER PRIMARY KEY, ZTEXT TEXT);")
		exec(db, "BEGIN;")
		for index in 0..<200 {
			exec(db, "INSERT INTO ZMESSAGE (ZTEXT) VALUES ('\(marker) \(index) \(String(repeating: "x", count: 200))');")
		}
		exec(db, "INSERT INTO ZMESSAGE (ZTEXT) VALUES ('kept');")
		exec(db, "COMMIT;")
		exec(db, "PRAGMA wal_checkpoint(TRUNCATE);")
		exec(db, "DELETE FROM ZMESSAGE WHERE ZTEXT LIKE 'SECRET%';")

		// Another connection in the middle of a read, as a fetch is.
		var reader: OpaquePointer?
		#expect(sqlite3_open(storeURL.path, &reader) == SQLITE_OK)
		defer { sqlite3_close(reader) }
		var statement: OpaquePointer?
		#expect(sqlite3_prepare_v2(reader, "SELECT ZTEXT FROM ZMESSAGE;", -1, &statement, nil) == SQLITE_OK)
		#expect(sqlite3_step(statement) == SQLITE_ROW)

		#expect(!PersistenceController.vacuumStore(at: storeURL, busyTimeoutMilliseconds: 200))
		#expect(!PersistenceController.checkpointStore(at: storeURL, busyTimeoutMilliseconds: 200))
		let stillThere = fileBytes(storeURL).range(of: Data(marker.utf8)) != nil || fileBytes(walURL).range(of: Data(marker.utf8)) != nil
		#expect(stillThere, "which is why it has to count as not done")

		// The read ends; the next try finishes.
		sqlite3_finalize(statement)
		#expect(PersistenceController.vacuumStore(at: storeURL, busyTimeoutMilliseconds: 200))
		#expect(fileBytes(storeURL).range(of: Data(marker.utf8)) == nil)
		#expect(fileBytes(walURL).range(of: Data(marker.utf8)) == nil)
	}

	@Test func noStoreIsNothingToDo() throws {
		let folder = try scratchFolder()
		defer { try? FileManager.default.removeItem(at: folder) }
		#expect(PersistenceController.vacuumStore(at: folder.appendingPathComponent("Meshtastic.store")))
		#expect(PersistenceController.checkpointStore(at: folder.appendingPathComponent("Meshtastic.store")))
	}

	@Test func copiesOfABrokenStoreAreRemoved() throws {
		let folder = try scratchFolder()
		defer { try? FileManager.default.removeItem(at: folder) }
		let names = [
			"Meshtastic.store", "Meshtastic.store-wal",
			"Meshtastic.store-broken-1700000000", "Meshtastic.store-broken-1700000000-wal",
			"Meshtastic.store-broken-1700000000-shm", "notes.txt"
		]
		for name in names {
			try Data([1]).write(to: folder.appendingPathComponent(name))
		}

		PersistenceController.removeBrokenStoreCopies(in: [folder])

		let left = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
		#expect(left == ["Meshtastic.store", "Meshtastic.store-wal", "notes.txt"])
	}
}

// MARK: - Siri

#if os(iOS) && canImport(CarPlay)
@Suite("Messages go to Siri only for CarPlay", .serialized)
@MainActor
struct SiriDonationTests {

	@Test func messagesAreDonatedOnlyWhileACarIsConnected() throws {
		let container = try freshContainer()
		let context = ModelContext(container)
		let alice = try seedNode(0x0D23_0001, longName: "Alice", in: context)
		let message = MessageEntity()
		context.insert(message)
		message.messageId = 0x0D23_1001
		message.messagePayload = "private words"
		message.fromUser = alice.user
		try context.save()

		let wasConnected = CarPlayIntentDonation.isCarPlayConnected
		defer { CarPlayIntentDonation.isCarPlayConnected = wasConnected }

		CarPlayIntentDonation.isCarPlayConnected = false
		#expect(CarPlayIntentDonation.receivedMessageInteraction(message) == nil)
		#expect(CarPlayIntentDonation.outgoingMessageInteraction(content: "hi", toUserNum: 5, channel: 0) == nil)

		CarPlayIntentDonation.isCarPlayConnected = true
		let incoming = try #require(CarPlayIntentDonation.receivedMessageInteraction(message))
		#expect((incoming.intent as? INSendMessageIntent)?.content == "private words")
		#expect(CarPlayIntentDonation.outgoingMessageInteraction(content: "hi", toUserNum: 5, channel: 0) != nil)

		// Reactions are never donated.
		message.isEmoji = true
		#expect(CarPlayIntentDonation.receivedMessageInteraction(message) == nil)
	}
}
#endif

// MARK: - Limits on what the mesh can grow

@Suite("Trace routes and profile cards are capped")
@MainActor
struct StoreCapTests {

	private func route(_ id: Int64, sent: Bool, minutesAgo: Double, in context: ModelContext) {
		let route = TraceRouteEntity()
		context.insert(route)
		route.id = id
		route.sent = sent
		route.time = Date().addingTimeInterval(-minutesAgo * 60)
	}

	private func routeIds(in context: ModelContext) throws -> Set<Int64> {
		Set(try context.fetch(FetchDescriptor<TraceRouteEntity>()).map(\.id))
	}

	@Test func oldestHeardTraceRoutesGoFirst() throws {
		let context = ModelContext(try freshContainer())
		route(1, sent: false, minutesAgo: 50, in: context)
		route(2, sent: false, minutesAgo: 40, in: context)
		route(3, sent: true, minutesAgo: 60, in: context)
		route(4, sent: false, minutesAgo: 30, in: context)
		route(5, sent: true, minutesAgo: 20, in: context)
		route(6, sent: false, minutesAgo: 10, in: context)
		try context.save()

		#expect(TraceRouteEntity.pruneOldest(in: context, cap: 6) == 0)
		#expect(TraceRouteEntity.pruneOldest(in: context, cap: 4) == 2)
		try context.save()
		#expect(try routeIds(in: context) == [3, 4, 5, 6], "the user's own stay while heard ones are left")

		#expect(TraceRouteEntity.pruneOldest(in: context, cap: 1) == 3)
		try context.save()
		#expect(try routeIds(in: context) == [5], "then the oldest of the user's own")
	}

	@Test func aRouteNotSavedYetIsKept() throws {
		let context = ModelContext(try freshContainer())
		route(1, sent: false, minutesAgo: 10, in: context)
		try context.save()
		let fresh = TraceRouteEntity()
		context.insert(fresh)
		fresh.id = 2

		#expect(TraceRouteEntity.pruneOldest(in: context, cap: 1) == 1)
		try context.save()
		#expect(try routeIds(in: context) == [2])
	}

	@Test func theDefaultCapHolds() throws {
		let context = ModelContext(try freshContainer())
		for id in 0..<(TraceRouteEntity.maxStored + 5) {
			route(Int64(id), sent: false, minutesAgo: Double(10_000 - id), in: context)
		}
		try context.save()

		#expect(TraceRouteEntity.pruneOldest(in: context) == 5)
		try context.save()
		let ids = try routeIds(in: context)
		#expect(ids.count == TraceRouteEntity.maxStored)
		#expect(!ids.contains(0) && ids.contains(5))
	}

	private func card(_ name: String) -> ProfileCard {
		ProfileCard(displayName: name, emoji: "", color: 0, photoVersion: 0)
	}

	private static let start = Date(timeIntervalSince1970: 1_800_000_000)

	@Test func oldestCardOnlyProfilesGoFirst() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProfileCap-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let profiles = ProfileStore(folder: folder)
		profiles.receivedCard(card("Saved"), from: 1, channel: nil, now: Self.start)
		profiles.setContact(true, for: 1, radioName: "Saved")
		profiles.receivedCard(card("Nicknamed"), from: 2, channel: nil, now: Self.start)
		profiles.setNickname("Nick", for: 2)
		// Out of order by number, so it's the times that decide.
		for (minutes, num) in [(1, Int64(13)), (2, 10), (3, 14), (4, 11), (5, 12)] {
			profiles.receivedCard(card("Card \(num)"), from: num, channel: nil, now: Self.start.addingTimeInterval(Double(minutes) * 60))
		}

		profiles.pruneCardOnlyProfiles(keeping: 12, cap: 3)

		#expect(Set(profiles.contacts.keys) == [1, 2, 14, 11, 12])
	}

	/// The private card is what keeps a group from naming that person, so cards heard in a
	/// group go first, however old the private one is.
	@Test func privateCardsGoOnlyAfterGroupOnes() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProfileCap-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let profiles = ProfileStore(folder: folder)
		profiles.receivedCard(card("Pat"), from: 7, channel: nil, now: Self.start)
		for (offset, num) in (Int64(20)...Int64(24)).enumerated() {
			profiles.receivedCard(card("Group \(num)"), from: num, channel: 1, groupKey: "1:Hikers:ab", now: Self.start.addingTimeInterval(Double(offset + 1)))
		}
		profiles.receivedCard(card("Sam"), from: 8, channel: nil, now: Self.start.addingTimeInterval(10))

		profiles.pruneCardOnlyProfiles(keeping: 24, cap: 4)
		#expect(Set(profiles.contacts.keys) == [7, 8, 23, 24])

		// None left from a group but the one just taken: then the oldest private one.
		profiles.pruneCardOnlyProfiles(keeping: 24, cap: 2)
		#expect(Set(profiles.contacts.keys) == [8, 24])
		#expect(!profiles.receivedCard(card("Not Sam"), from: 8, channel: 1, groupKey: "1:Hikers:ab"))
		#expect(profiles.contacts[8]?.card?.displayName == "Sam")
	}

	/// The flood the limit was meant for: cards from made-up numbers in a group. It can't push
	/// out someone whose card came privately, which would let a group card name them.
	@Test func aGroupFloodDoesNotPushOutAPrivateCard() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProfileCap-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let profiles = ProfileStore(folder: folder)
		profiles.receivedCard(card("Pat"), from: 7, channel: nil, now: Self.start)
		let limit = ProfileStore.maxCardOnlyProfiles
		for num in Int64(1000)..<Int64(1000 + limit + 5) {
			profiles.receivedCard(card("Flood"), from: num, channel: 1, groupKey: "1:Hikers:ab",
								  now: Self.start.addingTimeInterval(Double(num)))
		}

		#expect(profiles.contacts.count == limit)
		#expect(profiles.contacts[7]?.cardSource == .direct)
		#expect(!profiles.receivedCard(card("Mallory as Pat"), from: 7, channel: 1, groupKey: "1:Hikers:ab"))
		#expect(profiles.contacts[7]?.card?.displayName == "Pat")
	}

	/// A card saved before arrival times were kept has none. It's dated once, at the first load
	/// after the update, so it goes in order with everyone else's: neither first nor never.
	@Test func cardsFromBeforeTheUpdateAreDatedOnce() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProfileCap-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let profiles = ProfileStore(folder: folder)
		profiles.receivedCard(card("Known"), from: 5, channel: 1, groupKey: "1:Hikers:ab", now: Self.start)
		// As a build from before wrote it: no arrival time.
		let file = folder.appendingPathComponent("profiles.json")
		var saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
		let contacts = try #require(saved["contacts"] as? [Any])
		saved["contacts"] = contacts.map { item -> Any in
			guard var profile = item as? [String: Any] else { return item }
			profile.removeValue(forKey: "cardReceivedAt")
			return profile
		}
		try JSONSerialization.data(withJSONObject: saved).write(to: file)
		let before = Date()
		let reopened = ProfileStore(folder: folder)
		let stamped = try #require(reopened.contacts[5]?.cardReceivedAt)
		#expect(stamped >= before && stamped <= Date(), "dated at the load")
		#expect(ProfileStore(folder: folder).contacts[5]?.cardReceivedAt == stamped, "saved, and a later load leaves it")

		// Cards that arrive later are newer than it, so past the limit it goes before them.
		reopened.receivedCard(card("New"), from: 6, channel: 1, groupKey: "1:Hikers:ab", now: stamped.addingTimeInterval(100))
		reopened.receivedCard(card("Newer"), from: 9, channel: 1, groupKey: "1:Hikers:ab", now: stamped.addingTimeInterval(200))
		reopened.pruneCardOnlyProfiles(keeping: 9, cap: 2)

		#expect(Set(reopened.contacts.keys) == [6, 9])
	}

	/// After the update, someone with the limit's worth of undated cards still takes a newcomer's
	/// group card: the undated ones are dated at the load, so the newcomer's isn't first to go.
	@Test func aNewcomersCardIsTakenAfterTheUpdate() throws {
		let limit = ProfileStore.maxCardOnlyProfiles
		for extra in [0, 20] {
			let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProfileCap-\(UUID().uuidString)", isDirectory: true)
			defer { try? FileManager.default.removeItem(at: folder) }
			let profiles = ProfileStore(folder: folder)
			for num in 1...limit {
				profiles.receivedCard(card("P\(num)"), from: Int64(num), channel: 1, groupKey: "1:Hikers:ab", now: Self.start.addingTimeInterval(Double(num)))
			}
			// Written by a build from before: no arrival times, and (it had no limit) more cards
			// than the limit. The file holds contacts as [number, profile, number, profile, …].
			let file = folder.appendingPathComponent("profiles.json")
			var saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
			var contacts = try #require(saved["contacts"] as? [Any]).map { item -> Any in
				guard var profile = item as? [String: Any] else { return item }
				profile.removeValue(forKey: "cardReceivedAt")
				return profile
			}
			let template = try #require(contacts.first { $0 is [String: Any] })
			for num in 0..<extra {
				contacts.append(limit + 1 + num)
				contacts.append(template)
			}
			saved["contacts"] = contacts
			try JSONSerialization.data(withJSONObject: saved).write(to: file)

			let reopened = ProfileStore(folder: folder)
			#expect(reopened.contacts.count == limit + extra)
			#expect(reopened.receivedCard(card("Stranger"), from: 900_000, channel: 1, groupKey: "1:Hikers:ab",
										  now: Date().addingTimeInterval(60)), "\(limit + extra) undated cards")
			#expect(reopened.contacts[900_000] != nil)
			#expect(reopened.contacts.count == limit)
		}
	}

	@Test func receivingCardsKeepsToTheLimit() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProfileCap-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let profiles = ProfileStore(folder: folder)
		profiles.receivedCard(card("Saved"), from: 1, channel: nil)
		profiles.setContact(true, for: 1, radioName: "Saved")
		let limit = ProfileStore.maxCardOnlyProfiles
		for num in Int64(100)..<Int64(100 + limit + 3) {
			profiles.receivedCard(card("Card"), from: num, channel: nil)
		}

		#expect(profiles.contacts.count == limit + 1)
		#expect(profiles.contacts[1]?.isContact == true)
		#expect(profiles.contacts[100] == nil && profiles.contacts[102] == nil)
		#expect(profiles.contacts[103] != nil && profiles.contacts[Int64(100 + limit + 2)] != nil)
		#expect(ProfileStore(folder: folder).contacts.count == limit + 1, "and that is what's saved")
	}
}
