//
//  LinkTrustTests.swift
//  MeshtasticTests
//
//  A contact link only says who someone is and what their key is. It can't mark the key as
//  checked in person or block the node, and its key only goes to the radio once the user says
//  yes. A channel link shows what it will turn on before Save.
//

import Testing
import Foundation
import SwiftData
import MeshtasticProtobufs
@testable import Meshtastic

/// Records what reaches the radio.
private actor LinkTrustMockConnection: Connection {
	let type: TransportType = .ble
	var isConnected: Bool = true
	private(set) var sentPackets: [ToRadio] = []

	/// Every add_contact admin message sent, in order.
	var addedContacts: [SharedContact] {
		sentPackets.compactMap { toRadio in
			guard case let .packet(meshPacket) = toRadio.payloadVariant,
				  case let .decoded(dataMessage) = meshPacket.payloadVariant,
				  dataMessage.portnum == .adminApp,
				  let admin = try? AdminMessage(serializedBytes: dataMessage.payload),
				  case let .addContact(contact) = admin.payloadVariant else { return nil }
			return contact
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

@Suite("Contact link trust", .serialized)
@MainActor
struct ContactLinkTrustTests {

	private let linkKey = Data(repeating: 0x5A, count: 32)

	/// A node number nobody else in the test run uses, so stored keys from other tests don't count.
	private func freshNodeNum() -> Int64 {
		Int64(UInt32.random(in: 0x1000_0000...0x7FFF_FFFF))
	}

	/// What a forged link carries: a key, plus the bits that would mark it verified and block the node.
	private func forgedContact(nodeNum: Int64) -> SharedContact {
		var user = User()
		user.id = String(format: "!%08x", UInt32(nodeNum))
		user.longName = "Alice"
		user.shortName = "AL"
		user.publicKey = linkKey
		var contact = SharedContact()
		contact.nodeNum = UInt32(nodeNum)
		contact.user = user
		contact.manuallyVerified = true
		contact.shouldIgnore = true
		return contact
	}

	private func pangeaLink(for contact: SharedContact) throws -> URL {
		let fragment = try contact.serializedData().base64EncodedString().base64ToBase64url()
		let code = PangeaCode.code(for: Int64(contact.nodeNum)).filter { $0 != "@" && $0 != "-" }
		return try #require(URL(string: "pangea://dm/\(code)#\(fragment)"))
	}

	private func meshtasticLink(for contact: SharedContact) throws -> URL {
		let fragment = try contact.serializedData().base64EncodedString().base64ToBase64url()
		return try #require(URL(string: "https://meshtastic.org/v/#\(fragment)"))
	}

	private func makeManager(_ connection: LinkTrustMockConnection, myNum: Int64 = 0x0BAD_F00D) -> AccessoryManager {
		let manager = AccessoryManager(transports: [])
		var device = Device(
			id: UUID(),
			name: "Test Radio",
			transportType: .ble,
			identifier: "link-trust-test",
			connectionState: .connected,
			num: myNum
		)
		device.firmwareVersion = "2.7.15"
		manager.activeConnection = (device: device, connection: connection)
		manager.activeDeviceNum = myNum
		manager.isConnected = true
		return manager
	}

	// MARK: Flags

	@Test("stripping drops the trust and ignore bits and keeps who they are")
	func strippingKeepsIdentity() {
		let forged = forgedContact(nodeNum: 0x1A2B_3C4D)
		let stripped = forged.withoutLinkTrustFlags
		#expect(!stripped.manuallyVerified)
		#expect(!stripped.shouldIgnore)
		#expect(stripped.nodeNum == forged.nodeNum)
		#expect(stripped.user == forged.user)
	}

	@Test("a pangea:// link can't carry the trust or ignore bits")
	func pangeaLinkDropsFlags() throws {
		let forged = forgedContact(nodeNum: 0x1A2B_3C4D)
		let invite = try #require(PangeaCode.invite(from: try pangeaLink(for: forged)))
		let contact = try #require(invite.contact)
		#expect(!contact.manuallyVerified)
		#expect(!contact.shouldIgnore)
		#expect(contact.user.publicKey == linkKey)
		#expect(invite.displayName == "Alice")
	}

	@Test("a meshtastic.org/v/ link (as opened from outside the app) can't carry them either")
	func meshtasticLinkDropsFlags() throws {
		let forged = forgedContact(nodeNum: 0x1A2B_3C4D)
		let invite = try #require(PangeaCode.invite(from: try meshtasticLink(for: forged)))
		let contact = try #require(invite.contact)
		#expect(!contact.manuallyVerified)
		#expect(!contact.shouldIgnore)
		#expect(contact.user.publicKey == linkKey)
	}

	@Test("the resolver's contact is stripped even when handed one with the bits set")
	func resolverStripsFlags() throws {
		let forged = forgedContact(nodeNum: 0x1A2B_3C4D)
		let invite = PangeaCode.Invite(nodeNum: Int64(forged.nodeNum), contact: forged)
		let contact = try #require(ContactResolver.linkContact(in: invite))
		#expect(!contact.manuallyVerified)
		#expect(!contact.shouldIgnore)
		#expect(contact.user.publicKey == linkKey)

		var keyless = forged
		keyless.user.publicKey = Data()
		#expect(ContactResolver.linkContact(in: PangeaCode.Invite(nodeNum: Int64(forged.nodeNum), contact: keyless)) == nil)
	}

	// MARK: Confirmation

	@Test("a link's key needs a yes; a typed code doesn't")
	func linkNeedsConfirmationTypedCodeDoesNot() throws {
		let manager = makeManager(LinkTrustMockConnection())
		let nodeNum = freshNodeNum()
		let resolver = ContactResolver()

		let fromLink = try #require(PangeaCode.invite(from: try pangeaLink(for: forgedContact(nodeNum: nodeNum))))
		#expect(resolver.needsConfirmation(fromLink, accessoryManager: manager))

		let typed = try #require(PangeaCode.invite(from: PangeaCode.code(for: nodeNum)))
		#expect(typed.contact == nil)
		#expect(!resolver.needsConfirmation(typed, accessoryManager: manager))
	}

	@Test("the question names them and their code")
	func questionNamesContactAndCode() {
		let nodeNum: Int64 = 0x1A2B_3C4D
		let invite = PangeaCode.Invite(nodeNum: nodeNum, contact: forgedContact(nodeNum: nodeNum))
		let question = NewMessageSheet.confirmQuestion(for: invite)
		#expect(question.contains("Alice"))
		#expect(question.contains(PangeaCode.code(for: nodeNum)))

		let noName = PangeaCode.Invite(nodeNum: nodeNum)
		#expect(NewMessageSheet.confirmQuestion(for: noName).contains(PangeaCode.code(for: nodeNum)))

		var long = forgedContact(nodeNum: nodeNum)
		long.user.longName = String(repeating: "A", count: 500)
		let longQuestion = NewMessageSheet.confirmQuestion(for: PangeaCode.Invite(nodeNum: nodeNum, contact: long))
		#expect(longQuestion.count < 120)
	}

	@Test("a link's name stays on one short line")
	func linkNameStaysOnOneLine() {
		let nodeNum: Int64 = 0x1A2B_3C4E
		let code = PangeaCode.code(for: nodeNum)
		func question(_ name: String) -> String {
			var contact = forgedContact(nodeNum: nodeNum)
			contact.user.longName = name
			return NewMessageSheet.confirmQuestion(for: PangeaCode.Invite(nodeNum: nodeNum, contact: contact))
		}

		// Line breaks can't push the real code down out of view.
		let pushed = question("Alice\n\n\n\n\n\r\nTrusted\u{2028}Bank\tSupport")
		let hasLineBreak = pushed.contains { $0.isNewline }
		#expect(!hasLineBreak)
		#expect(pushed.contains("Alice Trusted Bank Support"))
		#expect(pushed.contains(code))

		// Direction overrides can't reorder what follows the name.
		let reordered = question("Alice\u{202E}XM9F")
		let hasOverride = reordered.unicodeScalars.contains { $0.properties.isBidiControl }
		#expect(!hasOverride)
		#expect(reordered.contains(code))

		// A few characters carrying a huge number of combining marks are cut too.
		let heavy = "A" + String(repeating: "\u{0301}", count: 100_000)
		let marked = question(heavy + heavy)
		#expect(marked.utf16.count < 200)
		#expect(marked.contains(code))

		// An ordinary name, emoji included, is shown as it is.
		#expect(NewMessageSheet.oneLineName("Zoë 👩‍👩‍👧 Park") == "Zoë 👩‍👩‍👧 Park")
		#expect(NewMessageSheet.oneLineName(String(repeating: "B", count: 41)) == String(repeating: "B", count: 40) + "…")
		#expect(NewMessageSheet.oneLineName(" \n\u{202E} ").isEmpty)
	}

	@Test("without a yes, nothing from the link is written to the radio")
	func unconfirmedLinkWritesNothing() async throws {
		let connection = LinkTrustMockConnection()
		let manager = makeManager(connection)
		let nodeNum = freshNodeNum()
		let invite = try #require(PangeaCode.invite(from: try pangeaLink(for: forgedContact(nodeNum: nodeNum))))

		let resolver = ContactResolver()
		_ = await resolver.resolveAndWait(invite, accessoryManager: manager)

		#expect(await connection.addedContacts.isEmpty)
	}

	@Test("after a yes, the key goes to the radio without the trust or ignore bits")
	func confirmedLinkWritesStrippedContact() async throws {
		let connection = LinkTrustMockConnection()
		let manager = makeManager(connection)
		let nodeNum = freshNodeNum()
		let invite = try #require(PangeaCode.invite(from: try pangeaLink(for: forgedContact(nodeNum: nodeNum))))

		let resolver = ContactResolver()
		let outcome = await resolver.resolveAndWait(invite, accessoryManager: manager, addsLinkContact: true)

		#expect(outcome == .ready(nodeNum: nodeNum))
		let added = await connection.addedContacts
		#expect(added.count == 1)
		let contact = try #require(added.first)
		#expect(Int64(contact.nodeNum) == nodeNum)
		#expect(contact.user.publicKey == linkKey)
		#expect(!contact.manuallyVerified)
		#expect(!contact.shouldIgnore)
	}

	@Test("a QR code scanned in person adds their key with no question")
	func scannedQRCodeAddsTheKey() async throws {
		let connection = LinkTrustMockConnection()
		let manager = makeManager(connection)
		let nodeNum = freshNodeNum()
		let link = try pangeaLink(for: forgedContact(nodeNum: nodeNum))
		let scanned = try #require(PangeaCode.scannedInvite(from: link.absoluteString))

		let resolver = ContactResolver()
		#expect(!resolver.needsConfirmation(scanned, accessoryManager: manager))
		let outcome = await resolver.resolveAndWait(scanned, accessoryManager: manager)

		#expect(outcome == .ready(nodeNum: nodeNum))
		let added = await connection.addedContacts
		#expect(added.count == 1)
		let contact = try #require(added.first)
		#expect(contact.user.publicKey == linkKey)
		#expect(!contact.manuallyVerified)
		#expect(!contact.shouldIgnore)

		// The same link typed or pasted is not a scan.
		let pasted = try #require(PangeaCode.invite(from: link.absoluteString))
		#expect(!pasted.scannedInPerson)
	}

	@Test("a link tapped in a message keeps only the code, never the key")
	func messageLinkDropsTheKey() throws {
		let inbox = PangeaInbox.shared
		defer {
			inbox.pendingInvite = nil
			inbox.isComposing = false
		}
		let nodeNum = freshNodeNum()
		let link = try pangeaLink(for: forgedContact(nodeNum: nodeNum))

		#expect(inbox.handle(url: link, fromMessage: true))
		let fromMessage = try #require(inbox.pendingInvite)
		#expect(fromMessage.nodeNum == nodeNum)
		#expect(fromMessage.contact == nil)
		#expect(fromMessage.displayName == nil)
		#expect(!ContactResolver().needsConfirmation(fromMessage, accessoryManager: makeManager(LinkTrustMockConnection())))

		// Opened from outside the app, the link still carries the key, behind the question.
		#expect(inbox.handle(url: link))
		let external = try #require(inbox.pendingInvite)
		#expect(external.contact?.user.publicKey == linkKey)
		#expect(ContactResolver().needsConfirmation(external, accessoryManager: makeManager(LinkTrustMockConnection())))
	}

	@Test("a key we already hold wins: no question, and nothing written")
	func existingKeyWins() async throws {
		let connection = LinkTrustMockConnection()
		let manager = makeManager(connection)
		let nodeNum = freshNodeNum()

		let context = PersistenceController.shared.context
		let user = UserEntity()
		user.num = nodeNum
		user.publicKey = Data(repeating: 0x11, count: 32)
		user.pkiEncrypted = true
		context.insert(user)
		try context.save()

		let invite = try #require(PangeaCode.invite(from: try pangeaLink(for: forgedContact(nodeNum: nodeNum))))
		let resolver = ContactResolver()
		#expect(!resolver.needsConfirmation(invite, accessoryManager: manager))

		let outcome = await resolver.resolveAndWait(invite, accessoryManager: manager, addsLinkContact: true)
		#expect(outcome == .ready(nodeNum: nodeNum))
		#expect(await connection.addedContacts.isEmpty)

		context.delete(user)
		try context.save()
	}
}

@Suite("Channel link disclosure")
// The sheet is a view, so its helpers run on the main actor.
@MainActor
struct ChannelLinkDisclosureTests {

	@Test("a plain encrypted channel shows no warnings")
	func plainChannelIsQuiet() {
		var channel = ChannelSettings()
		channel.name = "Friends"
		channel.psk = Data(repeating: 1, count: 32)
		#expect(SaveChannelQRCode.channelWarnings(channel).isEmpty)
	}

	@Test("internet sharing both ways is called out")
	func mqttIsShown() {
		var channel = ChannelSettings()
		channel.uplinkEnabled = true
		#expect(SaveChannelQRCode.channelWarnings(channel).count == 1)
		channel.downlinkEnabled = true
		let warnings = SaveChannelQRCode.channelWarnings(channel)
		#expect(warnings.count == 2)
		#expect(warnings.contains { $0.contains("uplink") })
		#expect(warnings.contains { $0.contains("downlink") })
	}

	@Test("exact location is called out, approximate or none isn't")
	func exactLocationIsShown() {
		var channel = ChannelSettings()
		// No module settings: the radio is told not to share location.
		#expect(SaveChannelQRCode.channelWarnings(channel).isEmpty)

		channel.moduleSettings.positionPrecision = 13
		#expect(SaveChannelQRCode.channelWarnings(channel).isEmpty)

		channel.moduleSettings.positionPrecision = 32
		#expect(SaveChannelQRCode.channelWarnings(channel) == [String(localized: "Sets location shared on this channel to exact")])
	}

	private var current: Config.LoRaConfig {
		var config = Config.LoRaConfig()
		config.txEnabled = true
		config.region = .us
		config.modemPreset = .longFast
		config.usePreset = true
		config.hopLimit = 3
		return config
	}

	@Test("the same LoRa settings raise nothing")
	func sameLoRaIsQuiet() {
		#expect(SaveChannelQRCode.loraWarnings(current: current, incoming: current).isEmpty)
	}

	@Test("transmit off is called out, including when the link just leaves it out")
	func transmitOffIsShown() {
		var incoming = current
		incoming.txEnabled = false
		#expect(SaveChannelQRCode.loraWarnings(current: current, incoming: incoming).count == 1)

		// A link built without the field decodes as transmit off.
		var bare = Config.LoRaConfig()
		bare.region = .us
		#expect(!SaveChannelQRCode.loraWarnings(current: current, incoming: bare).isEmpty)

		// Already off: nothing changes, nothing to say.
		var off = current
		off.txEnabled = false
		#expect(SaveChannelQRCode.loraWarnings(current: off, incoming: incoming).isEmpty)
	}

	@Test("duty-cycle override, ignored nodes and frequency offset are called out")
	func hiddenLoRaChangesAreShown() {
		var incoming = current
		incoming.overrideDutyCycle = true
		incoming.ignoreIncoming = [0x1111, 0x2222]
		incoming.frequencyOffset = 25
		let warnings = SaveChannelQRCode.loraWarnings(current: current, incoming: incoming)
		#expect(warnings.count == 3)
		#expect(warnings.contains { $0.contains("2") && $0.contains("nodes") })

		incoming.ignoreIncoming = [0x1111]
		#expect(SaveChannelQRCode.loraWarnings(current: current, incoming: incoming).contains {
			$0 == String(localized: "Ignores 1 node: your radio will drop everything it sends.")
		})
	}
}
