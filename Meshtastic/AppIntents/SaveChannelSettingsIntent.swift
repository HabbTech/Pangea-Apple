//
//  SaveChannelSettingsIntent.swift
//  Pangea
//
//  Created by Benjamin Faershtein on 10/6/24.
//

import Foundation
import AppIntents
import MeshtasticProtobufs

// Define the AppIntent for saving channel settings from a URL
struct SaveChannelSettingsIntent: AppIntent {
	// Define a title and description for the intent
	static let title: LocalizedStringResource = "Save Channel Settings"
	// Changes the radio or its settings, so not from a locked phone.
	static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
	static let description: IntentDescription = "Takes a Pangea channel URL and saves the channel settings."

	// Define the input for the intent (the channel URL)
	@Parameter(title: "Channel URL", description: "The URL for the channel settings")
	var channelUrl: URL

	// Define the function that performs the main logic
	func perform() async throws -> some IntentResult {
		// Ensure the BLE Manager is connected
		if !(await AccessoryManager.shared.isConnected) {
			throw AppIntentErrors.AppIntentError.notConnected
		}

		let channelLink: MeshtasticChannelURL
		do {
			channelLink = try MeshtasticChannelURL.parse(channelUrl.absoluteString)
		} catch let error as MeshtasticChannelURL.ParseError {
			throw AppIntentErrors.AppIntentError.message(error.localizedDescription)
		}
		// Require explicit confirmation before mutating radio state, mirroring the in-app
		// QR/URL flow (SaveChannelQRCode) and the destructive intents (ShutDownNodeIntent /
		// FactoryResetNodeIntent). Without this, an untrusted Shortcut could silently replace
		// the radio's channel list, PSKs, and LoRa config in the background.
		// requestConfirmation throws if the user declines; let that cancellation propagate
		// unchanged rather than mislabeling it as a save failure.
		// The add path only sends channels; the replace path also rewrites LoRa config and
		// reboots the radio. Describe each case accurately so the prompt matches the mutation.
		let question = channelLink.addChannels
			? String(localized: "This will add channels to your connected Pangea radio. Your LoRa settings will not change. Continue?")
			: String(localized: "This will REPLACE the channels and LoRa settings on your connected Pangea radio. Continue?")
		// Pangea: a replace lists the same LoRa warnings as the in-app sheet, so a crafted link
		// can't silence or overheat the radio behind a plain "Continue?".
		let warnings = channelLink.addChannels ? [] : await Self.loraWarnings(for: channelLink.channelSet)
		let dialog = ([question] + warnings).joined(separator: "\n\n")
		try await requestConfirmation(result: .result(dialog: "\(dialog)"))
		do {
			try await AccessoryManager.shared.saveChannelSet(
				channelSet: channelLink.channelSet,
				addChannels: channelLink.addChannels
			)
		} catch {
			throw AppIntentErrors.AppIntentError.message("Failed to save the channel settings.")
		}
		return .result()
	}

	/// What `SaveChannelQRCode` warns about in the link's LoRa settings, against the connected
	/// radio's as the app has them stored.
	@MainActor
	private static func loraWarnings(for channelSet: ChannelSet) -> [String] {
		guard channelSet.hasLoraConfig else { return [] }
		let context = PersistenceController.shared.context
		let current = AccessoryManager.shared.activeDeviceNum
			.flatMap { getNodeInfo(id: $0, context: context)?.loRaConfig }
			.map(SaveChannelQRCode.radioLoRaConfig) ?? SaveChannelQRCode.defaultLoRaConfig()
		return SaveChannelQRCode.loraWarnings(current: current, incoming: channelSet.loraConfig)
	}
}
