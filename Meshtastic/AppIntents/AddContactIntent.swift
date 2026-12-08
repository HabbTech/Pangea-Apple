//
//  AddContactIntent.swift
//  Pangea
//
//  Created by Benjamin Faershtein on 5/13/25.
//

import AppIntents
import MeshtasticProtobufs

struct AddContactIntent: AppIntent {
	static let title: LocalizedStringResource = "Add Contact"
	// Changes the radio or its settings, so not from a locked phone.
	static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
	static let description: IntentDescription = "Takes a Pangea contact URL and saves it to the nodes database"

	@Parameter(title: "Contact URL", description: "The URL for the node to add")
	var contactUrl: URL

	// Define the function that performs the main logic
	func perform() async throws -> some IntentResult {
		// Ensure the BLE Manager is connected
		if !(await AccessoryManager.shared.isConnected) {
			throw AppIntentErrors.AppIntentError.notConnected
		}

		if ContactURLHandler.canHandle(contactUrl) {
			let parsed: MeshContactURL
			do {
				parsed = try MeshContactURL.parse(contactUrl.absoluteString)
			} catch {
				throw AppIntentErrors.AppIntentError.message("Failed to parse contact data: \(error.localizedDescription)")
			}
			// Confirm before adding a contact, mirroring the in-app
			// AddContactConfirmationView — an untrusted Shortcut should not be able to
			// silently inject a contact (and its public key) in the background.
			try await requestConfirmation(
				result: .result(dialog: "Add this Pangea contact to your nodes?")
			)
			// The link can't vouch for itself: its trust and ignore bits are dropped.
			guard let data = try? parsed.contact.withoutLinkTrustFlags.serializedData() else {
				throw AppIntentErrors.AppIntentError.message("The URL is not a valid Pangea contact link")
			}
			do {
				try await AccessoryManager.shared.addContactFromURL(base64UrlString: data.base64EncodedString())
			} catch {
				throw AppIntentErrors.AppIntentError.message("Failed to add/parse contact data: \(error.localizedDescription)")
			}
			// Return a success result
			return .result()
		} else {
			throw AppIntentErrors.AppIntentError.message("The URL is not a valid Pangea contact link")
		}
	}
}
