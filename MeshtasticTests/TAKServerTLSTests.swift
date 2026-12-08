//
//  TAKServerTLSTests.swift
//  MeshtasticTests
//
//  The TAK server end to end over real TLS on the loopback: TAK apps holding
//  this install's client certificate connect and their CoT gets through; a
//  client with no certificate, or with one from another CA, is turned away.
//  Also the Expert Mode gate.
//

import Foundation
import Network
import Security
import Testing

@testable import Meshtastic

/// A TLS client like a TAK app: optional client identity, trusts only the given CA for the server.
final class TAKTestClient: @unchecked Sendable {
	let connection: NWConnection
	private let queue: DispatchQueue
	private let lock = NSLock()
	private var received = Data()
	private var ready = false
	private var ended = false
	private var serverTrusted: Bool?

	init(port: Int, identity: SecIdentity?, serverCA: SecCertificate) {
		let queue = DispatchQueue(label: "tak.test.client")
		self.queue = queue
		let tls = NWProtocolTLS.Options()
		if let identity, let secIdentity = sec_identity_create(identity) {
			sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentity)
		}
		let anchors = [serverCA] as CFArray
		let box = WeakBox()
		sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, secTrust, complete in
			let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
			SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, "127.0.0.1" as CFString))
			SecTrustSetAnchorCertificates(trust, anchors)
			SecTrustSetAnchorCertificatesOnly(trust, true)
			let trusted = SecTrustEvaluateWithError(trust, nil)
			box.client?.update { $0.serverTrusted = trusted }
			complete(trusted)
		}, queue)
		connection = NWConnection(
			host: "127.0.0.1",
			port: NWEndpoint.Port(integerLiteral: UInt16(port)),
			using: NWParameters(tls: tls)
		)
		box.client = self
	}

	private final class WeakBox: @unchecked Sendable {
		weak var client: TAKTestClient?
	}

	private func update(_ change: (TAKTestClient) -> Void) {
		lock.lock()
		change(self)
		lock.unlock()
	}

	func start() {
		connection.stateUpdateHandler = { [weak self] state in
			guard let self else { return }
			switch state {
			case .ready:
				self.update { $0.ready = true }
				self.receive()
			case .failed, .cancelled:
				self.update { $0.ended = true }
			default:
				break
			}
		}
		connection.start(queue: queue)
	}

	private func receive() {
		connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
			guard let self else { return }
			if let data {
				self.update { $0.received.append(data) }
			}
			if isComplete || error != nil {
				self.update { $0.ended = true }
				return
			}
			self.receive()
		}
	}

	func send(_ xml: String) {
		connection.send(content: Data(xml.utf8), completion: .contentProcessed { [weak self] error in
			if error != nil {
				self?.update { $0.ended = true }
			}
		})
	}

	func cancel() {
		connection.cancel()
	}

	var isReady: Bool { lock.lock(); defer { lock.unlock() }; return ready }
	var hasEnded: Bool { lock.lock(); defer { lock.unlock() }; return ended }
	var trustedServer: Bool? { lock.lock(); defer { lock.unlock() }; return serverTrusted }
	var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: received, as: UTF8.self) }
}

/// Polls until `condition` holds or `timeout` passes.
@MainActor
func takWait(_ timeout: TimeInterval, _ condition: @MainActor () -> Bool) async -> Bool {
	let deadline = Date().addingTimeInterval(timeout)
	while Date() < deadline {
		if condition() { return true }
		try? await Task.sleep(nanoseconds: 50_000_000)
	}
	return condition()
}

func takTestPLI(uid: String, callsign: String) -> String {
	"""
	<event version="2.0" uid="\(uid)" type="a-f-G-U-C" time="2026-10-21T00:00:00Z" start="2026-10-21T00:00:00Z" stale="2036-10-21T00:00:00Z" how="m-g">\
	<point lat="35.0458" lon="-85.3094" hae="200" ce="10" le="10"/><detail><contact callsign="\(callsign)" endpoint="*:-1:stcp"/></detail></event>
	"""
}

func takImportedIdentity(_ p12: Data, password: String) throws -> SecIdentity {
	let imported = takPKCS12Import(p12, password: password)
	guard imported.status == errSecSuccess, let value = imported.items.first?[kSecImportItemIdentity as String] else {
		throw TAKCertificateError.importFailed(imported.status)
	}
	return value as! SecIdentity // swiftlint:disable:this force_cast
}

@Suite("TAK server TLS", .serialized)
@MainActor
struct TAKServerTLSTests {

	private func freePort() -> Int {
		Int.random(in: 20_000...60_000)
	}

	@Test func onlyClientsFromThisInstallsCAConnect() async throws {
		let certificates = isolatedTAKCertificateManager()
		let server = TAKServerManager(observingExpertMode: false)
		let port = freePort()
		defer {
			server.stop()
			certificates.eraseAll()
		}

		try await server.start(expertMode: true, certificates: certificates, port: port)
		#expect(await takWait(10) { server.isRunning }, "listener ready on 127.0.0.1:\(port)")

		// What a TAK app gets from the data package.
		let package = try certificates.dataPackageCertificates()
		let clientIdentity = try takImportedIdentity(package.client, password: package.clientPassword)
		let serverCA = try #require(try certificates.clientTrustAnchors().first)

		let alpha = TAKTestClient(port: port, identity: clientIdentity, serverCA: serverCA)
		let bravo = TAKTestClient(port: port, identity: clientIdentity, serverCA: serverCA)
		defer {
			alpha.cancel()
			bravo.cancel()
		}
		alpha.start()
		bravo.start()
		#expect(await takWait(10) { alpha.isReady && bravo.isReady })
		#expect(alpha.trustedServer == true, "server certificate checks out for 127.0.0.1 against this install's CA")
		#expect(await takWait(10) { server.connectedClients.count == 2 })
		// The server greets each client with its protocol support.
		#expect(await takWait(5) { bravo.text.contains("t-x-takp-v") })

		// A CoT from one TAK app reaches the server and the other app.
		alpha.send(takTestPLI(uid: "TEST-ALPHA-UID", callsign: "ALPHA"))
		#expect(await takWait(10) { bravo.text.contains("TEST-ALPHA-UID") })
		#expect(await takWait(5) { server.connectedClients.contains { $0.callsign == "ALPHA" } })

		// Asked to switch to the protobuf protocol, the server says no and stays on XML.
		alpha.send("""
		<event version="2.0" uid="protocol-request" type="t-x-takp-q" time="2026-10-21T00:00:00Z" start="2026-10-21T00:00:00Z" stale="2036-10-21T00:00:00Z" how="m-g">\
		<point lat="0" lon="0" hae="0" ce="9999999" le="9999999"/><detail><TakControl><TakRequest version="1"/></TakControl></detail></event>
		""")
		#expect(await takWait(10) { alpha.text.contains("<TakResponse status=\"false\"/>") })

		// No client certificate: turned away.
		let anonymous = TAKTestClient(port: port, identity: nil, serverCA: serverCA)
		defer { anonymous.cancel() }
		anonymous.start()
		_ = await takWait(5) { anonymous.isReady || anonymous.hasEnded }
		anonymous.send(takTestPLI(uid: "TEST-NOCERT-UID", callsign: "NOCERT"))
		#expect(await takWait(10) { anonymous.hasEnded }, "a client without a certificate is disconnected")

		// A certificate from another CA (another install's data package): turned away.
		let other = try TAKTestCertificates.second.get()
		let otherIdentity = try takImportedIdentity(other.clientPKCS12, password: other.clientPassword)
		let stranger = TAKTestClient(port: port, identity: otherIdentity, serverCA: serverCA)
		defer { stranger.cancel() }
		stranger.start()
		_ = await takWait(5) { stranger.isReady || stranger.hasEnded }
		stranger.send(takTestPLI(uid: "TEST-OTHERCA-UID", callsign: "OTHERCA"))
		#expect(await takWait(10) { stranger.hasEnded }, "a client from another CA is disconnected")

		// Neither got anything through, and the server only has the two it accepted.
		try await Task.sleep(nanoseconds: 1_000_000_000)
		#expect(!bravo.text.contains("TEST-NOCERT-UID"))
		#expect(!bravo.text.contains("TEST-OTHERCA-UID"))
		#expect(server.connectedClients.count == 2)
		#expect(!server.connectedClients.contains { $0.callsign == "NOCERT" || $0.callsign == "OTHERCA" })
		#expect(!anonymous.text.contains("t-x-takp-v"))
		#expect(!stranger.text.contains("t-x-takp-v"))

		// The accepted apps are still connected.
		#expect(!alpha.hasEnded && !bravo.hasEnded)
		alpha.send(takTestPLI(uid: "TEST-ALPHA-AGAIN", callsign: "ALPHA"))
		#expect(await takWait(10) { bravo.text.contains("TEST-ALPHA-AGAIN") })

		// Turning Expert Mode off stops the server and drops the apps.
		server.applyExpertMode(false)
		#expect(await takWait(5) { !server.isRunning })
		#expect(await takWait(10) { alpha.hasEnded && bravo.hasEnded })
	}

	/// Once a CA is imported, this install's own client is refused too.
	@Test func importedCARefusesTheGeneratedClient() async throws {
		let certificates = isolatedTAKCertificateManager()
		let server = TAKServerManager(observingExpertMode: false)
		let port = freePort()
		defer {
			server.stop()
			certificates.eraseAll()
		}
		try certificates.ensureGeneratedCertificates()
		let generated = try certificates.dataPackageCertificates()
		let generatedIdentity = try takImportedIdentity(generated.client, password: generated.clientPassword)
		let serverCA = try #require(try certificates.clientTrustAnchors().first)
		let own = try TAKTestCertificates.third.get()
		try certificates.importClientCACertificate(from: takPEM(own.caCertificate))
		defer { certificates.deleteClientCACertificates() }

		try await server.start(expertMode: true, certificates: certificates, port: port)
		#expect(await takWait(10) { server.isRunning })

		let retired = TAKTestClient(port: port, identity: generatedIdentity, serverCA: serverCA)
		defer { retired.cancel() }
		retired.start()
		_ = await takWait(5) { retired.isReady || retired.hasEnded }
		retired.send(takTestPLI(uid: "TEST-RETIRED-UID", callsign: "RETIRED"))
		#expect(await takWait(10) { retired.hasEnded })

		let accepted = TAKTestClient(port: port, identity: try takImportedIdentity(own.clientPKCS12, password: own.clientPassword), serverCA: serverCA)
		defer { accepted.cancel() }
		accepted.start()
		#expect(await takWait(10) { accepted.isReady })
		#expect(await takWait(10) { server.connectedClients.count == 1 })
		#expect(!server.connectedClients.contains { $0.callsign == "RETIRED" })
	}

	@Test func serverOnlyStartsInExpertMode() async throws {
		let certificates = isolatedTAKCertificateManager()
		let server = TAKServerManager(observingExpertMode: false)
		defer {
			server.stop()
			certificates.eraseAll()
		}
		do {
			try await server.start(expertMode: false, certificates: certificates, port: freePort())
			Issue.record("started outside Expert Mode")
		} catch TAKServerError.expertModeOff {
			// Expected
		}
		try await Task.sleep(nanoseconds: 300_000_000)
		#expect(!server.isRunning)
		// Nothing was made for it either.
		#expect(!certificates.hasGeneratedCertificates)
	}

	/// Setting `UserDefaults.expertModeEnabled` posts the change while its setter still holds the
	/// value; the server's Expert Mode observer reading it back then crashed the app.
	@Test func expertModeObserverToleratesTheSetter() async throws {
		let server = TAKServerManager.shared
		server.enabled = false
		let saved = UserDefaults.expertModeEnabled
		UserDefaults.expertModeEnabled = !saved
		UserDefaults.expertModeEnabled = saved
		try await Task.sleep(nanoseconds: 300_000_000)
		#expect(!server.isRunning)
	}

	@Test func clearAppDataRemovesTheCertificates() async throws {
		let certificates = isolatedTAKCertificateManager()
		let server = TAKServerManager(observingExpertMode: false)
		defer { certificates.eraseAll() }
		try await server.start(expertMode: true, certificates: certificates, port: freePort())
		#expect(await takWait(10) { server.isRunning })
		#expect(certificates.hasGeneratedCertificates)

		server.eraseAllData(certificates: certificates)
		#expect(await takWait(5) { !server.isRunning })
		#expect(!server.enabled)
		#expect(!certificates.hasGeneratedCertificates)
		#expect(certificates.getServerIdentity() == nil)
	}

	/// Clear App Data right after the first start, while its certificates are still being made:
	/// the start gives up quietly and no new set is left behind.
	@Test func clearAppDataDuringAFirstStartLeavesNothing() async throws {
		let certificates = isolatedTAKCertificateManager()
		let server = TAKServerManager(observingExpertMode: false)
		defer {
			server.stop()
			certificates.eraseAll()
		}
		let starting = Task { try await server.start(expertMode: true, certificates: certificates, port: freePort()) }
		await Task.yield()
		server.eraseAllData(certificates: certificates)
		_ = try? await starting.value
		try await Task.sleep(nanoseconds: 300_000_000)
		#expect(!server.isRunning)
		#expect(!certificates.hasGeneratedCertificates)
		#expect(server.lastError == nil)
	}

	/// A server left running makes new certificates once they're within a month of expiring (the
	/// app checks when it comes to the front), and says once that TAK apps need the new package.
	@Test func aRunningServerRenewsCertificatesAboutToExpire() async throws {
		let certificates = isolatedTAKCertificateManager()
		let server = TAKServerManager(observingExpertMode: false)
		let noticeWas = server.certificatesRenewed
		defer {
			server.stop()
			certificates.eraseAll()
			server.certificatesRenewed = noticeWas
		}
		try await server.start(expertMode: true, certificates: certificates, port: freePort())
		#expect(await takWait(10) { server.isRunning })
		server.certificatesRenewed = false
		let fresh = try #require(certificates.generatedCertificatesExpireAt)

		// Not due: nothing changes.
		await server.renewCertificatesIfDue(expertMode: true, certificates: certificates)
		#expect(certificates.generatedCertificatesExpireAt == fresh)
		#expect(!server.certificatesRenewed)

		// A set made 710 days ago has 20 left.
		try certificates.resetCertificates(now: Date().addingTimeInterval(-710 * 24 * 3600))
		let expiring = try #require(certificates.generatedCertificatesExpireAt)
		await server.renewCertificatesIfDue(expertMode: true, certificates: certificates)
		#expect(await takWait(10) { server.isRunning })
		let renewed = try #require(certificates.generatedCertificatesExpireAt)
		#expect(renewed > expiring.addingTimeInterval(600 * 24 * 3600))
		#expect(server.certificatesRenewed)
	}

	/// Stopped while a start makes new certificates in place of expiring ones: the new set is
	/// stored all the same, so the notice is given though the server doesn't come up.
	@Test func aRenewalIsNotedWhenTheServerStopsMeanwhile() async throws {
		let day: TimeInterval = 24 * 3600
		let certificates = isolatedTAKCertificateManager()
		let server = TAKServerManager(observingExpertMode: false)
		let noticeWas = server.certificatesRenewed
		defer {
			server.stop()
			certificates.eraseAll()
			server.certificatesRenewed = noticeWas
		}
		try certificates.resetCertificates(now: Date().addingTimeInterval(-710 * day))
		let expiring = try #require(certificates.generatedCertificatesExpireAt)
		server.certificatesRenewed = false

		let starting = Task { try await server.start(expertMode: true, certificates: certificates, port: freePort()) }
		await Task.yield()
		server.stop()
		try await starting.value
		try await Task.sleep(nanoseconds: 300_000_000)
		#expect(!server.isRunning)
		#expect(try #require(certificates.generatedCertificatesExpireAt) > expiring.addingTimeInterval(600 * day))
		#expect(server.certificatesRenewed)
	}

	/// A renewal the Keychain won't store: the server runs on the set it has, which is still
	/// valid, and says why, rather than going off a month early. Coming back to the app tries
	/// again without touching the server, so connected TAK apps stay connected. Once storing
	/// works, it renews and restarts on the new set.
	@Test func aFailedRenewalKeepsTheServerOnTheCurrentSet() async throws {
		let day: TimeInterval = 24 * 3600
		let adds = TAKKeychainAdds()
		let certificates = isolatedTAKCertificateManager(adds: adds)
		let server = TAKServerManager(observingExpertMode: false)
		let port = freePort()
		let noticeWas = server.certificatesRenewed
		defer {
			server.stop()
			certificates.eraseAll()
			server.certificatesRenewed = noticeWas
		}
		try certificates.resetCertificates(now: Date().addingTimeInterval(-710 * day))
		let expiring = try #require(certificates.generatedCertificatesExpireAt)

		adds.fail(after: 0)
		// Doesn't throw: a throwing start is the one that turns the server off.
		try await server.start(expertMode: true, certificates: certificates, port: port)
		#expect(await takWait(10) { server.isRunning })
		#expect(certificates.generatedCertificatesExpireAt == expiring)
		#expect(server.lastError?.hasPrefix("Couldn't make new TAK certificates") == true)

		// A TAK app set up with the current set connects.
		let package = try certificates.dataPackageCertificates()
		let identity = try takImportedIdentity(package.client, password: package.clientPassword)
		let serverCA = try #require(try certificates.clientTrustAnchors().first)
		let app = TAKTestClient(port: port, identity: identity, serverCA: serverCA)
		defer { app.cancel() }
		app.start()
		#expect(await takWait(10) { app.isReady })
		#expect(await takWait(10) { server.connectedClients.count == 1 })

		// The check when the app comes to the front tries again, still failing: the server and
		// the app connected to it carry on, and the reason is shown again.
		server.lastError = nil
		await server.renewCertificatesIfDue(expertMode: true, certificates: certificates)
		#expect(server.lastError?.hasPrefix("Couldn't make new TAK certificates") == true)
		#expect(server.isRunning)
		#expect(certificates.generatedCertificatesExpireAt == expiring)
		try await Task.sleep(nanoseconds: 1_000_000_000)
		#expect(!app.hasEnded, "the connected TAK app wasn't dropped")
		#expect(server.connectedClients.count == 1)
		app.send(takTestPLI(uid: "TEST-AFTER-FAILED-RENEWAL", callsign: "STILLHERE"))
		#expect(await takWait(10) { server.connectedClients.contains { $0.callsign == "STILLHERE" } })

		adds.allow()
		await server.renewCertificatesIfDue(expertMode: true, certificates: certificates)
		#expect(await takWait(10) { server.isRunning })
		#expect(try #require(certificates.generatedCertificatesExpireAt) > expiring.addingTimeInterval(600 * day))
		#expect(await takWait(5) { server.lastError == nil })
		// The restart on the new set drops apps on the old one, which then need the new package.
		#expect(await takWait(10) { app.hasEnded })
		#expect(server.certificatesRenewed)
	}

	/// A renewal that fails when the set in use isn't valid any more: there's nothing to run on,
	/// so the server goes off with the reason, as a start would.
	@Test func aFailedRenewalWithNoValidSetTurnsTheServerOff() async throws {
		let day: TimeInterval = 24 * 3600
		let adds = TAKKeychainAdds()
		let certificates = isolatedTAKCertificateManager(adds: adds)
		let server = TAKServerManager(observingExpertMode: false)
		defer {
			server.stop()
			certificates.eraseAll()
		}
		try await server.start(expertMode: true, certificates: certificates, port: freePort())
		#expect(await takWait(10) { server.isRunning })

		// While it runs, the stored set is one that has expired (as after weeks in the background).
		try certificates.resetCertificates(now: Date().addingTimeInterval(-731 * day))
		#expect(!certificates.hasUsableGeneratedCertificates())
		adds.fail(after: 0)
		await server.renewCertificatesIfDue(expertMode: true, certificates: certificates)
		#expect(await takWait(5) { !server.isRunning })
		#expect(!server.enabled)
		#expect(server.lastError?.hasPrefix("Couldn't set up the TAK certificates") == true)
	}

	/// Downloading the data package makes new certificates when they're due, which stops every
	/// package shared before from connecting: it gives the same notice as a renewal by the
	/// server, cleared once the new package is saved. The first set, replacing none, gives none.
	@Test func aDataPackageThatRenewsTheCertificatesGivesTheNotice() async throws {
		let day: TimeInterval = 24 * 3600
		let certificates = isolatedTAKCertificateManager()
		let server = TAKServerManager(observingExpertMode: false)
		let noticeWas = server.certificatesRenewed
		defer {
			certificates.eraseAll()
			server.certificatesRenewed = noticeWas
		}
		server.certificatesRenewed = false
		try await server.ensureCertificatesForDataPackage(certificates: certificates)
		#expect(certificates.hasGeneratedCertificates)
		#expect(!server.certificatesRenewed)

		// 29 days left.
		try certificates.resetCertificates(now: Date().addingTimeInterval(-701 * day))
		let expiring = try #require(certificates.generatedCertificatesExpireAt)
		try await server.ensureCertificatesForDataPackage(certificates: certificates)
		#expect(try #require(certificates.generatedCertificatesExpireAt) > expiring.addingTimeInterval(600 * day))
		#expect(server.certificatesRenewed)

		server.dataPackageWasSaved()
		#expect(!server.certificatesRenewed)
	}
}
