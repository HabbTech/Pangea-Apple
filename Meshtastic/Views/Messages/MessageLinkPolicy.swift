//
//  MessageLinkPolicy.swift
//  Pangea
//
//  What a tap on a link in a received message may do once Pangea's own links are handled.
//

import Foundation

enum MessageLinkPolicy {
	/// Where a tapped link goes.
	enum Action: Equatable {
		/// A web page. A message's link text can say anything, so the user is shown this host,
		/// the one the link really opens, and asked first. `url` is the link with its host
		/// spelled that same way, so what opens is what was shown.
		case confirmWeb(host: String, url: URL)
		/// A phone number. iOS itself asks before calling, showing the real number.
		case call
		/// An e-mail address. Mail opens a draft, and nothing is sent until the user sends it.
		case mail
		/// Anything else: another app's scheme, or a web link with no host or one that isn't a
		/// plain name once decoded. Not opened.
		case refuse
	}

	static func action(for url: URL) -> Action {
		switch url.scheme?.lowercased() {
		case "http", "https":
			guard let host = displayHost(of: url), let opened = openableURL(url, host: host) else { return .refuse }
			return .confirmWeb(host: host, url: opened)
		case "tel":
			return .call
		case "mailto":
			return .mail
		default:
			return .refuse
		}
	}

	/// Pangea's own links, which the message view handles itself before asking `action(for:)`:
	/// invites and @codes, mentions, and contact and channel links.
	static func isPangeaLink(_ url: URL) -> Bool {
		url.scheme?.lowercased() == PangeaCode.scheme
			|| mentionedNode(in: url) != nil
			|| ContactURLHandler.canHandle(url)
			|| MeshtasticChannelURL.canHandle(url)
	}

	/// Whether a tap on this link in a message does anything. One that doesn't is shown as
	/// plain text, so it doesn't look like a link.
	static func opens(_ url: URL) -> Bool {
		isPangeaLink(url) || action(for: url) != .refuse
	}

	/// The node an @mention links to, as meshtastic:///nodes?nodenum=<num>.
	static func mentionedNode(in url: URL) -> Int64? {
		guard url.scheme == "meshtastic",
			  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
			  components.path == "/nodes",
			  let value = components.queryItems?.first(where: { $0.name == "nodenum" })?.value else { return nil }
		return Int64(value)
	}

	/// Characters a host may hold once decoded and converted: a DNS name, in ASCII.
	private static let hostCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-_")

	/// The host as it will be looked up, lowercased, without a trailing dot, and in ASCII. A name
	/// in another script is shown in its xn-- form, so a look-alike of a familiar name doesn't
	/// pass for it. Foundation leaves a percent-encoded host as it is, and decoding it would show
	/// the look-alike, so it's decoded and converted here the way a browser does. Nil when the
	/// result isn't a plain name or an IP address.
	static func displayHost(of url: URL) -> String? {
		guard let encoded = url.host(percentEncoded: true),
			  let decoded = encoded.removingPercentEncoding else { return nil }
		var host = decoded
		if !decoded.unicodeScalars.allSatisfy(\.isASCII) {
			// Only letters in another script are converted. Anything else that was percent-encoded
			// (a slash, @, a space) can't be part of a name and stays to be refused below.
			guard decoded.lowercased().unicodeScalars.allSatisfy({ !$0.isASCII || hostCharacters.contains($0) }),
				  let converted = URL(string: "https://\(decoded)/")?.host(percentEncoded: false) else { return nil }
			host = converted
		}
		host = host.lowercased()
		if host.hasSuffix(".") { host.removeLast() }
		// An IPv6 address, which Foundation hands back without its brackets. Only one written
		// as it is: a percent-encoded colon is a name with a colon in it.
		let isIPv6 = encoded == decoded && host.contains(":")
		guard !host.isEmpty,
			  host.unicodeScalars.allSatisfy({ hostCharacters.contains($0) || (isIPv6 && ($0 == ":" || $0 == ".")) }) else { return nil }
		return host
	}

	/// The link with its host replaced by `host`, unless it already reads that way.
	private static func openableURL(_ url: URL, host: String) -> URL? {
		guard let encoded = url.host(percentEncoded: true),
			  encoded.contains("%") || !encoded.unicodeScalars.allSatisfy(\.isASCII) else { return url }
		guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
		components.percentEncodedHost = host
		return components.url
	}
}
