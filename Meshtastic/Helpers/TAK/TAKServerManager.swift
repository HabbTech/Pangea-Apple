//
//  TAKServerManager.swift
//  Pangea
//
//  Created by niccellular 12/26/25
//

import Foundation
import Network
import OSLog
import Combine
import SwiftUI
import SwiftData
import MeshtasticProtobufs

enum TAKServerError: LocalizedError {
	case noServerCertificate
	case noClientCACertificate
	case tlsConfigurationFailed
	case listenerFailed(String)
	case clientNotFound
	case notRunning
	case primaryChannelInvalid(String)
	case expertModeOff
	case certificateSetupFailed(String)
	case certificateRenewalFailed(String)

	var errorDescription: String? {
		switch self {
		case .noServerCertificate:
			return String(localized: "No server certificate. Reset TAK Certificates, or import a server .p12.")
		case .noClientCACertificate:
			return String(localized: "No CA to check TAK apps against. Reset TAK Certificates, or import your CA (.pem).")
		case .expertModeOff:
			return String(localized: "The TAK Server only runs in Expert Mode.")
		case .certificateSetupFailed(let reason):
			return String(localized: "Couldn't set up the TAK certificates: \(reason)")
		case .certificateRenewalFailed(let reason):
			return String(localized: "Couldn't make new TAK certificates (\(reason)). The server keeps using the current ones until they expire. Pangea tries again when the server next starts or when you open Pangea.")
		case .tlsConfigurationFailed:
			return String(localized: "Couldn't set up TLS for the TAK Server.")
		case .listenerFailed(let reason):
			return String(localized: "Couldn't start the TAK Server: \(reason)")
		case .clientNotFound:
			return String(localized: "That TAK app isn't connected.")
		case .notRunning:
			return String(localized: "The TAK Server isn't running.")
		case .primaryChannelInvalid(let reason):
			return reason
		}
	}
}

struct PrimaryChannelIssue: Identifiable {
	let id = UUID()
	let title: String
	let description: String
	let canAutoFix: Bool
}

/// Manages the TAK Server lifecycle, TLS connections, and client management
/// Runs on MainActor for thread safety, following the AccessoryManager pattern
@MainActor
final class TAKServerManager: ObservableObject {

	// MARK: - Published State

	@Published private(set) var isRunning = false
	@Published private(set) var connectedClients: [TAKClientInfo] = []
	@Published var lastError: String?
	@Published private(set) var primaryChannelIssues: [PrimaryChannelIssue] = []
	@Published private(set) var readOnlyMode = false
	
	/// User toggle for read-only mode - locked to true if channel has issues
	@AppStorage("takServerReadOnly") var userReadOnlyMode = false {
		// Pangea: once the user sets it, it's theirs, so a later valid check leaves it alone.
		didSet { readOnlyForcedByCheck = false }
	}

	/// Pangea: whether `userReadOnlyMode` is on only because the channel check turned it on,
	/// so the check turns it off again once the channel is fine.
	@AppStorage("takServerReadOnlyForced") private(set) var readOnlyForcedByCheck = false
	
	/// Enable Mesh to CoT converter - bridges Pangea packets to TAK format
	@AppStorage("takServerMeshToCot") var meshToCotEnabled = false

	/// Set when the server made new certificates in place of expiring ones: TAK apps set up with
	/// the old data package can't connect until they get the new one. Cleared by downloading it.
	@AppStorage("takCertificatesRenewed") var certificatesRenewed = false

	// MARK: - Configuration (persisted via AppStorage)

	@AppStorage("takServerChannel") var channel: Int = 0

	@AppStorage("takServerEnabled") var enabled = false {
		didSet {
			Task {
				if enabled && listener == nil {
					try? await start()
				} else if !enabled && (listener != nil || isStarting) {
					// Also stops a start that's still making certificates.
					stop()
				}
			}
		}
	}

	/// Fixed port - always use TLS port 8089
	nonisolated static let defaultTLSPort = 8089
	static let defaultTCPPort = 8087  // Legacy, not used

	/// Port is fixed to 8089 (mTLS)
	var port: Int { Self.defaultTLSPort }

	/// Always use TLS/mTLS
	var useTLS: Bool { true }

	// MARK: - Bridge

	/// Bridge for converting between CoT and Pangea formats
	var bridge: TAKMeshtasticBridge?

	// MARK: - Private Properties

	private var listener: NWListener?
	private var connections: [ObjectIdentifier: TAKConnection] = [:]
	private var connectionTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
	private let queue = DispatchQueue(label: "tak.server", qos: .userInitiated)

	// Offline message queue — buffers mesh-originated CoT messages when no TAK
	// clients are connected, then drains them when a client reconnects. Entries
	// expire after offlineQueueTTL to avoid delivering stale situational data.
	//
	// Both parsed CoT messages (the `broadcast(_:)` path) and raw XML payloads
	// (the `broadcastRawXml(_:)` path used for V2 shapes / routes / markers
	// where detail elements survive only as wire bytes) get queued. Raw XML is
	// kept verbatim instead of being re-parsed to preserve <link point="..."/>
	// vertices and other elements that CoTMessage strips.
	private enum QueuedPayload {
		case message(CoTMessage)
		case rawXml(String)
	}
	private struct QueuedMessage {
		let payload: QueuedPayload
		let enqueuedAt: Date
	}
	private var offlineQueue: [QueuedMessage] = []
	private let offlineQueueTTL: TimeInterval = 5 * 60  // 5 minutes
	private let offlineQueueMaxSize = 50

	/// Set while `start` makes certificates, so a second start doesn't make another listener.
	private var isStarting = false
	/// Set while `renewCertificatesIfDue` makes certificates, so coming back to the app again
	/// meanwhile doesn't start another set.
	private var isRenewing = false
	/// Bumped by `stop`, so a start that was still making certificates doesn't open a listener after.
	private var lifecycle = 0
	/// Why the last start couldn't renew the certificates it's running on, kept as `lastError` once
	/// the listener is ready.
	private var renewalFailure: String?
	private var listeningPort = TAKServerManager.defaultTLSPort

	/// Expert Mode as last seen in UserDefaults, to act only when it changes.
	private var lastSeenExpertMode = TAKServerManager.storedExpertMode
	private var expertModeObserver: NSObjectProtocol?
	private var foregroundObserver: NSObjectProtocol?

	/// Read straight from UserDefaults: the change notification arrives while
	/// `UserDefaults.expertModeEnabled`'s setter is still running, and reading that property
	/// back then is an exclusivity violation (a crash).
	nonisolated static var storedExpertMode: Bool {
		UserDefaults.standard.bool(forKey: UserDefaults.Keys.expertModeEnabled.rawValue)
	}

	static let shared = TAKServerManager(observingExpertMode: true)

	/// - Parameter observingExpertMode: stop the server when Expert Mode goes off, and start it
	///   again (if enabled) when it comes back. Off only for test instances.
	init(observingExpertMode: Bool) {
		guard observingExpertMode else { return }
		expertModeObserver = NotificationCenter.default.addObserver(
			forName: UserDefaults.didChangeNotification, object: nil, queue: .main
		) { [weak self] _ in
			let expertMode = TAKServerManager.storedExpertMode
			Task { @MainActor in
				guard let self, expertMode != self.lastSeenExpertMode else { return }
				self.lastSeenExpertMode = expertMode
				self.applyExpertMode(expertMode)
			}
		}
		// A server left running would otherwise keep presenting certificates past their expiry.
		foregroundObserver = NotificationCenter.default.addObserver(
			forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
		) { [weak self] _ in
			Task { @MainActor in
				await self?.renewCertificatesIfDue()
			}
		}
	}

	/// TAK is part of Expert Mode: turning it off stops the server. Turning it back on starts the
	/// server again if it was enabled.
	func applyExpertMode(_ expertMode: Bool) {
		if !expertMode {
			guard listener != nil || isStarting || isRunning else { return }
			Logger.tak.info("Expert Mode is off, stopping the TAK Server")
			stop()
		} else if enabled && listener == nil && !isStarting {
			Task {
				do {
					try await start(expertMode: true)
				} catch {
					Logger.tak.error("Failed to start TAK Server with Expert Mode: \(error.localizedDescription)")
				}
			}
		}
	}

	// MARK: - Initialization

	/// Initialize the TAK server on app startup
	/// Call this from app initialization to restore server state
	func initializeOnStartup() {
		Self.cleanUpAfterEarlierVersions()

		guard enabled else {
			Logger.tak.debug("TAK Server not enabled, skipping startup")
			return
		}

		guard Self.storedExpertMode else {
			Logger.tak.debug("TAK Server enabled but Expert Mode is off, skipping startup")
			return
		}

		guard !isRunning else {
			Logger.tak.debug("TAK Server already running")
			return
		}

		Logger.tak.info("TAK Server enabled, starting on app launch")
		Task {
			do {
				try await start()
			} catch {
				Logger.tak.error("Failed to start TAK Server on startup: \(error.localizedDescription)")
			}
		}
	}

	/// At every launch, whether or not TAK is used now: removes a data package an earlier version
	/// left in Documents (one could hold an imported server key and its password), and has the
	/// certificate manager move Keychain items earlier versions stored to this device only
	/// (`TAKCertificateManager.init`), off the main thread.
	nonisolated static func cleanUpAfterEarlierVersions() {
		TAKDataPackageGenerator.removeLeftoverPackages()
		Task.detached(priority: .utility) {
			_ = TAKCertificateManager.shared
		}
	}

	// MARK: - Primary Channel Validation

	/// Check the primary channel for validity
	/// Returns true if the primary channel is valid for TAK server operation
	func checkPrimaryChannelValidity() {
		// Pangea: with no radio there's no channel to check, which isn't a channel problem.
		// Checked again once a radio has reported its channels (see `processFromRadio`).
		guard let deviceNum = AccessoryManager.shared.activeDeviceNum else {
			Logger.tak.debug("No radio connected, skipping the primary channel check")
			return
		}
		let context = PersistenceController.shared.context
		// Pangea: one MyInfo is kept per node heard, so pick the connected radio's.
		var descriptor = FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == deviceNum })
		descriptor.fetchLimit = 1
		
		var issues: [PrimaryChannelIssue] = []
		var isValid = true
		
		do {
			let myInfos = try context.fetch(descriptor)
			guard let myInfo = myInfos.first,
				  let primaryChannel = myInfo.channels.first(where: { $0.index == 0 || $0.role == 1 }) else {
				issues.append(PrimaryChannelIssue(
					title: "No Primary Channel",
					description: "No primary channel found on device",
					canAutoFix: false
				))
				isValid = false
				updateChannelStatus(issues: issues, isValid: isValid)
				return
			}
			
		let channelName = primaryChannel.name ?? ""
		let channelPsk = primaryChannel.psk ?? Data()
		let pskBase64 = channelPsk.base64EncodedString()
		
		if channelName.isEmpty {
			issues.append(PrimaryChannelIssue(
				title: "Unnamed Primary Channel",
				description: "TAK Server requires a private channel. Please set up a dedicated TAK channel (name 'TAK' recommended). Tap the button below to auto-configure.",
				canAutoFix: true
			))
			isValid = false
		}
		
		// Use byte length for encryption strength checks (not Base64 string length)
		let pskBytes = channelPsk.count
		if pskBytes == 0 {
			issues.append(PrimaryChannelIssue(
				title: "Public Channel Not Supported",
				description: "TAK Server requires a private channel with encryption. Public channels expose your location and messages. Tap the button below to set up a private TAK channel.",
				canAutoFix: true
			))
			isValid = false
		} else if channelPsk == Data([0x01]) {
			// Default key is single byte 0x01
			issues.append(PrimaryChannelIssue(
				title: "Default Encryption Key",
				description: "TAK Server requires a unique private channel key. The default key is not secure. Tap the button below to set up a proper private TAK channel.",
				canAutoFix: true
			))
			isValid = false
		} else if pskBytes < 16 {
			// Less than 128-bit (16 bytes)
			issues.append(PrimaryChannelIssue(
				title: "Weak Encryption Key",
				description: "TAK Server requires at least 128-bit encryption for your privacy. Tap the button below to set up a secure private TAK channel.",
				canAutoFix: true
			))
			isValid = false
		}
			
			updateChannelStatus(issues: issues, isValid: isValid)
			
		} catch {
			Logger.tak.error("Failed to fetch MyInfo for channel validation: \(error.localizedDescription)")
			issues.append(PrimaryChannelIssue(
				title: "Error Checking Channel",
				description: "Could not verify primary channel settings",
				canAutoFix: false
			))
			updateChannelStatus(issues: issues, isValid: false)
		}
	}
	
	private func updateChannelStatus(issues: [PrimaryChannelIssue], isValid: Bool) {
		primaryChannelIssues = issues
		readOnlyMode = !isValid
		
		let next = Self.readOnlyAfterCheck(isValid: isValid, userReadOnly: userReadOnlyMode, forced: readOnlyForcedByCheck)
		if next.userReadOnly != userReadOnlyMode {
			userReadOnlyMode = next.userReadOnly
		}
		readOnlyForcedByCheck = next.forced
		
		if !isValid && isRunning {
			Logger.tak.warning("TAK Server running in read-only mode due to primary channel issues")
		}
	}
	
	/// Pangea: read-only after a channel check. A failed check turns it on and remembers that
	/// it did; a passing one turns it off only if the check had turned it on, never when the
	/// user chose it.
	nonisolated static func readOnlyAfterCheck(isValid: Bool, userReadOnly: Bool, forced: Bool) -> (userReadOnly: Bool, forced: Bool) {
		if !isValid {
			return userReadOnly && !forced ? (true, false) : (true, true)
		}
		return forced ? (false, false) : (userReadOnly, false)
	}

	/// Check if TAK client messages should be forwarded to mesh
	var shouldForwardTAKToMesh: Bool {
		return !userReadOnlyMode
	}

	// MARK: - Server Lifecycle

	/// Start the TAK server: mutual TLS on 127.0.0.1, so only TAK apps on this device that hold
	/// a client certificate from an accepted CA can connect.
	/// - Parameters:
	///   - expertMode: TAK is part of Expert Mode, so the server doesn't start outside it.
	///   - certificates: where the certificates come from; replaced only by tests.
	///   - port: 8089, TAK's TLS port; replaced only by tests.
	func start(
		expertMode: Bool = TAKServerManager.storedExpertMode,
		certificates: TAKCertificateManager = .shared,
		port: Int = TAKServerManager.defaultTLSPort
	) async throws {
		guard expertMode else {
			Logger.tak.info("Not starting the TAK Server: Expert Mode is off")
			throw TAKServerError.expertModeOff
		}
		guard listener == nil, !isStarting else {
			Logger.tak.info("TAK Server already running")
			return
		}
		isStarting = true
		defer { isStarting = false }
		let startedLifecycle = lifecycle

		checkPrimaryChannelValidity()

		Logger.tak.info("Starting TAK Server on port \(port) (TLS mode)")

		// This install's certificates are made the first time the server starts, off the main
		// thread: three RSA keys take a moment. Clear App Data meanwhile throws the new set away.
		let eraseCount = certificates.eraseCount
		let made = await Task.detached(priority: .userInitiated) {
			Result { try TAKServerManager.ensureCertificates(certificates, eraseCount: eraseCount) }
		}.value
		// Said even when the server was stopped meanwhile: the new set is stored either way, and
		// data packages shared before no longer connect. Not after a Clear App Data, which removed it.
		if case .success(let result) = made, result.replaced, certificates.eraseCount == eraseCount {
			certificatesWereRenewed(certificates)
		}
		// Stopped, or started elsewhere, while the certificates were being made.
		guard startedLifecycle == lifecycle, listener == nil else { return }
		renewalFailure = nil
		if case .failure(let error) = made {
			// A failed renewal leaves the set in use as it was. While that's still valid the server
			// runs on it and says why it couldn't renew, rather than going off a month early.
			guard certificates.hasUsableGeneratedCertificates() else {
				let failure = TAKServerError.certificateSetupFailed(error.localizedDescription)
				lastError = failure.localizedDescription
				enabled = false
				throw failure
			}
			Logger.tak.error("Couldn't renew the TAK certificates, keeping the current ones: \(error.localizedDescription)")
			renewalFailure = TAKServerError.certificateRenewalFailed(error.localizedDescription).localizedDescription
			lastError = renewalFailure
		}

		guard let identity = certificates.getServerIdentity() else {
			let error = TAKServerError.noServerCertificate
			lastError = error.localizedDescription
			enabled = false
			throw error
		}
		let clientCAs: [SecCertificate]
		do {
			// A Keychain error here must not fall back to accepting this install's own client.
			clientCAs = try certificates.clientTrustAnchors()
		} catch {
			lastError = error.localizedDescription
			enabled = false
			throw error
		}
		guard !clientCAs.isEmpty else {
			let error = TAKServerError.noClientCACertificate
			lastError = error.localizedDescription
			enabled = false
			throw error
		}
		for (index, ca) in clientCAs.enumerated() {
			if let summary = SecCertificateCopySubjectSummary(ca) as String? {
				Logger.tak.info("Client CA[\(index)]: \(summary)")
			}
		}

		let parameters: NWParameters
		do {
			parameters = try Self.makeTLSParameters(identity: identity, clientCAs: clientCAs, port: port, queue: queue)
		} catch {
			lastError = error.localizedDescription
			enabled = false
			throw error
		}

		// Create and configure listener
		do {
			listener = try NWListener(using: parameters)
		} catch {
			lastError = TAKServerError.listenerFailed(error.localizedDescription).localizedDescription
			Logger.tak.error("Failed to create TAK listener: \(error.localizedDescription)")
			enabled = false
			throw error
		}
		listeningPort = port

		// Set up state handler
		listener?.stateUpdateHandler = { [weak self] state in
			Task { @MainActor in
				self?.handleListenerState(state)
			}
		}

		// Set up new connection handler
		listener?.newConnectionHandler = { [weak self] connection in
			Task { @MainActor in
				await self?.handleNewConnection(connection)
			}
		}

		// Start listening
		listener?.start(queue: queue)
	}

	/// The listener's TLS setup. The server presents `identity`, requires a client certificate,
	/// and accepts it only if it chains to one of `clientCAs` (and nothing else: not the system's
	/// roots) and is valid for client authentication. A client with no certificate, or with one
	/// from another CA, fails the handshake.
	nonisolated static func makeTLSParameters(identity: SecIdentity, clientCAs: [SecCertificate], port: Int, queue: DispatchQueue) throws -> NWParameters {
		let tlsOptions = NWProtocolTLS.Options()

		guard let secIdentity = sec_identity_create(identity) else {
			Logger.tak.error("Failed to create sec_identity from server identity")
			throw TAKServerError.tlsConfigurationFailed
		}
		sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)

		// Set minimum TLS version to 1.2 (TAK standard)
		sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)

		// Ask for, and require, a client certificate.
		sec_protocol_options_set_peer_authentication_required(tlsOptions.securityProtocolOptions, true)

		let trustRoots = clientCAs as CFArray
		sec_protocol_options_set_verify_block(
			tlsOptions.securityProtocolOptions,
			{ _, secTrust, completion in
				let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
				completion(Self.isAcceptedClient(trust, anchors: trustRoots))
			},
			queue
		)

		// TCP options
		let tcpOptions = NWProtocolTCP.Options()
		tcpOptions.enableKeepalive = true
		tcpOptions.keepaliveIdle = 60

		let parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
		parameters.allowLocalEndpointReuse = true

		// Bind to localhost only - only allow TAK clients on the same device
		parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
			host: NWEndpoint.Host("127.0.0.1"),
			port: NWEndpoint.Port(integerLiteral: UInt16(port))
		)
		return parameters
	}

	/// Whether a connecting client's certificate chain is one the server accepts: it ends at one of
	/// `anchors` and passes Apple's checks for a TLS client certificate (dates, signatures, key
	/// usage and the clientAuth purpose).
	nonisolated static func isAcceptedClient(_ trust: SecTrust, anchors: CFArray) -> Bool {
		// SSL policy with server=false checks a client certificate (clientAuth purpose).
		SecTrustSetPolicies(trust, SecPolicyCreateSSL(false, nil))
		SecTrustSetAnchorCertificates(trust, anchors)
		SecTrustSetAnchorCertificatesOnly(trust, true)
		var error: CFError?
		let isValid = SecTrustEvaluateWithError(trust, &error)
		if let error {
			Logger.tak.error("Client cert validation error: \(error.localizedDescription)")
		}
		Logger.tak.info("Client certificate validation: \(isValid ? "passed" : "failed")")
		return isValid
	}

	/// Stop the TAK server
	func stop() {
		Logger.tak.info("Stopping TAK Server")

		lifecycle += 1
		listener?.cancel()
		listener = nil

		// Cancel all connection tasks
		for (_, task) in connectionTasks {
			task.cancel()
		}
		connectionTasks.removeAll()

		// Disconnect all clients
		for (_, connection) in connections {
			Task {
				await connection.disconnect()
			}
		}
		connections.removeAll()
		connectedClients.removeAll()

		isRunning = false
		lastError = nil

		Logger.tak.info("TAK Server stopped")
	}

	/// Restart the server (useful after configuration changes)
	func restart() async throws {
		stop()
		try await Task.sleep(nanoseconds: 500_000_000)  // 0.5s delay
		try await start()
	}

	/// Makes this install's certificates if needed.
	/// - Returns: whether a new set was made, and whether it replaced an earlier one, which data
	///   packages already shared need.
	nonisolated private static func ensureCertificates(_ certificates: TAKCertificateManager, eraseCount: Int) throws -> (made: Bool, replaced: Bool) {
		let hadSet = certificates.hasGeneratedCertificates
		let made = try certificates.ensureGeneratedCertificates(eraseCount: eraseCount)
		return (made, made && hadSet)
	}

	/// Before a data package is made: makes this install's certificates if there are none yet or
	/// they're due for renewal, and a running server picks up new ones. New ones in place of a set
	/// are recorded as on a start, but without the notification: this runs from the TAK Server
	/// screen, which shows the notice until the new package is saved.
	func ensureCertificatesForDataPackage(certificates: TAKCertificateManager = .shared) async throws {
		// Clear App Data meanwhile throws the new set away rather than keeping it.
		let eraseCount = certificates.eraseCount
		let made = try await Task.detached(priority: .userInitiated) {
			try TAKServerManager.ensureCertificates(certificates, eraseCount: eraseCount)
		}.value
		if made.replaced {
			certificatesWereRenewed(certificates, notify: false)
		}
		if made.made {
			await restartIfRunning()
		}
	}

	/// The new data package is saved, so the renewal notice has done its job.
	func dataPackageWasSaved() {
		certificatesRenewed = false
	}

	/// New certificates in place of expiring ones: TAK apps need the new data package, so say so
	/// once, here and on the TAK Server screen, unless only the user's own certificates are in use.
	private func certificatesWereRenewed(_ certificates: TAKCertificateManager, notify: Bool = true) {
		Logger.tak.info("Made new TAK certificates in place of expiring ones")
		guard !(certificates.hasCustomServerCertificate() && certificates.hasClientCACertificate()) else { return }
		certificatesRenewed = true
		guard notify else { return }
		let manager = LocalNotificationManager()
		manager.notifications.append(Notification(
			id: "tak.certificates.renewed",
			title: String(localized: "TAK Certificates Renewed"),
			subtitle: String(localized: "TAK Server"),
			content: String(localized: "Download the new data package in Settings → TAK Server and import it in iTAK. The old one no longer connects."),
			target: "tak",
			path: "meshtastic:///settings/tak"
		))
		manager.schedule()
	}

	/// While the server runs, makes new certificates once they're within the renewal margin of
	/// expiring, or if they aren't valid yet, and restarts the server on them. Checked whenever the
	/// app comes to the front. The new set is made first: if it can't be, the server and the TAK
	/// apps connected to it carry on with the set in use while that's valid, and `lastError` says why.
	func renewCertificatesIfDue(
		expertMode: Bool = TAKServerManager.storedExpertMode,
		certificates: TAKCertificateManager = .shared,
		now: Date = Date()
	) async {
		guard listener != nil, !isStarting, !isRenewing, certificates.generatedCertificatesNeedRenewal(now: now) else { return }
		Logger.tak.info("TAK certificates are due for renewal")
		isRenewing = true
		defer { isRenewing = false }
		let startedLifecycle = lifecycle
		// Clear App Data meanwhile throws the new set away.
		let eraseCount = certificates.eraseCount
		let made = await Task.detached(priority: .userInitiated) {
			Result { try TAKServerManager.ensureCertificates(certificates, eraseCount: eraseCount) }
		}.value
		if case .success(let result) = made, result.replaced, certificates.eraseCount == eraseCount {
			certificatesWereRenewed(certificates)
		}
		// Stopped or restarted meanwhile: a start uses the set that's stored now.
		guard startedLifecycle == lifecycle, listener != nil else { return }
		switch made {
		case .success(let result):
			// Not made here: a data package or a reset made it, and restarted the server on it.
			guard result.made else { return }
			Logger.tak.info("Restarting the TAK Server on its new certificates")
			stop()
			do {
				try await start(expertMode: expertMode, certificates: certificates, port: listeningPort)
			} catch {
				Logger.tak.error("Failed to restart TAK Server with new certificates: \(error.localizedDescription)")
			}
		case .failure(let error):
			guard certificates.hasUsableGeneratedCertificates(now: now) else {
				// Nothing valid left to run on: off, as a start in this state would be.
				Logger.tak.error("Couldn't renew the TAK certificates, and the current ones aren't valid: \(error.localizedDescription)")
				stop()
				lastError = TAKServerError.certificateSetupFailed(error.localizedDescription).localizedDescription
				enabled = false
				return
			}
			Logger.tak.error("Couldn't renew the TAK certificates, keeping the server on the current ones: \(error.localizedDescription)")
			renewalFailure = TAKServerError.certificateRenewalFailed(error.localizedDescription).localizedDescription
			lastError = renewalFailure
		}
	}

	/// After the certificates change: a running server picks up the new ones, and connected
	/// TAK apps are dropped (the old ones may no longer be accepted).
	func restartIfRunning() async {
		guard listener != nil else { return }
		do {
			try await restart()
		} catch {
			Logger.tak.error("Failed to restart TAK Server: \(error.localizedDescription)")
		}
	}

	/// Clear App Data: stops the server, turns it off, and removes every TAK certificate, the
	/// saved routes and any data package left behind. Turning it on again makes new certificates,
	/// so TAK apps need a new data package.
	func eraseAllData(certificates: TAKCertificateManager = .shared) {
		stop()
		enabled = false
		certificatesRenewed = false
		offlineQueue.removeAll()
		bridge = nil
		certificates.eraseAll()
		TAKDataPackageGenerator.removeLeftoverPackages()
		RouteDataPackageGenerator.removeSavedRoutes()
	}

	// MARK: - State Handling

	private func handleListenerState(_ state: NWListener.State) {
		switch state {
		case .ready:
			isRunning = true
			lastError = renewalFailure
			Logger.tak.info("TAK Server listening on port \(self.listeningPort)")

		case .failed(let error):
			isRunning = false
			lastError = error.localizedDescription
			enabled = false
			// Let go of the failed listener, so a later start can make a new one.
			listener?.cancel()
			listener = nil
			Logger.tak.error("TAK Server failed: \(error.localizedDescription)")

		case .cancelled:
			isRunning = false
			Logger.tak.info("TAK Server cancelled")

		case .waiting(let error):
			Logger.tak.warning("TAK Server waiting: \(error.localizedDescription)")

		case .setup:
			Logger.tak.debug("TAK Server setup")

		@unknown default:
			break
		}
	}

	// MARK: - Connection Management

	private func handleNewConnection(_ nwConnection: NWConnection) async {
		let connectionId = ObjectIdentifier(nwConnection)
		let connection = TAKConnection(connection: nwConnection)

		connections[connectionId] = connection

		Logger.tak.info("New TAK client connecting: \(nwConnection.endpoint.debugDescription)")

		// Start handling the connection
		let eventStream = await connection.start()

		// Create task to handle connection events
		let task = Task {
			for await event in eventStream {
				await handleConnectionEvent(event, connectionId: connectionId)
			}
			// Connection ended
			await removeConnection(connectionId)
		}

		connectionTasks[connectionId] = task
	}

	private func handleConnectionEvent(_ event: TAKConnectionEvent, connectionId: ObjectIdentifier) async {
		switch event {
		case .connected(let clientInfo):
			connectedClients.append(clientInfo)
			Logger.tak.info("TAK client connected: \(clientInfo.displayName) (total connected: \(self.connections.count))")

			// Drain any messages that arrived while no clients were connected
			await drainOfflineQueue()

			// Send all mesh node positions to the newly connected client
			if meshToCotEnabled {
				await ensureBridge().broadcastAllNodesToTAK()
			}

		case .clientInfoUpdated(let clientInfo):
			// Update the client info in our list
			if let index = connectedClients.firstIndex(where: { $0.id == clientInfo.id }) {
				connectedClients[index] = clientInfo
			}

		case .message(let cotMessage, let clientInfo):
			Logger.tak.info("Received CoT from TAK client: \(cotMessage.type)")
			// Forward to Meshtastic mesh via bridge (lazily create if needed)
			let activeBridge = ensureBridge()
			await activeBridge.sendToMesh(cotMessage, clientInfo: clientInfo)
			// Also fan out to OTHER connected TAK clients on this server, so
			// e.g. an ATAK client on the same in-app TAK Server sees chats and
			// PLIs from a peer iTAK client without having to wait for the
			// message to round-trip through the mesh (which won't happen at
			// all — radios don't echo to sender, so without this fan-out
			// co-located clients can't see each other). Prefer the original
			// raw XML the client sent so detail elements (chatgrp,
			// serverdestination, link, remarks) survive intact; fall back to
			// the parsed CoTMessage if for some reason the raw XML wasn't
			// captured.
			if let rawXml = cotMessage.sourceEventXml {
				await broadcastRawXml(rawXml, except: connectionId)
			} else {
				await broadcast(cotMessage, except: connectionId)
			}

		case .disconnected:
			await removeConnection(connectionId)

		case .error(let error):
			Logger.tak.error("TAK client error: \(error.localizedDescription)")
		}
	}

	private func removeConnection(_ connectionId: ObjectIdentifier) async {
		connectionTasks[connectionId]?.cancel()
		connectionTasks.removeValue(forKey: connectionId)

		if let connection = connections.removeValue(forKey: connectionId) {
			let endpoint = await connection.endpoint
			connectedClients.removeAll { $0.endpoint.debugDescription == endpoint.debugDescription }
			Logger.tak.info("TAK client disconnected")
		}
	}

	// MARK: - Message Distribution

	/// Broadcast a CoT message to all connected TAK clients.
	/// When no clients are connected, queues the message for delivery
	/// when a client reconnects (up to 5-minute TTL, max 50 messages).
	///
	/// `except` skips a specific connection — used by the local fan-out
	/// path to avoid echoing a client's own message back to itself.
	func broadcast(_ cotMessage: CoTMessage, except sender: ObjectIdentifier? = nil) async {
		// If `sender` is set, only `enqueueOffline` if there are no OTHER
		// connections — a message from the sole connected client doesn't
		// need to be queued because there is nobody to deliver it to.
		let recipientCount = connections.keys.filter { $0 != sender }.count
		let totalCount = connections.count
		guard recipientCount > 0 else {
			if sender == nil {
				enqueueOffline(.message(cotMessage))
				Logger.tak.info("Queued CoT for offline delivery (0 TAK clients connected): \(cotMessage.type)")
			} else {
				Logger.tak.info("CoT fan-out skipped: sender is the only connected TAK client (total=\(totalCount), type=\(cotMessage.type))")
			}
			return
		}

		Logger.tak.info("Broadcasting CoT to \(recipientCount) TAK client(s) (total=\(totalCount), excludingSender=\(sender != nil)): \(cotMessage.type)")

		// Snapshot the entry set up front so we never observe a mutation made
		// by `removeConnection(_:)` (which `await`s on `TAKConnection.endpoint`
		// and therefore lets other `@MainActor` work reenter) while iterating.
		// Failed IDs are collected and removed after the loop completes.
		let entries = Array(connections)
		var failed: [ObjectIdentifier] = []
		for (connectionId, connection) in entries where connectionId != sender {
			do {
				try await connection.send(cotMessage)
			} catch {
				Logger.tak.error("Failed to send to TAK client: \(error.localizedDescription)")
				failed.append(connectionId)
			}
		}
		for connectionId in failed {
			await removeConnection(connectionId)
		}
	}

	/// Broadcast raw CoT XML verbatim to TAK clients, bypassing CoTMessage
	/// parsing which strips shape detail elements (vertices, colors, stroke).
	/// When no clients are connected, queues the XML for delivery on
	/// reconnect — V2 routes/shapes are intentionally forwarded through
	/// this path to preserve detail, so dropping them when offline would
	/// defeat the point of the parallel offline queue on `broadcast(_:)`.
	///
	/// `except` skips a specific connection — used by the local fan-out
	/// path to avoid echoing a client's own message back to itself.
	func broadcastRawXml(_ xml: String, except sender: ObjectIdentifier? = nil) async {
		let recipientCount = connections.keys.filter { $0 != sender }.count
		let totalCount = connections.count
		guard recipientCount > 0 else {
			if sender == nil {
				enqueueOffline(.rawXml(xml))
				Logger.tak.info("Queued raw XML for offline delivery (0 TAK clients connected)")
			} else {
				Logger.tak.info("Raw XML fan-out skipped: sender is the only connected TAK client (total=\(totalCount))")
			}
			return
		}
		Logger.tak.info("Broadcasting raw XML to \(recipientCount) TAK client(s) (total=\(totalCount), excludingSender=\(sender != nil))")
		// Same defensive snapshot + post-loop removal as `broadcast(_:)`.
		let entries = Array(connections)
		var failed: [ObjectIdentifier] = []
		for (connectionId, connection) in entries where connectionId != sender {
			do {
				try await connection.sendRawXML(xml)
			} catch {
				Logger.tak.error("Failed to send raw XML to TAK client: \(error.localizedDescription)")
				failed.append(connectionId)
			}
		}
		for connectionId in failed {
			await removeConnection(connectionId)
		}
	}

	/// Append a payload to the offline queue, pruning expired entries first
	/// and enforcing the max-size cap by dropping the oldest entry.
	private func enqueueOffline(_ payload: QueuedPayload) {
		// Nothing to deliver to while the server is off; don't keep mesh traffic around for it.
		guard listener != nil else { return }
		let cutoff = Date().addingTimeInterval(-offlineQueueTTL)
		offlineQueue.removeAll { $0.enqueuedAt < cutoff }
		if offlineQueue.count >= offlineQueueMaxSize {
			offlineQueue.removeFirst()
		}
		offlineQueue.append(QueuedMessage(payload: payload, enqueuedAt: Date()))
	}

	/// Drain any queued messages to newly connected TAK clients.
	private func drainOfflineQueue() async {
		let cutoff = Date().addingTimeInterval(-offlineQueueTTL)
		let valid = offlineQueue.filter { $0.enqueuedAt >= cutoff }
		offlineQueue.removeAll()
		guard !valid.isEmpty else { return }
		Logger.tak.info("Draining \(valid.count) queued message(s) to reconnected TAK client")
		for queued in valid {
			switch queued.payload {
			case .message(let msg):
				await broadcast(msg)
			case .rawXml(let xml):
				await broadcastRawXml(xml)
			}
		}
	}
	
	/// Ensure bridge is initialized and ready for mesh-to-CoT broadcasting
	/// Returns true if broadcasting is possible (meshToCotEnabled and server running).
	/// Call this before any mesh-to-CoT broadcast operations.
	///
	/// We deliberately do NOT gate on `!connectedClients.isEmpty` here. The
	/// callers (`AccessoryManager` handlers for positions, text messages, and
	/// waypoints) rely on this method as their entry point into the bridge —
	/// if it returns false when no client is connected, the message is dropped
	/// before `broadcast(_:)` ever gets a chance to enqueue it for offline
	/// delivery. The whole point of the offline queue is to absorb traffic
	/// that arrives between server start and the first TAK client connecting;
	/// `broadcast(_:)` / `broadcastRawXml(_:)` already enqueue when
	/// `connectedClients` is empty, so we hand them the call unconditionally.
	func ensureBridgeReadyForMeshToCot() -> Bool {
		guard meshToCotEnabled, isRunning else { return false }
		ensureBridge()
		return true
	}

	/// Lazily create the TAK bridge if it does not already exist.
	/// Used by both mesh-to-CoT broadcasts and CoT-to-mesh forwarding so that
	/// the bridge always exists whenever it is needed, regardless of whether
	/// AccessoryManager.initializeTAKBridge() has already fired.
	@discardableResult
	func ensureBridge() -> TAKMeshtasticBridge {
		if let bridge { return bridge }
		Logger.tak.info("Lazily initializing TAK bridge")
		let accessoryManager = AccessoryManager.shared
		let newBridge = TAKMeshtasticBridge(
			accessoryManager: accessoryManager,
			takServerManager: self
		)
		newBridge.context = accessoryManager.context
		bridge = newBridge
		return newBridge
	}

	/// Send a CoT message to a specific client
	func send(_ cotMessage: CoTMessage, to clientId: UUID) async throws {
		guard let clientInfo = connectedClients.first(where: { $0.id == clientId }) else {
			throw TAKServerError.clientNotFound
		}

		for (_, connection) in connections {
			let endpoint = await connection.endpoint
			if endpoint.debugDescription == clientInfo.endpoint.debugDescription {
				try await connection.send(cotMessage)
				return
			}
		}

		throw TAKServerError.clientNotFound
	}

	// MARK: - Auto-fix Primary Channel

	/// Automatically fix the primary channel to TAK-compatible settings
	/// Sets: Name="TAK", 256-bit AES key, preserves existing LoRa channel
	/// Returns true if successful
	func autoFixPrimaryChannel() async -> Bool {
		let accessoryManager = AccessoryManager.shared

		guard accessoryManager.isConnected else {
			Logger.tak.error("Cannot fix channel: Not connected to device")
			return false
		}

		Logger.tak.info("Auto-fixing primary channel for TAK compatibility")

		let context = PersistenceController.shared.context

		guard let connectedNodeNum = accessoryManager.activeDeviceNum else {
			Logger.tak.error("Cannot fix channel: No active device number")
			return false
		}

		guard let connectedNode = getNodeInfo(id: connectedNodeNum, context: context),
			  let user = connectedNode.user else {
			Logger.tak.error("Cannot fix channel: No connected node or user found")
			return false
		}

		// Pangea: one MyInfo is kept per node heard, so pick the connected radio's.
		var descriptor = FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == connectedNodeNum })
		descriptor.fetchLimit = 1

		do {
			let myInfos = try context.fetch(descriptor)
			guard let myInfo = myInfos.first,
				  let primaryChannel = myInfo.channels.first(where: { $0.index == 0 || $0.role == 1 }) else {
				Logger.tak.error("Cannot fix channel: No primary channel found")
				return false
			}

			let newKey = generateChannelKey(size: 32)
			guard let newPsk = Data(base64Encoded: newKey) else {
				Logger.tak.error("Failed to decode generated channel key; aborting primary channel fix")
				return false
			}

			primaryChannel.name = "TAK"
			primaryChannel.psk = newPsk
			primaryChannel.role = 1
			primaryChannel.index = 0

			if let idx = myInfo.channels.firstIndex(of: primaryChannel), idx != 0 {
				myInfo.channels.remove(at: idx)
				myInfo.channels.insert(primaryChannel, at: 0)
			}

			try context.save()

			var channel = Channel()
			channel.index = 0
			channel.role = .primary
			channel.settings.name = "TAK"
			channel.settings.psk = newPsk
			channel.settings.uplinkEnabled = primaryChannel.uplinkEnabled
			channel.settings.downlinkEnabled = primaryChannel.downlinkEnabled
			channel.settings.moduleSettings.positionPrecision = UInt32(primaryChannel.positionPrecision)

			try await accessoryManager.saveChannel(channel: channel, fromUser: user, toUser: user)

			Logger.tak.info("Successfully fixed primary channel: name=TAK, key=256-bit")

			// Also set LoRa modem preset to shortFast for optimal TAK performance
			var loraConfig = Config.LoRaConfig()
			loraConfig.modemPreset = .shortFast
			loraConfig.usePreset = true
			loraConfig.txEnabled = true
			loraConfig.hopLimit = 3
			
			// Get current LoRa config to preserve other settings
			if let currentLoRa = connectedNode.loRaConfig {
				loraConfig.region = Config.LoRaConfig.RegionCode(rawValue: Int(currentLoRa.regionCode)) ?? .unset
				loraConfig.channelNum = UInt32(currentLoRa.channelNum)
				loraConfig.txPower = Int32(currentLoRa.txPower)
				loraConfig.bandwidth = UInt32(currentLoRa.bandwidth)
				loraConfig.codingRate = UInt32(currentLoRa.codingRate)
				loraConfig.spreadFactor = UInt32(currentLoRa.spreadFactor)
			}
			
			do {
				try await accessoryManager.saveLoRaConfig(config: loraConfig, fromUser: user, toUser: user)
				Logger.tak.info("Successfully set LoRa modem preset to shortFast")
			} catch {
				Logger.tak.warning("Failed to set LoRa modem preset: \(error.localizedDescription)")
			}

			checkPrimaryChannelValidity()

			return true

		} catch {
			Logger.tak.error("Failed to fix primary channel: \(error.localizedDescription)")
			return false
		}
	}

	// MARK: - Status

	/// Get server status description
	var statusDescription: String {
		if isRunning {
			return String(localized: "Running on 127.0.0.1:\(listeningPort) (mTLS)")
		} else if let error = lastError {
			return String(localized: "Error: \(error)")
		} else {
			return String(localized: "Stopped")
		}
	}
}
