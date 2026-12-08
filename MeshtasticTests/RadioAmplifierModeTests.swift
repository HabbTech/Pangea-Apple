//
//  RadioAmplifierModeTests.swift
//  MeshtasticTests
//
//  A radio's receive amplifier (FEM LNA) mode isn't in the app's LoRa settings, so every
//  LoRa write sent the default, Off. The app now remembers the mode each radio reports
//  and puts it back on every write.
//

import Foundation
import SwiftData
import Testing
@testable import Meshtastic
import MeshtasticProtobufs

@MainActor
@Suite("Receive amplifier mode", .serialized)
struct RadioAmplifierModeTests {

	/// Removes what a test remembered for `nums` from the app's own defaults, where the writes
	/// under test keep it.
	private func forget(_ nums: [Int64]) {
		let defaults = UserDefaults.standard
		var all = defaults.dictionary(forKey: RadioAmplifierModes.defaultsKey) ?? [:]
		for num in nums {
			all[String(num)] = nil
		}
		defaults.set(all, forKey: RadioAmplifierModes.defaultsKey)
	}

	private func makeManager(connection: MockChannelSetConnection, deviceNum: Int64) -> AccessoryManager {
		let manager = AccessoryManager(transports: [])
		// The init takes over the shared MQTT delegate; hand it back to the app's manager.
		MqttClientProxyManager.shared.delegate = AccessoryManager.shared
		let device = Device(
			id: UUID(),
			name: "Test Radio",
			transportType: .ble,
			identifier: "amplifier-mode-test-\(deviceNum)",
			connectionState: .connected,
			num: deviceNum
		)
		manager.activeConnection = (device: device, connection: connection)
		manager.activeDeviceNum = deviceNum
		return manager
	}

	/// Every LoRa config the radio was sent, in order.
	private func sentLoRaConfigs(_ connection: MockChannelSetConnection) async -> [Config.LoRaConfig] {
		await connection.sentPackets.compactMap { toRadio in
			guard case let .packet(meshPacket) = toRadio.payloadVariant,
				  case let .decoded(dataMessage) = meshPacket.payloadVariant,
				  let admin = try? AdminMessage(serializedBytes: dataMessage.payload),
				  case let .setConfig(config) = admin.payloadVariant,
				  case let .lora(lora) = config.payloadVariant else { return nil }
			return lora
		}
	}

	/// A Replace link as Apple clients make it: the amplifier mode left at the default, Off.
	private func replaceLink(amplifier: Config.LoRaConfig.FEM_LNA_Mode = .disabled) -> ChannelSet {
		var channelSet = ChannelSet()
		var settings = ChannelSettings()
		settings.name = "TestNet"
		channelSet.settings = [settings]
		var lora = Config.LoRaConfig()
		lora.usePreset = true
		lora.region = .us
		lora.modemPreset = .longFast
		lora.hopLimit = 3
		lora.txEnabled = true
		lora.femLnaMode = amplifier
		channelSet.loraConfig = lora
		return channelSet
	}

	@Test func eachRadiosReportIsRemembered() async {
		let first: Int64 = 0x0A3B_0001, second: Int64 = 0x0A3B_0002
		defer { forget([first, second]) }
		#expect(RadioAmplifierModes.mode(for: first) == nil)

		var lora = Config.LoRaConfig()
		lora.femLnaMode = .notPresent
		await MeshPackets.shared.upsertLoRaConfigPacket(config: lora, nodeNum: first)
		lora.femLnaMode = .enabled
		await MeshPackets.shared.upsertLoRaConfigPacket(config: lora, nodeNum: second)

		#expect(RadioAmplifierModes.mode(for: first) == .notPresent)
		#expect(RadioAmplifierModes.mode(for: second) == .enabled)

		// A later report replaces the earlier one.
		lora.femLnaMode = .disabled
		await MeshPackets.shared.upsertLoRaConfigPacket(config: lora, nodeNum: second)
		#expect(RadioAmplifierModes.mode(for: second) == .disabled)
	}

	@Test func replaceKeepsTheRadiosOwnMode() async throws {
		let deviceNum: Int64 = 0x0A3B_0003
		defer { forget([deviceNum]) }
		RadioAmplifierModes.remember(.enabled, for: deviceNum)

		for linkMode: Config.LoRaConfig.FEM_LNA_Mode in [.disabled, .notPresent] {
			let connection = MockChannelSetConnection()
			let manager = makeManager(connection: connection, deviceNum: deviceNum)
			try await manager.saveChannelSet(channelSet: replaceLink(amplifier: linkMode), addChannels: false)

			let sent = await sentLoRaConfigs(connection)
			#expect(sent.count == 1)
			#expect(sent.first?.femLnaMode == .enabled, "link said \(linkMode)")
			// The rest of the link's LoRa settings still go.
			#expect(sent.first?.region == .us)
		}
	}

	@Test func anUnknownModeKeepsTheLinksValue() async throws {
		let deviceNum: Int64 = 0x0A3B_0004
		forget([deviceNum])

		for linkMode: Config.LoRaConfig.FEM_LNA_Mode in [.disabled, .enabled] {
			let connection = MockChannelSetConnection()
			let manager = makeManager(connection: connection, deviceNum: deviceNum)
			try await manager.saveChannelSet(channelSet: replaceLink(amplifier: linkMode), addChannels: false)
			#expect(await sentLoRaConfigs(connection).map(\.femLnaMode) == [linkMode])
		}
	}

	@Test func theRegionWriteKeepsTheRadiosOwnMode() async throws {
		let deviceNum: Int64 = 0x0A3B_0005
		let context = PersistenceController.shared.context
		func removeNode() throws {
			for node in try context.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == deviceNum })) {
				context.delete(node)
			}
			for user in try context.fetch(FetchDescriptor<UserEntity>(predicate: #Predicate { $0.num == deviceNum })) {
				context.delete(user)
			}
			try context.save()
		}
		try removeNode()
		defer {
			try? removeNode()
			forget([deviceNum])
		}
		// A radio fresh out of the box: no region, settings as stored (no amplifier mode there).
		let node = NodeInfoEntity()
		node.id = deviceNum
		node.num = deviceNum
		context.insert(node)
		let user = UserEntity()
		user.num = deviceNum
		user.longName = "Test Radio"
		context.insert(user)
		node.user = user
		let stored = LoRaConfigEntity()
		context.insert(stored)
		stored.regionCode = 0
		stored.usePreset = true
		stored.hopLimit = 3
		stored.txEnabled = true
		node.loRaConfig = stored
		try context.save()
		RadioAmplifierModes.remember(.enabled, for: deviceNum)

		let connection = MockChannelSetConnection()
		let manager = makeManager(connection: connection, deviceNum: deviceNum)
		let rebooting = try await RadioAutoConfig.apply(name: "", region: .us, accessoryManager: manager)

		#expect(rebooting)
		let sent = await sentLoRaConfigs(connection)
		#expect(sent.count == 1)
		#expect(sent.first?.region == .us)
		#expect(sent.first?.femLnaMode == .enabled)
	}

	@Test func forgettingRemovesEveryRadiosMode() throws {
		let defaults = try #require(UserDefaults(suiteName: "RadioAmplifierModeTests"))
		defer { defaults.removePersistentDomain(forName: "RadioAmplifierModeTests") }
		RadioAmplifierModes.remember(.enabled, for: 1, defaults: defaults)
		RadioAmplifierModes.remember(.notPresent, for: 2, defaults: defaults)
		#expect(RadioAmplifierModes.mode(for: 1, defaults: defaults) == .enabled)

		RadioAmplifierModes.forgetAll(defaults: defaults)

		#expect(RadioAmplifierModes.mode(for: 1, defaults: defaults) == nil)
		#expect(RadioAmplifierModes.mode(for: 2, defaults: defaults) == nil)
		// Clear App Data removes it with the other per-radio settings.
		#expect(RadioPairing.localDefaultsKeys.contains(RadioAmplifierModes.defaultsKey))
	}
}
