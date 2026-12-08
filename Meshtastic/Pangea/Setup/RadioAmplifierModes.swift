//
//  RadioAmplifierModes.swift
//  Pangea
//
//  Remembers each radio's receive amplifier (FEM LNA) mode, so writing its LoRa
//  settings doesn't change it.
//

import Foundation
import MeshtasticProtobufs

/// The receive amplifier mode each radio last reported, by node number. The app's stored LoRa
/// settings don't hold it, and no screen offers it, so every LoRa write built from them or from
/// a channel link would send the default, Off, and turn a fitted amplifier off. Kept outside the
/// database so a radio switch doesn't lose it; Forget and Clear App Data remove it.
enum RadioAmplifierModes {

	static let defaultsKey = "pangeaAmplifierModes"
	/// Reports arrive on the packet actor while other code reads and writes on the main actor.
	private static let lock = NSLock()

	/// What the radio last reported, or nil when it hasn't been heard from.
	static func mode(for num: Int64, defaults: UserDefaults = .standard) -> Config.LoRaConfig.FEM_LNA_Mode? {
		guard let raw = defaults.dictionary(forKey: defaultsKey)?[String(num)] as? Int else { return nil }
		return Config.LoRaConfig.FEM_LNA_Mode(rawValue: raw)
	}

	static func remember(_ mode: Config.LoRaConfig.FEM_LNA_Mode, for num: Int64, defaults: UserDefaults = .standard) {
		lock.withLock {
			var all = defaults.dictionary(forKey: defaultsKey) ?? [:]
			all[String(num)] = mode.rawValue
			defaults.set(all, forKey: defaultsKey)
		}
	}

	/// `config` with the radio's own amplifier mode when it's known, and as it is otherwise.
	static func keepingRadioMode(_ config: Config.LoRaConfig, for num: Int64, defaults: UserDefaults = .standard) -> Config.LoRaConfig {
		guard let mode = mode(for: num, defaults: defaults) else { return config }
		var kept = config
		kept.femLnaMode = mode
		return kept
	}

	static func forgetAll(defaults: UserDefaults = .standard) {
		lock.withLock {
			defaults.removeObject(forKey: defaultsKey)
		}
	}
}
