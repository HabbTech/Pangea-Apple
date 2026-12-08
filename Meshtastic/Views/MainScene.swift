import OSLog
import SwiftData
import SwiftUI
import TipKit
import UIKit

/// One main window. Owns that window's navigation. The database, the radio,
/// and the badge stay on `AppState` and are shared with every other window.
struct MainScene: View {
	let persistenceController: PersistenceController
	@StateObject private var router = Router()
	@StateObject private var nodeFilters = NodeFilterParameters()
	@StateObject private var pairRadio = PairRadioPresenter()
	@ObservedObject private var legacyImport = LegacyStoreImport.shared
	@EnvironmentObject private var appState: AppState
	@EnvironmentObject private var accessoryManager: AccessoryManager
	@Environment(\.scenePhase) private var scenePhase
	@State private var saveChannelLink: SaveChannelLinkData?
	@State private var pendingContact: PendingContact?
	@State private var routerToken: UUID?
	/// The map file the "Add this map?" alert is asking about, and the import failure it's
	/// showing. The router keeps both until they're answered; these are only what's on screen.
	@State private var shownMapFile: URL?
	@State private var shownMapImportFailure: Router.MapImportFailure?
	@State private var hostWindow = WindowReference()

	/// TipKit configuration must run once per process. This view stays mounted
	/// across node switches; the flag is a backstop if a window is recreated.
	private static var hasConfiguredTips = false

	var body: some View {
		sceneContent
			.background(WindowReader(reference: hostWindow))
			// Pangea: above the reset gate below, so clearing the old radio's chats while pairing
			// a different one (which unmounts the store-bound tree) doesn't close the sheet before
			// its name/region step. Nothing in it reads the store through SwiftUI, so it needs no
			// .modelContainer; it gets its own copy of what it reads from the environment.
			.sheet(isPresented: $pairRadio.isPresented) {
				PairRadioSheet()
					.environmentObject(accessoryManager)
					.environmentObject(appState)
					.tint(Color.pangeaPrimary)
			}
			.environmentObject(router)
			.environmentObject(nodeFilters)
			.environmentObject(pairRadio)
			.onAppear {
				if routerToken == nil {
					routerToken = appState.sceneRouters.register(router)
					if let launch = appState.takeLaunchNavigation() {
						router.navigationState = launch
					}
				}
				// A notification can arrive before this window exists. `onChange`
				// does not replay the value it already holds.
				claimPendingRoute()
			}
			.onDisappear {
				guard let routerToken else { return }
				appState.sceneRouters.unregister(routerToken)
				self.routerToken = nil
			}
			.onOpenURL { url in
				Logger.mesh.debug("URL received")
				dispatchIncomingURL(url, fromActivity: false)
			}
			// Pangea: a map file opened from outside the app is kept only after a yes. Only its
			// buttons answer: closed any other way, it's asked again (`showMapAlertsWhenFree`).
			.alert(
				shownMapFile.map { OfflineMapImportValidator.format(for: $0) == nil } == true
					? LocalizedStringKey("Add this map overlay?")
					: LocalizedStringKey("Add this offline map?"),
				isPresented: Binding(
					get: { shownMapFile != nil },
					set: { if !$0 { shownMapFile = nil } }
				),
				presenting: shownMapFile
			) { url in
				Button("Add Map") {
					router.confirmMapFile(url)
				}
				Button("Cancel", role: .cancel) {
					router.declineMapFile(url)
				}
			} message: { url in
				Text("\"\(url.deletingPathExtension().lastPathComponent)\" will be saved on this device and shown on the map. Only add maps from people you trust.")
			}
			// Pangea: and if it couldn't be added, the same alert the in-app importers show.
			.alert(
				shownMapImportFailure?.isOfflineMap == false
					? LocalizedStringKey("Upload Error")
					: LocalizedStringKey("Couldn’t Import Offline Map"),
				isPresented: Binding(
					get: { shownMapImportFailure != nil },
					set: { if !$0 { shownMapImportFailure = nil } }
				),
				presenting: shownMapImportFailure
			) { _ in
				Button("OK", role: .cancel) {
					router.mapImportFailure = nil
				}
			} message: { failure in
				Text(failure.message)
			}
			.task(id: router.pendingMapFile != nil || router.mapImportFailure != nil) {
				await showMapAlertsWhenFree()
			}
			.onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { userActivity in
				Logger.mesh.debug("Browsing web user activity received")
				saveChannelLink = nil
				if let url = userActivity.webpageURL {
					dispatchIncomingURL(url, fromActivity: true)
				}
			}
			// Pangea: an open main window takes every link, so one opened from the map window
			// (Send Message on a profile) lands here instead of in a new main window.
			.handlesExternalEvents(preferring: ["*"], allowing: ["*"])
			.onChange(of: appState.pendingRoute?.id) { _, _ in
				claimPendingRoute()
			}
			.onChange(of: scenePhase) { _, phase in
				if phase == .active {
					claimPendingRoute()
				}
			}
			.task {
				// Pangea: placeholders saved by an earlier version as "Pangea 1a2b" go back to the
				// firmware default name. Its own context, so nothing on screen sees a half-done pass.
				// After the old store's import, which owns the store until it has saved.
				if legacyImport.holdsStore {
					await legacyImport.waitUntilFinished()
				}
				if !legacyImport.needsFreeSpace {
					renameOldPlaceholderNames(context: ModelContext(persistenceController.container))
				}
				// Skip TipKit during marketing screenshot capture so tip popovers never
				// appear in the shots (unconfigured TipKit displays nothing).
				if !Self.hasConfiguredTips, !CommandLine.arguments.contains("--marketing-capture") {
					Self.hasConfiguredTips = true
					try? Tips.configure(
						[
							.datastoreLocation(.applicationDefault),
							.displayFrequency(.immediate)
						]
					)
				}
			}
	}

	@ViewBuilder
	private var sceneContent: some View {
		if legacyImport.holdsStore {
			// Pangea: the old chats are still being imported (or the import ran out of space and
			// the store waits for the app to be reopened); nothing may read the store yet.
			LegacyImportPlaceholder(needsFreeSpace: legacyImport.needsFreeSpace)
				.onDisappear {
					appState.refreshBadgeCount(context: persistenceController.container.mainContext)
				}
		} else if appState.isDatabaseResetting {
			// Unmount the SwiftData-bound tree — including `.modelContainer` —
			// while a node switch clears the store. The modifier's bridge
			// observes save notifications process-wide and never rebinds; a
			// stale bridge traps on the next save. The
			// router stays on this view, above the gate, so the window keeps
			// its tab.
			DatabaseResettingPlaceholder(isErasingAppData: appState.isErasingAppData)
		} else {
			loadedContent
		}
	}

	private var loadedContent: some View {
		EventFirmwareTintScope {
			ContentView(
				appState: appState,
				router: router
			)
			.id(appState.databaseResetID)
			// The AccentColor asset alone doesn't reach every SwiftUI surface, so
			// tint the scene explicitly to keep the Fossil primary consistent.
			.tint(Color.pangeaPrimary)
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
			// Badge refresh reads the store, so it has to unmount with the
			// container during a node switch. Message lists, Siri, and CarPlay
			// all post this.
			.onReceive(
				NotificationCenter.default.publisher(for: .meshMessagesDidChange)
					.debounce(for: .seconds(1), scheduler: DispatchQueue.main)
			) { _ in
				appState.refreshBadgeCount(context: persistenceController.container.mainContext)
			}
		}
		.modelContainer(persistenceController.container)
		.environmentObject(appState)
		.environmentObject(accessoryManager)
		.environmentObject(router)
		.environmentObject(nodeFilters)
		.environmentObject(MeshtasticAPI.shared)
	}

	/// Notification taps land on `AppState` because the app delegate has no
	/// window. This window takes the route only while it is active, and clears
	/// it so another window does not navigate too.
	private func claimPendingRoute() {
		guard scenePhase == .active else { return }
		guard let url = appState.claimPendingRoute() else { return }
		dispatchIncomingURL(url, fromActivity: false)
	}

	/// Pangea: shows the question about a map file opened from outside, or why it couldn't be
	/// added, once nothing else is up in this window and setup is done, and again if something
	/// closed it before it was answered. An alert from here closes whatever sheet or cover is
	/// up below it (setup, the Lockdown and Firmware gates, Pair Radio, a message being
	/// written), and the gates don't come back on their own.
	private func showMapAlertsWhenFree() async {
		while router.pendingMapFile != nil || router.mapImportFailure != nil {
			// Also lets a sheet that opens with the window, as setup does, come up first.
			do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
			guard shownMapFile == nil, shownMapImportFailure == nil,
				  !UserDefaults.firstLaunch, !hostWindow.isPresenting else { continue }
			if let failure = router.mapImportFailure {
				shownMapImportFailure = failure
			} else {
				shownMapFile = router.pendingMapFile
			}
		}
	}

	private func dispatchIncomingURL(_ url: URL, fromActivity: Bool) {
		// Pangea: group invites, @codes and profile links first.
		if PangeaInbox.shared.handle(url: url) {
			return
		}
		if url.isFileURL {
			router.importMapFile(url: url)
		} else if ContactURLHandler.canHandle(url) {
			// Pangea: a contact link from a Pangea user opens as a chat invite.
			if let invite = PangeaCode.invite(from: url) {
				PangeaInbox.shared.open(invite)
			} else if let pending = ContactURLHandler.makePendingContact(from: url, accessoryManager: accessoryManager) {
				pendingContact = pending
			}
		} else if MeshtasticChannelURL.canHandle(url) {
			handleChannelLinkURL(url, fromActivity: fromActivity)
		} else if url.absoluteString.lowercased().contains("meshtastic:///") {
			router.route(url: url)
		}
	}

	@discardableResult
	private func handleChannelLinkURL(_ url: URL, fromActivity: Bool) -> Bool {
		saveChannelLink = nil

		guard MeshtasticChannelURL.canHandle(url) else {
			return false
		}

		let channelLink: MeshtasticChannelURL
		do {
			channelLink = try MeshtasticChannelURL.parse(url.absoluteString)
		} catch {
			Logger.mesh.error("Could not parse channel URL: \(error.localizedDescription, privacy: .public)")
			return false
		}

		saveChannelLink = SaveChannelLinkData(data: channelLink.payload, add: channelLink.addChannels)
		Logger.services.debug("Add Channel \(channelLink.addChannels, privacy: .public)")

		let source = fromActivity ? "User Activity" : "Open URL"
		Logger.mesh.debug("User wants to open a Channel Settings URL (\(source, privacy: .public))")
		return true
	}
}

/// The window a view is in. SwiftUI doesn't say whether a sheet, cover or alert is up in it;
/// the window's root view controller does.
@MainActor
final class WindowReference {
	weak var window: UIWindow?

	/// Whether anything is shown over the window's content: a sheet, a cover, an alert, a
	/// menu. Before the view is in a window, that isn't known, so it counts as yes.
	var isPresenting: Bool {
		guard let root = window?.rootViewController else { return true }
		return root.presentedViewController != nil
	}
}

/// Puts the window it's in into a `WindowReference`. Draws nothing and takes no touches.
private struct WindowReader: UIViewRepresentable {
	let reference: WindowReference

	func makeUIView(context: Context) -> ReaderView {
		let view = ReaderView()
		view.reference = reference
		view.isUserInteractionEnabled = false
		return view
	}

	func updateUIView(_ uiView: ReaderView, context: Context) {}

	final class ReaderView: UIView {
		var reference: WindowReference?

		override func didMoveToWindow() {
			super.didMoveToWindow()
			reference?.window = window
		}
	}
}
