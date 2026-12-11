//
//  MqttInputLimitTests.swift
//  MeshtasticTests
//
//  Broker messages are untrusted and decoded on the main thread, and the phone should only
//  talk to a broker when the radio asks it to carry MQTT.
//

import Testing
import Foundation
import SwiftData
@testable import Meshtastic
import MeshtasticProtobufs

@Suite("MQTT input limits")
@MainActor
struct MqttInputLimitTests {

	private func varint(_ value: Int) -> [UInt8] {
		var value = value
		var out: [UInt8] = []
		repeat {
			var byte = UInt8(value & 0x7F)
			value >>= 7
			if value > 0 { byte |= 0x80 }
			out.append(byte)
		} while value > 0
		return out
	}

	private func field(_ tag: Int, _ body: [UInt8]) -> [UInt8] {
		varint(tag << 3 | 2) + varint(body.count) + body
	}

	/// A ServiceEnvelope whose packet repeats its `decoded` payload `count` times, each with
	/// one unknown field, the shape that used to take quadratic time to decode.
	private func repeatedDecodedEnvelope(count: Int) -> Data {
		let occurrence = field(4, field(99, [UInt8](repeating: 0x41, count: 32)))
		var packet: [UInt8] = []
		packet.reserveCapacity(occurrence.count * count)
		for _ in 0..<count { packet += occurrence }
		return Data(field(1, packet))
	}

	@Test func realEnvelopesAreWithinTheLimit() throws {
		var envelope = ServiceEnvelope()
		envelope.channelID = "LongFast"
		envelope.gatewayID = "!aabbccdd"
		var packet = MeshPacket()
		var data = DataMessage()
		data.payload = Data(repeating: 0x61, count: 233)
		packet.decoded = data
		envelope.packet = packet
		let bytes = try envelope.serializedData()
		#expect(MqttForwardFilter.isWithinSizeLimit(bytes.count))
	}

	@Test func oversizedMessagesAreRefused() {
		#expect(MqttForwardFilter.isWithinSizeLimit(MqttForwardFilter.maxPayloadBytes))
		#expect(!MqttForwardFilter.isWithinSizeLimit(MqttForwardFilter.maxPayloadBytes + 1))
		#expect(!MqttForwardFilter.isWithinSizeLimit(2_000_000))
	}

	@Test func repeatedPayloadFieldsDecodeInLinearTime() throws {
		// About 1.1 MB. Before the generated code was rebuilt this took over a second in a
		// release build and far longer in a debug one.
		let bytes = repeatedDecodedEnvelope(count: 32_000)
		let start = Date()
		_ = try ServiceEnvelope(serializedBytes: bytes)
		#expect(Date().timeIntervalSince(start) < 1.0)
	}

	@Test func onlyARadioThatUsesThePhoneForMqttConnects() {
		let context = TestContainerProvider.shared.mainContext
		let node = NodeInfoEntity()
		context.insert(node)
		#expect(!MqttClientProxyManager.usesClientProxy(node))

		let mqtt = MQTTConfigEntity()
		node.mqttConfig = mqtt
		mqtt.enabled = true
		mqtt.proxyToClientEnabled = false
		#expect(!MqttClientProxyManager.usesClientProxy(node))

		mqtt.enabled = false
		mqtt.proxyToClientEnabled = true
		#expect(!MqttClientProxyManager.usesClientProxy(node))

		mqtt.enabled = true
		mqtt.proxyToClientEnabled = true
		#expect(MqttClientProxyManager.usesClientProxy(node))
		context.delete(node)
	}
}
