//
//  CarPlayIntentDonation.swift
//  Pangea
//
//  Copyright(c) Garth Vander Houwen 4/16/26.
//
//  Donates SiriKit interactions when messages are received so that
//  conversations appear in CarPlay's messaging interface and Siri
//  can read them aloud.
//

#if canImport(Intents)
import Intents
import OSLog

/// What Pangea has handed to Siri. iOS keeps donated interactions, message text included, in its
/// own stores outside the app, so they go when the app's data does.
enum SiriDonations {

	/// Deletes every interaction this app has donated: the CarPlay ones and the ones behind
	/// message notifications.
	static func deleteAll() {
		INInteraction.deleteAll { error in
			if let error {
				Logger.services.error("🚗 [Siri] Couldn't delete donated interactions: \(error.localizedDescription, privacy: .public)")
			}
		}
	}
}
#endif

#if os(iOS) && canImport(CarPlay)
import CoreData
import Intents
import OSLog
import os

enum CarPlayIntentDonation {

	/// Whether a car is connected, set by the CarPlay scene. Messages are donated only then:
	/// CarPlay's Messages list is what needs them, and every donation leaves the message's text in
	/// iOS's own stores. Notifications donate their own message for Siri to read out (see
	/// `incomingMessageIntent`), so that keeps working without a car.
	private static let carPlayConnected = OSAllocatedUnfairLock(initialState: false)

	static var isCarPlayConnected: Bool {
		get { carPlayConnected.withLock { $0 } }
		set { carPlayConnected.withLock { $0 = newValue } }
	}

	/// Donates an incoming message interaction so it appears in CarPlay Messages.
	/// Call this after saving a new `MessageEntity` to Core Data.
	static func donateReceivedMessage(_ message: MessageEntity) {
		guard let interaction = receivedMessageInteraction(message) else { return }
		let senderName = message.fromUser?.longName ?? "unknown"
		interaction.donate { error in
			if let error {
				Logger.services.error("🚗 [CarPlay] Failed to donate interaction: \(error.localizedDescription, privacy: .public)")
			} else {
				Logger.services.debug("🚗 [CarPlay] Donated incoming message from \(senderName, privacy: .private)")
			}
		}
	}

	/// The interaction `donateReceivedMessage` donates, or nil when nothing is donated: no car
	/// connected, no sender, or a reaction or admin message.
	static func receivedMessageInteraction(_ message: MessageEntity) -> INInteraction? {
		guard isCarPlayConnected else { return nil }
		guard let fromUser = message.fromUser else { return nil }
		guard !message.isEmoji, !message.admin else { return nil }

		let sender = IntentMessageConverters.inPerson(from: fromUser)
		let me = mePerson()

		let intent: INSendMessageIntent
		if message.toUser != nil {
			// Direct message
			intent = INSendMessageIntent(
				recipients: [me],
				outgoingMessageType: .outgoingMessageText,
				content: message.messagePayload,
				speakableGroupName: nil,
				conversationIdentifier: "dm-\(fromUser.num)",
				serviceName: "Pangea",
				sender: sender,
				attachments: nil
			)
		} else {
			// Channel message
			let channelName = channelDisplayName(for: message.channel)
			let groupName = INSpeakableString(spokenPhrase: channelName)
			intent = INSendMessageIntent(
				recipients: [me],
				outgoingMessageType: .outgoingMessageText,
				content: message.messagePayload,
				speakableGroupName: groupName,
				conversationIdentifier: "channel-\(message.channel)",
				serviceName: "Pangea",
				sender: sender,
				attachments: nil
			)
			intent.setImage(
				INImage(named: "antenna.radiowaves.left.and.right"),
				forParameterNamed: \.speakableGroupName
			)
		}

		let interaction = INInteraction(intent: intent, response: nil)
		interaction.direction = .incoming
		return interaction
	}

	/// Donates an outgoing message interaction after the user sends a message.
	static func donateOutgoingMessage(content: String, toUserNum: Int64, channel: Int32) {
		guard let interaction = outgoingMessageInteraction(content: content, toUserNum: toUserNum, channel: channel) else { return }
		interaction.donate { error in
			if let error {
				Logger.services.error("🚗 [CarPlay] Failed to donate outgoing interaction: \(error.localizedDescription, privacy: .public)")
			}
		}
	}

	/// The interaction `donateOutgoingMessage` donates, or nil while no car is connected.
	static func outgoingMessageInteraction(content: String, toUserNum: Int64, channel: Int32) -> INInteraction? {
		guard isCarPlayConnected else { return nil }
		let me = mePerson()

		let intent: INSendMessageIntent
		if toUserNum != 0 {
			let handleValue = "\(toUserNum)@meshtastic.local"
			let recipientHandle = INPersonHandle(value: handleValue, type: .emailAddress)
			let recipient = INPerson(
				personHandle: recipientHandle,
				nameComponents: nil,
				displayName: "Node \(toUserNum.toHex())",
				image: nil,
				contactIdentifier: String(toUserNum),
				customIdentifier: String(toUserNum)
			)
			intent = INSendMessageIntent(
				recipients: [recipient],
				outgoingMessageType: .outgoingMessageText,
				content: content,
				speakableGroupName: nil,
				conversationIdentifier: "dm-\(toUserNum)",
				serviceName: "Pangea",
				sender: me,
				attachments: nil
			)
		} else {
			let channelName = channelDisplayName(for: channel)
			let groupName = INSpeakableString(spokenPhrase: channelName)
			intent = INSendMessageIntent(
				recipients: nil,
				outgoingMessageType: .outgoingMessageText,
				content: content,
				speakableGroupName: groupName,
				conversationIdentifier: "channel-\(channel)",
				serviceName: "Pangea",
				sender: me,
				attachments: nil
			)
		}

		let interaction = INInteraction(intent: intent, response: nil)
		interaction.direction = .outgoing
		return interaction
	}

	// MARK: - Helpers

	/// Builds an INSendMessageIntent for a received message, suitable for use with
	/// Communication Notifications (`UNMutableNotificationContent.updating(from:)`).
	/// Returns nil if the message has no sender.
	static func incomingMessageIntent(from message: MessageEntity) -> INSendMessageIntent? {
		guard let fromUser = message.fromUser else { return nil }

		let sender = IntentMessageConverters.inPerson(from: fromUser)
		let me = mePerson()

		if message.toUser != nil {
			// Direct message
			return INSendMessageIntent(
				recipients: [me],
				outgoingMessageType: .outgoingMessageText,
				content: message.messagePayload,
				speakableGroupName: nil,
				conversationIdentifier: "dm-\(fromUser.num)",
				serviceName: "Pangea",
				sender: sender,
				attachments: nil
			)
		} else {
			// Channel message
			let channelName = channelDisplayName(for: message.channel)
			let groupName = INSpeakableString(spokenPhrase: channelName)
			let intent = INSendMessageIntent(
				recipients: [me],
				outgoingMessageType: .outgoingMessageText,
				content: message.messagePayload,
				speakableGroupName: groupName,
				conversationIdentifier: "channel-\(message.channel)",
				serviceName: "Pangea",
				sender: sender,
				attachments: nil
			)
			intent.setImage(
				INImage(named: "antenna.radiowaves.left.and.right"),
				forParameterNamed: \.speakableGroupName
			)
			return intent
		}
	}

	static func mePerson() -> INPerson {
		let meHandle = INPersonHandle(value: "me", type: .unknown)
		return INPerson(
			personHandle: meHandle,
			nameComponents: nil,
			displayName: "Me",
			image: nil,
			contactIdentifier: "me",
			customIdentifier: "me",
			isMe: true
		)
	}

	static func channelDisplayName(for index: Int32) -> String {
		if index == 0 {
			return "Primary Channel"
		}
		return "Channel \(index)"
	}
}
#endif
