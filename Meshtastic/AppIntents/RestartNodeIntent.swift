//
//  RestartNodeIntent.swift
//  Pangea
//
//  Created by Benjamin Faershtein on 8/24/24.
//

import Foundation
import AppIntents

struct RestartNodeIntent: AppIntent {
	static let title: LocalizedStringResource = "Restart"
	// Changes the radio or its settings, so not from a locked phone.
	static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

	static let description: IntentDescription = "Restart to the node you are connected to"

	func perform() async throws -> some IntentResult {

		if !(await AccessoryManager.shared.isConnected) {
			throw AppIntentErrors.AppIntentError.notConnected
		}
		// Safely unwrap the connectedNode using if let
		let context = await MainActor.run { PersistenceController.shared.context }
		if let connectedPeripheralNum = await AccessoryManager.shared.activeDeviceNum,
		   let connectedNode = getNodeInfo(id: connectedPeripheralNum, context: context),
		   let fromUser = connectedNode.user,
		   let toUser = connectedNode.user {

			// Attempt to send shutdown, throw an error if it fails
			do {
				try await AccessoryManager.shared.sendReboot(fromUser: fromUser, toUser: toUser)
			} catch {
				throw AppIntentErrors.AppIntentError.message("Failed to restart")
			}
		} else {
			throw AppIntentErrors.AppIntentError.message("Failed to retrieve connected node or required data")
		}
		return .result()
	}
}
