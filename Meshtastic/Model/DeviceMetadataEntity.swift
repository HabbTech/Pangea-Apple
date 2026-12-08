//
//  DeviceMetadataEntity.swift
//  Meshtastic
//
//  SwiftData model for device metadata.
//

import Foundation
import SwiftData
import MeshtasticProtobufs

@Model
final class DeviceMetadataEntity {
	var canShutdown: Bool = false
	var deviceStateVersion: Int32 = 0
	var excludedModules: Int32 = 0
	var firmwareVersion: String?
	var hasBluetooth: Bool = false
	var hasEthernet: Bool = false
	var hasWifi: Bool = false
	/// Whether this firmware build includes XEdDSA packet signature verification.
	/// Read-only capability: gates the Packet Authenticity policy selector in Security config.
	var hasXeddsa: Bool = false
	var hwModel: String?
	var positionFlags: Int32 = 0
	var role: Int32 = 0
	var time: Date?

	var metadataNode: NodeInfoEntity?

	init() {}

	func update(from metadata: DeviceMetadata) {
		time = Date()
		deviceStateVersion = Int32(truncatingIfNeeded: metadata.deviceStateVersion)
		canShutdown = metadata.canShutdown
		hasWifi = metadata.hasWifi_p
		hasBluetooth = metadata.hasBluetooth_p
		hasEthernet = metadata.hasEthernet_p
		hasXeddsa = metadata.hasXeddsa_p
		role = Int32(metadata.role.rawValue)
		positionFlags = Int32(truncatingIfNeeded: metadata.positionFlags)
		excludedModules = Int32(truncatingIfNeeded: metadata.excludedModules)

		firmwareVersion = Self.displayVersion(metadata.firmwareVersion)
	}

	/// The release part of a firmware version, "2.7.24" from "2.7.24.b246bcd": everything
	/// before the last dot, or the first six characters when there is no dot. Any string is
	/// safe here, since the radio's metadata can arrive from other nodes on the mesh.
	static func displayVersion(_ raw: String) -> String {
		if let lastDot = raw.lastIndex(of: ".") {
			return String(raw[..<lastDot])
		}
		return String(raw.prefix(6))
	}
}
