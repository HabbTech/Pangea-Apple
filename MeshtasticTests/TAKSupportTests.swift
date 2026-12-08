//
//  TAKSupportTests.swift
//  MeshtasticTests
//
//  The rest of the TAK path: data package and route package layout, the
//  route folder cap and notification limit, TAK links in standard mode, and
//  CoT that can't break the TAK app's stream or crash the bridge.
//

import Foundation
import MeshtasticProtobufs
import MeshtasticTAK
import Testing

@testable import Meshtastic

/// The entries of a zip with stored (uncompressed) entries, read from its central directory,
/// each checked against its CRC-32.
func takZipEntries(_ zip: Data) throws -> [String: Data] {
	let bytes = [UInt8](zip)
	func le16(_ offset: Int) -> Int { Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 }
	func le32(_ offset: Int) -> Int { le16(offset) | le16(offset + 2) << 16 }
	let end = bytes.count - 22
	guard end >= 0, le32(end) == 0x0605_4B50 else { throw CocoaError(.fileReadCorruptFile) }
	var offset = le32(end + 16)
	var entries: [String: Data] = [:]
	for _ in 0..<le16(end + 10) {
		guard le32(offset) == 0x0201_4B50 else { throw CocoaError(.fileReadCorruptFile) }
		let crc = UInt32(le32(offset + 16))
		let size = le32(offset + 20)
		let nameLength = le16(offset + 28)
		let skip = le16(offset + 30) + le16(offset + 32)
		let local = le32(offset + 42)
		let name = String(decoding: bytes[(offset + 46)..<(offset + 46 + nameLength)], as: UTF8.self)
		guard le32(local) == 0x0403_4B50, le16(local + 8) == 0 else { throw CocoaError(.fileReadCorruptFile) }
		let start = local + 30 + le16(local + 26) + le16(local + 28)
		let data = Data(bytes[start..<(start + size)])
		guard takCRC32(data) == crc else { throw CocoaError(.fileReadCorruptFile) }
		entries[name] = data
		offset += 46 + nameLength + skip
	}
	return entries
}

func takCRC32(_ data: Data) -> UInt32 {
	var crc: UInt32 = 0xFFFF_FFFF
	for byte in data {
		crc ^= UInt32(byte)
		for _ in 0..<8 {
			crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1)))
		}
	}
	return ~crc
}

let takTestRouteXML = """
<event version="2.0" uid="a3f58c21-91e4-4b76-8d5f-6291704835ab" type="b-m-r" time="2026-03-15T14:22:10Z" start="2026-03-15T14:22:10Z" stale="2036-03-16T14:22:10Z" how="h-e">\
<point lat="33.12040" lon="-107.24480" hae="9999999.0" ce="9999999.0" le="9999999.0"/><detail><__routeinfo/>\
<link_attr method="Driving" direction="Infil" prefix="CP" stroke="3"/>\
<link uid="wp-1" type="b-m-p-w" callsign="CP1" point="33.12040,-107.24480"/>\
<link uid="wp-2" type="b-m-p-w" callsign="CP2" point="33.12160,-107.24330"/>\
<link uid="wp-3" type="b-m-p-w" callsign="CP3" point="33.12290,-107.24200"/>\
<contact callsign="Route Alpha"/></detail></event>
"""

@Suite("TAK data packages")
struct TAKDataPackageTests {

	@Test func dataPackageUsesTheTAKServerLayout() throws {
		let set = try TAKTestCertificates.first.get()
		let material = TAKCertificateManager.DataPackageCertificates(
			truststore: set.truststorePKCS12, truststorePassword: set.truststorePassword,
			client: set.clientPKCS12, clientPassword: set.clientPassword
		)
		let zip = TAKDataPackageGenerator.package(material, serverHost: "127.0.0.1", port: 8089, description: "Pangea TAK Server", uid: "test-uid")
		let entries = try takZipEntries(zip)
		#expect(Set(entries.keys) == ["MANIFEST/manifest.xml", "certs/pangea-tak.pref", "certs/pangea-truststore.p12", "certs/pangea-client.p12"])
		#expect(entries["certs/pangea-client.p12"] == set.clientPKCS12)
		#expect(entries["certs/pangea-truststore.p12"] == set.truststorePKCS12)

		// The manifest names every file at the path it's at.
		let manifest = String(decoding: try #require(entries["MANIFEST/manifest.xml"]), as: UTF8.self)
		for path in entries.keys where path != "MANIFEST/manifest.xml" {
			#expect(manifest.contains("zipEntry=\"\(path)\""))
		}

		// The pref points at the server and carries this set's passwords, never the old shared one.
		let pref = String(decoding: try #require(entries["certs/pangea-tak.pref"]), as: UTF8.self)
		#expect(pref.contains(">127.0.0.1:8089:ssl<"))
		#expect(pref.contains(">cert/pangea-truststore.p12<"))
		#expect(pref.contains(">cert/pangea-client.p12<"))
		#expect(pref.contains(">\(set.truststorePassword)<"))
		#expect(pref.contains(">\(set.clientPassword)<"))
		#expect(!pref.contains("meshtastic"))
		// Both files parse as XML.
		#expect(XMLParser(data: Data(pref.utf8)).parse())
		#expect(XMLParser(data: Data(manifest.utf8)).parse())
	}

	@Test func passwordsWithXMLCharactersAreEscaped() throws {
		let pref = TAKDataPackageGenerator.configPref(
			serverHost: "127.0.0.1", port: 8089, description: "Team <A> & \"B\"",
			truststorePassword: "a&b", clientPassword: "<'x'>"
		)
		#expect(XMLParser(data: Data(pref.utf8)).parse())
		#expect(pref.contains("a&amp;b"))
	}

	@Test func routePackageHasTheManifestWhereTAKLooksForIt() throws {
		let (fileName, zip) = try #require(RouteDataPackageGenerator.generateDataPackage(routeXml: takTestRouteXML))
		#expect(fileName == "a3f58c21-91e4-4b76-8d5f-6291704835ab.zip")
		let entries = try takZipEntries(zip)
		#expect(Set(entries.keys) == ["MANIFEST/manifest.xml", "a3f58c21-91e4-4b76-8d5f-6291704835ab.kml"])
		let kml = String(decoding: try #require(entries["a3f58c21-91e4-4b76-8d5f-6291704835ab.kml"]), as: UTF8.self)
		// Full precision: "%g" used to round -107.2448 to -107.245, about 20 m off.
		#expect(kml.contains("-107.2448000,33.1204000,0.0"))
		#expect(kml.contains("-107.2420000,33.1229000,0.0"))
		#expect(XMLParser(data: Data(kml.utf8)).parse())
	}

	@Test func routeFileNamesStayShort() throws {
		let name = RouteDataPackageGenerator.sanitizeForFilename(String(repeating: "a", count: 400))
		#expect(name.count == 100)
		// One letter carrying hundreds of combining marks is one character but over a kilobyte,
		// and letters outside ASCII take up to four bytes each: the cap holds in bytes too.
		for uid in ["a" + String(repeating: "\u{301}", count: 600), String(repeating: "\u{1D400}", count: 100), "Ünïcödé-ルート"] {
			let safe = RouteDataPackageGenerator.sanitizeForFilename(uid)
			#expect(safe.utf8.count <= 100)
			#expect(safe.unicodeScalars.allSatisfy { $0.isASCII })
		}
		#expect(RouteDataPackageGenerator.sanitizeForFilename("Route-1_a.b") == "Route-1_a.b")
		// Saved for real: the name fits.
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tak-routes-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: folder) }
		let hostile = takTestRouteXML.replacingOccurrences(of: "a3f58c21-91e4-4b76-8d5f-6291704835ab", with: "a" + String(repeating: "\u{301}", count: 600))
		let (fileName, zip) = try #require(RouteDataPackageGenerator.generateDataPackage(routeXml: hostile))
		#expect(RouteDataPackageGenerator.saveToDocuments(fileName: fileName, zipData: zip, folder: folder) != nil)
	}

	/// Attribute values come out of the XML still escaped; written out again they're escaped once.
	@Test func routeNamesAreEscapedOnce() throws {
		let route = takTestRouteXML.replacingOccurrences(of: "<contact callsign=\"Route Alpha\"/>", with: "<contact callsign=\"Alpha &amp; Bravo &lt;1&gt; &#x41;&#66;\"/>")
		#expect(RouteDataPackageGenerator.extractRouteName(routeXml: route) == "Alpha & Bravo <1> AB")
		let kml = try #require(RouteDataPackageGenerator.generateKml(routeXml: route))
		#expect(kml.routeName == "Alpha & Bravo <1> AB")
		#expect(kml.kml.contains("<name>Alpha &amp; Bravo &lt;1&gt; AB</name>"))
		#expect(!kml.kml.contains("&amp;amp;"))
		let (_, zip) = try #require(RouteDataPackageGenerator.generateDataPackage(routeXml: route))
		let manifest = String(decoding: try #require(try takZipEntries(zip)["MANIFEST/manifest.xml"]), as: UTF8.self)
		#expect(manifest.contains("value=\"Alpha &amp; Bravo &lt;1&gt; AB\""))
		#expect(XMLParser(data: Data(manifest.utf8)).parse())
	}

	/// Decoded once, and only what XML defines: `&amp;lt;` is the text `&lt;`.
	@Test func xmlUnescapingDecodesOnce() {
		#expect("a&amp;lt;b".xmlUnescaped == "a&lt;b")
		#expect("&quot;&apos;&#169;&#xA9;".xmlUnescaped == "\"'©©")
		#expect("AT&T &nbsp; &; &#7; &#xFFFF; &".xmlUnescaped == "AT&T &nbsp; &; &#7; &#xFFFF; &")
		#expect("plain".xmlUnescaped == "plain")
		// A combining mark after the `;` joins it into another character; it's still found.
		#expect(Array("Route &amp;\u{301} &lt;\u{FE0F}".xmlUnescaped.unicodeScalars) == Array("Route &\u{301} <\u{FE0F}".unicodeScalars))
	}

	/// Two route UIDs that differ only in characters a file name can't keep get files of their
	/// own; a UID that's already a safe file name is kept as it is.
	@Test func routeUidsThatDifferOnlyInReplacedCharactersDontShareAFile() throws {
		let cyrillic = ["Маршрут", "Дорогая"]
		let names = cyrillic.map(RouteDataPackageGenerator.sanitizeForFilename)
		#expect(names[0] != names[1])
		#expect(RouteDataPackageGenerator.sanitizeForFilename("a/b") != RouteDataPackageGenerator.sanitizeForFilename("a:b"))
		#expect(RouteDataPackageGenerator.sanitizeForFilename("a..b") != RouteDataPackageGenerator.sanitizeForFilename("a_b"))
		let longer = String(repeating: "a", count: 400)
		#expect(RouteDataPackageGenerator.sanitizeForFilename(longer) != RouteDataPackageGenerator.sanitizeForFilename(longer + "a"))
		for name in names + [RouteDataPackageGenerator.sanitizeForFilename(longer)] {
			#expect(name.utf8.count <= 100)
			#expect(name.unicodeScalars.allSatisfy { $0.isASCII })
		}
		let uuid = UUID().uuidString
		#expect(RouteDataPackageGenerator.sanitizeForFilename(uuid) == uuid)
		#expect(RouteDataPackageGenerator.sanitizeForFilename("Route-1_a.b") == "Route-1_a.b")

		// Saved for real: two files.
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tak-routes-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: folder) }
		for uid in cyrillic {
			let route = takTestRouteXML.replacingOccurrences(of: "a3f58c21-91e4-4b76-8d5f-6291704835ab", with: uid)
			let (fileName, zip) = try #require(RouteDataPackageGenerator.generateDataPackage(routeXml: route))
			#expect(RouteDataPackageGenerator.saveToDocuments(fileName: fileName, zipData: zip, folder: folder) != nil)
		}
		#expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
	}

	/// The DOS date in a zip holds 1980 to 2107; a clock outside that is held at the nearest end.
	/// 2108 or later used to overflow and crash.
	@Test func zipDatesOutsideTheDOSRangeAreHeldAtItsEnds() throws {
		let calendar = Calendar(identifier: .gregorian)
		for (year, written) in [(1970, 1980), (2026, 2026), (2107, 2107), (2108, 2107), (2200, 2107)] {
			let date = try #require(calendar.date(from: DateComponents(year: year, month: 6, day: 15, hour: 12)))
			let zip = TAKZipWriter.archive([.init(path: "a.txt", data: Data("a".utf8))], modified: date)
			#expect(try takZipEntries(zip)["a.txt"] == Data("a".utf8), "\(year)")
			// The local header's date: offset 12, the year in its top seven bits.
			let dosDate = Int(zip[12]) | Int(zip[13]) << 8
			#expect((dosDate >> 9) + 1980 == written, "\(year)")
		}
	}

	/// Control characters can't be written in XML at all, escaped or not: a route name holding
	/// one would make the KML and manifest unreadable.
	@Test func routeFilesStayReadableWithControlCharacters() throws {
		let route = takTestRouteXML.replacingOccurrences(of: "Route Alpha", with: "Route&#x9;Alpha")
		var kml = try #require(RouteDataPackageGenerator.generateKml(routeXml: route))
		#expect(XMLParser(data: Data(kml.kml.utf8)).parse())
		// Straight from the SDK's XML, which keeps them.
		let raw = takTestRouteXML.replacingOccurrences(of: "Route Alpha", with: "Route\u{1B}[31mAlpha\u{7}")
		kml = try #require(RouteDataPackageGenerator.generateKml(routeXml: raw))
		#expect(XMLParser(data: Data(kml.kml.utf8)).parse())
		#expect(kml.kml.contains("<name>Route[31mAlpha</name>"))
		let (_, zip) = try #require(RouteDataPackageGenerator.generateDataPackage(routeXml: raw))
		let manifest = try #require(try takZipEntries(zip)["MANIFEST/manifest.xml"])
		#expect(XMLParser(data: manifest).parse())
	}
}

@Suite("TAK route limits")
struct TAKRouteLimitTests {

	/// Anyone on the channel can send routes, each with its own name: only the newest are kept.
	@Test func savedRoutesAreCapped() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tak-routes-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: folder) }
		let limit = RouteDataPackageGenerator.maxSavedRoutes
		// Each one older than the next, all older than the one being written.
		let start = Date().addingTimeInterval(-1000)
		for index in 0..<(limit + 5) {
			let url = try #require(RouteDataPackageGenerator.saveToDocuments(fileName: "route-\(index).zip", zipData: Data([UInt8(index & 0xFF)]), folder: folder))
			try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(Double(index))], ofItemAtPath: url.path)
		}
		RouteDataPackageGenerator.pruneSavedRoutes(in: folder, keeping: limit)
		let names = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
		#expect(names.count == limit)
		#expect(!names.contains("route-0.zip"))
		#expect(names.contains("route-\(limit + 4).zip"))
	}

	@Test func routeNotificationsAreRateLimited() {
		var limiter = RouteNotificationLimiter(limit: 3, window: 600)
		let start = Date()
		let offsets: [TimeInterval] = [0, 1, 2, 3, 599, 600, 600.5, 601]
		let allowed = offsets.map { limiter.allow(at: start.addingTimeInterval($0)) }
		// Three, then nothing until the first leaves the ten-minute window, then one more for
		// each that leaves it.
		#expect(allowed == [true, true, true, false, false, true, false, true])
	}

	@Test func appLimitIsAFewPerTenMinutes() async {
		let limiter = await RouteDataPackageGenerator.notificationLimiter
		#expect(limiter.limit == 3)
		#expect(limiter.window == 600)
	}

	/// With the server off, a route off the mesh isn't decoded or saved.
	@MainActor
	@Test func routesAreIgnoredWhileTheServerIsOff() async throws {
		TAKServerManager.shared.stop()
		#expect(!TAKServerManager.shared.isRunning)
		// A uid of its own, so a file left by an earlier run can't make this pass.
		let uid = UUID().uuidString
		let saved = try #require(RouteDataPackageGenerator.routesFolder).appendingPathComponent("\(uid).zip")
		defer { try? FileManager.default.removeItem(at: saved) }

		let packet = try MeshtasticTAK.CotXmlParser().parse(takTestRouteXML.replacingOccurrences(of: "a3f58c21-91e4-4b76-8d5f-6291704835ab", with: uid))
		let payload = try MeshtasticTAK.TakCompressor().compress(packet)
		var data = DataMessage()
		data.portnum = .atakPluginV2
		data.payload = payload
		var meshPacket = MeshPacket()
		meshPacket.from = 0x1234_5678
		meshPacket.to = 0xFFFF_FFFF
		meshPacket.decoded = data
		AccessoryManager.shared.handleATAKPluginV2Packet(meshPacket)

		try await Task.sleep(nanoseconds: 1_500_000_000)
		#expect(!FileManager.default.fileExists(atPath: saved.path))
	}

	/// What the check above would find if the gate were gone: the same packet makes a package
	/// under that uid, so the test can fail.
	@Test func theIgnoredRouteWouldOtherwiseBeSaved() throws {
		let uid = UUID().uuidString
		let packet = try MeshtasticTAK.CotXmlParser().parse(takTestRouteXML.replacingOccurrences(of: "a3f58c21-91e4-4b76-8d5f-6291704835ab", with: uid))
		let payload = try MeshtasticTAK.TakCompressor().compress(packet)
		let xml = try #require(AccessoryManager.takClientXML(fromV2: try MeshtasticTAK.TakCompressor().decompress(payload)))
		let (fileName, _) = try #require(RouteDataPackageGenerator.generateDataPackage(routeXml: xml))
		#expect(fileName == "\(uid).zip")
	}

	/// Port 72 too: with the server off nothing is decoded and no callsign is remembered.
	@MainActor
	@Test func legacyTAKPacketsAreIgnoredWhileTheServerIsOff() async throws {
		TAKServerManager.shared.stop()
		let callsign = "OFF-\(UUID().uuidString)"
		var takPacket = MeshtasticProtobufs.TAKPacket()
		takPacket.contact.callsign = callsign
		takPacket.contact.deviceCallsign = "ANDROID-\(UUID().uuidString)"
		var data = DataMessage()
		data.portnum = .atakPlugin
		data.payload = try takPacket.serializedData()
		var meshPacket = MeshPacket()
		meshPacket.from = 0x1234_5678
		meshPacket.to = 0xFFFF_FFFF
		meshPacket.decoded = data
		AccessoryManager.shared.handleATAKPluginPacket(meshPacket)
		try await Task.sleep(nanoseconds: 300_000_000)
		#expect(TAKServerManager.shared.bridge?.lookupDeviceUID(forCallsign: callsign) == nil)
	}

	/// Anyone on the channel can send any number of callsigns; only so many are remembered.
	@MainActor
	@Test func rememberedCallsignsAreCapped() {
		let bridge = TAKMeshtasticBridge(accessoryManager: nil, takServerManager: nil)
		let limit = TAKMeshtasticBridge.maxKnownContacts
		let callsigns = (0..<(limit + 50)).map { "CS-\($0)" }
		for callsign in callsigns {
			bridge.registerContact(callsign: callsign, deviceUID: "UID-\(callsign)")
		}
		#expect(callsigns.filter { bridge.lookupDeviceUID(forCallsign: $0) != nil }.count == limit)
		// The newest is always kept, and a known callsign moving to a new device is just updated.
		#expect(bridge.lookupDeviceUID(forCallsign: callsigns.last!) == "UID-\(callsigns.last!)")
		bridge.registerContact(callsign: callsigns.last!, deviceUID: "UID-moved")
		#expect(bridge.lookupDeviceUID(forCallsign: callsigns.last!) == "UID-moved")
		#expect(callsigns.filter { bridge.lookupDeviceUID(forCallsign: $0) != nil }.count == limit)
	}

	/// A data package an earlier version left in Documents goes at launch, not only with Clear
	/// App Data: one made with imported certificates held the server's key and password.
	@Test func earlierVersionsDataPackageIsRemovedAtLaunch() throws {
		let documents = try #require(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
		let old = documents.appendingPathComponent("Meshtastic_TAK_Server.zip")
		try Data("old package".utf8).write(to: old)
		defer { try? FileManager.default.removeItem(at: old) }
		TAKServerManager.cleanUpAfterEarlierVersions()
		#expect(!FileManager.default.fileExists(atPath: old.path))
	}
}

@Suite("TAK links")
@MainActor
struct TAKLinkTests {

	@Test func takLinksDoNotOpenInStandardMode() {
		for path in ["tak", "takConfig"] {
			let router = Router()
			router.route(url: URL(string: "meshtastic:///settings/\(path)")!, expertMode: false)
			#expect(router.selectedTab == .settings)
			#expect(router.settingsPath.isEmpty)
		}
		// Other settings links are unchanged.
		let router = Router()
		router.route(url: URL(string: "meshtastic:///settings/appSettings")!, expertMode: false)
		#expect(router.settingsPath == [.appSettings])
	}

	@Test func takLinksOpenInExpertMode() {
		let router = Router()
		router.route(url: URL(string: "meshtastic:///settings/tak")!, expertMode: true)
		#expect(router.settingsPath == [.tak])
	}

	/// pangea:// links are all Pangea's own (invites, codes); none opens a settings screen.
	@Test func pangeaSchemeNeverReachesSettings() {
		let inbox = PangeaInbox.shared
		let wasComposing = inbox.isComposing
		#expect(inbox.handle(url: URL(string: "pangea:///settings/tak")!))
		#expect(inbox.isComposing == wasComposing)
		#expect(inbox.joinRequest == nil)
	}
}

@Suite("TAK CoT hardening")
struct TAKCoTHardeningTests {

	/// The server only speaks XML (version 0); it must not agree to switch a client to protobuf.
	@Test func protocolRequestVersionIsRead() {
		#expect(TAKConnection.requestedProtocolVersion("<event><detail><TakControl><TakRequest version='1'/></TakControl></detail></event>") == "1")
		#expect(TAKConnection.requestedProtocolVersion(#"<TakControl><TakRequest version="0"/></TakControl>"#) == "0")
		#expect(TAKConnection.requestedProtocolVersion("<event uid='x'/>") == nil)
	}

	/// Values from the mesh can't write markup into a TAK app's stream.
	@Test func everyAttributeIsEscaped() throws {
		let hostile = "x' evil='1'/><event uid='INJECTED"
		var message = CoTMessage(
			uid: "GeoChat.SENDER.\(hostile).MSG-1",
			type: "b-t-f\(hostile)",
			how: "h-g\(hostile)",
			contact: CoTContact(callsign: hostile, endpoint: hostile),
			chat: CoTChat(message: hostile, senderCallsign: hostile, chatroom: hostile)
		)
		message.remarks = hostile
		let xml = message.toXML()
		#expect(!xml.contains("evil='1'"))
		#expect(xml.components(separatedBy: "<event").count == 2)
		#expect(XMLParser(data: Data(xml.utf8)).parse())
		let parsed = try #require(CoTMessage.parse(from: xml))
		#expect(parsed.type == "b-t-f\(hostile)")
	}

	/// Control characters from the mesh can't be escaped into XML; they're dropped, so the event
	/// still parses and the TAK app's stream carries on.
	@Test func controlCharactersFromTheMeshCantBreakTheStream() throws {
		let hostile = ["bell\u{7}", "nul\u{0}x", "esc\u{1B}[31m", "ff\u{FFFF}", "fe\u{FFFE}"]
		for text in hostile {
			let message = CoTMessage(
				uid: "GeoChat.SENDER.All Chat Rooms.\(text)",
				type: "b-t-f",
				contact: CoTContact(callsign: text),
				chat: CoTChat(message: text, senderCallsign: text)
			)
			let xml = message.toXML()
			#expect(XMLParser(data: Data(xml.utf8)).parse(), "\(text.debugDescription)")
		}
		// What XML allows stays: tab, newline, carriage return, and any real character.
		#expect("a\tb\nc\rd é 🛰️ \u{10000}".xmlCharactersOnly == "a\tb\nc\rd é 🛰️ \u{10000}")
		#expect("bell\u{7}\u{1F}\u{FFFE}x".xmlCharactersOnly == "bellx")
	}

	/// The same for V2 packets, whose XML the TAK SDK builds.
	@Test func controlCharactersInV2PacketsAreDropped() throws {
		var packet = try MeshtasticTAK.CotXmlParser().parse(takTestPLI(uid: "TEST-V2-UID", callsign: "SAFE"))
		packet.callsign = "bad\u{7}\u{1B}callsign"
		let raw = MeshtasticTAK.CotXmlBuilder().build(packet)
		// The SDK alone leaves it unreadable.
		#expect(!XMLParser(data: Data(raw.utf8)).parse())
		let xml = try #require(AccessoryManager.takClientXML(fromV2: packet))
		#expect(XMLParser(data: Data(xml.utf8)).parse())
		#expect(xml.contains("badcallsign"))
		#expect(!xml.hasPrefix("<?xml"))
	}

	/// `&`, `<`, `>`, `'` or `"` followed by a combining mark is one character, and escaping a
	/// whole character at a time left it raw. Every path to a TAK app still escapes it.
	@Test func markupFollowedByACombiningMarkIsStillEscaped() throws {
		let marks = ["\u{301}", "\u{5B0}", "\u{FE0F}", "\u{20E3}"]
		let entities = ["&": "&amp;", "<": "&lt;", ">": "&gt;", "'": "&apos;", "\"": "&quot;"]
		for (special, entity) in entities {
			for mark in marks {
				let text = "caf\(special)\(mark) ok"
				let label = text.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ")
				#expect(Array(text.xmlEscaped.unicodeScalars) == Array("caf\(entity)\(mark) ok".unicodeScalars), "\(label)")

				// What the server writes for a chat, callsign and remarks from the mesh.
				var message = CoTMessage(
					uid: "GeoChat.SENDER.All Chat Rooms.\(text)",
					type: "b-t-f",
					contact: CoTContact(callsign: text),
					chat: CoTChat(message: text, senderCallsign: text)
				)
				message.remarks = text
				let xml = message.toXML()
				#expect(XMLParser(data: Data(xml.utf8)).parse(), "toXML \(label)")

				// Port 257: read back by CoTXMLParser and written again.
				let relayed = try #require(CoTMessage.parse(from: xml), "\(label)")
				#expect(Array((relayed.chat?.message ?? "").unicodeScalars) == Array(text.unicodeScalars), "\(label)")
				#expect(XMLParser(data: Data(relayed.toXML().utf8)).parse(), "relayed \(label)")

				// A route's name, read from its XML into the KML and manifest.
				let route = takTestRouteXML.replacingOccurrences(of: "Route Alpha", with: text.xmlEscaped)
				let kml = try #require(RouteDataPackageGenerator.generateKml(routeXml: route))
				#expect(Array(kml.routeName.unicodeScalars) == Array(text.unicodeScalars), "\(label)")
				#expect(XMLParser(data: Data(kml.kml.utf8)).parse(), "KML \(label)")
				let (_, zip) = try #require(RouteDataPackageGenerator.generateDataPackage(routeXml: route))
				#expect(XMLParser(data: try #require(try takZipEntries(zip)["MANIFEST/manifest.xml"])).parse(), "manifest \(label)")

				// V2: the SDK escapes the same way; what it gets wrong is dropped, not passed on.
				var packet = try MeshtasticTAK.CotXmlParser().parse(takTestPLI(uid: "TEST-V2-UID", callsign: "SAFE"))
				packet.callsign = text
				if let v2 = AccessoryManager.takClientXML(fromV2: packet) {
					#expect(XMLParser(data: Data(v2.utf8)).parse(), "V2 \(label)")
				} else {
					#expect(!XMLParser(data: Data(MeshtasticTAK.CotXmlBuilder().build(packet).utf8)).parse(), "V2 dropped \(label)")
				}
			}
		}
		// A mark anywhere else is ordinary text and goes through.
		var packet = try MeshtasticTAK.CotXmlParser().parse(takTestPLI(uid: "TEST-V2-UID", callsign: "SAFE"))
		packet.callsign = "Ame\u{301}lie"
		#expect(AccessoryManager.takClientXML(fromV2: packet)?.contains("Ame\u{301}lie") == true)
	}

	/// GeoChat.<sender>.<room>.<id>: the id is last. Taking the room gave every message one id.
	@Test func geoChatMessageIdIsTheLastPart() {
		let first = CoTMessage(uid: "GeoChat.ANDROID-1.All Chat Rooms.id-one", type: "b-t-f", chat: CoTChat(message: "one"))
		let second = CoTMessage(uid: "GeoChat.ANDROID-1.All Chat Rooms.id-two", type: "b-t-f", chat: CoTChat(message: "two"))
		#expect(first.toXML().contains("messageId='id-one'"))
		#expect(second.toXML().contains("messageId='id-two'"))
		#expect(first.toXML().contains("chatgrp uid0='ANDROID-1'"))
	}

	/// Numbers a TAK app sends that don't fit the wire fields are dropped or clamped, not trapped on.
	@MainActor
	@Test func outOfRangePositionsDoNotCrash() throws {
		let bridge = TAKMeshtasticBridge(accessoryManager: nil, takServerManager: nil)
		let offGlobe = CoTMessage(uid: "u", type: "a-f-G-U-C", latitude: 1000, longitude: 0, contact: CoTContact(callsign: "X"))
		#expect(bridge.convertToTAKPacket(cot: offGlobe) == nil)
		let notANumber = CoTMessage(uid: "u", type: "a-f-G-U-C", latitude: .nan, longitude: 0, contact: CoTContact(callsign: "X"))
		#expect(bridge.convertToTAKPacket(cot: notANumber) == nil)

		var extreme = CoTMessage(uid: "u", type: "a-f-G-U-C", latitude: 35, longitude: -85, hae: -1e30, contact: CoTContact(callsign: "X"))
		extreme.track = CoTTrack(speed: .infinity, course: 1e20)
		extreme.status = CoTStatus(battery: Int.max)
		let packet = try #require(bridge.convertToTAKPacket(cot: extreme))
		#expect(packet.pli.altitude == Int32.min)
		#expect(packet.pli.speed == 0)
		#expect(packet.pli.course == UInt32.max)
		#expect(packet.status.battery == 100)
		#expect(packet.pli.latitudeI == 350_000_000)
	}
}
