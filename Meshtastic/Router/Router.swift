import Combine
import SwiftData
import OSLog
import SwiftUI

@MainActor
class Router: ObservableObject {

	@Published
	var selectedTab: NavigationState.Tab

	/// Transient deep-link *command* for the Messages tab (carries the channelId/userNum payload).
	/// Set by `route(url:)` / restoration and consumed exactly once by the Messages view, which
	/// resolves it into a selected conversation and then clears it. Kept separate from
	/// `messagesSection` so the one-shot payload never reaches the sidebar selection and so a later
	/// tab re-appear can't re-resolve it and snap the user back into the notified conversation.
	@Published
	var messagesState: MessagesNavigationState?

	/// Durable, payload-free Messages sidebar/section selection (`.channels()` / `.directMessages()`
	/// / nil). Drives the sidebar `List` selection and the content column. Because it only ever
	/// holds payload-free values it always matches a sidebar row, keeping the collapsed
	/// `NavigationSplitView` back stack intact. Survives across tab switches; reset by `popToRoot`.
	@Published
	var messagesSection: MessagesNavigationState?

	@Published
	var mapState: MapNavigationState?

	@Published
	var settingsPath: [SettingsNavigationState] = []

	/// The control a search result asked for, cleared by the screen that honours it.
	/// Separate from `settingsPath` because the path is also how deep links and restored
	/// state name a screen, and neither singles out a control.
	///
	/// Set it through `navigate(toSetting:focusing:)` rather than directly: a request
	/// left behind by navigation that never reached the screen owning that field would
	/// be picked up later by whichever screen does own it.
	@Published
	private(set) var settingsFieldFocus: FieldIdentity?

	/// Opens a settings screen, optionally asking it to single out one control.
	/// Any earlier request is dropped, so only the most recent navigation can scroll.
	///
	/// Not checked against Expert Mode like links are (`linkOpens`): only settings search calls
	/// it, and search is Expert Mode's, and offers developer screens only where Settings lists them.
	func navigate(toSetting setting: SettingsNavigationState, focusing field: FieldIdentity? = nil) {
		settingsFieldFocus = field
		settingsPath = [setting]
	}

	/// Called by the screen that honoured the request, and by any navigation that did
	/// not come from a search result.
	func clearSettingsFieldFocus() {
		settingsFieldFocus = nil
	}

	@Published
	var discoveryShowHistory: Bool = false

	/// A map file (offline map or overlay) handed to the app from outside, waiting on the user to say yes.
	@Published
	var pendingMapFile: URL?

	/// Map files that arrived while another was being asked about or added, in the order they came.
	private(set) var waitingMapFiles: [URL] = []

	/// The map file the user said yes to, while it's being added.
	private var addingMapFile: URL?

	/// A map file the user agreed to add that couldn't be, and why.
	struct MapImportFailure {
		let isOfflineMap: Bool
		let message: String
	}

	@Published
	var mapImportFailure: MapImportFailure?

	/// Computed property that assembles the individual per-tab properties into a `NavigationState`.
	/// Provided for backward compatibility (e.g. tests) and convenience. Setting it opens any
	/// screen: only tests and the performance run's launch state do; links go through `route`.
	var navigationState: NavigationState {
		get {
			return NavigationState(
				selectedTab: selectedTab,
				messages: messagesState,
				nodeListSelectedNodeNum: selectedNodeNum,
				map: mapState,
				settings: settingsPath.last
			)
		}
		set {
			selectedTab = newValue.selectedTab
			messagesState = newValue.messages
			messagesSection = newValue.messages?.sidebarSection
			selectedNodeNum = newValue.nodeListSelectedNodeNum
			mapState = newValue.map
			if let setting = newValue.settings {
				settingsPath = [setting]
				settingsFieldFocus = nil
			} else {
				settingsPath = []
				settingsFieldFocus = nil
			}
		}
	}

	/// The currently selected node in the NavigationSplitView detail pane.
	@Published var selectedNodeNum: Int64?

	// MARK: Node Object ID Cache

	/// In-memory cache mapping node numbers to their SwiftData `PersistentIdentifier` for O(1) lookups.
	/// Thread-safe by virtue of Router's @MainActor isolation — all access is on the main thread.
	private var nodeObjectIDCache: [Int64: PersistentIdentifier] = [:]

	/// Updates the node cache from a set of fetched nodes. Call this when the node list changes.
	func updateNodeIndex<C: Collection>(from nodes: C) where C.Element: NodeInfoEntity {
		nodeObjectIDCache = Dictionary(
			nodes.map { ($0.num, $0.persistentModelID) },
			uniquingKeysWith: { _, new in new }
		)
	}

	/// Looks up a node using the in-memory cache for O(1) performance, falling back to a SwiftData fetch.
	func cachedNodeInfo(id: Int64, context: ModelContext) -> NodeInfoEntity? {
		if let persistentID = nodeObjectIDCache[id] {
			if let node = context.model(for: persistentID) as? NodeInfoEntity {
				return node
			}
			// Stale entry (object deleted or faulted) — evict and fall back to a fresh fetch
			nodeObjectIDCache.removeValue(forKey: id)
		}
		// Cache miss — fall back to standard fetch
		let node = getNodeInfo(id: id, context: context)
		if let node {
			nodeObjectIDCache[id] = node.persistentModelID
		}
		return node
	}

	private var cancellables: Set<AnyCancellable> = []

	init(
		navigationState: NavigationState = NavigationState(
			selectedTab: .connect
		)
	) {
		self.selectedTab = navigationState.selectedTab
		self.messagesState = navigationState.messages
		self.messagesSection = navigationState.messages?.sidebarSection
		if let num = navigationState.nodeListSelectedNodeNum {
			self.selectedNodeNum = num
		}
		self.mapState = navigationState.map
		if let setting = navigationState.settings {
			self.settingsPath = [setting]
			settingsFieldFocus = nil
		}

		$selectedTab.sink { tab in
			Logger.services.info("🛣 [App] Routed to \(tab.rawValue, privacy: .public)")
		}.store(in: &cancellables)
	}

	/// - Parameters:
	///   - expertMode: in standard mode a settings link opens only a screen standard mode lists;
	///     any other lands on the Settings list (see `linkOpens`).
	///   - developerBuild: whether this build shows the Developers section (debug and TestFlight).
	func route(
		url: URL,
		expertMode: Bool = UserDefaults.expertModeEnabled,
		developerBuild: Bool = Bundle.main.isDebug || Bundle.main.isTestFlight
	) {
		guard url.scheme == "meshtastic" else {
			Logger.services.error("🛣 [App] Received routing URL \(url, privacy: .public) with invalid scheme. Ignoring route.")
			return
		}
		guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
			Logger.services.error("🛣 [App] Received routing URL \(url, privacy: .public) with invalid host path. Ignoring route.")
			return
		}

		if components.path == "/messages" {
			routeMessages(components)
		} else if components.path == "/connect" {
			selectedTab = .connect
		} else if components.path == "/nodes" {
			routeNodes(components)
		} else if components.path == "/map" {
			routeMap(components)
		} else if components.path.hasPrefix("/settings") {
			routeSettings(components, expertMode: expertMode, developerBuild: developerBuild)
		} else {
			Logger.services.warning("🛣 [App] Failed to route url: \(url, privacy: .public)")
		}
	}

	// MARK: Routing Helpers

	private func routeMessages(
		_ components: URLComponents
	) {
		let channelId = components.queryItems?
			.first(where: { $0.name == "channelId" })?
			.value
			.flatMap(Int32.init)
		let userNum = components.queryItems?
			.first(where: { $0.name == "userNum" })?
			.value
			.flatMap(Int64.init)
		let messageId = components.queryItems?
			.first(where: { $0.name == "messageId" })?
			.value
			.flatMap(Int64.init)

		let state: MessagesNavigationState? = if let channelId {
			.channels(channelId: channelId, messageId: messageId)
		} else if let userNum {
			.directMessages(userNum: userNum, messageId: messageId)
		} else {
			nil
		}
		selectedTab = .messages
		messagesState = state
		messagesSection = state?.sidebarSection
	}

	private func routeNodes(_ components: URLComponents) {
		let nodeId = components.queryItems?
			.first(where: { $0.name == "nodenum" })?
			.value
			.flatMap(Int64.init)

		selectedTab = .nodes
		if let nodeId {
			selectedNodeNum = nodeId
		} else {
			selectedNodeNum = nil
		}
	}

	func navigateToNodeDetail(nodeNum: Int64) {
		Logger.services.info("🛣 [App] Direct route to node detail \(nodeNum, privacy: .public)")
		selectedTab = .nodes
		selectedNodeNum = nodeNum
	}

	func popToRoot(tab: NavigationState.Tab) {
		switch tab {
		case .messages:
			messagesState = nil
			messagesSection = nil
		case .nodes:
			selectedNodeNum = nil
		case .map:
			mapState = nil
		case .settings:
			settingsPath = []
			settingsFieldFocus = nil
		default:
			break
		}
	}

	/// Drops every detail stack in this window. Leaves `selectedTab` alone so a
	/// store reset can unmount doomed model objects without dragging every
	/// window onto the same tab.
	func popAllStacks() {
		popToRoot(tab: .messages)
		popToRoot(tab: .nodes)
		popToRoot(tab: .map)
		popToRoot(tab: .settings)
		discoveryShowHistory = false
	}

	private func routeMap(_ components: URLComponents) {
		let nodeId = components.queryItems?
			.first(where: { $0.name == "nodenum" })?
			.value
			.flatMap(Int64.init)
		let waypointId = components.queryItems?
			.first(where: { $0.name == "waypointId" })?
			.value
			.flatMap(Int64.init)
		let traceRouteId = components.queryItems?
			.first(where: { $0.name == "tracerouteId" })?
			.value
			.flatMap(Int64.init)

		selectedTab = .map
		mapState = if let nodeId {
			.selectedNode(nodeId)
		} else if let waypointId {
			.waypoint(waypointId)
		} else if let traceRouteId {
			.traceRoute(traceRouteId)
		} else {
			nil
		}
	}

	/// Takes a map file (GeoJSON overlay or offline map) handed to the app as a file URL — e.g. via
	/// "Open in Meshtastic" from the Share Sheet, the Files app, or a drag-and-drop — and, once the
	/// user agrees, imports it through the same pipeline as the in-app file picker. Called from
	/// `onOpenURL` for file URLs, which is a distinct path from `route(url:)` (that only handles
	/// `meshtastic://` scheme URLs).
	func importMapFile(url: URL) {
		// Pangea: anyone can AirDrop or share a map file, so it's only kept once the user agrees.
		// One question at a time: a file that arrives meanwhile is asked about after the one
		// before it is answered and, if it was a yes, added or turned away. The same file opened
		// again while it waits is asked about once.
		let known = [pendingMapFile, addingMapFile].compactMap { $0 } + waitingMapFiles
		guard !known.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) else {
			Logger.services.info("🗺️ [App] That map file is already waiting on the user.")
			return
		}
		waitingMapFiles.append(url)
		askAboutNextMapFile()
	}

	/// Puts the next waiting map file to the user once nothing is being asked about or added.
	private func askAboutNextMapFile() {
		guard pendingMapFile == nil, addingMapFile == nil, !waitingMapFiles.isEmpty else { return }
		pendingMapFile = waitingMapFiles.removeFirst()
	}

	/// The question about `url` has its answer.
	private func doneAsking(about url: URL) {
		if pendingMapFile == url {
			pendingMapFile = nil
		} else {
			waitingMapFiles.removeAll { $0 == url }
		}
	}

	/// The user agreed to keep the map file they were asked about. The next file is asked about
	/// once this one is added or turned away, so a failure isn't shown after another file's question.
	func confirmMapFile(_ url: URL) {
		doneAsking(about: url)
		addingMapFile = url
		if OfflineMapImportValidator.format(for: url) != nil {
			importOfflineMap(url: url)
		} else {
			importMapOverlay(url: url)
		}
	}

	/// The user said no, so nothing is kept, not even the copy iOS made for the app.
	func declineMapFile(_ url: URL) {
		doneAsking(about: url)
		Self.removeInboxCopy(of: url)
		askAboutNextMapFile()
	}

	/// A file the user said yes to is in, or was turned away (its failure is set by now).
	private func finishedAddingMapFile(_ url: URL) {
		if addingMapFile == url {
			addingMapFile = nil
		}
		askAboutNextMapFile()
	}

	private func importMapOverlay(url: URL) {
		selectedTab = .map

		Task {
			// Copied in or turned away: either way the copy iOS made for the app goes.
			defer {
				Self.removeInboxCopy(of: url)
				self.finishedAddingMapFile(url)
			}
			do {
				let metadata = try await MapDataManager.shared.processUploadedFile(from: url)
				Logger.services.info("🗺️ [App] Imported '\(metadata.originalName, privacy: .public)' (\(metadata.overlayCount, privacy: .public) overlays) via Open In.")
			} catch {
				Logger.services.error("🗺️ [App] Open In GeoJSON import failed: \(error.localizedDescription, privacy: .public)")
				await showMapImportFailure(MapImportFailure(isOfflineMap: false, message: error.localizedDescription))
			}
		}
	}

	/// Imports an offline basemap handed to the app through Files, AirDrop, or Open In.
	func importOfflineMap(url: URL) {
		selectedTab = .map
		let hasAccess = url.startAccessingSecurityScopedResource()
		Task { @MainActor in
			defer {
				if hasAccess { url.stopAccessingSecurityScopedResource() }
				Self.removeInboxCopy(of: url)
				self.finishedAddingMapFile(url)
			}
			do {
				let region = try await OfflineMapManager.shared.importOfflineMap(from: url)
				Logger.services.info("🗺️ [Offline] Imported '\(region.name, privacy: .private)' via Open In.")
			} catch {
				Logger.services.error("🗺️ [Offline] Map archive import failed: \(error.localizedDescription, privacy: .private)")
				await showMapImportFailure(MapImportFailure(isOfflineMap: true, message: error.localizedDescription))
			}
		}
	}

	/// The "Add" alert may still be closing, and SwiftUI won't show another until it has.
	private func showMapImportFailure(_ failure: MapImportFailure) async {
		try? await Task.sleep(for: .milliseconds(700))
		mapImportFailure = failure
	}

	/// Whether a file is the copy iOS put in Documents/Inbox when it was AirDropped or shared to
	/// the app. A file opened in place from Files is the user's own and never counts.
	static func isInboxCopy(_ url: URL, documents: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first) -> Bool {
		guard url.isFileURL, let documents else { return false }
		let inbox = documents.appendingPathComponent("Inbox", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
		return url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(inbox + "/")
	}

	static func removeInboxCopy(of url: URL, documents: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first) {
		guard isInboxCopy(url, documents: documents) else { return }
		do {
			try FileManager.default.removeItem(at: url)
		} catch {
			Logger.services.error("🗺️ [App] Couldn't remove a map file's inbox copy: \(error.localizedDescription, privacy: .public)")
		}
	}

	/// At launch: map files still waiting on the user when Pangea or its window closed. They were
	/// never agreed to, so their inbox copies go. Only ones put in the inbox before `cutoff`: a file
	/// Pangea is opened with is put there before the launch and only reaches a window after it.
	/// A file whose date added can't be read is left.
	static func removeUnansweredInboxCopies(
		documents: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
		addedBefore cutoff: Date = Date().addingTimeInterval(-10 * 60)
	) {
		guard let documents else { return }
		let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
		guard let files = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.addedToDirectoryDateKey]) else { return }
		for file in files {
			guard let added = (try? file.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate, added < cutoff else { continue }
			removeInboxCopy(of: file, documents: documents)
		}
	}

	/// The settings screens standard mode lists, the only ones a link opens there. Every other
	/// one, any added later included, is Expert Mode's: a web page, a QR code or another app
	/// can't drop someone into the radio, security or MQTT settings standard mode keeps from them.
	static let standardModeLinkDestinations: Set<SettingsNavigationState> = [
		.about, .appSettings, .routes, .routeRecorder, .firmwareUpdates
	]

	/// The Developers section's screens (file deleter, data browser, device links, tools).
	/// Settings lists them only in Expert Mode on debug and TestFlight builds. Backup Management
	/// isn't one: it's in Backup & Restore, in Expert Mode on every build.
	static let developerLinkDestinations: Set<SettingsNavigationState> = [
		.coreDataBrowser, .deviceLinks, .appFiles, .tools
	]

	/// Whether a link may open `destination`. One that may not lands on the Settings list; so
	/// do the app's own notification links to Logs and Security in standard mode.
	static func linkOpens(_ destination: SettingsNavigationState, expertMode: Bool, developerBuild: Bool) -> Bool {
		if developerLinkDestinations.contains(destination) {
			return expertMode && developerBuild
		}
		return expertMode || standardModeLinkDestinations.contains(destination)
	}

	private func routeSettings(_ components: URLComponents, expertMode: Bool, developerBuild: Bool) {
		let segments = components.path
			.split(separator: "/")
			.dropFirst()
			.map(String.init)

		let settingFromPath = segments.first
			.flatMap(SettingsNavigationState.init(rawValue:))
			.flatMap { Self.linkOpens($0, expertMode: expertMode, developerBuild: developerBuild) ? $0 : nil }

		selectedTab = .settings
		if let settingFromPath {
			settingsPath = [settingFromPath]
			settingsFieldFocus = nil
		} else {
			settingsPath = []
			settingsFieldFocus = nil
		}

		if settingFromPath == .localMeshDiscovery && segments.count > 1 && segments[1] == "history" {
			discoveryShowHistory = true
		}
	}
}

/// The open windows' routers.
///
/// A node switch has to pop detail views on every window before it touches the
/// store, and that pop has to happen in the call, not on a later `onChange`:
/// the views are still mounted, holding model objects the reset is about to
/// destroy. Each window registers the router it owns. This does not own a tab.
///
/// Not itself main-actor isolated: `AppState` is created and passed into the
/// packet actor, and a main-actor type cannot live on it. Every method hops
/// to the main actor before touching a router. The dictionary is only used
/// from those methods.
final class SceneRouters: @unchecked Sendable {
	private var routers: [UUID: Router] = [:]

	@MainActor
	@discardableResult
	func register(_ router: Router) -> UUID {
		let id = UUID()
		routers[id] = router
		return id
	}

	@MainActor
	func unregister(_ id: UUID) {
		routers.removeValue(forKey: id)
	}

	@MainActor
	func popAllStacks() {
		for router in Array(routers.values) {
			router.popAllStacks()
		}
	}
}
