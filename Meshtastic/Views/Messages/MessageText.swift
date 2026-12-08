import MeshtasticProtobufs
import OSLog
import SwiftUI
#if !targetEnvironment(macCatalyst)
import Translation
#endif

struct MessageText: View {
	@Environment(\.modelContext) private var context
	@EnvironmentObject var accessoryManager: AccessoryManager
	@EnvironmentObject private var router: Router

	let message: MessageEntity
	let tapBackDestination: MessageDestination
	let isCurrentUser: Bool
	let onReply: () -> Void
	let onTapback: () -> Void
	// State for handling channel URL sheet
	@State private var saveChannelLink: SaveChannelLinkData?
	@State private var pendingContact: PendingContact?
	@State private var isShowingDeleteConfirmation = false
	@State private var isShowingTranslationPresentation = false
	/// A web link waiting on "Open": the text of a link can say anything, so its real host is shown first.
	@State private var pendingWebLink: PendingWebLink?

	private struct PendingWebLink {
		let url: URL
		let host: String
	}

	var body: some View {
		messageContent
			.environment(\.openURL, OpenURLAction { url in
				handleURL(url)
			})
			.sheet(item: $saveChannelLink) { link in
				SaveChannelQRCode(
					channelSetLink: link.data,
					addChannels: link.add,
					accessoryManager: accessoryManager
				)
				.presentationDetents([.large])
				#if !targetEnvironment(macCatalyst)
				.presentationDragIndicator(.visible)
				#endif
			}
			.contactImportSheet($pendingContact, accessoryManager: accessoryManager)
			.confirmationDialog(
				"Are you sure you want to delete this message?",
				isPresented: $isShowingDeleteConfirmation,
				titleVisibility: .visible
			) {
				Button("Delete Message", role: .destructive) {
					deleteMessage()
				}
				Button("Cancel", role: .cancel) {}
			}
			.confirmationDialog(
				"Open this link?",
				isPresented: Binding(get: { pendingWebLink != nil }, set: { if !$0 { pendingWebLink = nil } }),
				titleVisibility: .visible,
				presenting: pendingWebLink
			) { link in
				Button("Open") {
					UIApplication.shared.open(link.url)
				}
				Button("Cancel", role: .cancel) {}
			} message: { link in
				Text("This link goes to \(link.host).")
			}
	}

	private var sourceMessageText: String {
		message.messagePayload ?? "EMPTY MESSAGE"
	}

	private var hasTranslatedText: Bool { message.hasTranslatedPayload }

	private var isShowingTranslatedText: Bool {
		message.isShowingTranslatedText
	}

	private var canTranslate: Bool {
		guard !sourceMessageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
		#if targetEnvironment(macCatalyst)
		return false
		#else
		if #available(iOS 17.4, macOS 14.4, *) {
			return true
		}
		return false
		#endif
	}

	private var messageContent: some View {
		#if !targetEnvironment(macCatalyst)
		if #available(iOS 17.4, macOS 14.4, *), canTranslate {
			return AnyView(
				baseMessageContent
					.translationPresentation(
						isPresented: $isShowingTranslationPresentation,
						text: sourceMessageText,
						attachmentAnchor: .rect(.bounds),
						arrowEdge: .top,
						replacementAction: { replacement in
							saveTranslatedText(replacement)
						}
					)
			)
		}
		#endif

		return AnyView(baseMessageContent)
	}

	private func colorLinks(in source: AttributedString) -> AttributedString {
		var result = source
		for run in result.runs {
			guard let link = run.link else { continue }
			// Pangea: a link a tap won't open is plain text, so it doesn't look like a dead link.
			guard MessageLinkPolicy.opens(link) else {
				result[run.range].link = nil
				continue
			}
			result[run.range].foregroundColor = linkColor
			if isCurrentUser {
				// Same colour as the text around it, so underlined to read as a link.
				result[run.range].underlineStyle = .single
			}
		}
		return result
	}

	/// Pangea: on the user's own Fossil bubble any blue is hard to read (the palette's link
	/// blue, and even a light one, are about 2:1 on it), so links there are white like the
	/// text, as in Messages. SwiftUI draws link runs in the tint, so both use this.
	private var linkColor: Color {
		isCurrentUser ? .white : Color("Colors/MeshtasticLink")
	}

	private var baseMessageContent: some View {
		// Pangea: @names of people in the chat become links to them first.
		let payload = MentionParser.resolveMentions(
			in: Mentions.linkify(message.displayedMarkdownPayload),
			context: context
		)
		return Group {
			if let attributed = try? AttributedString(markdown: payload, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
				Text(colorLinks(in: attributed))
			} else {
				Text(LocalizedStringKey(payload))
			}
		}
			// Never yield vertical space to row siblings: without this, a flexible sibling in the
			// message row (the tapback pill's ScrollView) could win the height auction and the
			// bubble text tail-truncated with "…" on long wrapping messages.
			.fixedSize(horizontal: false, vertical: true)
			.tint(linkColor)
			.padding(.vertical, 10)
			.padding(.horizontal, 8)
			.foregroundColor(isCurrentUser ? .white : Color("Colors/MeshtasticBubbleText"))
			.background(isCurrentUser ? Color.accentFill : Color("Colors/MeshtasticBubble"))
			.cornerRadius(15)
			.overlay(messageOverlays)
			.contextMenu {
				MessageContextMenuItems(
					message: message,
					tapBackDestination: tapBackDestination,
					isCurrentUser: isCurrentUser,
					isShowingDeleteConfirmation: $isShowingDeleteConfirmation,
					onTapback: onTapback,
					onReply: onReply,
					canTranslate: canTranslate,
						hasTranslatedText: hasTranslatedText,
					isShowingTranslatedText: isShowingTranslatedText,
					onTranslate: { isShowingTranslationPresentation = true },
						onToggleTranslatedText: { toggleTranslatedText() },
						onClearTranslation: { clearTranslation() }
				)
			}
	}
	
	/// A bottom-trailing status badge (encryption lock, signing shield, store-forward envelope) with
	/// its symbol, tint, and localized VoiceOver label.
	private struct CornerBadge: Identifiable {
		/// Symbols are distinct within a single message's badge set, so this is a stable identity.
		var id: String { symbol }
		let symbol: String
		let tint: Color
		let label: String
	}

	/// Bottom-trailing status badges (encryption lock, signing shield, store-forward envelope), laid out
	/// in a single row so they sit side by side instead of stacking on the same corner pixel when a
	/// message qualifies for more than one (e.g. a signed store-and-forward broadcast).
	///
	/// Symbols/tints are drawn per badge here; the underlying flags and labels come from
	/// `MessageEntity.activeStatusBadges`, the single source of truth shared with the message rows'
	/// combined `accessibilityLabel` (issue #016 T003).
	private var cornerBadges: [CornerBadge] {
		message.activeStatusBadges(destination: tapBackDestination, isCurrentUser: isCurrentUser).compactMap { badge in
			switch badge {
			// Lock = private: a PKI-encrypted DM.
			case .encrypted:
				return CornerBadge(symbol: "lock.circle.fill", tint: .green, label: badge.label)
			// Shield = authentic: a radio-verified, XEdDSA-signed broadcast. Affirmative only —
			// unsigned traffic shows nothing, and the ingest path only sets the flag on broadcasts,
			// never DMs.
			case .verified:
				return CornerBadge(symbol: "checkmark.shield.fill", tint: .green, label: badge.label)
			case .storeForward:
				return CornerBadge(symbol: "envelope.circle.fill", tint: .gray, label: badge.label)
			case .detectionSensor, .translated:
				// Rendered as their own overlays below, not as corner badges.
				return nil
			}
		}
	}

	@ViewBuilder
	private var messageOverlays: some View {
		let badges = cornerBadges
		if !badges.isEmpty {
			VStack(alignment: .trailing) {
				Spacer()
				HStack(spacing: 2) {
					Spacer()
					ForEach(badges) { badge in
						Image(systemName: badge.symbol)
							.symbolRenderingMode(.palette)
							.foregroundStyle(.white, badge.tint)
							.font(.system(size: 20))
							.accessibilityLabel(badge.label)
					}
				}
				.offset(x: 8, y: 8)
			}
		}
		if message.isDetectionSensorMessage(destination: tapBackDestination) {
			Image(systemName: "sensor.fill")
				.padding()
				.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
				.foregroundStyle(Color.orange)
				.symbolRenderingMode(.multicolor)
				.symbolEffect(.variableColor.reversing.cumulative, options: .repeat(20).speed(3))
				.offset(x: 20, y: -20)
				.accessibilityLabel(MessageEntity.StatusBadge.detectionSensor.label)
		}
		if isShowingTranslatedText {
			Image(systemName: "translate")
				.font(.system(size: 20))
				.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
				.foregroundStyle(Color.blue)
				.symbolRenderingMode(.hierarchical)
				.offset(x: 38, y: 8)
				.accessibilityLabel(MessageEntity.StatusBadge.translated.label)
		}
	}

	private func handleURL(_ url: URL) -> OpenURLAction.Result {
		saveChannelLink = nil
		// Pangea: mentions and group invites open right here instead of going out to the system and back.
		if PangeaInbox.shared.handle(url: url, fromMessage: true) {
			return .handled
		}
		// Handle meshtastic:/// deep links — node navigation from @mention taps
		if let nodeNum = MessageLinkPolicy.mentionedNode(in: url) {
			router.navigateToNodeDetail(nodeNum: nodeNum)
			return .handled
		}
		var addChannels = false
		if ContactURLHandler.canHandle(url) {
			if let pending = ContactURLHandler.makePendingContact(from: url, accessoryManager: accessoryManager) {
				pendingContact = pending
			}
			return .handled // Prevent default browser opening
		} else if MeshtasticChannelURL.canHandle(url) {
			do {
				let channelLink = try MeshtasticChannelURL.parse(url.absoluteString)
				addChannels = channelLink.addChannels
				self.saveChannelLink = SaveChannelLinkData(data: channelLink.payload, add: addChannels)
				Logger.services.debug("Add Channel: \(addChannels, privacy: .public)")
				Logger.mesh.debug("Opening Channel Settings URL")
				return .handled // Prevent default browser opening
			} catch {
				Logger.services.error("Invalid channel URL: \(error.localizedDescription, privacy: .public)")
				return .discarded
			}
		}
		// Pangea: anything else came from whoever sent the message. Web links open only after the
		// user sees where they really go; phone numbers and e-mail addresses go to apps that ask
		// first; other apps' schemes aren't opened at all.
		switch MessageLinkPolicy.action(for: url) {
		case .confirmWeb(let host, let opened):
			pendingWebLink = PendingWebLink(url: opened, host: host)
			return .handled
		case .call, .mail:
			return .systemAction
		case .refuse:
			Logger.services.info("Not opening a message link with scheme \(url.scheme ?? "none", privacy: .public)")
			return .discarded
		}
	}

	private func deleteMessage() {
		context.delete(message)
		do {
			try context.save()
		} catch {
			Logger.data.error("Failed to delete message \(message.messageId, privacy: .public): \(error.localizedDescription, privacy: .public)")
		}
	}

	private func saveTranslatedText(_ replacement: String) {
		message.messagePayloadTranslated = replacement
		message.messagePayloadTranslatedMarkdown = generateMessageMarkdown(message: replacement)
		message.showTranslatedMessage = true

		do {
			try context.save()
		} catch {
			Logger.data.error("Failed to save translated message \(message.messageId, privacy: .public): \(error.localizedDescription, privacy: .public)")
		}
	}

	private func toggleTranslatedText() {
		guard hasTranslatedText else { return }
		message.showTranslatedMessage.toggle()

		do {
			try context.save()
		} catch {
			Logger.data.error("Failed to toggle translated message \(message.messageId, privacy: .public): \(error.localizedDescription, privacy: .public)")
		}
	}

	private func clearTranslation() {
		message.messagePayloadTranslated = nil
		message.messagePayloadTranslatedMarkdown = nil
		message.showTranslatedMessage = false

		do {
			try context.save()
		} catch {
			Logger.data.error("Failed to clear translated message \(message.messageId, privacy: .public): \(error.localizedDescription, privacy: .public)")
		}
	}
}
