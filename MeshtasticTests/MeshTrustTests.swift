//
//  MeshTrustTests.swift
//  MeshtasticTests
//
//  What a packet off the mesh is allowed to change. The `from` on a channel packet is not
//  authenticated and packet ids travel in the clear, so each test sends the forged packet and
//  checks it changes nothing, then sends the real one and checks it still works.
//

import Testing
import Foundation
import SwiftData
import MeshtasticProtobufs
@testable import Meshtastic

/// An in-memory store per test, so the rows one test seeds never meet another's.
@MainActor
private func freshMesh() throws -> (MeshPackets, ModelContainer) {
	let container = try ModelContainer(
		for: Schema(MeshtasticSchema.allModels),
		configurations: ModelConfiguration(isStoredInMemoryOnly: true)
	)
	return (MeshPackets(modelContainer: container), container)
}

@MainActor
@discardableResult
private func seedNode(
	num: Int64,
	longName: String,
	shortName: String,
	publicKey: Data? = nil,
	in container: ModelContainer
) throws -> NodeInfoEntity {
	let context = ModelContext(container)
	let node = NodeInfoEntity()
	node.id = num
	node.num = num
	context.insert(node)
	let user = UserEntity()
	user.num = num
	user.userId = num.toHex()
	user.longName = longName
	user.shortName = shortName
	if let publicKey {
		user.publicKey = publicKey
		user.pkiEncrypted = true
	}
	context.insert(user)
	node.user = user
	try context.save()
	return node
}

@MainActor
private func fetchNode(_ num: Int64, in container: ModelContainer) throws -> NodeInfoEntity? {
	try ModelContext(container).fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == num })).first
}

// MARK: - Admin responses

@Suite("Admin responses only from nodes we asked", .serialized)
@MainActor
struct AdminResponseTrustTests {

	private static let myNum: Int64 = 0x0A11_0001
	/// The key the remote nodes below are known by, and seal their replies with.
	private static let remoteKey = Data(repeating: 0x5A, count: 32)

	private func securityResponse(passkey: Data) -> AdminMessage {
		var admin = AdminMessage()
		admin.sessionPasskey = passkey
		var security = Config.SecurityConfig()
		security.adminKey = [Data(repeating: 0x41, count: 32)]
		var config = Config()
		config.security = security
		admin.getConfigResponse = config
		return admin
	}

	private func metadataResponse(passkey: Data) -> AdminMessage {
		var admin = AdminMessage()
		admin.sessionPasskey = passkey
		var metadata = DeviceMetadata()
		metadata.firmwareVersion = "2.7.15.b246bcd"
		admin.getDeviceMetadataResponse = metadata
		return admin
	}

	private func packet(from: Int64, to: Int64 = AdminResponseTrustTests.myNum, requestID: UInt32, message: AdminMessage, sealedWith key: Data? = AdminResponseTrustTests.remoteKey) throws -> MeshPacket {
		var packet = MeshPacket()
		packet.from = UInt32(from)
		packet.to = UInt32(to)
		packet.decoded.portnum = .adminApp
		packet.decoded.payload = try message.serializedData()
		packet.decoded.requestID = requestID
		// A remote reply arrives the way the radio hands over a PKI packet: marked, with the
		// sender's key. The connected radio's own replies are made on it and carry neither.
		if from != Self.myNum, let key {
			packet.pkiEncrypted = true
			packet.publicKey = key
		}
		return packet
	}

	@Test func unsolicitedConfigResponseIsNotStored() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0A11_1001
		try seedNode(num: num, longName: "Remote", shortName: "RM", publicKey: Self.remoteKey, in: container)

		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: 0x0A11_1001, message: securityResponse(passkey: Data([0x78]))),
			connectedNodeNum: Self.myNum
		)

		let node = try #require(try fetchNode(num, in: container))
		#expect(node.securityConfig == nil)
		#expect(node.sessionPasskey == nil)
		#expect(!node.hasBeenAdministered)
	}

	@Test func unsolicitedMetadataResponseDoesNotCreateANode() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0A11_1002

		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: 0x0A11_1002, message: metadataResponse(passkey: Data([0x01, 0x02]))),
			connectedNodeNum: Self.myNum
		)

		#expect(try fetchNode(num, in: container) == nil)
	}

	@Test func responseToOurRequestIsStored() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0A11_1003
		try seedNode(num: num, longName: "Remote", shortName: "RM", publicKey: Self.remoteKey, in: container)
		let requestId: UInt32 = 0x0A11_1003
		MeshPackets.noteAdminRequestSent(to: num, packetId: requestId, expecting: .deviceMetadata)

		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: requestId, message: metadataResponse(passkey: Data([0xAB, 0xCD]))),
			connectedNodeNum: Self.myNum
		)

		let node = try #require(try fetchNode(num, in: container))
		#expect(node.metadata?.firmwareVersion == "2.7.15")
		#expect(node.sessionPasskey == Data([0xAB, 0xCD]))
		#expect(node.hasBeenAdministered)
	}

	@Test func ourRequestIdFromAnotherNodeIsNotStored() async throws {
		let (mesh, container) = try freshMesh()
		let asked: Int64 = 0x0A11_1004
		let other: Int64 = 0x0A11_1005
		try seedNode(num: other, longName: "Other", shortName: "OT", publicKey: Self.remoteKey, in: container)
		let requestId: UInt32 = 0x0A11_1004
		MeshPackets.noteAdminRequestSent(to: asked, packetId: requestId, expecting: .config(.securityConfig))

		await mesh.adminAppPacket(
			packet: try packet(from: other, requestID: requestId, message: securityResponse(passkey: Data([0x01]))),
			connectedNodeNum: Self.myNum
		)

		let node = try #require(try fetchNode(other, in: container))
		#expect(node.securityConfig == nil)
		#expect(node.sessionPasskey == nil)
	}

	@Test func responseAddressedToAnotherNodeIsNotStored() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0A11_1006
		try seedNode(num: num, longName: "Remote", shortName: "RM", publicKey: Self.remoteKey, in: container)
		let requestId: UInt32 = 0x0A11_1006
		MeshPackets.noteAdminRequestSent(to: num, packetId: requestId, expecting: .config(.securityConfig))

		await mesh.adminAppPacket(
			packet: try packet(from: num, to: 0x0A11_9999, requestID: requestId, message: securityResponse(passkey: Data([0x01]))),
			connectedNodeNum: Self.myNum
		)

		#expect(try fetchNode(num, in: container)?.securityConfig == nil)
	}

	@Test func connectedRadioResponseIsStored() async throws {
		// The radio answers the app's local admin requests itself; those must keep working.
		let (mesh, container) = try freshMesh()
		try seedNode(num: Self.myNum, longName: "Mine", shortName: "MY", in: container)
		MeshPackets.noteAdminRequestSent(to: Self.myNum, packetId: 0x0A11_1007, expecting: .deviceMetadata)

		await mesh.adminAppPacket(
			packet: try packet(from: Self.myNum, requestID: 0x0A11_1007, message: metadataResponse(passkey: Data())),
			connectedNodeNum: Self.myNum
		)

		#expect(try fetchNode(Self.myNum, in: container)?.metadata?.firmwareVersion == "2.7.15")
	}

	@Test func oldRequestsExpire() {
		let num: Int64 = 0x0A11_1008
		let requestId: UInt32 = 0x0A11_1008
		let longAgo = Date().addingTimeInterval(-(MeshPackets.sentAdminRequestLifetime + 60))
		MeshPackets.noteAdminRequestSent(to: num, packetId: requestId, expecting: .deviceMetadata, at: longAgo)
		#expect(!MeshPackets.adminRequestWasSent(to: num, packetId: requestId))
	}

	@Test func requestIdZeroNeverMatches() {
		MeshPackets.noteAdminRequestSent(to: 0x0A11_1009, packetId: 0, expecting: .deviceMetadata)
		#expect(!MeshPackets.adminRequestWasSent(to: 0x0A11_1009, packetId: 0))
	}

	@Test func gateTakesRecordedRequestsOnly() {
		let remote: Int64 = 0x0A11_100A
		var reply = MeshPacket()
		reply.from = UInt32(remote)
		reply.to = UInt32(Self.myNum)
		reply.decoded.requestID = 0x0A11_100A
		reply.pkiEncrypted = true
		reply.publicKey = Self.remoteKey
		let metadata = metadataResponse(passkey: Data())
		#expect(!MeshPackets.acceptsAdminResponse(reply, reply: metadata, connectedNodeNum: Self.myNum, storedPublicKey: Self.remoteKey))
		MeshPackets.noteAdminRequestSent(to: remote, packetId: 0x0A11_100A, expecting: .deviceMetadata)
		#expect(MeshPackets.acceptsAdminResponse(reply, reply: metadata, connectedNodeNum: Self.myNum, storedPublicKey: Self.remoteKey))

		var local = MeshPacket()
		local.from = UInt32(Self.myNum)
		local.to = UInt32(Self.myNum)
		local.decoded.requestID = 0x0A11_1012
		#expect(!MeshPackets.acceptsAdminResponse(local, reply: metadata, connectedNodeNum: Self.myNum, storedPublicKey: nil))
		MeshPackets.noteAdminRequestSent(to: Self.myNum, packetId: 0x0A11_1012, expecting: .deviceMetadata)
		#expect(MeshPackets.acceptsAdminResponse(local, reply: metadata, connectedNodeNum: Self.myNum, storedPublicKey: nil))
	}

	@Test func aRemoteReplyMustBeSealedWithTheStoredKey() {
		// Someone with the channel key hears our request id and races the real reply.
		let remote: Int64 = 0x0A11_1013
		let requestId: UInt32 = 0x0A11_1013
		let metadata = metadataResponse(passkey: Data([0x66]))
		MeshPackets.noteAdminRequestSent(to: remote, packetId: requestId, expecting: .deviceMetadata)
		var forged = MeshPacket()
		forged.from = UInt32(remote)
		forged.to = UInt32(Self.myNum)
		forged.decoded.requestID = requestId

		// Sent on the channel, so the radio did not decrypt it with any node's key.
		#expect(!MeshPackets.acceptsAdminResponse(forged, reply: metadata, connectedNodeNum: Self.myNum, storedPublicKey: Self.remoteKey))
		// Sealed by someone else's key.
		forged.pkiEncrypted = true
		forged.publicKey = Data(repeating: 0xE7, count: 32)
		#expect(!MeshPackets.acceptsAdminResponse(forged, reply: metadata, connectedNodeNum: Self.myNum, storedPublicKey: Self.remoteKey))
		// We hold no key for the node, so nothing can be checked.
		forged.publicKey = Self.remoteKey
		#expect(!MeshPackets.acceptsAdminResponse(forged, reply: metadata, connectedNodeNum: Self.myNum, storedPublicKey: nil))
		#expect(!MeshPackets.acceptsAdminResponse(forged, reply: metadata, connectedNodeNum: Self.myNum, storedPublicKey: Data()))
		// Off MQTT, where whoever published it set those fields.
		forged.viaMqtt = true
		#expect(!MeshPackets.acceptsAdminResponse(forged, reply: metadata, connectedNodeNum: Self.myNum, storedPublicKey: Self.remoteKey))

		// None of those used up the request: the real reply still lands.
		var real = forged
		real.viaMqtt = false
		#expect(MeshPackets.acceptsAdminResponse(real, reply: metadata, connectedNodeNum: Self.myNum, storedPublicKey: Self.remoteKey))
	}

	@Test func anUnsealedReplyToOurRequestIsNotStored() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0A11_1014
		try seedNode(num: num, longName: "Remote", shortName: "RM", publicKey: Self.remoteKey, in: container)
		let requestId: UInt32 = 0x0A11_1014
		MeshPackets.noteAdminRequestSent(to: num, packetId: requestId, expecting: .config(.securityConfig))

		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: requestId, message: securityResponse(passkey: Data([0x66])), sealedWith: nil),
			connectedNodeNum: Self.myNum
		)
		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: requestId, message: securityResponse(passkey: Data([0x67])), sealedWith: Data(repeating: 0xE7, count: 32)),
			connectedNodeNum: Self.myNum
		)

		var node = try #require(try fetchNode(num, in: container))
		#expect(node.securityConfig == nil)
		#expect(node.sessionPasskey == nil)
		#expect(!node.hasBeenAdministered)

		// The real reply, sealed with the node's key, is still taken.
		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: requestId, message: securityResponse(passkey: Data([0xAB]))),
			connectedNodeNum: Self.myNum
		)
		node = try #require(try fetchNode(num, in: container))
		#expect(node.securityConfig != nil)
		#expect(node.sessionPasskey == Data([0xAB]))
	}

	@Test func aReplyFromANodeWithNoStoredKeyIsNotStored() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0A11_1015
		try seedNode(num: num, longName: "Remote", shortName: "RM", in: container)
		let requestId: UInt32 = 0x0A11_1015
		MeshPackets.noteAdminRequestSent(to: num, packetId: requestId, expecting: .deviceMetadata)

		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: requestId, message: metadataResponse(passkey: Data([0x66]))),
			connectedNodeNum: Self.myNum
		)

		let node = try #require(try fetchNode(num, in: container))
		#expect(node.metadata == nil)
		#expect(node.sessionPasskey == nil)
	}

	@Test func ourNumberWithNoRecordedRequestIsNotTaken() async throws {
		// A packet off the mesh carrying our radio's number, on firmware that leaves the
		// transport unset, so it looks made on the radio. It answers nothing the app asked.
		let (mesh, container) = try freshMesh()
		try seedNode(num: Self.myNum, longName: "Mine", shortName: "MY", in: container)

		await mesh.adminAppPacket(
			packet: try packet(from: Self.myNum, requestID: 0x0A11_1016, message: securityResponse(passkey: Data([0x66]))),
			connectedNodeNum: Self.myNum
		)

		#expect(try fetchNode(Self.myNum, in: container)?.securityConfig == nil)
	}

	@Test func localConfigDownloadIsNotGated() async throws {
		// want_config arrives as FromRadio.config frames, not admin messages, and needs no request.
		let (mesh, container) = try freshMesh()
		try seedNode(num: Self.myNum, longName: "Mine", shortName: "MY", in: container)
		var config = Config()
		config.lora = Config.LoRaConfig()
		config.lora.hopLimit = 4

		await mesh.localConfig(config: config, nodeNum: Self.myNum, nodeLongName: "Mine")

		#expect(try fetchNode(Self.myNum, in: container)?.loRaConfig?.hopLimit == 4)
	}

	@Test func aRequestIsAnsweredOnce() async throws {
		// Someone who heard our request id sends their own "reply" after the real one.
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0A11_100B
		try seedNode(num: num, longName: "Remote", shortName: "RM", publicKey: Self.remoteKey, in: container)
		let requestId: UInt32 = 0x0A11_100B
		MeshPackets.noteAdminRequestSent(to: num, packetId: requestId, expecting: .deviceMetadata)

		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: requestId, message: metadataResponse(passkey: Data([0xAB]))),
			connectedNodeNum: Self.myNum
		)
		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: requestId, message: securityResponse(passkey: Data([0x66]))),
			connectedNodeNum: Self.myNum
		)

		let node = try #require(try fetchNode(num, in: container))
		#expect(node.metadata?.firmwareVersion == "2.7.15")
		#expect(node.sessionPasskey == Data([0xAB]))
		#expect(node.securityConfig == nil)
		#expect(!MeshPackets.adminRequestWasSent(to: num, packetId: requestId))
	}

	@Test func ourNumberHeardOverTheAirIsNotOurRadio() {
		// Even with the id of a request the app did send the radio.
		MeshPackets.noteAdminRequestSent(to: Self.myNum, packetId: 0x0A11_1017, expecting: .deviceMetadata)
		var overLoRa = MeshPacket()
		overLoRa.from = UInt32(Self.myNum)
		overLoRa.to = UInt32(Self.myNum)
		overLoRa.decoded.requestID = 0x0A11_1017
		overLoRa.transportMechanism = .transportLora
		#expect(!MeshPackets.acceptsAdminResponse(overLoRa, reply: metadataResponse(passkey: Data()), connectedNodeNum: Self.myNum, storedPublicKey: nil))

		var overMqtt = overLoRa
		overMqtt.transportMechanism = .transportInternal
		overMqtt.viaMqtt = true
		#expect(!MeshPackets.acceptsAdminResponse(overMqtt, reply: metadataResponse(passkey: Data()), connectedNodeNum: Self.myNum, storedPublicKey: nil))
	}

	/// A manager whose sends are recorded the way the app records them.
	private func recordingManager() -> AccessoryManager {
		let manager = AccessoryManager(transports: [])
		// The init takes over the shared MQTT delegate; hand it back to the app's manager.
		MqttClientProxyManager.shared.delegate = AccessoryManager.shared
		manager.activeDeviceNum = Self.myNum
		return manager
	}

	private func adminSend(to destination: Int64, id: UInt32, _ message: AdminMessage) throws -> ToRadio {
		var packet = MeshPacket()
		packet.to = UInt32(destination)
		packet.id = id
		packet.decoded.portnum = .adminApp
		packet.decoded.payload = try message.serializedData()
		var toRadio = ToRadio()
		toRadio.packet = packet
		return toRadio
	}

	private func loraResponse(hopLimit: UInt32, passkey: Data) -> AdminMessage {
		var admin = AdminMessage()
		admin.sessionPasskey = passkey
		var lora = Config.LoRaConfig()
		lora.hopLimit = hopLimit
		var config = Config()
		config.lora = lora
		admin.getConfigResponse = config
		return admin
	}

	@Test func requestsToTheConnectedRadioAreRecorded() throws {
		let manager = recordingManager()
		let remote: Int64 = 0x0A11_100C

		var getLora = AdminMessage()
		getLora.getConfigRequest = .loraConfig
		var setLora = AdminMessage()
		var lora = Config()
		lora.lora = Config.LoRaConfig()
		setLora.setConfig = lora
		var reboot = AdminMessage()
		reboot.rebootSeconds = 5

		manager.noteSentAdminRequest(try adminSend(to: Self.myNum, id: 0x0A11_100C, getLora))
		#expect(MeshPackets.adminRequestWasSent(to: Self.myNum, packetId: 0x0A11_100C))
		manager.noteSentAdminRequest(try adminSend(to: remote, id: 0x0A11_100D, getLora))
		#expect(MeshPackets.adminRequestWasSent(to: remote, packetId: 0x0A11_100D))
		// A set or reboot only gets a routing ack, so it leaves no record open.
		manager.noteSentAdminRequest(try adminSend(to: remote, id: 0x0A11_100E, setLora))
		#expect(!MeshPackets.adminRequestWasSent(to: remote, packetId: 0x0A11_100E))
		manager.noteSentAdminRequest(try adminSend(to: remote, id: 0x0A11_100F, reboot))
		#expect(!MeshPackets.adminRequestWasSent(to: remote, packetId: 0x0A11_100F))
		// An empty payload is not a request either.
		manager.noteSentAdminRequest(try adminSend(to: remote, id: 0x0A11_1010, AdminMessage()))
		#expect(!MeshPackets.adminRequestWasSent(to: remote, packetId: 0x0A11_1010))
	}

	@Test func aSetRequestsIdCannotCarryAForgedSecurityConfig() async throws {
		// Someone hears the id of a remote settings save and answers it with their admin key.
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0A11_1011
		try seedNode(num: num, longName: "Remote", shortName: "RM", publicKey: Self.remoteKey, in: container)
		let context = ModelContext(container)
		let seeded = try #require(try context.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == num })).first)
		seeded.sessionPasskey = Data([0x5E, 0x55])
		try context.save()
		let manager = recordingManager()
		var setLora = AdminMessage()
		var lora = Config()
		lora.lora = Config.LoRaConfig()
		setLora.setConfig = lora
		let requestId: UInt32 = 0x0A11_1011
		manager.noteSentAdminRequest(try adminSend(to: num, id: requestId, setLora))

		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: requestId, message: securityResponse(passkey: Data([0x66]))),
			connectedNodeNum: Self.myNum
		)

		let stored = try #require(try fetchNode(num, in: container))
		#expect(stored.securityConfig == nil)
		#expect(stored.sessionPasskey == Data([0x5E, 0x55]))
		#expect(!stored.hasBeenAdministered)
	}

	@Test func aReplyOfTheWrongKindIsDroppedAndLeavesTheRequestOpen() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0A11_1012
		try seedNode(num: num, longName: "Remote", shortName: "RM", publicKey: Self.remoteKey, in: container)
		let manager = recordingManager()
		var getLora = AdminMessage()
		getLora.getConfigRequest = .loraConfig
		let requestId: UInt32 = 0x0A11_1012
		manager.noteSentAdminRequest(try adminSend(to: num, id: requestId, getLora))

		// A security config answering a lora request is not the reply it asked for.
		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: requestId, message: securityResponse(passkey: Data([0x66]))),
			connectedNodeNum: Self.myNum
		)
		var stored = try #require(try fetchNode(num, in: container))
		#expect(stored.securityConfig == nil)
		#expect(stored.sessionPasskey == nil)
		#expect(MeshPackets.adminRequestWasSent(to: num, packetId: requestId))

		// The real lora reply still lands and closes the request.
		await mesh.adminAppPacket(
			packet: try packet(from: num, requestID: requestId, message: loraResponse(hopLimit: 5, passkey: Data([0xAB]))),
			connectedNodeNum: Self.myNum
		)
		stored = try #require(try fetchNode(num, in: container))
		#expect(stored.loRaConfig?.hopLimit == 5)
		#expect(stored.sessionPasskey == Data([0xAB]))
		#expect(!MeshPackets.adminRequestWasSent(to: num, packetId: requestId))
	}

	@Test func expectedRepliesMatchOnlyTheirOwnKind() throws {
		var getSecurity = AdminMessage()
		getSecurity.getConfigRequest = .securityConfig
		let security = try #require(MeshPackets.ExpectedAdminReply(request: getSecurity))
		#expect(security.isAnswered(by: securityResponse(passkey: Data())))
		#expect(!security.isAnswered(by: loraResponse(hopLimit: 3, passkey: Data())))
		#expect(!security.isAnswered(by: metadataResponse(passkey: Data())))

		var getTelemetry = AdminMessage()
		getTelemetry.getModuleConfigRequest = .telemetryConfig
		var telemetryReply = AdminMessage()
		var telemetry = ModuleConfig()
		telemetry.telemetry = ModuleConfig.TelemetryConfig()
		telemetryReply.getModuleConfigResponse = telemetry
		var mqttReply = AdminMessage()
		var mqtt = ModuleConfig()
		mqtt.mqtt = ModuleConfig.MQTTConfig()
		mqttReply.getModuleConfigResponse = mqtt
		let telemetryExpected = try #require(MeshPackets.ExpectedAdminReply(request: getTelemetry))
		#expect(telemetryExpected.isAnswered(by: telemetryReply))
		#expect(!telemetryExpected.isAnswered(by: mqttReply))

		// Channels are asked for by number (index + 1).
		var getChannel = AdminMessage()
		getChannel.getChannelRequest = 2
		var channelReply = AdminMessage()
		var channel = Channel()
		channel.index = 1
		channelReply.getChannelResponse = channel
		let channelExpected = try #require(MeshPackets.ExpectedAdminReply(request: getChannel))
		#expect(channelExpected.isAnswered(by: channelReply))
		channel.index = 2
		channelReply.getChannelResponse = channel
		#expect(!channelExpected.isAnswered(by: channelReply))

		var setOwner = AdminMessage()
		setOwner.setOwner = User()
		#expect(MeshPackets.ExpectedAdminReply(request: setOwner) == nil)
		var commit = AdminMessage()
		commit.commitEditSettings = true
		#expect(MeshPackets.ExpectedAdminReply(request: commit) == nil)
		var getZeroChannel = AdminMessage()
		getZeroChannel.getChannelRequest = 0
		#expect(MeshPackets.ExpectedAdminReply(request: getZeroChannel) == nil)
	}
}

// MARK: - NODEINFO identity

@Suite("NODEINFO without the stored key cannot rename a node", .serialized)
@MainActor
struct NodeInfoIdentityTests {

	private let aliceKey = Data(repeating: 0x11, count: 32)

	private func userPacket(from num: Int64, longName: String, shortName: String, publicKey: Data = Data()) throws -> MeshPacket {
		var user = User()
		user.id = num.toHex()
		user.longName = longName
		user.shortName = shortName
		user.publicKey = publicKey
		var packet = MeshPacket()
		packet.from = UInt32(num)
		packet.to = Constants.maximumNodeNum
		packet.decoded.portnum = .nodeinfoApp
		packet.decoded.payload = try user.serializedData()
		return packet
	}

	/// A User that also decodes as a NodeInfo with num 0, the names "Bob"/"BOB" and favorite set.
	private func confusionPacket(from num: Int64) -> MeshPacket {
		var bytes: [UInt8] = [0x0A, 0x09]
		bytes += Array("!a1b2c3d4".utf8)
		bytes += [0x12, 0x0A, 0x12, 0x03]
		bytes += Array("Bob".utf8)
		bytes += [0x1A, 0x03]
		bytes += Array("BOB".utf8)
		bytes += [0x50, 0x01]
		var packet = MeshPacket()
		packet.from = UInt32(num)
		packet.to = Constants.maximumNodeNum
		packet.decoded.portnum = .nodeinfoApp
		packet.decoded.payload = Data(bytes)
		return packet
	}

	@Test func keylessNodeInfoKeepsAKeyedNodesNames() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0B11_0001
		try seedNode(num: num, longName: "Alice", shortName: "AL", publicKey: aliceKey, in: container)

		await mesh.upsertNodeInfoPacket(packet: try userPacket(from: num, longName: "Bob", shortName: "BOB"))
		await mesh.flushDebouncedSaves()

		let user = try #require(try fetchNode(num, in: container)?.user)
		#expect(user.longName == "Alice")
		#expect(user.shortName == "AL")
		#expect(user.publicKey == aliceKey)
	}

	@Test func differentKeyKeepsNamesAndRaisesTheMismatch() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0B11_0002
		try seedNode(num: num, longName: "Alice", shortName: "AL", publicKey: aliceKey, in: container)

		await mesh.upsertNodeInfoPacket(packet: try userPacket(from: num, longName: "Bob", shortName: "BOB", publicKey: Data(repeating: 0x22, count: 32)))
		await mesh.flushDebouncedSaves()

		let user = try #require(try fetchNode(num, in: container)?.user)
		#expect(user.longName == "Alice")
		#expect(user.publicKey == aliceKey)
		#expect(user.keyMatch == false)
	}

	/// The key is public, so a matching key is not proof the packet came from Alice: anyone who has
	/// heard her NODEINFO can send this one. The radio name follows it, as it does on the radio itself.
	@Test func nodeInfoCarryingTheStoredKeyChangesTheRadioName() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0B11_0003
		try seedNode(num: num, longName: "Alice", shortName: "AL", publicKey: aliceKey, in: container)

		await mesh.upsertNodeInfoPacket(packet: try userPacket(from: num, longName: "Alice Smith", shortName: "AS", publicKey: aliceKey))
		await mesh.flushDebouncedSaves()

		let user = try #require(try fetchNode(num, in: container)?.user)
		#expect(user.longName == "Alice Smith")
		#expect(user.shortName == "AS")
		#expect(user.keyMatch)
	}

	/// What Pangea shows for a saved contact comes from their nickname or Pangea card first, and
	/// NODEINFO never writes either, so a replayed key can't rename them in Pangea's lists.
	@Test func nodeInfoCannotChangeASavedContactsNicknameOrCard() async throws {
		let (mesh, container) = try freshMesh()
		let withNickname: Int64 = 0x0B11_0009
		let withCard: Int64 = 0x0B11_000A
		try seedNode(num: withNickname, longName: "Alice", shortName: "AL", publicKey: aliceKey, in: container)
		try seedNode(num: withCard, longName: "Bear Radio", shortName: "BR", publicKey: Data(repeating: 0x33, count: 32), in: container)
		let store = ProfileStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
		store.setContact(true, for: withNickname, radioName: "Alice")
		store.setNickname("Mum", for: withNickname)
		store.setContact(true, for: withCard, radioName: "Bear Radio")
		store.receivedCard(ProfileCard(displayName: "Bear", emoji: "🐻", color: 2, photoVersion: 0), from: withCard, channel: nil)

		await mesh.upsertNodeInfoPacket(packet: try userPacket(from: withNickname, longName: "Bank Support", shortName: "BNK", publicKey: aliceKey))
		await mesh.upsertNodeInfoPacket(packet: try userPacket(from: withCard, longName: "Bank Support", shortName: "BNK", publicKey: Data(repeating: 0x33, count: 32)))
		await mesh.flushDebouncedSaves()

		let first = try #require(try fetchNode(withNickname, in: container)?.user)
		let second = try #require(try fetchNode(withCard, in: container)?.user)
		#expect(store.name(for: first) == "Mum")
		#expect(store.name(for: second) == "Bear")
		#expect(store.profile(withNickname)?.nickname == "Mum")
		#expect(store.profile(withCard)?.card?.displayName == "Bear")
	}

	@Test func nodeWithoutAKeyStillRenamesAndLearnsItsKey() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0B11_0004
		try seedNode(num: num, longName: "Meshtastic 0004", shortName: "0004", in: container)

		await mesh.upsertNodeInfoPacket(packet: try userPacket(from: num, longName: "Carol", shortName: "CA", publicKey: aliceKey))
		await mesh.flushDebouncedSaves()

		let user = try #require(try fetchNode(num, in: container)?.user)
		#expect(user.longName == "Carol")
		#expect(user.publicKey == aliceKey)
	}

	@Test func nodeWithoutAKeyStillRenamesFromAKeylessNodeInfo() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0B11_0005
		try seedNode(num: num, longName: "Meshtastic 0005", shortName: "0005", in: container)

		await mesh.upsertNodeInfoPacket(packet: try userPacket(from: num, longName: "Dave", shortName: "DV"))
		await mesh.flushDebouncedSaves()

		#expect(try fetchNode(num, in: container)?.user?.longName == "Dave")
	}

	@Test func crossTypedPayloadCannotZeroTheNumberOrFavorite() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0B11_0006
		try seedNode(num: num, longName: "Alice", shortName: "AL", publicKey: aliceKey, in: container)

		await mesh.upsertNodeInfoPacket(packet: confusionPacket(from: num))
		await mesh.flushDebouncedSaves()

		let node = try #require(try fetchNode(num, in: container))
		#expect(node.favorite == false)
		#expect(node.user?.num == num)
		#expect(node.user?.userId == num.toHex())
		#expect(node.user?.longName == "Alice")
	}

	@Test func crossTypedPayloadOnAnUnkeyedNodeKeepsItsNumber() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0B11_0007
		try seedNode(num: num, longName: "Meshtastic 0007", shortName: "0007", in: container)

		await mesh.upsertNodeInfoPacket(packet: confusionPacket(from: num))
		await mesh.flushDebouncedSaves()

		let node = try #require(try fetchNode(num, in: container))
		#expect(node.favorite == false)
		#expect(node.user?.num == num)
		#expect(node.user?.userId == num.toHex())
	}

	@Test func newNodeIsNotFavoritedByItsPayload() async throws {
		let (mesh, container) = try freshMesh()
		let num: Int64 = 0x0B11_0008
		var nodeInfo = NodeInfo()
		nodeInfo.num = UInt32(num)
		nodeInfo.isFavorite = true
		var packet = MeshPacket()
		packet.from = UInt32(num)
		packet.decoded.portnum = .nodeinfoApp
		packet.decoded.payload = try nodeInfo.serializedData()

		await mesh.upsertNodeInfoPacket(packet: packet)
		await mesh.flushDebouncedSaves()

		#expect(try fetchNode(num, in: container)?.favorite == false)
	}
}

// MARK: - Direct messages without encryption

@Suite("Unencrypted DMs from keyed contacts are marked", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct UnconfirmedDirectMessageTests {

	private static let myNum: Int64 = 0x0C11_0001
	private static let aliceNum: Int64 = 0x0C11_0002
	private let aliceKey = Data(repeating: 0x33, count: 32)

	private func seedConversation(aliceHasKey: Bool, in container: ModelContainer) throws {
		try seedNode(num: Self.myNum, longName: "Me", shortName: "ME", in: container)
		try seedNode(num: Self.aliceNum, longName: "Alice", shortName: "AL", publicKey: aliceHasKey ? aliceKey : nil, in: container)
	}

	private func dm(id: UInt32, text: String, pkiEncrypted: Bool, publicKey: Data = Data(), to: Int64 = UnconfirmedDirectMessageTests.myNum) -> MeshPacket {
		var packet = MeshPacket()
		packet.id = id
		packet.from = UInt32(Self.aliceNum)
		packet.to = UInt32(to)
		packet.decoded.portnum = .textMessageApp
		packet.decoded.payload = Data(text.utf8)
		packet.pkiEncrypted = pkiEncrypted
		packet.publicKey = publicKey
		return packet
	}

	private func fetchMessage(_ id: Int64, in container: ModelContainer) throws -> MessageEntity? {
		try ModelContext(container).fetch(FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.messageId == id })).first
	}

	private func makeMesh(in container: ModelContainer, recorder: NotificationRecorder) async -> MeshPackets {
		let mesh = MeshPackets(modelContainer: container)
		await mesh.replaceNotificationScheduler { @MainActor @Sendable notifications in
			recorder.record(notifications)
		}
		return mesh
	}

	@Test func unencryptedDMFromAKeyedContactIsKeptAndMarked() async throws {
		let (_, container) = try freshMesh()
		try seedConversation(aliceHasKey: true, in: container)
		let recorder = NotificationRecorder()
		let mesh = await makeMesh(in: container, recorder: recorder)

		await mesh.textMessageAppPacket(
			packet: dm(id: 0x0C11_1001, text: "hi it's me, new number", pkiEncrypted: false),
			wantRangeTestPackets: false,
			connectedNode: Self.myNum,
			appState: nil
		)

		let message = try #require(try fetchMessage(0x0C11_1001, in: container))
		#expect(message.unconfirmedSender)
		#expect(message.pkiEncrypted == false)
		#expect(message.fromUser?.num == Self.aliceNum)

		await recorder.waitForNextNotification()
		let notification = try #require(recorder.notifications.first)
		#expect(notification.title == "Unverified message")
		#expect(!notification.title.contains("Alice"))
		#expect(notification.content.contains("Claims to be Alice"))
		#expect(notification.content.contains("hi it's me, new number"))
		#if os(iOS)
		#expect(notification.senderIntent == nil)
		#endif
	}

	@Test func encryptedDMFromAKeyedContactIsNotMarked() async throws {
		let (_, container) = try freshMesh()
		try seedConversation(aliceHasKey: true, in: container)
		let recorder = NotificationRecorder()
		let mesh = await makeMesh(in: container, recorder: recorder)

		await mesh.textMessageAppPacket(
			packet: dm(id: 0x0C11_1002, text: "hello", pkiEncrypted: true, publicKey: aliceKey),
			wantRangeTestPackets: false,
			connectedNode: Self.myNum,
			appState: nil
		)

		let message = try #require(try fetchMessage(0x0C11_1002, in: container))
		#expect(!message.unconfirmedSender)
		#expect(message.pkiEncrypted)

		await recorder.waitForNextNotification()
		#expect(recorder.notifications.first?.title == "Alice")
	}

	@Test func unencryptedDMFromAContactWithoutAKeyIsNotMarked() async throws {
		let (_, container) = try freshMesh()
		try seedConversation(aliceHasKey: false, in: container)
		let recorder = NotificationRecorder()
		let mesh = await makeMesh(in: container, recorder: recorder)

		await mesh.textMessageAppPacket(
			packet: dm(id: 0x0C11_1003, text: "hello", pkiEncrypted: false),
			wantRangeTestPackets: false,
			connectedNode: Self.myNum,
			appState: nil
		)

		#expect(try fetchMessage(0x0C11_1003, in: container)?.unconfirmedSender == false)
		await recorder.waitForNextNotification()
		#expect(recorder.notifications.first?.title == "Alice")
	}

	@Test func channelMessageFromAKeyedContactIsNotMarked() {
		var packet = dm(id: 0x0C11_1004, text: "hello all", pkiEncrypted: false, to: Int64(Constants.maximumNodeNum))
		packet.channel = 0
		#expect(!MeshPackets.isUnconfirmedDirectMessage(packet: packet, senderKey: aliceKey, connectedNode: Self.myNum, isBroadcast: true))
	}

	@Test func ruleNeedsAHeldKeyAndAMissingEncryption() {
		let plain = dm(id: 1, text: "x", pkiEncrypted: false)
		let sealed = dm(id: 2, text: "x", pkiEncrypted: true, publicKey: aliceKey)
		#expect(MeshPackets.isUnconfirmedDirectMessage(packet: plain, senderKey: aliceKey, connectedNode: Self.myNum, isBroadcast: false))
		#expect(!MeshPackets.isUnconfirmedDirectMessage(packet: sealed, senderKey: aliceKey, connectedNode: Self.myNum, isBroadcast: false))
		#expect(!MeshPackets.isUnconfirmedDirectMessage(packet: plain, senderKey: nil, connectedNode: Self.myNum, isBroadcast: false))
		#expect(!MeshPackets.isUnconfirmedDirectMessage(packet: plain, senderKey: Data(), connectedNode: Self.myNum, isBroadcast: false))
		// Not addressed to us.
		#expect(!MeshPackets.isUnconfirmedDirectMessage(packet: plain, senderKey: aliceKey, connectedNode: 0x0C11_0099, isBroadcast: false))
	}
}

// MARK: - Delivery receipts

@Suite("Delivery receipts only from the recipient or our radio", .serialized)
@MainActor
struct DeliveryReceiptTrustTests {

	private static let myNum: Int64 = 0x0D11_0001
	private static let bobNum: Int64 = 0x0D11_0002
	private static let eveNum: Int64 = 0x0D11_0003

	/// Seeds a DM we sent to Bob.
	private func seedSentMessage(id: Int64, in container: ModelContainer) throws {
		try seedNode(num: Self.myNum, longName: "Me", shortName: "ME", in: container)
		try seedNode(num: Self.bobNum, longName: "Bob", shortName: "BO", publicKey: Data(repeating: 0x44, count: 32), in: container)
		let context = ModelContext(container)
		let myNum = Self.myNum
		let bobNum = Self.bobNum
		let me = try #require(try context.fetch(FetchDescriptor<UserEntity>(predicate: #Predicate { $0.num == myNum })).first)
		let bob = try #require(try context.fetch(FetchDescriptor<UserEntity>(predicate: #Predicate { $0.num == bobNum })).first)
		let message = MessageEntity()
		context.insert(message)
		message.messageId = id
		message.messagePayload = "are you there?"
		message.fromUser = me
		message.toUser = bob
		message.pkiEncrypted = true
		try context.save()
	}

	private func routing(from: Int64, to: Int64 = DeliveryReceiptTrustTests.myNum, requestID: Int64, error: Routing.Error = .none) throws -> MeshPacket {
		var routing = Routing()
		routing.errorReason = error
		var packet = MeshPacket()
		packet.from = UInt32(from)
		packet.to = UInt32(to)
		packet.decoded.portnum = .routingApp
		packet.decoded.requestID = UInt32(requestID)
		packet.decoded.payload = try routing.serializedData()
		return packet
	}

	private func fetchMessage(_ id: Int64, in container: ModelContainer) throws -> MessageEntity? {
		try ModelContext(container).fetch(FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.messageId == id })).first
	}

	@Test func ackFromAThirdNodeIsIgnored() async throws {
		let (mesh, container) = try freshMesh()
		let id: Int64 = 0x0D11_1001
		try seedSentMessage(id: id, in: container)

		await mesh.routingPacket(packet: try routing(from: Self.eveNum, requestID: id), connectedNodeNum: Self.myNum)
		await mesh.flushDebouncedSaves()

		let message = try #require(try fetchMessage(id, in: container))
		#expect(!message.realACK)
		#expect(!message.receivedACK)
	}

	@Test func errorFromAThirdNodeIsIgnored() async throws {
		let (mesh, container) = try freshMesh()
		let id: Int64 = 0x0D11_1002
		try seedSentMessage(id: id, in: container)

		await mesh.routingPacket(packet: try routing(from: Self.eveNum, requestID: id, error: .maxRetransmit), connectedNodeNum: Self.myNum)
		await mesh.flushDebouncedSaves()

		#expect(try fetchMessage(id, in: container)?.ackError == 0)
	}

	@Test func ackFromTheRecipientMarksDelivered() async throws {
		let (mesh, container) = try freshMesh()
		let id: Int64 = 0x0D11_1003
		try seedSentMessage(id: id, in: container)

		await mesh.routingPacket(packet: try routing(from: Self.bobNum, requestID: id), connectedNodeNum: Self.myNum)
		await mesh.flushDebouncedSaves()

		let message = try #require(try fetchMessage(id, in: container))
		#expect(message.realACK)
		#expect(message.receivedACK)
	}

	@Test func radiosOwnAckMarksSentNotDelivered() async throws {
		let (mesh, container) = try freshMesh()
		let id: Int64 = 0x0D11_1004
		try seedSentMessage(id: id, in: container)

		await mesh.routingPacket(packet: try routing(from: Self.myNum, to: Self.myNum, requestID: id), connectedNodeNum: Self.myNum)
		await mesh.flushDebouncedSaves()

		let message = try #require(try fetchMessage(id, in: container))
		#expect(message.receivedACK)
		#expect(!message.realACK)
	}

	@Test func radiosOwnErrorIsStillShown() async throws {
		let (mesh, container) = try freshMesh()
		let id: Int64 = 0x0D11_1005
		try seedSentMessage(id: id, in: container)

		await mesh.routingPacket(packet: try routing(from: Self.myNum, to: Self.myNum, requestID: id, error: .maxRetransmit), connectedNodeNum: Self.myNum)
		await mesh.flushDebouncedSaves()

		#expect(try fetchMessage(id, in: container)?.ackError == Int32(Routing.Error.maxRetransmit.rawValue))
	}

	@Test func ruleTakesRecipientAndRadioOnly() throws {
		let fromBob = try routing(from: Self.bobNum, requestID: 1)
		let fromRadio = try routing(from: Self.myNum, to: Self.myNum, requestID: 1)
		let fromEve = try routing(from: Self.eveNum, requestID: 1)
		#expect(MeshPackets.routingMayUpdateDirectMessage(fromBob, recipient: Self.bobNum, connectedNodeNum: Self.myNum))
		#expect(MeshPackets.routingMayUpdateDirectMessage(fromRadio, recipient: Self.bobNum, connectedNodeNum: Self.myNum))
		#expect(!MeshPackets.routingMayUpdateDirectMessage(fromEve, recipient: Self.bobNum, connectedNodeNum: Self.myNum))
	}

	@Test func ourNumberHeardOverTheAirCannotChangeDelivery() async throws {
		// Someone sends a "failed" error under our radio's number; the radio marks it as heard.
		let (mesh, container) = try freshMesh()
		let id: Int64 = 0x0D11_1006
		try seedSentMessage(id: id, in: container)

		var overLoRa = try routing(from: Self.myNum, to: Self.myNum, requestID: id, error: .maxRetransmit)
		overLoRa.transportMechanism = .transportLora
		var overMqtt = try routing(from: Self.myNum, to: Self.myNum, requestID: id, error: .maxRetransmit)
		overMqtt.viaMqtt = true
		#expect(!MeshPackets.routingMayUpdateDirectMessage(overLoRa, recipient: Self.bobNum, connectedNodeNum: Self.myNum))
		#expect(!MeshPackets.routingMayUpdateDirectMessage(overMqtt, recipient: Self.bobNum, connectedNodeNum: Self.myNum))

		await mesh.routingPacket(packet: overLoRa, connectedNodeNum: Self.myNum)
		await mesh.routingPacket(packet: overMqtt, connectedNodeNum: Self.myNum)
		await mesh.flushDebouncedSaves()
		let message = try #require(try fetchMessage(id, in: container))
		#expect(message.ackError == 0)
		#expect(!message.receivedACK)
	}
}

// MARK: - Trace routes we started

/// Stands in for the radio link; nothing sent is looked at.
private actor TraceRouteMockConnection: Connection {
	let type: TransportType = .ble
	var isConnected: Bool = true
	func send(_ data: ToRadio) async throws {}
	func connect() async throws -> AsyncStream<ConnectionEvent> {
		AsyncStream { $0.finish() }
	}
	func disconnect(withError: Error?, shouldReconnect: Bool) async throws {}
	func drainPendingPackets() async throws {}
	func startDrainPendingPackets() throws {}
	func appDidEnterBackground() {}
	func appDidBecomeActive() {}
}

@Suite("Trace route answers only from the node we traced", .serialized)
@MainActor
struct TraceRouteTrustTests {

	private static let myNum: Int64 = 0x0C11_0001

	/// Returns the container too: the manager's context doesn't keep it alive.
	private func makeManager() throws -> (AccessoryManager, ModelContainer) {
		let container = try ModelContainer(
			for: Schema(MeshtasticSchema.allModels),
			configurations: ModelConfiguration(isStoredInMemoryOnly: true)
		)
		let manager = AccessoryManager(transports: [])
		// The init takes over the shared MQTT delegate; hand it back to the app's manager.
		MqttClientProxyManager.shared.delegate = AccessoryManager.shared
		manager.context = container.mainContext
		let device = Device(id: UUID(), name: "Test Radio", transportType: .ble, identifier: "trace-route-test",
							connectionState: .connected, num: Self.myNum)
		manager.activeConnection = (device: device, connection: TraceRouteMockConnection())
		return (manager, container)
	}

	private func response(from: Int64, requestID: UInt32, via hop: UInt32) throws -> MeshPacket {
		var route = RouteDiscovery()
		route.route = [hop]
		var packet = MeshPacket()
		packet.from = UInt32(from)
		packet.to = UInt32(Self.myNum)
		packet.decoded.portnum = .tracerouteApp
		packet.decoded.requestID = requestID
		packet.decoded.payload = try route.serializedData()
		return packet
	}

	@Test func anotherNodeCannotAnswerOurTraceRoute() throws {
		let (manager, container) = try makeManager()
		defer { withExtendedLifetime(container) {} }
		let target = NodeInfoEntity()
		target.num = 0x0C11_0002
		manager.context.insert(target)
		let traceRoute = TraceRouteEntity()
		traceRoute.id = 0x0C11_0003
		traceRoute.sent = true
		traceRoute.node = target
		manager.context.insert(traceRoute)
		try manager.context.save()

		manager.handleTraceRouteApp(try response(from: 0x0C11_0009, requestID: 0x0C11_0003, via: 0x0C11_00AA))
		#expect(!traceRoute.response)
		#expect(traceRoute.hops.isEmpty)

		manager.handleTraceRouteApp(try response(from: target.num, requestID: 0x0C11_0003, via: 0x0C11_00BB))
		#expect(traceRoute.response)
		#expect(traceRoute.toNum == target.num)
		// Us, the one hop, and them.
		#expect(traceRoute.hops.count == 3)
	}
}

// MARK: - Signed message badge

@Suite("Signed message badge")
struct SignedMessageBadgeTests {

	@Test func voiceOverSaysSignedNotWhoSentIt() {
		// The shield means the message was signed with the sending node's key. The name shown
		// can still be changed by others nearby, so the label doesn't vouch for the sender.
		let label = MessageEntity.StatusBadge.verified.label
		#expect(label == String(localized: "Signed message"))
		#expect(!label.localizedCaseInsensitiveContains("sender"))
	}
}
