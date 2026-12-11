//
//  NodeAdministrationTests.swift
//  MeshtasticTests
//
//  Copyright(c) Garth Vander Houwen 8/30/26.
//
//  Covers NodeInfoEntity.hasBeenAdministered: set when a correlated admin response
//  carrying a session passkey is ingested, and not set by the local config download,
//  non-response admin variants, or uncorrelated/unsolicited responses. Also covers
//  the hasLiveAdminSession and firmwareSupportsStatusMessage gates the editor uses.
//

import Testing
import Foundation
import SwiftData
import MeshtasticProtobufs
@testable import Meshtastic

@Suite("Node administration tracking", .serialized)
@MainActor
struct NodeAdministrationTests {

	/// The connected node's number — admin responses are addressed to it.
	private static let myNum: Int64 = 0x0BEEF
	/// The key every seeded node is known by; remote replies arrive sealed with it.
	private static let nodeKey = Data(repeating: 0x5A, count: 32)

	private func freshMesh() throws -> (MeshPackets, ModelContainer) {
		let container = try ModelContainer(
			for: Schema(MeshtasticSchema.allModels),
			configurations: ModelConfiguration(isStoredInMemoryOnly: true)
		)
		return (MeshPackets(modelContainer: container), container)
	}

	private func seedNode(num: Int64, in container: ModelContainer) throws {
		let context = ModelContext(container)
		let node = NodeInfoEntity()
		node.id = num
		node.num = num
		context.insert(node)
		let user = UserEntity()
		user.num = num
		user.userId = num.toHex()
		user.publicKey = Self.nodeKey
		context.insert(user)
		node.user = user
		try context.save()
	}

	private func fetchNode(num: Int64, in container: ModelContainer) throws -> NodeInfoEntity {
		let context = ModelContext(container)
		return try #require(context.fetch(
			FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == num })
		).first)
	}

	private func adminPacket(
		from num: Int64,
		message: AdminMessage,
		to: Int64 = NodeAdministrationTests.myNum,
		requestID: UInt32 = 4242
	) throws -> MeshPacket {
		// Admin responses are only taken for requests the app sent, so record the request this
		// response answers first. A message that answers no request (a set) records nothing.
		if let expected = expectedReply(for: message) {
			MeshPackets.noteAdminRequestSent(to: num, packetId: requestID, expecting: expected)
		}
		var packet = MeshPacket()
		packet.from = UInt32(num)
		packet.to = UInt32(to)
		packet.decoded.portnum = .adminApp
		packet.decoded.payload = try message.serializedData()
		packet.decoded.requestID = requestID
		if num != Self.myNum {
			// As the radio hands over a reply it decrypted with the node's key.
			packet.pkiEncrypted = true
			packet.publicKey = Self.nodeKey
		}
		return packet
	}

	/// The request kind `response` answers, as the app records it when sending that request.
	private func expectedReply(for response: AdminMessage) -> MeshPackets.ExpectedAdminReply? {
		switch response.payloadVariant {
		case .getConfigResponse(let config):
			MeshPackets.ExpectedAdminReply.configType(of: config).map { .config($0) }
		case .getModuleConfigResponse(let moduleConfig):
			MeshPackets.ExpectedAdminReply.moduleConfigType(of: moduleConfig).map { .moduleConfig($0) }
		case .getDeviceMetadataResponse:
			.deviceMetadata
		default:
			nil
		}
	}

	private func deviceConfigResponse(passkey: Data?) -> AdminMessage {
		var admin = AdminMessage()
		if let passkey {
			admin.sessionPasskey = passkey
		}
		var config = Config()
		config.device = Config.DeviceConfig()
		admin.getConfigResponse = config
		return admin
	}

	@Test func configResponseWithPasskeyMarksAdministered() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x11AA22
		try seedNode(num: num, in: container)

		let admin = deviceConfigResponse(passkey: Data([0xA5, 0x5A, 0x99, 0x01]))
		await mesh.adminAppPacket(packet: try adminPacket(from: num, message: admin), connectedNodeNum: Self.myNum)

		let node = try fetchNode(num: num, in: container)
		#expect(node.hasBeenAdministered)
		#expect(node.sessionPasskey == Data([0xA5, 0x5A, 0x99, 0x01]))
		#expect(node.sessionExpiration != nil)
	}

	@Test func moduleConfigResponseWithPasskeyMarksAdministered() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x22BB33
		try seedNode(num: num, in: container)

		var admin = AdminMessage()
		admin.sessionPasskey = Data([0x01, 0x02, 0x03])
		var moduleConfig = ModuleConfig()
		moduleConfig.statusmessage = ModuleConfig.StatusMessageConfig()
		admin.getModuleConfigResponse = moduleConfig

		await mesh.adminAppPacket(packet: try adminPacket(from: num, message: admin), connectedNodeNum: Self.myNum)

		let node = try fetchNode(num: num, in: container)
		#expect(node.hasBeenAdministered)
	}

	@Test func metadataResponseFromUnknownNodeIsIgnored() async throws {
		// A node never heard has no key on file, so its reply can't be checked and is dropped
		// rather than creating the node. Remote admin needs the node's key to send anyway.
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x33CC44

		var admin = AdminMessage()
		admin.sessionPasskey = Data([0x0F, 0xF0])
		var metadata = DeviceMetadata()
		metadata.firmwareVersion = "2.8.0"
		admin.getDeviceMetadataResponse = metadata

		await mesh.adminAppPacket(packet: try adminPacket(from: num, message: admin), connectedNodeNum: Self.myNum)

		let context = ModelContext(container)
		#expect(try context.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == num })).isEmpty)
	}

	@Test func responseWithoutPasskeyDoesNotMark() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x44DD55
		try seedNode(num: num, in: container)

		let admin = deviceConfigResponse(passkey: nil)
		await mesh.adminAppPacket(packet: try adminPacket(from: num, message: admin), connectedNodeNum: Self.myNum)

		let node = try fetchNode(num: num, in: container)
		#expect(!node.hasBeenAdministered)
	}

	@Test func localConfigDownloadDoesNotMark() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x55EE66
		try seedNode(num: num, in: container)

		var config = Config()
		config.device = Config.DeviceConfig()
		await mesh.localConfig(config: config, nodeNum: num, nodeLongName: "Test Node")

		let node = try fetchNode(num: num, in: container)
		#expect(!node.hasBeenAdministered)
		// The local download carries no passkey, so it leaves the stored one alone.
		#expect(node.sessionPasskey == nil)
	}

	@Test func setConfigRequestWithPasskeyDoesNotMark() async throws {
		// Only response variants count — a set request is something we (or another
		// node) sent, not proof this node answered us. A set from a remote node never
		// gets past the reply check, so this one comes from the connected radio itself,
		// which does, and reaches the check on the kind of message.
		let (mesh, container) = try freshMesh()
		try seedNode(num: Self.myNum, in: container)

		func ownRadioPacket(_ message: AdminMessage) throws -> MeshPacket {
			var packet = MeshPacket()
			packet.from = UInt32(Self.myNum)
			packet.to = UInt32(Self.myNum)
			packet.transportMechanism = .transportInternal
			packet.decoded.portnum = .adminApp
			packet.decoded.payload = try message.serializedData()
			packet.decoded.requestID = 4242
			return packet
		}

		var admin = AdminMessage()
		admin.sessionPasskey = Data([0x09, 0x09])
		var config = Config()
		config.device = Config.DeviceConfig()
		admin.setConfig = config

		// The radio's replies count only for a request this app recorded.
		MeshPackets.noteAdminRequestSent(to: Self.myNum, packetId: 4242, expecting: .config(.deviceConfig))
		await mesh.adminAppPacket(packet: try ownRadioPacket(admin), connectedNodeNum: Self.myNum)
		let afterSet = try fetchNode(num: Self.myNum, in: container)
		#expect(!afterSet.hasBeenAdministered)

		// The same packet carrying a config response does mark, so the set above was turned
		// away by its kind and not before.
		await mesh.adminAppPacket(
			packet: try ownRadioPacket(deviceConfigResponse(passkey: Data([0x09, 0x09]))),
			connectedNodeNum: Self.myNum
		)
		let afterResponse = try fetchNode(num: Self.myNum, in: container)
		#expect(afterResponse.hasBeenAdministered)
	}

	@Test func uncorrelatedResponseDoesNotMark() async throws {
		// requestID == 0 means the message is not a reply to a request we sent.
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x77AA88
		try seedNode(num: num, in: container)

		let admin = deviceConfigResponse(passkey: Data([0x01]))
		await mesh.adminAppPacket(
			packet: try adminPacket(from: num, message: admin, requestID: 0),
			connectedNodeNum: Self.myNum
		)

		let node = try fetchNode(num: num, in: container)
		#expect(!node.hasBeenAdministered)
	}

	@Test func responseAddressedToAnotherNodeDoesNotMark() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x88BB99
		try seedNode(num: num, in: container)

		let admin = deviceConfigResponse(passkey: Data([0x01]))
		await mesh.adminAppPacket(
			packet: try adminPacket(from: num, message: admin, to: 0x0D00D),
			connectedNodeNum: Self.myNum
		)

		let node = try fetchNode(num: num, in: container)
		#expect(!node.hasBeenAdministered)
	}

	@Test func unknownConnectedNodeDoesNotMark() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x99CC00
		try seedNode(num: num, in: container)

		let admin = deviceConfigResponse(passkey: Data([0x01]))
		await mesh.adminAppPacket(packet: try adminPacket(from: num, message: admin), connectedNodeNum: nil)

		let node = try fetchNode(num: num, in: container)
		#expect(!node.hasBeenAdministered)
	}

	@Test func markIsNeverCleared() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0xAADD11
		try seedNode(num: num, in: container)

		let withPasskey = deviceConfigResponse(passkey: Data([0x01]))
		await mesh.adminAppPacket(packet: try adminPacket(from: num, message: withPasskey), connectedNodeNum: Self.myNum)

		// A later response without a passkey must not clear the flag.
		let withoutPasskey = deviceConfigResponse(passkey: nil)
		await mesh.adminAppPacket(packet: try adminPacket(from: num, message: withoutPasskey), connectedNodeNum: Self.myNum)

		let node = try fetchNode(num: num, in: container)
		#expect(node.hasBeenAdministered)
	}
}

@Suite("Admin session and firmware gates", .serialized)
@MainActor
struct AdminSessionGateTests {

	private func freshNode() throws -> (NodeInfoEntity, ModelContext) {
		let container = try ModelContainer(
			for: Schema(MeshtasticSchema.allModels),
			configurations: ModelConfiguration(isStoredInMemoryOnly: true)
		)
		let context = ModelContext(container)
		let node = NodeInfoEntity()
		node.num = 0x1234
		node.id = 0x1234
		context.insert(node)
		return (node, context)
	}

	@Test func liveSessionRequiresNonEmptyPasskeyAndFutureExpiration() throws {
		let (node, _) = try freshNode()
		node.sessionPasskey = Data([0x01, 0x02])
		node.sessionExpiration = Date().addingTimeInterval(300)
		#expect(node.hasLiveAdminSession)
	}

	@Test func emptyPasskeyIsNotALiveSession() throws {
		let (node, _) = try freshNode()
		node.sessionPasskey = Data()
		node.sessionExpiration = Date().addingTimeInterval(300)
		#expect(!node.hasLiveAdminSession)
	}

	@Test func expiredSessionIsNotLive() throws {
		let (node, _) = try freshNode()
		node.sessionPasskey = Data([0x01, 0x02])
		node.sessionExpiration = Date().addingTimeInterval(-1)
		#expect(!node.hasLiveAdminSession)
	}

	@Test func missingExpirationIsNotLive() throws {
		let (node, _) = try freshNode()
		node.sessionPasskey = Data([0x01, 0x02])
		node.sessionExpiration = nil
		#expect(!node.hasLiveAdminSession)
	}

	@Test func unknownFirmwareIsPermissive() throws {
		let (node, _) = try freshNode()
		#expect(node.firmwareSupportsStatusMessage)
	}

	@Test func olderFirmwareDoesNotSupportStatusMessage() throws {
		let (node, context) = try freshNode()
		let metadata = DeviceMetadataEntity()
		metadata.firmwareVersion = "2.7.15"
		context.insert(metadata)
		node.metadata = metadata
		#expect(!node.firmwareSupportsStatusMessage)
	}

	@Test func minimumFirmwareSupportsStatusMessage() throws {
		let (node, context) = try freshNode()
		let metadata = DeviceMetadataEntity()
		metadata.firmwareVersion = "2.8.0"
		context.insert(metadata)
		node.metadata = metadata
		#expect(node.firmwareSupportsStatusMessage)
	}

	@Test func newerFirmwareWithBuildHashSupportsStatusMessage() throws {
		let (node, context) = try freshNode()
		let metadata = DeviceMetadataEntity()
		metadata.firmwareVersion = "2.9.1.3a0c08b"
		context.insert(metadata)
		node.metadata = metadata
		#expect(node.firmwareSupportsStatusMessage)
	}
}

/// Records what reaches the radio.
private actor SessionPasskeyMockConnection: Connection {
	let type: TransportType = .ble
	var isConnected: Bool = true
	private(set) var sentPackets: [ToRadio] = []

	/// The session passkey on every admin message sent, in order.
	var sentPasskeys: [Data] {
		sentPackets.compactMap { toRadio in
			guard case let .packet(meshPacket) = toRadio.payloadVariant,
				  case let .decoded(dataMessage) = meshPacket.payloadVariant,
				  dataMessage.portnum == .adminApp,
				  let admin = try? AdminMessage(serializedBytes: dataMessage.payload) else { return nil }
			return admin.sessionPasskey
		}
	}

	func send(_ data: ToRadio) async throws {
		sentPackets.append(data)
	}

	func connect() async throws -> AsyncStream<ConnectionEvent> {
		AsyncStream { $0.finish() }
	}
	func disconnect(withError: Error?, shouldReconnect: Bool) async throws {}
	func drainPendingPackets() async throws {}
	func startDrainPendingPackets() throws {}
	func appDidEnterBackground() {}
	func appDidBecomeActive() {}
}

@Suite("Remote admin session passkey", .serialized)
@MainActor
struct RemoteAdminSessionPasskeyTests {

	private static let myNum: Int64 = 0x0C0FFEE
	/// The key every seeded node is known by; remote replies arrive sealed with it.
	private static let nodeKey = Data(repeating: 0x5A, count: 32)

	private func freshMesh() throws -> (MeshPackets, ModelContainer) {
		let container = try ModelContainer(
			for: Schema(MeshtasticSchema.allModels),
			configurations: ModelConfiguration(isStoredInMemoryOnly: true)
		)
		return (MeshPackets(modelContainer: container), container)
	}

	private func seedNode(num: Int64, in container: ModelContainer) throws {
		let context = ModelContext(container)
		let node = NodeInfoEntity()
		node.id = num
		node.num = num
		context.insert(node)
		let user = UserEntity()
		user.num = num
		user.userId = num.toHex()
		user.longName = "Node \(num.toHex())"
		user.shortName = "ND"
		user.publicKey = Self.nodeKey
		context.insert(user)
		node.user = user
		try context.save()
	}

	private func fetchNode(num: Int64, in context: ModelContext) throws -> NodeInfoEntity {
		try #require(context.fetch(
			FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == num })
		).first)
	}

	/// An MQTT module config reply to a request the app sent.
	private func mqttReply(from num: Int64, requestID: UInt32, passkey: Data?) throws -> MeshPacket {
		MeshPackets.noteAdminRequestSent(to: num, packetId: requestID, expecting: .moduleConfig(.mqttConfig))
		var admin = AdminMessage()
		if let passkey {
			admin.sessionPasskey = passkey
		}
		var moduleConfig = ModuleConfig()
		moduleConfig.mqtt = ModuleConfig.MQTTConfig()
		admin.getModuleConfigResponse = moduleConfig
		var packet = MeshPacket()
		packet.from = UInt32(num)
		packet.to = UInt32(Self.myNum)
		packet.decoded.portnum = .adminApp
		packet.decoded.payload = try admin.serializedData()
		packet.decoded.requestID = requestID
		if num != Self.myNum {
			// As the radio hands over a reply it decrypted with the node's key.
			packet.pkiEncrypted = true
			packet.publicKey = Self.nodeKey
		}
		return packet
	}

	@Test func moduleConfigReplyStoresItsPasskey() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x5E5501
		try seedNode(num: num, in: container)

		await mesh.adminAppPacket(
			packet: try mqttReply(from: num, requestID: 0x5E5501, passkey: Data([0xC1, 0xC2])),
			connectedNodeNum: Self.myNum
		)

		let node = try fetchNode(num: num, in: ModelContext(container))
		#expect(node.mqttConfig != nil)
		#expect(node.sessionPasskey == Data([0xC1, 0xC2]))
		#expect(node.hasLiveAdminSession)
	}

	@Test func nothingWithoutAPasskeyErasesTheStoredOne() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x5E5502
		try seedNode(num: num, in: container)
		await mesh.adminAppPacket(
			packet: try mqttReply(from: num, requestID: 0x5E5502, passkey: Data([0xD1])),
			connectedNodeNum: Self.myNum
		)

		// A later reply with no passkey, the copy kept after a save, and a local download.
		await mesh.adminAppPacket(
			packet: try mqttReply(from: num, requestID: 0x5E5503, passkey: nil),
			connectedNodeNum: Self.myNum
		)
		await mesh.upsertMqttModuleConfigPacket(config: ModuleConfig.MQTTConfig(), nodeNum: num)
		await mesh.upsertRtttlConfigPacket(ringtone: "a:d=4,o=5,b=100:c", nodeNum: num)
		var config = Config()
		config.lora = Config.LoRaConfig()
		await mesh.localConfig(config: config, nodeNum: num, nodeLongName: "Remote")

		let node = try fetchNode(num: num, in: ModelContext(container))
		#expect(node.sessionPasskey == Data([0xD1]))
	}

	@Test func aSaveAfterLoadingModuleConfigCarriesThePasskey() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x5E5504
		try seedNode(num: Self.myNum, in: container)
		try seedNode(num: num, in: container)
		await mesh.adminAppPacket(
			packet: try mqttReply(from: num, requestID: 0x5E5504, passkey: Data([0xE1, 0xE2, 0xE3])),
			connectedNodeNum: Self.myNum
		)

		let connection = SessionPasskeyMockConnection()
		let manager = AccessoryManager(transports: [])
		// The init takes over the shared MQTT delegate; hand it back to the app's manager.
		MqttClientProxyManager.shared.delegate = AccessoryManager.shared
		let device = Device(
			id: UUID(),
			name: "Test Radio",
			transportType: .ble,
			identifier: "session-passkey-test",
			connectionState: .connected,
			num: Self.myNum
		)
		manager.activeConnection = (device: device, connection: connection)
		manager.activeDeviceNum = Self.myNum
		manager.isConnected = true

		let context = ModelContext(container)
		let fromUser = try #require(try fetchNode(num: Self.myNum, in: context).user)
		let toUser = try #require(try fetchNode(num: num, in: context).user)
		_ = try await manager.saveMQTTConfig(config: ModuleConfig.MQTTConfig(), fromUser: fromUser, toUser: toUser)

		// The mesh loaded more module config before the next save, and the save's own copy ran.
		await mesh.adminAppPacket(
			packet: try mqttReply(from: num, requestID: 0x5E5505, passkey: nil),
			connectedNodeNum: Self.myNum
		)
		await mesh.upsertMqttModuleConfigPacket(config: ModuleConfig.MQTTConfig(), nodeNum: num)
		let laterContext = ModelContext(container)
		let laterFromUser = try #require(try fetchNode(num: Self.myNum, in: laterContext).user)
		let laterToUser = try #require(try fetchNode(num: num, in: laterContext).user)
		_ = try await manager.saveMQTTConfig(config: ModuleConfig.MQTTConfig(), fromUser: laterFromUser, toUser: laterToUser)

		#expect(await connection.sentPasskeys == [Data([0xE1, 0xE2, 0xE3]), Data([0xE1, 0xE2, 0xE3])])
	}
}

@Suite("Remote admin replies and saves", .serialized)
@MainActor
struct RemoteAdminReplyStorageTests {

	private static let myNum: Int64 = 0x0C0DE5
	/// The key every seeded node is known by; remote replies arrive sealed with it.
	private static let nodeKey = Data(repeating: 0x5A, count: 32)

	private func freshMesh() throws -> (MeshPackets, ModelContainer) {
		let container = try ModelContainer(
			for: Schema(MeshtasticSchema.allModels),
			configurations: ModelConfiguration(isStoredInMemoryOnly: true)
		)
		return (MeshPackets(modelContainer: container), container)
	}

	private func seedNode(num: Int64, in context: ModelContext, passkey: Data? = nil, expiration: Date? = nil) throws {
		let node = NodeInfoEntity()
		node.id = num
		node.num = num
		node.sessionPasskey = passkey
		node.sessionExpiration = expiration
		context.insert(node)
		let user = UserEntity()
		user.num = num
		user.userId = num.toHex()
		user.longName = "Node \(num.toHex())"
		user.shortName = "ND"
		user.publicKey = Self.nodeKey
		context.insert(user)
		node.user = user
		try context.save()
	}

	private func fetchNode(num: Int64, in context: ModelContext) throws -> NodeInfoEntity {
		try #require(context.fetch(
			FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == num })
		).first)
	}

	/// An admin reply addressed to the connected radio. With `expecting`, the request it answers
	/// is recorded first; the connected radio's own replies come over the internal transport.
	private func reply(
		from num: Int64,
		requestID: UInt32,
		admin: AdminMessage,
		expecting: MeshPackets.ExpectedAdminReply?
	) throws -> MeshPacket {
		if let expecting {
			MeshPackets.noteAdminRequestSent(to: num, packetId: requestID, expecting: expecting)
		}
		var packet = MeshPacket()
		packet.from = UInt32(num)
		packet.to = UInt32(Self.myNum)
		packet.decoded.portnum = .adminApp
		packet.decoded.payload = try admin.serializedData()
		packet.decoded.requestID = requestID
		if num == Self.myNum {
			packet.transportMechanism = .transportInternal
		} else {
			// As the radio hands over a reply it decrypted with the node's key.
			packet.pkiEncrypted = true
			packet.publicKey = Self.nodeKey
		}
		return packet
	}

	@Test func aRemoteRingtoneReplyIsStoredAsSent() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x5E5601
		try seedNode(num: num, in: ModelContext(container))
		let tune = "Tune:d=4,o=5,b=100:c,e,g"
		var admin = AdminMessage()
		admin.getRingtoneResponse = tune
		admin.sessionPasskey = Data([0x11, 0x12])

		await mesh.adminAppPacket(
			packet: try reply(from: num, requestID: 0x5E5601, admin: admin, expecting: .ringtone),
			connectedNodeNum: Self.myNum
		)

		let node = try fetchNode(num: num, in: ModelContext(container))
		#expect(node.rtttlConfig?.ringtone == tune)
		#expect(node.sessionPasskey == Data([0x11, 0x12]))
		#expect(node.hasLiveAdminSession)
	}

	@Test func theConnectedRadiosRingtoneReplyIsStoredAsSent() async throws {
		let (mesh, container) = try freshMesh()
		try seedNode(num: Self.myNum, in: ModelContext(container))
		let tune = "24:d=32,o=5,b=565:f6,p,f6,4p,p,f6,p,f6"
		var admin = AdminMessage()
		admin.getRingtoneResponse = tune

		await mesh.adminAppPacket(
			packet: try reply(from: Self.myNum, requestID: 0x5E5602, admin: admin, expecting: .ringtone),
			connectedNodeNum: Self.myNum
		)

		let node = try fetchNode(num: Self.myNum, in: ModelContext(container))
		#expect(node.rtttlConfig?.ringtone == tune)
	}

	nonisolated private static let cannedMessageTexts = [
		"Hi",
		"Café|Olé",
		"ok 👍|no",
		"Say \"hi\"|ok",
		"11: x|y",
		"a\\b|c",
		"Hi|Bye|Yes"
	]

	private func seedCannedMessages(num: Int64, in container: ModelContainer) throws {
		let context = ModelContext(container)
		try seedNode(num: num, in: context)
		let canned = CannedMessageConfigEntity()
		context.insert(canned)
		try fetchNode(num: num, in: context).cannedMessageConfig = canned
		try context.save()
	}

	@Test(arguments: cannedMessageTexts)
	func theConnectedRadiosCannedMessagesAreStoredAsSent(_ text: String) async throws {
		let (mesh, container) = try freshMesh()
		try seedCannedMessages(num: Self.myNum, in: container)
		var admin = AdminMessage()
		admin.getCannedMessageModuleMessagesResponse = text
		admin.sessionPasskey = Data([0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28])

		await mesh.adminAppPacket(
			packet: try reply(from: Self.myNum, requestID: 0x5E5610, admin: admin, expecting: .cannedMessages),
			connectedNodeNum: Self.myNum
		)

		let node = try fetchNode(num: Self.myNum, in: ModelContext(container))
		#expect(node.cannedMessageConfig?.messages == text)
	}

	@Test(arguments: cannedMessageTexts)
	func aRemoteNodesCannedMessagesAreStoredAsSent(_ text: String) async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x5E5611
		try seedCannedMessages(num: num, in: container)
		var admin = AdminMessage()
		admin.getCannedMessageModuleMessagesResponse = text
		admin.sessionPasskey = Data([0x31, 0x32])

		await mesh.adminAppPacket(
			packet: try reply(from: num, requestID: 0x5E5611, admin: admin, expecting: .cannedMessages),
			connectedNodeNum: Self.myNum
		)

		let node = try fetchNode(num: num, in: ModelContext(container))
		#expect(node.cannedMessageConfig?.messages == text)
	}

	@Test func anUnrequestedRemoteCannedMessagesReplyIsIgnored() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x5E5612
		try seedCannedMessages(num: num, in: container)
		var admin = AdminMessage()
		admin.getCannedMessageModuleMessagesResponse = "Injected|text"

		await mesh.adminAppPacket(
			packet: try reply(from: num, requestID: 0x5E5612, admin: admin, expecting: nil),
			connectedNodeNum: Self.myNum
		)

		let node = try fetchNode(num: num, in: ModelContext(container))
		#expect(node.cannedMessageConfig?.messages == nil)
	}

	@Test func anOversizedRingtoneIsCutToTheFirmwareLimit() async throws {
		let (mesh, container) = try freshMesh()
		try seedNode(num: Self.myNum, in: ModelContext(container))
		// 115 two-byte characters fill 230 bytes; the emoji after them does not fit.
		let fits = String(repeating: "é", count: 115)
		var admin = AdminMessage()
		admin.getRingtoneResponse = fits + "👍" + String(repeating: "c", count: 10_000)

		await mesh.adminAppPacket(
			packet: try reply(from: Self.myNum, requestID: 0x5E5613, admin: admin, expecting: .ringtone),
			connectedNodeNum: Self.myNum
		)

		let stored = try #require(try fetchNode(num: Self.myNum, in: ModelContext(container)).rtttlConfig?.ringtone)
		#expect(stored == fits)
		#expect(stored.utf8.count == 230)
	}

	@Test func ringtoneClampKeepsWholeCharacters() {
		let tune = "24:d=32,o=5,b=565:f6,p,f6"
		#expect(MeshPackets.clampedRingtone(tune) == tune)
		let exact = String(repeating: "a", count: 230)
		#expect(MeshPackets.clampedRingtone(exact) == exact)
		// A 4-byte emoji that would straddle the limit is dropped whole.
		let straddling = String(repeating: "a", count: 228) + "👍"
		#expect(MeshPackets.clampedRingtone(straddling) == String(repeating: "a", count: 228))
		#expect(MeshPackets.clampedRingtone("") == "")
	}

	@Test func aRemoteNeighborInfoReplyIsStored() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x5E5603
		try seedNode(num: num, in: ModelContext(container))
		var neighborInfo = ModuleConfig.NeighborInfoConfig()
		neighborInfo.enabled = true
		neighborInfo.updateInterval = 14_400
		neighborInfo.transmitOverLora = true
		var moduleConfig = ModuleConfig()
		moduleConfig.neighborInfo = neighborInfo
		var admin = AdminMessage()
		admin.getModuleConfigResponse = moduleConfig
		admin.sessionPasskey = Data([0x21, 0x22])

		await mesh.adminAppPacket(
			packet: try reply(from: num, requestID: 0x5E5603, admin: admin, expecting: .moduleConfig(.neighborinfoConfig)),
			connectedNodeNum: Self.myNum
		)

		let node = try fetchNode(num: num, in: ModelContext(container))
		let stored = try #require(node.neighborInfoConfig)
		#expect(stored.enabled)
		#expect(stored.updateInterval == 14_400)
		#expect(stored.transmitOverLora)
		#expect(node.sessionPasskey == Data([0x21, 0x22]))
		#expect(node.hasLiveAdminSession)
	}

	@Test func aRemotePaxCounterReplyIsStored() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x5E5604
		try seedNode(num: num, in: ModelContext(container))
		var pax = ModuleConfig.PaxcounterConfig()
		pax.enabled = true
		pax.paxcounterUpdateInterval = 900
		pax.wifiThreshold = -70
		pax.bleThreshold = -60
		var moduleConfig = ModuleConfig()
		moduleConfig.paxcounter = pax
		var admin = AdminMessage()
		admin.getModuleConfigResponse = moduleConfig
		admin.sessionPasskey = Data([0x31, 0x32])

		await mesh.adminAppPacket(
			packet: try reply(from: num, requestID: 0x5E5604, admin: admin, expecting: .moduleConfig(.paxcounterConfig)),
			connectedNodeNum: Self.myNum
		)

		let node = try fetchNode(num: num, in: ModelContext(container))
		let stored = try #require(node.paxCounterConfig)
		#expect(stored.enabled)
		#expect(stored.updateInterval == 900)
		#expect(stored.wifiThreshold == -70)
		#expect(stored.bleThreshold == -60)
		#expect(node.sessionPasskey == Data([0x31, 0x32]))
		#expect(node.hasLiveAdminSession)
	}

	/// The save screens keep their own copy of what they sent through `MeshPackets.shared`, so
	/// this one runs on the shared store.
	@Test func savesDoNotRestartAnExpiredSession() async throws {
		let num: Int64 = 0x5E5605
		let myNum = Self.myNum
		let context = PersistenceController.shared.context
		for stale in try context.fetch(FetchDescriptor<NodeInfoEntity>(
			predicate: #Predicate { $0.num == num || $0.num == myNum }
		)) {
			context.delete(stale)
		}
		for stale in try context.fetch(FetchDescriptor<UserEntity>(
			predicate: #Predicate { $0.num == num || $0.num == myNum }
		)) {
			context.delete(stale)
		}
		try context.save()
		let expiredAt = Date().addingTimeInterval(-3600)
		try seedNode(num: Self.myNum, in: context)
		try seedNode(num: num, in: context, passkey: Data([0x41, 0x42, 0x43]), expiration: expiredAt)
		MeshPackets.recreateShared()

		let connection = SessionPasskeyMockConnection()
		let manager = AccessoryManager(transports: [])
		// The init takes over the shared MQTT delegate; hand it back to the app's manager.
		MqttClientProxyManager.shared.delegate = AccessoryManager.shared
		let device = Device(
			id: UUID(),
			name: "Test Radio",
			transportType: .ble,
			identifier: "expired-session-save-test",
			connectionState: .connected,
			num: Self.myNum
		)
		manager.activeConnection = (device: device, connection: connection)
		manager.activeDeviceNum = Self.myNum
		manager.isConnected = true

		let fromUser = try #require(try fetchNode(num: Self.myNum, in: context).user)
		let toUser = try #require(try fetchNode(num: num, in: context).user)
		var lora = Config.LoRaConfig()
		lora.hopLimit = 5
		_ = try await manager.saveBluetoothConfig(config: Config.BluetoothConfig(), fromUser: fromUser, toUser: toUser)
		_ = try await manager.saveDisplayConfig(config: Config.DisplayConfig(), fromUser: fromUser, toUser: toUser)
		_ = try await manager.saveDeviceConfig(config: Config.DeviceConfig(), fromUser: fromUser, toUser: toUser)
		_ = try await manager.saveLoRaConfig(config: lora, fromUser: fromUser, toUser: toUser)

		// The saves went out with the stored passkey and their copies landed here...
		#expect(await connection.sentPasskeys == Array(repeating: Data([0x41, 0x42, 0x43]), count: 4))
		var node = try fetchNode(num: num, in: ModelContext(PersistenceController.shared.container))
		#expect(node.bluetoothConfig != nil)
		#expect(node.displayConfig != nil)
		#expect(node.deviceConfig != nil)
		#expect(node.loRaConfig?.hopLimit == 5)
		// ...but nothing from the node renewed the session, so it is still over.
		#expect(abs((node.sessionExpiration ?? .distantFuture).timeIntervalSince(expiredAt)) < 1)
		#expect(!node.hasLiveAdminSession)

		// A reply from the node with a fresh passkey still starts a new one.
		var config = Config()
		config.lora = lora
		var admin = AdminMessage()
		admin.getConfigResponse = config
		admin.sessionPasskey = Data([0x51, 0x52, 0x53])
		await MeshPackets.shared.adminAppPacket(
			packet: try reply(from: num, requestID: 0x5E5605, admin: admin, expecting: .config(.loraConfig)),
			connectedNodeNum: Self.myNum
		)
		node = try fetchNode(num: num, in: ModelContext(PersistenceController.shared.container))
		#expect(node.sessionPasskey == Data([0x51, 0x52, 0x53]))
		#expect(node.hasLiveAdminSession)
	}
}
