// Copyright (C) 2022 Garth Vander Houwen

import SwiftUI
import SwiftData
import OSLog
import TipKit
import MeshtasticProtobufs
import WatchConnectivity

@main
struct MeshtasticAppleApp: App {

#if os(iOS)
	@UIApplicationDelegateAdaptor(MeshtasticAppDelegate.self) private var appDelegate
#endif
	@StateObject var appState: AppState
	@StateObject private var lockdownCoordinator: LockdownCoordinator
	@ObservedObject private var legacyImport = LegacyStoreImport.shared
	private let persistenceController: PersistenceController?
	private let accessoryManager: AccessoryManager
	@Environment(\.scenePhase) var scenePhase

	private static let isRunningTests = NSClassFromString("XCTestCase") != nil || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
	private static let isChirpyOTADemo: Bool = {
		#if DEBUG
		return CommandLine.arguments.contains("--chirpy-ota-demo")
		#else
		return false
		#endif
	}()
	private static var shouldInitializeAppServices: Bool {
		!isRunningTests && !isChirpyOTADemo
	}
	init() {

		let persistenceController: PersistenceController? = Self.shouldInitializeAppServices ? PersistenceController.shared : nil
#if DEBUG
		let performanceSeedConfiguration = PerformanceSeedData.configuration
		if let performanceSeedConfiguration {
			PerformanceSeedData.prepareDefaults(for: performanceSeedConfiguration)
		}
		let performanceSeedDisablesDiscovery = performanceSeedConfiguration?.disableDiscovery == true
#else
		let performanceSeedDisablesDiscovery = false
#endif

		let appState = AppState()

		accessoryManager = AccessoryManager.shared
		accessoryManager.appState = appState

		// Lockdown coordinator. Constructed here so it lives at app scope and is
		// injected into the SwiftUI environment for views to observe. The sender
		// is wired after construction to avoid an init-time cycle with AccessoryManager.
		let lockdown = LockdownCoordinator()
		lockdown.setSender(accessoryManager)
		accessoryManager.lockdownCoordinator = lockdown
		self._lockdownCoordinator = StateObject(wrappedValue: lockdown)

		self._appState = StateObject(wrappedValue: appState)

		self.persistenceController = persistenceController
#if os(iOS)
		self.appDelegate.appState = appState
#endif

#if DEBUG
		if let persistenceController, let performanceSeedConfiguration {
			PerformanceSeedData.seedIfNeeded(
				using: persistenceController,
				configuration: performanceSeedConfiguration,
				appState: appState
			)
		}
		// Independent of the node performance seed: seeds a sample Discovery session with beacons
		// when launched with --meshtastic-seed-beacons, without resetting the store or blocking a
		// live radio connection.
		if let persistenceController {
			PerformanceSeedData.seedDiscoveryBeaconsIfRequested(using: persistenceController)
		}
#endif

		if Self.shouldInitializeAppServices {
			// Initialize map data manager
			MapDataManager.shared.initialize()

			// Initialize WatchConnectivity session
			_ = WatchSessionManager.shared
#if DEBUG
			// Show tips in development — but not during marketing screenshot capture, where TipKit
			// popovers would clutter the shots.
			if !CommandLine.arguments.contains("--marketing-capture") {
				try? Tips.resetDatastore()
			}
#endif
			// Pangea: an old store's chats are imported off the main thread. The window shows
			// "Updating your chats…" meanwhile, and nothing connects until it has saved
			// (connect(to:) waits for it too).
			let legacyImport = LegacyStoreImport.shared
			if let persistenceController, persistenceController.needsLegacyImport {
				legacyImport.start(into: persistenceController.container)
			}
			// Radio secrets an earlier version kept in the store move to the Keychain, after the
			// old chats' import, which can bring some in.
			if let persistenceController {
				// Keychain items outlive the app. With no store before this launch, what an earlier
				// install left there belongs to no radio here; before anything connects.
				if persistenceController.isNewStore {
					RadioSecretStore.shared.deleteAll()
				}
				Task {
					await legacyImport.waitUntilFinished()
					// The provisional store before the first unlock is empty: every secret would look
					// like one with no settings. The next launch does this.
					guard !legacyImport.needsFreeSpace, !persistenceController.isProvisionalPendingFirstUnlock else { return }
					let context = ModelContext(persistenceController.container)
					if RadioSecretStore.shared.moveSecretsOutOfStore(in: context) > 0 {
						await persistenceController.clearStoreLog()
					}
					RadioSecretStore.shared.removeSecretsWithoutSettings(in: context, keeping: Int64(UserDefaults.preferredPeripheralNum))
					// The same secrets in the old store copies kept on disk.
					await CoreDataMigrationService.clearSecretsFromKeptStores()
				}
			}
			// The removed docs translation uploader kept a GitHub token in the Keychain, and its
			// switch in UserDefaults.
			KeychainHelper.standard.deleteAll(service: KeychainHelper.retiredTranslationsService)
			UserDefaults.standard.removeObject(forKey: "participateInDistributedTranslations")
			// Map files shared to an earlier launch that closed before the user answered.
			Router.removeUnansweredInboxCopies()
			if !UserDefaults.firstLaunch {
				// If this is first launch, we will show onboarding screens which
				// Step through the authorization process. Do not start discovery
				// unitl this workflow completes, otherwise the discovery process
			// may trigger permission dialogs too soon.
				if !performanceSeedDisablesDiscovery {
					if legacyImport.holdsStore {
						let manager = accessoryManager
						Task {
							await legacyImport.waitUntilFinished()
							guard !legacyImport.needsFreeSpace else { return }
							manager.startDiscovery()
						}
					} else {
						accessoryManager.startDiscovery()
					}
				}
			}
#if DEBUG
			// Automated perf/stress testing: connect straight to a TCP radio (or replay
			// server) with `-meshtastic-connect-tcp <host[:port]>`, skipping the Connect
			// tab entirely. DEBUG-only, like the other automation hooks above.
			let arguments = ProcessInfo.processInfo.arguments
			if let flagIndex = arguments.firstIndex(of: "-meshtastic-connect-tcp"),
			   arguments.indices.contains(flagIndex + 1),
			   let tcpTransport = accessoryManager.transportForType(.tcp),
			   let device = tcpTransport.device(forManualConnection: arguments[flagIndex + 1]) {
				let manager = accessoryManager
				Task {
					// Give startup (container, transports, discovery) a beat to settle.
					try? await Task.sleep(for: .seconds(2))
					Logger.services.info("🧪 [App] Auto-connecting to TCP device \(device.identifier, privacy: .public) (launch argument)")
					try? await manager.connect(to: device)
				}
			}
#endif
		}
	}

	/// Runs the work the app owes at backgrounding — the main-context save, then the
	/// entity-cap eviction — under one background task assertion.
	///
	/// `beginBackgroundTask` is what asks iOS for time to finish work after the app leaves
	/// the screen. Both pieces need it: between them they are the app's heaviest SwiftData
	/// work and they start at the moment iOS begins charging for background CPU. The
	/// expiration handler fires shortly before the grant runs out and sets the flag the
	/// chunked eviction checks, so the pass ends at a committed boundary and whatever is
	/// left waits for the next background transition.
	///
	/// The save goes first and stays on the main actor: it is the one that must happen (it
	/// is flushing edits the user just made), while the eviction is housekeeping that can
	/// resume later.
	///
	/// On Mac Catalyst the assertion is a no-op the system accepts, so the same path runs
	/// everywhere without a platform branch here.
	private func startBackgroundMaintenance(_ persistenceController: PersistenceController) {
		// Numbered, because backgrounding twice in quick succession leaves two passes in
		// flight and each has its own grant. The handler quotes its own number so an older
		// pass expiring cannot stop a newer one.
		let generation = MeshPackets.beginMaintenance()
		var taskID = UIBackgroundTaskIdentifier.invalid
		taskID = UIApplication.shared.beginBackgroundTask(withName: "BackgroundMaintenance") {
			MeshPackets.expireMaintenance(generation)
			Logger.services.warning("🗄️ [Caps] Background time expired; eviction will stop at the next chunk")
		}
		Task { @MainActor in
			do {
				try persistenceController.container.mainContext.save()
				Logger.services.info("💾 [App] Saved SwiftData context when the app went to the background.")
			} catch {
				Logger.services.error("💥 [App] Failed to save context when the app goes to the background.")
			}
			await MeshPackets.shared.enforceEntityCapsAndSave()
			// Nothing to clear: the next pass takes a new number, which supersedes any
			// expiry recorded against this one.
			if taskID != .invalid {
				UIApplication.shared.endBackgroundTask(taskID)
			}
		}
	}

	var body: some Scene {
		WindowGroup {
			Group {
			if Self.isRunningTests {
				Color.clear
			} else if Self.isChirpyOTADemo {
				// Kept out of the release build's view type on purpose, not just behind a flag
				// that is false there: this type can never be on screen in release.
				#if DEBUG
				FirmwareUpdateGameDemoHost()
				#endif
			} else if let persistenceController {
				// Stays mounted across a node switch so this window's router survives.
				// The SwiftData tree unmounts inside MainScene.
				MainScene(persistenceController: persistenceController)
			}
			}
			.appAppearance()
			.onChange(of: lockdownCoordinator.state) { _, newState in
				// US-3: when the coordinator resolves to .lockNowAcknowledged
				// (either via inbound LOCKED status or a BLE disconnect race),
				// tear down the connection so the next reconnect re-auths.
				if case .lockNowAcknowledged = newState {
					Task { try? await accessoryManager.closeConnection() }
				}
			}
		}
		.onChange(of: scenePhase) { (_, newScenePhase) in
			// Also skipped in Chirpy OTA demo mode, where persistenceController is nil —
			// backgrounding the demo must not touch (or force-unwrap) SwiftData.
			guard Self.shouldInitializeAppServices, let persistenceController else { return }
			accessoryManager.isInBackground = (newScenePhase == .background)
			switch newScenePhase {
			case .background:
				Logger.services.info("🎬 [App] Scene is in the background")
				accessoryManager.appDidEnterBackground()
				// Entity-cap evictions run now, while no view is mid-render on the
				// doomed entities. Foregrounded, the packet actor defers them.
				//
				// Held under a background task assertion: this is the app's heaviest
				// SwiftData work and it starts at the moment iOS begins charging for
				// background CPU. Without the assertion there is no time granted and no
				// warning before the process is killed for the budget, which reads as a
				// Background High CPU termination. The expiration handler stops the
				// eviction on a committed chunk boundary instead.
				MeshPackets.appIsActive = false
				// Pangea: the store is the import's until it has saved.
				if !legacyImport.holdsStore {
					startBackgroundMaintenance(persistenceController)
				}
			case .inactive:
				Logger.services.info("🎬 [App] Scene is inactive")
			case .active:
				Logger.services.info("🎬 [App] Scene is active")
				MeshPackets.appIsActive = true
				accessoryManager.appDidBecomeActive()
				if !legacyImport.holdsStore {
					appState.refreshBadgeCount(context: persistenceController.container.mainContext)
				}
			@unknown default:
				Logger.services.error("🍎 [App] Apple must have changed something")
			}
		}
		.environmentObject(appState)
		.environmentObject(accessoryManager)
		.environmentObject(lockdownCoordinator)
		.environmentObject(MeshtasticAPI.shared)

			WindowGroup("Mesh Map", id: "meshmap-window") {
				// Gated on shouldInitializeAppServices (not just tests): in Chirpy OTA demo mode
				// persistenceController is nil, so building this scene would force-unwrap-crash.
				// Also gated on the database reset, for the same stale-bridge reason as the main
				// window: this scene's .modelContainer must unmount during a container swap.
				if Self.shouldInitializeAppServices, let persistenceController, !appState.isDatabaseResetting, !legacyImport.holdsStore {
					EventFirmwareTintScope {
						MapWindow()
							.id(appState.databaseResetID)
					}
					.appAppearance()
					.tint(Color.pangeaPrimary)
					.modelContainer(persistenceController.container)
					.environmentObject(appState)
					.environmentObject(accessoryManager)
					.environmentObject(lockdownCoordinator)
					.environmentObject(MeshtasticAPI.shared)
				}
			}
		.handlesExternalEvents(matching: [])
		.windowResizability(.contentMinSize)
		#if os(visionOS)
		.windowStyle(.plain)
		#endif
	}
}
