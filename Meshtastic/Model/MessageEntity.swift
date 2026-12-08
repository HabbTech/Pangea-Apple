//
//  MessageEntity.swift
//  Meshtastic
//
//  SwiftData model for messages.
//

import Foundation
import SwiftData

@Model
final class MessageEntity {
	var ackError: Int32 = 0
	var ackSNR: Float = 0.0
	var ackTimestamp: Int32 = 0
	var admin: Bool = false
	var adminDescription: String?
	var channel: Int32 = 0
	var isEmoji: Bool = false
	@Attribute(.unique) var messageId: Int64 = 0
	var messagePayload: String? = ""
	var messagePayloadMarkdown: String?
	var messagePayloadTranslated: String?
	var messagePayloadTranslatedMarkdown: String?
	var messageTimestamp: Int32 = 0
	var pkiEncrypted: Bool = false
	var portNum: Int32 = 0
	var publicKey: Data?
	var read: Bool = false
	var realACK: Bool = false
	var receivedACK: Bool = false
	var relayNode: Int64 = 0
	var relays: Int16 = 0
	var replyID: Int64 = 0
	var rssi: Int32 = 0
	var showTranslatedMessage: Bool = false
	var snr: Float = 0.0
	/// True when the radio verified this received broadcast's XEdDSA signature (MeshPacket.xeddsa_signed, field 22).
	/// Firmware only ever sets this on broadcasts — never on DMs — so it can be trusted on its own.
	var xeddsaSigned: Bool = false
	/// A direct message to us that came without encryption from a node whose public key we hold.
	/// That node's radio would have encrypted it, so the sender shown cannot be confirmed: anyone
	/// on the channel can put that node's number on a packet.
	var unconfirmedSender: Bool = false

	var fromUser: UserEntity?
	var toUser: UserEntity?

	init() {}
}

extension MessageEntity {
	/// Drops later occurrences of a repeated `messageId`, preserving order.
	///
	/// `messageId` is `@Attribute(.unique)`, but uniqueness is enforced per save:
	/// a sent message (main context) and its mesh echo (ingest actor) can coexist
	/// briefly before the constraint merges them. The message lists key their
	/// `ForEach` on `messageId`, and handing SwiftUI duplicate ids corrupts the
	/// List's collection-view batch update, which crashes. First occurrence wins —
	/// in the lists' chronological order that is the row the user already sees.
	static func deduplicatedByMessageId(_ messages: [MessageEntity]) -> [MessageEntity] {
		var seen = Set<Int64>()
		seen.reserveCapacity(messages.count)
		return messages.filter { seen.insert($0.messageId).inserted }
	}

	/// The id a received message is kept under when another sender's message already holds its
	/// packet id. Packet ids are only unique per sender, but `messageId` is unique across the store,
	/// so storing the second one under the plain id would overwrite the first. The sender goes in
	/// the top half and the packet id stays in the bottom half, which no on-air id (32 bits) can
	/// reach, and `packetId` still reads the on-air id back for replies.
	nonisolated static func collisionMessageId(packetId: Int64, from: Int64) -> Int64 {
		let sender = UInt64(truncatingIfNeeded: UInt32(truncatingIfNeeded: from))
		let id = UInt64(truncatingIfNeeded: UInt32(truncatingIfNeeded: packetId))
		return Int64(bitPattern: sender << 32 | id)
	}

	/// The id to store a received message under, or nil when it is already stored.
	///
	/// A row with the same packet id is the same message only when it came from the same sender.
	/// A row whose sender isn't known counts as the same, as before. A packet that claims to come
	/// from node 0 can't be told apart, so it is matched on the id alone.
	/// - Parameter stored: the rows holding `packetId` or its collision id.
	nonisolated static func receivedMessageStorageId(packetId: Int64, from: Int64, stored: [(messageId: Int64, senderNum: Int64?)]) -> Int64? {
		let collisionId = collisionMessageId(packetId: packetId, from: from)
		guard collisionId != packetId else {
			return stored.contains { $0.messageId == packetId } ? nil : packetId
		}
		if stored.contains(where: { $0.messageId == collisionId }) {
			return nil
		}
		guard let row = stored.first(where: { $0.messageId == packetId }) else {
			return packetId
		}
		if let sender = row.senderNum, sender != from {
			return collisionId
		}
		return nil
	}

	/// The id this message has on the air. The same as `messageId` except for a message kept under
	/// a collision id (see `collisionMessageId`), whose bottom half is the on-air id.
	var packetId: UInt32 {
		UInt32(truncatingIfNeeded: messageId)
	}
}
