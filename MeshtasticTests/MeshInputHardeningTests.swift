//
//  MeshInputHardeningTests.swift
//  MeshtasticTests
//
//  Packets any node in range can send must never crash the app. Each test feeds the value
//  that used to trap and checks the ordinary value still works.
//

import Testing
import Foundation
import SwiftData
import MeshtasticProtobufs
@testable import Meshtastic

@Suite("Device metadata from the mesh")
struct DeviceMetadataHardeningTests {

	@Test @MainActor func emptyMetadataDoesNotCrash() {
		let entity = DeviceMetadataEntity()
		TestContainerProvider.shared.mainContext.insert(entity)
		entity.update(from: DeviceMetadata())
		#expect(entity.firmwareVersion == "")
		#expect(entity.deviceStateVersion == 0)
	}

	@Test @MainActor func oversizedStateVersionDoesNotCrash() {
		let entity = DeviceMetadataEntity()
		TestContainerProvider.shared.mainContext.insert(entity)
		var metadata = DeviceMetadata()
		metadata.firmwareVersion = "2.7.0"
		metadata.deviceStateVersion = UInt32.max
		entity.update(from: metadata)
		#expect(entity.deviceStateVersion == -1)
	}

	@Test func releaseVersionDropsTheBuildSuffix() {
		#expect(DeviceMetadataEntity.displayVersion("2.7.24.b246bcd") == "2.7.24")
		#expect(DeviceMetadataEntity.displayVersion("2.7") == "2")
	}

	@Test func versionsWithoutADotNeverReadPastTheEnd() {
		#expect(DeviceMetadataEntity.displayVersion("") == "")
		#expect(DeviceMetadataEntity.displayVersion("abc") == "abc")
		#expect(DeviceMetadataEntity.displayVersion("abcdef") == "abcdef")
		#expect(DeviceMetadataEntity.displayVersion("abcdefgh") == "abcdef")
		#expect(DeviceMetadataEntity.displayVersion(".") == "")
	}
}

@Suite("Store and forward from the mesh")
struct StoreAndForwardHardeningTests {

	@Test func storeForwardConfigWithHugeValuesDoesNotCrash() {
		var config = ModuleConfig.StoreForwardConfig()
		config.records = UInt32.max
		config.historyReturnMax = 0x8000_0000
		config.historyReturnWindow = 7200
		let entity = StoreForwardConfigEntity(config: config)
		#expect(entity.records == -1)
		#expect(entity.historyReturnMax == Int32.min)
		#expect(entity.historyReturnWindow == 7200)
		config.records = 100
		entity.update(with: config)
		#expect(entity.records == 100)
	}

	@Test @MainActor func routerHistoryWithAHugeLastRequestDoesNotCrash() async throws {
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let config = ModelConfiguration("StoreForward-\(UUID().uuidString)", schema: schema, isStoredInMemoryOnly: true, allowsSave: true)
		let container = try ModelContainer(for: schema, configurations: config)
		let manager = AccessoryManager(transports: [])
		// The init takes over the shared MQTT delegate; hand it back to the app's manager.
		MqttClientProxyManager.shared.delegate = AccessoryManager.shared
		manager.context = container.mainContext
		let routerNum: Int64 = 0x5AF0_0001
		let node = NodeInfoEntity()
		node.num = routerNum
		manager.context.insert(node)
		try manager.context.save()

		var message = StoreAndForward()
		message.rr = .routerHistory
		message.history.lastRequest = 0x8000_0000
		var packet = MeshPacket()
		packet.from = UInt32(routerNum)
		packet.decoded.portnum = .storeForwardApp
		packet.decoded.payload = try message.serializedData()

		manager.storeAndForwardPacket(packet: packet, connectedNodeNum: 1)
		#expect(node.storeForwardConfig?.lastRequest == Int32.max)

		// The Client History button sends the stored value back without trapping.
		let connection = StoreForwardMockConnection()
		manager.activeConnection = (device: Device(id: UUID(), name: "Test Radio", transportType: .ble, identifier: "sf-test", connectionState: .connected, num: 1), connection: connection)
		let me = UserEntity()
		me.num = 1
		let router = UserEntity()
		router.num = routerNum
		router.userNode = node
		manager.context.insert(me)
		manager.context.insert(router)
		try await manager.requestStoreAndForwardClientHistory(fromUser: me, toUser: router, channel: 0)
		let sent = try #require(await connection.storeAndForwardRequests.first)
		#expect(sent.history.lastRequest == UInt32(Int32.max))
	}

	@Test @MainActor func clientHistoryRequestSurvivesStoredNegatives() async throws {
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let config = ModelConfiguration("StoreForwardRequest-\(UUID().uuidString)", schema: schema, isStoredInMemoryOnly: true, allowsSave: true)
		let container = try ModelContainer(for: schema, configurations: config)
		let manager = AccessoryManager(transports: [])
		MqttClientProxyManager.shared.delegate = AccessoryManager.shared
		manager.context = container.mainContext
		let connection = StoreForwardMockConnection()
		manager.activeConnection = (device: Device(id: UUID(), name: "Test Radio", transportType: .ble, identifier: "sf-test", connectionState: .connected, num: 1), connection: connection)

		// A module config with a window of 2^32 - 1 seconds is stored as -1, and an older store may hold a
		// negative last request.
		let sfConfig = StoreForwardConfigEntity()
		sfConfig.historyReturnWindow = -1
		sfConfig.lastRequest = Int32.min
		let node = NodeInfoEntity()
		node.num = 0x5AF0_0002
		node.storeForwardConfig = sfConfig
		let me = UserEntity()
		me.num = 1
		let router = UserEntity()
		router.num = node.num
		router.userNode = node
		for model in [sfConfig, node, me, router] as [any PersistentModel] {
			manager.context.insert(model)
		}

		try await manager.requestStoreAndForwardClientHistory(fromUser: me, toUser: router, channel: 0)
		let sent = try #require(await connection.storeAndForwardRequests.first)
		#expect(sent.history.window == UInt32.max)
		#expect(sent.history.lastRequest == 0)

		// Ordinary values go out unchanged.
		sfConfig.historyReturnWindow = 7200
		sfConfig.lastRequest = 42
		try await manager.requestStoreAndForwardClientHistory(fromUser: me, toUser: router, channel: 0)
		let ordinary = try #require(await connection.storeAndForwardRequests.last)
		#expect(ordinary.history.window == 7200)
		#expect(ordinary.history.lastRequest == 42)
	}
}

/// Records the store and forward requests sent to the radio.
private actor StoreForwardMockConnection: Connection {
	let type: TransportType = .ble
	var isConnected: Bool = true
	private var sentPackets: [ToRadio] = []

	var storeAndForwardRequests: [StoreAndForward] {
		sentPackets.compactMap { toRadio in
			guard case let .packet(meshPacket) = toRadio.payloadVariant,
				  case let .decoded(dataMessage) = meshPacket.payloadVariant,
				  dataMessage.portnum == .storeForwardApp else { return nil }
			return try? StoreAndForward(serializedBytes: dataMessage.payload)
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

/// The shared codec is used from the main actor in the app, so these run there, one at a time.
@Suite("TAK fountain packets from the mesh", .serialized)
@MainActor
struct FountainHeaderHardeningTests {

	/// A full-size data block: "FTN", transfer id, seed, K, length, then 220 payload bytes.
	private func block(transferId: UInt32, k: UInt8) -> Data {
		var data = Data(FountainConstants.magic)
		data.append(contentsOf: [UInt8(transferId >> 16 & 0xFF), UInt8(transferId >> 8 & 0xFF), UInt8(transferId & 0xFF)])
		data.append(contentsOf: [0x00, 0x01, k, 0x01, 0x00])
		data.append(Data(repeating: 0, count: FountainConstants.blockSize))
		return data
	}

	@Test(arguments: [UInt8(0), UInt8(1)])
	func blocksClaimingFewerThanTwoSourceBlocksAreRejected(k: UInt8) {
		let codec = FountainCodec.shared
		#expect(codec.parseDataHeader(block(transferId: 0xF0_0000 | UInt32(k), k: k)) == nil)
		#expect(codec.handleIncomingPacket(block(transferId: 0xF0_0000 | UInt32(k), k: k), senderNodeId: 1) == nil)
	}

	@Test func twoBlockHeadersStillParse() throws {
		let header = try #require(FountainCodec.shared.parseDataHeader(block(transferId: 0xF0_0002, k: 2)))
		#expect(header.K == 2)
	}

	@Test func encodedTransfersStillRoundTrip() throws {
		let original = Data((0..<600).map { UInt8($0 & 0xFF) })
		let transferId: UInt32 = 0x0A_BCDE
		let packets = FountainCodec.shared.encode(data: original, transferId: transferId)
		var decoded: Data?
		for packet in packets {
			if let result = FountainCodec.shared.handleIncomingPacket(packet, senderNodeId: 2) {
				decoded = result.data
				break
			}
		}
		#expect(decoded == original)
	}

	@Test func payloadsTooLargeForOneTransferAreRefused() throws {
		let codec = FountainCodec.shared
		#expect(codec.encode(data: Data(count: FountainConstants.maxTransferSize + 1), transferId: 0x0B_0001).isEmpty)
		#expect(codec.encode(data: Data(count: 70_000), transferId: 0x0B_0002).isEmpty)

		// The largest that fits still encodes, with its size in the header.
		let packets = codec.encode(data: Data(count: FountainConstants.maxTransferSize), transferId: 0x0B_0003)
		let first = try #require(packets.first)
		let header = try #require(codec.parseDataHeader(first))
		#expect(header.K == UInt8.max)
		#expect(Int(header.totalLength) == FountainConstants.maxTransferSize)
	}
}
