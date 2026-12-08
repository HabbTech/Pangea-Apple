//
//  UntrustedContentTests.swift
//  MeshtasticTests
//
//  Content that comes from someone else: profile photos, links in messages and docs,
//  map files, channel links, profile files and contact names. Each test feeds what an
//  attacker would send and checks the ordinary case still works.
//

import AppIntents
import Compression
import Foundation
import ImageIO
import MeshtasticProtobufs
import SwiftData
import Testing
import UIKit
import UniformTypeIdentifiers
import UserNotifications
@testable import Meshtastic

// MARK: - Profile photos

@Suite("Received photo formats")
struct ReceivedPhotoFormatTests {

	private func image(width: Int, height: Int) -> UIImage {
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
			UIColor.orange.setFill()
			context.fill(CGRect(x: 0, y: 0, width: width, height: height))
		}
	}

	private func encoded(_ type: UTType, width: Int = 64, height: Int = 64) -> Data? {
		guard let cgImage = image(width: width, height: height).cgImage else { return nil }
		let data = NSMutableData()
		guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
		CGImageDestinationAddImage(destination, cgImage, nil)
		guard CGImageDestinationFinalize(destination), data.length > 0 else { return nil }
		return data as Data
	}

	@Test func whatPangeaSendsIsAccepted() throws {
		let data = try #require(PhotoCompressor.avatarData(from: image(width: 400, height: 300)))
		let type = try #require(PhotoCompressor.avatarType(of: data))
		#expect(type == .heic || type == .jpeg)
		#expect(PhotoCompressor.isAcceptableAvatar(data))
		#expect(PhotoCompressor.avatarImage(from: data) != nil)
	}

	@Test func jpegAndHeicAreAccepted() throws {
		let jpeg = try #require(encoded(.jpeg))
		#expect(PhotoCompressor.avatarType(of: jpeg) == .jpeg)
		#expect(PhotoCompressor.isAcceptableAvatar(jpeg))
		// Not every simulator can write HEIC; when it can, the result is taken.
		if let heic = encoded(.heic) {
			#expect(PhotoCompressor.avatarType(of: heic) == .heic)
			#expect(PhotoCompressor.isAcceptableAvatar(heic))
			#expect(PhotoCompressor.avatarImage(from: heic) != nil)
		}
	}

	@Test func otherFormatsAreRefusedBeforeDecoding() throws {
		for type in [UTType.png, .tiff, .gif, .bmp] {
			let data = try #require(encoded(type), "could not write \(type.identifier)")
			#expect(PhotoCompressor.avatarType(of: data) == nil, "\(type.identifier)")
			#expect(!PhotoCompressor.isAcceptableAvatar(data), "\(type.identifier)")
			#expect(PhotoCompressor.avatarImage(from: data) == nil, "\(type.identifier)")
		}
	}

	@Test func aDisguisedFileIsRefused() throws {
		// JPEG's first bytes in front of a TIFF: the sniff says JPEG, ImageIO says otherwise.
		let tiff = try #require(encoded(.tiff))
		let disguised = Data([0xFF, 0xD8, 0xFF]) + tiff
		#expect(!PhotoCompressor.isAcceptableAvatar(disguised))
		#expect(PhotoCompressor.avatarImage(from: disguised) == nil)

		// An ISO media file of a brand Pangea never writes (AVIF).
		var avif = Data([0, 0, 0, 0x1C]) + Data("ftypavif".utf8)
		avif.append(Data(repeating: 0, count: 64))
		#expect(PhotoCompressor.avatarType(of: avif) == nil)
		#expect(!PhotoCompressor.isAcceptableAvatar(avif))
	}

	@Test func anotherCodecInsideAHeicIsRefused() throws {
		// Needs a HEIC encoder; most simulators have one.
		guard let heic = encoded(.heic) else { return }
		#expect(PhotoCompressor.holdsOnlyHEVC(heic))
		// A big one is written as a grid of HEVC tiles, which is still fine.
		let grid = try #require(encoded(.heic, width: 1600, height: 1600))
		#expect(PhotoCompressor.holdsOnlyHEVC(grid))
		if let fromUIKit = image(width: 300, height: 300).heicData() {
			#expect(PhotoCompressor.avatarType(of: fromUIKit) == .heic)
		}

		// The same file, its image item relabelled as AV1 or JPEG 2000.
		let item = try #require(heic.range(of: Data("hvc1".utf8)))
		for codec in ["av01", "j2k1", "jpeg"] {
			var relabelled = heic
			relabelled.replaceSubrange(item, with: Data(codec.utf8))
			#expect(PhotoCompressor.avatarType(of: relabelled) == nil, "\(codec)")
			#expect(!PhotoCompressor.isAcceptableAvatar(relabelled), "\(codec)")
			#expect(PhotoCompressor.avatarImage(from: relabelled) == nil, "\(codec)")
		}

		// An extra box at the top, such as an image sequence.
		var withMovie = heic
		withMovie.append(contentsOf: [0, 0, 0, 8] + Array("moov".utf8))
		#expect(PhotoCompressor.avatarType(of: withMovie) == nil)

		// Cut short.
		#expect(PhotoCompressor.avatarType(of: heic.prefix(heic.count / 2)) == nil)

		// A real AVIF with its brand changed to "heic", which ImageIO would decode as HEIC.
		if let avifType = UTType("public.avif"), let avif = encoded(avifType) {
			var disguised = avif
			disguised.replaceSubrange(8..<12, with: Data("heic".utf8))
			#expect(PhotoCompressor.avatarType(of: disguised) == nil)
			#expect(!PhotoCompressor.isAcceptableAvatar(disguised))
			#expect(PhotoCompressor.avatarImage(from: disguised) == nil)
		}
	}

	@Test func aLargeJpegStillDecodesSmall() throws {
		let big = try #require(encoded(.jpeg, width: 1600, height: 1600))
		// Too big to be kept from someone else...
		#expect(!PhotoCompressor.isAcceptableAvatar(big))
		// ...and never decoded past avatar size.
		let shown = try #require(PhotoCompressor.avatarImage(from: big))
		#expect(max(shown.size.width * shown.scale, shown.size.height * shown.scale) <= 256)
	}
}

// MARK: - Links in messages

@Suite("Links in received messages")
struct MessageLinkPolicyTests {

	private func links(in markdown: String) throws -> [URL] {
		let attributed = try AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
		return attributed.runs.compactMap(\.link)
	}

	/// The host the dialog shows for a web link, after checking Open goes to that same host.
	private func shownHost(_ url: URL) -> String? {
		guard case .confirmWeb(let host, let opened) = MessageLinkPolicy.action(for: url) else { return nil }
		var opens = opened.host(percentEncoded: true)?.lowercased() ?? ""
		if opens.hasSuffix(".") { opens.removeLast() }
		#expect(opens == host, "\(url.absoluteString) opens \(opened.absoluteString)")
		return host
	}

	private func shownHost(_ link: String) throws -> String? {
		shownHost(try #require(URL(string: link), "\(link)"))
	}

	@Test func aWebLinkShowsWhereItReallyGoes() throws {
		let url = try #require(try links(in: "[https://maps.apple.com/?q=shelter](https://evil.example/)").first)
		#expect(shownHost(url) == "evil.example")
		#expect(try shownHost("https://maps.apple.com@evil.example/login") == "evil.example")
		#expect(try shownHost("HTTPS://Evil.Example./a") == "evil.example")
		#expect(try shownHost("https://%65vil.example/") == "evil.example")
		#expect(try shownHost("https://apple.com%E3%80%82evil.com/") == "apple.com.evil.com")
		#expect(try shownHost("https://[::1]:8080/") == "::1")
	}

	@Test func aLookAlikeHostIsShownSpelledOut() throws {
		// "аpple.com" with a Cyrillic "а", written out and percent-encoded.
		let raw = try #require(try links(in: "[apple.com](https://\u{0430}pple.com/)").first)
		#expect(shownHost(raw) == "xn--pple-43d.com")
		let encoded = try #require(try links(in: "[apple.com](https://%D0%B0pple.com/)").first)
		#expect(shownHost(encoded) == "xn--pple-43d.com")
		// Bare in a message, as the detector links it.
		let bare = try links(in: generateMessageMarkdown(message: "see https://%D0%B0pple.com/ now"))
		#expect(bare.contains { shownHost($0) == "xn--pple-43d.com" })
		// A right-to-left name, percent-encoded.
		let arabic = try #require(try shownHost("https://%D8%A7%D9%84%D8%B9%D8%B1%D8%A8%D9%8A%D8%A9.com/"))
		#expect(arabic.hasPrefix("xn--"))
		// Open goes to the spelled-out host, with the rest of the link kept.
		guard case .confirmWeb(_, let opened) = MessageLinkPolicy.action(for: try #require(URL(string: "https://%D0%B0pple.com/x?y=1#z"))) else {
			Issue.record("expected a web link")
			return
		}
		#expect(opened.absoluteString == "https://xn--pple-43d.com/x?y=1#z")
	}

	@Test func aHostThatIsntANameIsRefused() throws {
		// A slash, an @, a colon, a space or a control character hidden in the host, a direction
		// override, and bytes that aren't text.
		for link in ["https://evil.com%2Fapple.com/", "https://a%40b.com/", "https://apple.com%3A443/", "https://%20apple.com/",
					 "https://ex%00ample.com/", "https://%E2%80%AEmoc.live/", "https://%FF.com/", "https://[fe80::1%25en0]/"] {
			let url = try #require(URL(string: link), "\(link)")
			#expect(MessageLinkPolicy.action(for: url) == .refuse, "\(link)")
			#expect(!MessageLinkPolicy.opens(url), "\(link)")
		}
	}

	@Test func otherSchemesAreNotOpened() throws {
		for link in ["foo://bar", "javascript:alert(1)", "ssh://host", "file:///etc/hosts", "sms:+15550100", "https://", "http:///path"] {
			let url = try #require(URL(string: link), "\(link)")
			#expect(MessageLinkPolicy.action(for: url) == .refuse, "\(link)")
		}
	}

	@Test func ordinaryLinksStillWork() throws {
		let detected = generateMessageMarkdown(message: "see https://meshtastic.org/docs or call 415-555-0100, or mail bob@example.com")
		let found = try links(in: detected)
		#expect(found.contains { shownHost($0) == "meshtastic.org" })
		#expect(found.contains { MessageLinkPolicy.action(for: $0) == .call })
		#expect(found.contains { MessageLinkPolicy.action(for: $0) == .mail })
		#expect(found.allSatisfy(MessageLinkPolicy.opens))
	}

	@Test func onlyLinksThatOpenLookLikeLinks() throws {
		for link in ["pangea://dm?code=abc", "meshtastic:///nodes?nodenum=3735928559", "https://meshtastic.org/e/#CgUYAyIBAQ",
					 "https://example.org/", "tel:4155550100", "mailto:bob@example.com"] {
			#expect(MessageLinkPolicy.opens(try #require(URL(string: link))), "\(link)")
		}
		for link in ["sms:+15550100", "foo://bar", "meshtastic:///settings/security", "meshtastic:///map", "https://evil.com%2Fapple.com/"] {
			#expect(!MessageLinkPolicy.opens(try #require(URL(string: link))), "\(link)")
		}
		#expect(MessageLinkPolicy.mentionedNode(in: try #require(URL(string: "meshtastic:///nodes?nodenum=3735928559"))) == 3735928559)
	}
}

// MARK: - Help pages

@Suite("Documentation page links")
struct DocLinkPolicyTests {

	private func opens(_ link: String, tapped: Bool = true, mainFrame: Bool = true) throws -> Bool {
		DocLinkPolicy.opensOutside(try #require(URL(string: link)), linkActivated: tapped, mainFrame: mainFrame)
	}

	@Test func tappedWebLinksAndAppScreensOpen() throws {
		#expect(try opens("https://meshtastic.org/docs"))
		#expect(try opens("http://example.org/"))
		#expect(try opens("meshtastic:///settings/about"))
		#expect(try opens("meshtastic:///nodes"))
		#expect(try opens("meshtastic:///map"))
	}

	@Test func nothingOpensUnlessTappedInThePage() throws {
		// A redirect, a script, or a frame loading by itself.
		#expect(!(try opens("https://example.org/", tapped: false)))
		#expect(!(try opens("https://example.org/", mainFrame: false)))
		#expect(!(try opens("meshtastic:///settings/about", tapped: false)))
	}

	@Test func keyCarryingAndForeignLinksNeverOpen() throws {
		#expect(!(try opens("meshtastic://e#CgUYAyIBAQ")))
		#expect(!(try opens("meshtastic:///e#CgUYAyIBAQ")))
		#expect(!(try opens("meshtastic:///v#CgUYAyIBAQ")))
		#expect(!(try opens("meshtastic:///settings/about#CgUYAyIBAQ")))
		#expect(!(try opens("pangea://group#abc")))
		#expect(!(try opens("javascript:alert(1)")))
		#expect(!(try opens("ssh://host")))
		#expect(!(try opens("https://")))
	}
}

// MARK: - Lock screen

@Suite("What works on a locked phone")
struct LockScreenTests {

	@Test @MainActor func notificationActionsNeedUnlocking() {
		let manager = LocalNotificationManager(removeDeliveredNotifications: { _ in })
		#expect(manager.thumbsUpAction.options.contains(.authenticationRequired))
		#expect(manager.thumbsDownAction.options.contains(.authenticationRequired))
		#expect(manager.replyInputAction.options.contains(.authenticationRequired))
	}

	// Siri, CarPlay and Shortcuts can send a message from a locked phone, as with Messages.
	@Test func messageIntentsWorkLocked() {
		#expect(MessageChannelIntent.authenticationPolicy == .alwaysAllowed)
		#expect(MessageNodeIntent.authenticationPolicy == .alwaysAllowed)
	}

	@Test func radioChangingIntentsNeedUnlocking() {
		let policies: [IntentAuthenticationPolicy] = [
			SendWaypointIntent.authenticationPolicy,
			RestartNodeIntent.authenticationPolicy,
			ShutDownNodeIntent.authenticationPolicy,
			FactoryResetNodeIntent.authenticationPolicy,
			DisconnectNodeIntent.authenticationPolicy,
			SaveChannelSettingsIntent.authenticationPolicy,
			AddContactIntent.authenticationPolicy,
			NodePositionIntent.authenticationPolicy
		]
		for policy in policies {
			#expect(policy == .requiresAuthentication)
		}
	}
}

// MARK: - Group membership

@Suite("Group membership for profile cards")
struct GroupPostMembershipTests {

	@Test @MainActor func onlyALivePostCounts() throws {
		let container = try ModelContainer(
			for: Schema(MeshtasticSchema.allModels),
			configurations: ModelConfiguration(isStoredInMemoryOnly: true)
		)
		let context = container.mainContext
		let reactor = UserEntity()
		reactor.num = 0x0E11_0001
		let replayed = UserEntity()
		replayed.num = 0x0E11_0002
		let poster = UserEntity()
		poster.num = 0x0E11_0003
		for user in [reactor, replayed, poster] {
			context.insert(user)
		}

		func message(_ id: Int64, from user: UserEntity, emoji: Bool = false, port: PortNum = .textMessageApp) {
			let entry = MessageEntity()
			entry.messageId = id
			entry.fromUser = user
			entry.channel = 2
			entry.messagePayload = emoji ? "👍" : "hi"
			entry.isEmoji = emoji
			entry.replyID = emoji ? 0x0E11_9999 : 0
			entry.portNum = Int32(port.rawValue)
			context.insert(entry)
		}
		message(0x0E11_1001, from: reactor, emoji: true)
		message(0x0E11_1002, from: replayed, port: .storeForwardApp)
		message(0x0E11_1003, from: poster)
		try context.save()

		#expect(!ProfileSync.hasPosted(reactor.num, in: 2, context: context))
		#expect(!ProfileSync.hasPosted(replayed.num, in: 2, context: context))
		#expect(ProfileSync.hasPosted(poster.num, in: 2, context: context))

		// The same people posting live do count.
		message(0x0E11_1004, from: reactor)
		message(0x0E11_1005, from: replayed)
		try context.save()
		#expect(ProfileSync.hasPosted(reactor.num, in: 2, context: context))
		#expect(ProfileSync.hasPosted(replayed.num, in: 2, context: context))
	}
}

// MARK: - Channel links

@Suite("Channel link radio warnings")
struct ChannelLinkRadioWarningTests {

	/// A radio as the app has it stored.
	private var current: Config.LoRaConfig {
		var config = Config.LoRaConfig()
		config.txEnabled = true
		config.region = .us
		return config
	}

	@Test func serialOnlyAndFanChangesAreShown() {
		var serial = current
		serial.serialHalOnly = true
		#expect(SaveChannelQRCode.loraWarnings(current: current, incoming: serial) == [
			String(localized: "Serial-only mode turned on: your radio will stop sending and receiving over the air.")
		])

		var fan = current
		fan.paFanDisabled = true
		#expect(SaveChannelQRCode.loraWarnings(current: current, incoming: fan) == [
			String(localized: "Amplifier fan turned off: a radio that has one may overheat when sending.")
		])

		var both = current
		both.serialHalOnly = true
		both.paFanDisabled = true
		#expect(SaveChannelQRCode.loraWarnings(current: current, incoming: both).count == 2)
	}

	@Test func anOrdinaryReplaceLinkSaysNothingAboutTheAmplifier() {
		// Most links carry the default, Off. Replace keeps the radio's own mode when it's known
		// (see RadioAmplifierModeTests), so no link mode is a change worth a line: not in the
		// sheet (the stored radio) and not in the Shortcut (the default when none is stored).
		for mode: Config.LoRaConfig.FEM_LNA_Mode in [.disabled, .enabled, .notPresent, .UNRECOGNIZED(7)] {
			var link = current
			link.femLnaMode = mode
			#expect(SaveChannelQRCode.loraWarnings(current: current, incoming: link).isEmpty, "\(mode)")
			var shortcutLink = SaveChannelQRCode.defaultLoRaConfig()
			shortcutLink.femLnaMode = mode
			#expect(SaveChannelQRCode.loraWarnings(current: SaveChannelQRCode.defaultLoRaConfig(), incoming: shortcutLink).isEmpty, "\(mode)")
		}
	}

	@Test func unchangedOrSaferValuesAreNotFlagged() {
		#expect(SaveChannelQRCode.loraWarnings(current: current, incoming: current).isEmpty)

		var fanOff = current
		fanOff.paFanDisabled = true
		fanOff.serialHalOnly = true
		// Same as the radio already has.
		#expect(SaveChannelQRCode.loraWarnings(current: fanOff, incoming: fanOff).isEmpty)
		// Turning the fan back on, or leaving serial-only mode, is no risk.
		var restored = fanOff
		restored.paFanDisabled = false
		restored.serialHalOnly = false
		#expect(SaveChannelQRCode.loraWarnings(current: fanOff, incoming: restored).isEmpty)
	}

	@Test func aShortcutWithNoStoredRadioStillWarns() {
		// What the Save Channel Settings action compares with when the radio's settings aren't stored.
		var silencing = SaveChannelQRCode.defaultLoRaConfig()
		silencing.txEnabled = false
		silencing.serialHalOnly = true
		let warnings = SaveChannelQRCode.loraWarnings(current: SaveChannelQRCode.defaultLoRaConfig(), incoming: silencing)
		#expect(warnings == [
			String(localized: "Transmit turned off: your radio will stop sending anything."),
			String(localized: "Serial-only mode turned on: your radio will stop sending and receiving over the air.")
		])
	}
}

// MARK: - Offline map files

@Suite("Offline map files from outside the app")
struct PMTilesHardeningTests {

	private let bounds = GeoBounds(minLon: -119.3, minLat: 40.7, maxLon: -119.1, maxLat: 40.9)

	/// Raw DEFLATE, the way gzip carries it.
	private func deflate(_ data: Data) throws -> Data {
		let capacity = data.count + 1024
		var output = Data(count: capacity)
		let written = output.withUnsafeMutableBytes { dst in
			data.withUnsafeBytes { src in
				compression_encode_buffer(
					dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
					src.bindMemory(to: UInt8.self).baseAddress!, data.count,
					nil, COMPRESSION_ZLIB
				)
			}
		}
		try #require(written > 0)
		return output.prefix(written)
	}

	/// A gzip member around `data`, stating `statedSize` as its inflated size.
	private func gzip(_ data: Data, statedSize: UInt32? = nil) throws -> Data {
		var member = Data([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF])
		member.append(try deflate(data))
		member.append(contentsOf: [0, 0, 0, 0]) // CRC, not checked
		var size = (statedSize ?? UInt32(truncatingIfNeeded: data.count)).littleEndian
		member.append(Data(bytes: &size, count: 4))
		return member
	}

	private func archive(
		root: Data,
		tileData: Data = Data(),
		maxZoom: Int = 15,
		gzipDirectories: Bool = false
	) -> Data {
		var header = PMTilesExtractor.buildHeader(
			rootDirOffset: 127, rootDirLength: UInt64(root.count),
			metadataOffset: 127 + UInt64(root.count), metadataLength: 0,
			tileDataOffset: 127 + UInt64(root.count), tileDataLength: UInt64(tileData.count),
			numTiles: 1, bounds: bounds, minZoom: 0, maxZoom: maxZoom,
			tileType: .png, tileCompression: .none
		)
		if gzipDirectories { header[97] = PMTilesCompression.gzip.rawValue }
		return header + root + tileData
	}

	private func write(_ data: Data) throws -> URL {
		let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pmtiles")
		try data.write(to: url)
		return url
	}

	@Test func aSoundArchiveIsAccepted() throws {
		let tile = Data("tile".utf8)
		let root = PMTilesExtractor.serializeDirectory([
			.init(tileID: PMTilesArchive.zxyToTileID(z: 10, x: 163, y: 357), offset: 0, length: UInt32(tile.count), runLength: 1)
		])
		let url = try write(archive(root: root, tileData: tile))
		defer { try? FileManager.default.removeItem(at: url) }
		let metadata = try OfflineMapImportValidator.validate(fileURL: url)
		#expect(metadata.maxZoom == 15)

		// And the same archive, its directory gzipped.
		let zipped = try write(archive(root: try gzip(root), tileData: tile, gzipDirectories: true))
		defer { try? FileManager.default.removeItem(at: zipped) }
		_ = try OfflineMapImportValidator.validate(fileURL: zipped)
		let reader = try #require(PMTilesArchive(url: zipped))
		#expect(reader.tileData(z: 10, x: 163, y: 357) == tile)
	}

	@Test func aRootDirectoryPastTheEndIsRefused() throws {
		let root = PMTilesExtractor.serializeDirectory([.init(tileID: 0, offset: 0, length: 4, runLength: 1)])
		var file = archive(root: root, tileData: Data("tile".utf8))
		file.removeLast(root.count + 2) // the header still claims the full directory
		let url = try write(file)
		defer { try? FileManager.default.removeItem(at: url) }
		#expect(throws: OfflineMapImportError.self) { try OfflineMapImportValidator.validate(fileURL: url) }
	}

	@Test func entriesPointingOutsideTheirSectionAreRefused() throws {
		let tooLong = PMTilesExtractor.serializeDirectory([.init(tileID: 0, offset: 0, length: 100, runLength: 1)])
		let url = try write(archive(root: tooLong, tileData: Data("tile".utf8)))
		defer { try? FileManager.default.removeItem(at: url) }
		#expect(throws: OfflineMapImportError.self) { try OfflineMapImportValidator.validate(fileURL: url) }

		// A leaf pointer into a leaf section the header says is empty.
		let leaf = PMTilesExtractor.serializeDirectory([.init(tileID: 0, offset: 0, length: 16, runLength: 0)])
		let leafURL = try write(archive(root: leaf, tileData: Data("tile".utf8)))
		defer { try? FileManager.default.removeItem(at: leafURL) }
		#expect(throws: OfflineMapImportError.self) { try OfflineMapImportValidator.validate(fileURL: leafURL) }
	}

	@Test func aDirectoryBombIsRefused() throws {
		// 32 MB of zeros squeezes to a few KB, past what a directory may inflate to.
		let bomb = try gzip(Data(count: 32 << 20))
		let url = try write(archive(root: bomb, gzipDirectories: true))
		defer { try? FileManager.default.removeItem(at: url) }
		#expect(throws: OfflineMapImportError.self) { try OfflineMapImportValidator.validate(fileURL: url) }
		// The reader refuses it too, rather than filling memory.
		let reader = try #require(PMTilesArchive(url: url))
		#expect(reader.tileData(z: 0, x: 0, y: 0) == nil)
	}

	@Test func aZoomNoTileIdFitsIsRefused() throws {
		let root = PMTilesExtractor.serializeDirectory([.init(tileID: 0, offset: 0, length: 4, runLength: 1)])
		let url = try write(archive(root: root, tileData: Data("tile".utf8), maxZoom: 40))
		defer { try? FileManager.default.removeItem(at: url) }
		#expect(throws: OfflineMapImportError.self) { try OfflineMapImportValidator.validate(fileURL: url) }
		// Looking one up at such a zoom doesn't trap either.
		_ = PMTilesArchive.zxyToTileID(z: 40, x: 1, y: 1)
		let reader = try #require(PMTilesArchive(url: url))
		#expect(reader.tileData(z: 40, x: 1, y: 1) == nil)
	}

	@Test func aStatedSizeIsOnlyAGuess() throws {
		// A gzip member claiming to inflate to almost 4 GB is read at its real size.
		let small = try gzip(Data("hello".utf8), statedSize: 0xFFFF_FFF0)
		#expect(PMTilesArchive.gunzip(small) == Data("hello".utf8))
		// One that really inflates past the limit is refused.
		let big = try gzip(Data(count: 8 << 20))
		#expect(PMTilesArchive.gunzip(big, limit: 1 << 20) == nil)
		#expect(PMTilesArchive.gunzip(big, limit: 16 << 20)?.count == 8 << 20)
	}

	@Test func aCountTheBytesCantHoldIsRefused() {
		// A varint count of 9,999,999 followed by nothing.
		var bytes: [UInt8] = []
		var value: UInt64 = 9_999_999
		while value >= 0x80 {
			bytes.append(UInt8(value & 0x7F) | 0x80)
			value >>= 7
		}
		bytes.append(UInt8(value))
		#expect(PMTilesArchive.deserializeDirectory(Data(bytes)).isEmpty)
	}

	@Test @MainActor func aFileFromOutsideWaitsForAYes() {
		let router = Router()
		let tab = router.selectedTab
		// Offline maps and overlays alike.
		for name in ["\(UUID().uuidString).pmtiles", "\(UUID().uuidString).mbtiles", "\(UUID().uuidString).geojson"] {
			let url = URL(fileURLWithPath: "/tmp/\(name)")
			router.importMapFile(url: url)
			#expect(router.pendingMapFile == url)
			#expect(router.selectedTab == tab)
			router.pendingMapFile = nil
		}
	}

	/// Files shared while one is being asked about wait their turn, inbox copies and all: none is
	/// let go unasked, and the same file opened again while it waits is asked about once.
	@Test @MainActor func filesThatArriveMeanwhileAreAskedAboutInTurn() throws {
		let documents = try #require(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
		let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
		try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
		let first = inbox.appendingPathComponent("\(UUID().uuidString).pmtiles")
		let second = inbox.appendingPathComponent("\(UUID().uuidString).geojson")
		let third = inbox.appendingPathComponent("\(UUID().uuidString).mbtiles")
		for file in [first, second, third] {
			try Data("map".utf8).write(to: file)
		}
		defer {
			for file in [first, second, third] {
				try? FileManager.default.removeItem(at: file)
			}
		}

		let router = Router()
		router.importMapFile(url: first)
		router.importMapFile(url: second)
		router.importMapFile(url: third)
		router.importMapFile(url: second)
		#expect(router.pendingMapFile == first)
		#expect(router.waitingMapFiles == [second, third])
		#expect(FileManager.default.fileExists(atPath: second.path))
		#expect(FileManager.default.fileExists(atPath: third.path))

		router.declineMapFile(first)
		#expect(!FileManager.default.fileExists(atPath: first.path))
		#expect(router.pendingMapFile == second)
		#expect(FileManager.default.fileExists(atPath: second.path))
		router.declineMapFile(second)
		#expect(router.pendingMapFile == third)
		router.declineMapFile(third)
		#expect(router.pendingMapFile == nil)
		#expect(router.waitingMapFiles.isEmpty)
		#expect(!FileManager.default.fileExists(atPath: third.path))

		// Declining a file opened in place (from Files) leaves the user's file alone.
		let own = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pmtiles")
		try Data("map".utf8).write(to: own)
		defer { try? FileManager.default.removeItem(at: own) }
		router.importMapFile(url: own)
		router.declineMapFile(own)
		#expect(router.pendingMapFile == nil)
		#expect(FileManager.default.fileExists(atPath: own.path))
	}

	/// After a yes, the next file is asked about once the one before is added or turned away, so
	/// its failure comes first rather than over another file's question. A file that arrives
	/// meanwhile still waits behind the ones before it.
	@Test @MainActor func theNextFileIsAskedAboutOnceTheOneBeforeIsDone() async throws {
		let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: directory) }
		let broken = directory.appendingPathComponent("broken.pmtiles")
		let next = directory.appendingPathComponent("next.geojson")
		let later = directory.appendingPathComponent("later.geojson")
		for file in [broken, next, later] {
			try Data("map".utf8).write(to: file)
		}

		let router = Router()
		router.importMapFile(url: broken)
		router.importMapFile(url: next)
		router.confirmMapFile(broken)
		#expect(router.pendingMapFile == nil)
		router.importMapFile(url: later)
		#expect(router.pendingMapFile == nil)
		#expect(router.waitingMapFiles == [next, later])

		let deadline = Date().addingTimeInterval(15)
		while router.pendingMapFile == nil, Date() < deadline {
			try await Task.sleep(for: .milliseconds(50))
		}
		#expect(router.mapImportFailure?.isOfflineMap == true)
		#expect(router.pendingMapFile == next)
		#expect(router.waitingMapFiles == [later])
	}

	/// Inbox copies left by a launch that closed before the user answered go at the next launch.
	/// One put there for this launch stays, and so does anything outside the inbox.
	@Test @MainActor func unansweredInboxCopiesGoAtTheNextLaunch() throws {
		let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
		try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: documents) }
		let copy = inbox.appendingPathComponent("shared.pmtiles")
		let own = documents.appendingPathComponent("mine.pmtiles")
		for file in [copy, own] {
			try Data("map".utf8).write(to: file)
		}

		// Put in the inbox after the cutoff: it's the file this launch was opened with.
		Router.removeUnansweredInboxCopies(documents: documents, addedBefore: Date().addingTimeInterval(-60))
		#expect(FileManager.default.fileExists(atPath: copy.path))

		// Put there before it: left from an earlier launch.
		Router.removeUnansweredInboxCopies(documents: documents, addedBefore: Date().addingTimeInterval(60))
		#expect(!FileManager.default.fileExists(atPath: copy.path))
		#expect(FileManager.default.fileExists(atPath: own.path))
	}

	@Test @MainActor func onlyTheCopyIOSMadeIsRemoved() throws {
		let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
		try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: documents) }

		let copy = inbox.appendingPathComponent("shared.pmtiles")
		let own = documents.appendingPathComponent("mine.pmtiles")
		for file in [copy, own] {
			try Data("map".utf8).write(to: file)
		}
		// A path that only looks like it's in the inbox.
		let escaping = URL(fileURLWithPath: inbox.path + "/../mine.pmtiles")
		#expect(!Router.isInboxCopy(escaping, documents: documents))
		Router.removeInboxCopy(of: escaping, documents: documents)
		Router.removeInboxCopy(of: own, documents: documents)
		#expect(FileManager.default.fileExists(atPath: own.path))

		#expect(Router.isInboxCopy(copy, documents: documents))
		Router.removeInboxCopy(of: copy, documents: documents)
		#expect(!FileManager.default.fileExists(atPath: copy.path))
	}
}

// MARK: - Ringtones and canned messages

@Suite("Ringtone and canned message limits")
struct PersonalizationClampTests {

	@Test func cannedMessagesAreCutToWhatTheFirmwareKeeps() {
		#expect(MeshPackets.clampedCannedMessages("hi|bye") == "hi|bye")
		let long = String(repeating: "a", count: 300)
		#expect(MeshPackets.clampedCannedMessages(long) == String(repeating: "a", count: 200))
		// Cut at a character, never through one.
		let straddling = String(repeating: "a", count: 199) + "é"
		#expect(MeshPackets.clampedCannedMessages(straddling) == String(repeating: "a", count: 199))
	}

	@Test func anImportedProfileIsCutToo() throws {
		var profile = DeviceProfile()
		profile.ringtone = "x:d=4,o=5,b=100:" + String(repeating: "c,", count: 300)
		profile.cannedMessages = String(repeating: "Help|", count: 100)
		let plan = try DeviceProfileImportPlan(profile: profile, currentUser: nil)

		var ringtone: String?
		var canned: String?
		for item in plan.items {
			switch item.payload {
			case .ringtone(let value): ringtone = value
			case .cannedMessagesText(let value): canned = value
			default: break
			}
		}
		#expect(try #require(ringtone).utf8.count <= 230)
		#expect(try #require(ringtone).hasPrefix("x:d=4,o=5,b=100:c,"))
		#expect(try #require(canned).utf8.count <= 200)

		// Short ones go as they are.
		var short = DeviceProfile()
		short.ringtone = "a:d=4,o=5,b=100:c"
		short.cannedMessages = "hi|bye"
		let shortPlan = try DeviceProfileImportPlan(profile: short, currentUser: nil)
		let payloads = shortPlan.items.map(\.payload)
		#expect(payloads.contains { if case .ringtone("a:d=4,o=5,b=100:c") = $0 { true } else { false } })
		#expect(payloads.contains { if case .cannedMessagesText("hi|bye") = $0 { true } else { false } })
	}
}

// MARK: - Contact names

@Suite("Names in add-contact confirmations")
struct ContactNameDrawingTests {

	@Test func stackedAccentsAreTrimmed() {
		let zalgo = "Z" + String(repeating: "\u{0301}\u{0316}", count: 40) + "oe"
		let shown = NewMessageSheet.oneLineName(zalgo)
		let first = shown.first.map { Array($0.unicodeScalars) } ?? []
		#expect(first.count <= 1 + NewMessageSheet.linkNameMarksPerCharacter)
		#expect(shown.hasSuffix("oe"))
	}

	@Test func charactersDrawnOutsideTheLineAreDropped() {
		#expect(NewMessageSheet.oneLineName("Al\u{FDFD}ice") == "Alice")
		#expect(NewMessageSheet.oneLineName("Bob \u{1242B}\u{12219}") == "Bob")
		#expect(NewMessageSheet.oneLineName("Eve\u{2E3B}") == "Eve")
		#expect(NewMessageSheet.oneLineName("\u{13000}\u{13430}\u{13001}") == "\u{13000}\u{13001}")
		// Circles drawn around everything before them.
		#expect(NewMessageSheet.oneLineName("Mallory\u{20DD}\u{20DD}") == "Mallory")
	}

	@Test func realNamesAreLeftAlone() {
		for name in ["Zoë Park", "Nguyễn Văn An", "ที่ดี", "Ελένη", "Jürgen", "李小龙", "1️⃣ Team", "👩🏽‍🚀 Ana", "José"] {
			#expect(NewMessageSheet.oneLineName(name) == name.precomposedStringWithCanonicalMapping, "\(name)")
		}
		// Decomposed accents are composed, not dropped.
		#expect(NewMessageSheet.oneLineName("Nguye\u{0302}\u{0303}n") == "Nguyễn")
	}
}

// MARK: - Docs translations

@Suite("No write token in the app")
struct NoBundledTokenTests {

	@Test func theAppBundlesNoSecretsFile() {
		#expect(Bundle.main.url(forResource: "secrets", withExtension: "json") == nil)
		#expect(Bundle.main.url(forResource: "Secrets", withExtension: "json") == nil)
	}
}

@Suite("Downloaded docs translations")
struct DownloadedDocTranslationTests {

	@Test func pagesFromAnEarlierVersionAreRemovedOnce() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let page = root.appendingPathComponent("es/html/user/messages.html")
		try FileManager.default.createDirectory(at: page.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data("<p>Hola</p>".utf8).write(to: page)
		defer { try? FileManager.default.removeItem(at: root) }
		let suite = "DownloadedDocTranslationTests.\(UUID().uuidString)"
		let defaults = try #require(UserDefaults(suiteName: suite))
		defer { defaults.removePersistentDomain(forName: suite) }

		TranslationCache.removeDownloadedTranslationsOnce(root: root, defaults: defaults)
		#expect(!FileManager.default.fileExists(atPath: root.path))

		// Pages translated on the device after that stay.
		try FileManager.default.createDirectory(at: page.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data("<p>Hola</p>".utf8).write(to: page)
		TranslationCache.removeDownloadedTranslationsOnce(root: root, defaults: defaults)
		#expect(FileManager.default.fileExists(atPath: page.path))
	}
}
