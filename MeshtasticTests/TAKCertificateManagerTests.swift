//
//  TAKCertificateManagerTests.swift
//  MeshtasticTests
//
//  How the TAK certificates are kept and chosen: made once per install and
//  kept to this device, imported CAs replacing the generated client, reset,
//  Clear App Data, and the certificates earlier versions shipped taken out.
//  Each test keeps to its own Keychain names.
//

import CryptoKit
import Foundation
import Security
import Testing

@testable import Meshtastic

/// The CA earlier versions shipped in the app (its client key was public).
let retiredBundledTAKCA = """
-----BEGIN CERTIFICATE-----
MIID4zCCAsugAwIBAgIUeM9XhqZCtta+QorYNjZSdAk3gkMwDQYJKoZIhvcNAQEL
BQAwgYAxCzAJBgNVBAYTAlVTMRMwEQYDVQQIDApDYWxpZm9ybmlhMRYwFAYDVQQH
DA1TYW4gRnJhbmNpc2NvMRMwEQYDVQQKDApNZXNodGFzdGljMRMwEQYDVQQLDApU
QUsgU2VydmVyMRowGAYDVQQDDBFNZXNodGFzdGljIFRBSyBDQTAeFw0yNTEyMzEx
OTQwMDJaFw0yODA0MDQxOTQwMDJaMIGAMQswCQYDVQQGEwJVUzETMBEGA1UECAwK
Q2FsaWZvcm5pYTEWMBQGA1UEBwwNU2FuIEZyYW5jaXNjbzETMBEGA1UECgwKTWVz
aHRhc3RpYzETMBEGA1UECwwKVEFLIFNlcnZlcjEaMBgGA1UEAwwRTWVzaHRhc3Rp
YyBUQUsgQ0EwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQC2F6/n1CI2
4dGtLt0irkfiU+PRmqkkuE7m49i7/FeH+38SEn9+0B4egW0kYRoRXmYdPzRsVttu
23LZ3RLjwB6fFI3tiA27mxD58AuEMfwVR7J29oHqFwuVhuqDyjkNpUPFUomKwzvK
SPJvoiHGkbQwWTMNP6T06tCg9llSE7SIgJWjzikQ+JsI37SqVGZ8K2evs7LTuyQh
ssJfYVB7aE1kNNyi8YFHLoCWQMB7h8qJ3hRd7QGFG9gfWuNrWtim61iiHgBAPTRw
gMn+YSIZiV9/iOytBKxFppNTxffEowF/iKBvgXwd9KHxYkk1Nvtcz5NJynSL75PT
8B7XiHCGhcgzAgMBAAGjUzBRMB0GA1UdDgQWBBRRe/o9Raj93Fq22ArNSNrpsye3
AzAfBgNVHSMEGDAWgBRRe/o9Raj93Fq22ArNSNrpsye3AzAPBgNVHRMBAf8EBTAD
AQH/MA0GCSqGSIb3DQEBCwUAA4IBAQAsuSQ+j/1Bm7HbZWzN5qChH554vucWoqI0
sVRHThvCASC6+wSosWZlx/Ag5KnRmBVsYA6CX5ztoF5keiSRy5G7qyRQVjITOq1o
4XUAHBtGxKdRCEzS84GnsW9qeWX7t/xxf2fFr9gPZ7Z4nuyNg7QyX5FM01BtAlZC
HbBhXvJyHRqJkMe7keYU7GmiAs1RZa+7593uEQ8DQ/kRvCzU0XswFSguJrd4Fnpi
PGesGOk0NHFQY9pIu9oshgPgMA9dEWnhhvAF3PZ3sLRn9sSuslj5oumFsTYboByE
aOKQshFe5xEX/4O7DI+wsD1Pt5gdT75nAuG7GEAIFKKGjQtUUYfH
-----END CERTIFICATE-----
"""

/// The client and server certificates that CA signed, shipped with their keys and the password
/// "meshtastic" in the old app bundle's client.p12 and server.p12 (printed by
/// `openssl pkcs12 -nokeys -clcerts`). Certificates only: their keys are not in the repo.
let retiredBundledTAKClient = """
-----BEGIN CERTIFICATE-----
MIID+DCCAuCgAwIBAgIUd56k3g03sIJYhCALwc94S+dIRfcwDQYJKoZIhvcNAQEL
BQAwgYAxCzAJBgNVBAYTAlVTMRMwEQYDVQQIDApDYWxpZm9ybmlhMRYwFAYDVQQH
DA1TYW4gRnJhbmNpc2NvMRMwEQYDVQQKDApNZXNodGFzdGljMRMwEQYDVQQLDApU
QUsgU2VydmVyMRowGAYDVQQDDBFNZXNodGFzdGljIFRBSyBDQTAeFw0yNTEyMzEx
OTQwMDJaFw0yODA0MDQxOTQwMDJaMHoxCzAJBgNVBAYTAlVTMRMwEQYDVQQIDApD
YWxpZm9ybmlhMRYwFAYDVQQHDA1TYW4gRnJhbmNpc2NvMRMwEQYDVQQKDApNZXNo
dGFzdGljMRMwEQYDVQQLDApUQUsgQ2xpZW50MRQwEgYDVQQDDAtJVEFLIENsaWVu
dDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAKqPaCdL3ucQ/Ia9eEBV
dqOxLTIkFn3hbr36w4iYJrRxUHH5YQPPlouZd9oSuD89fHzPmwFTaJbei+n7Qxae
WZOFM202MZWnUt0dEzJkmaR04ct3KuI5cy3z0O9uCQ/mFRbZoVk00TbhkjGOjdIu
Tps6zgH/yztDypDsNE4rk2eegUi5qJfwU93DmJHmOkk7bSXs+gMYlT2QM6BoBHZO
myd0stBPXl6c5KBR4dijbGHXTi2pyJUWOQpVRRt9x/O5JpyYOo8Yh+ApBXmMTjUN
oy7hwsMLEeeerIeS8D4T2WH5NdBwkVkKveIyyp7APQiupGFyC2ytCkVQAgEZyUfP
hhUCAwEAAaNvMG0wHwYDVR0jBBgwFoAUUXv6PUWo/dxattgKzUja6bMntwMwCQYD
VR0TBAIwADALBgNVHQ8EBAMCBaAwEwYDVR0lBAwwCgYIKwYBBQUHAwIwHQYDVR0O
BBYEFLzK5D5dHj3Syb0ipZJqbvL/g0cSMA0GCSqGSIb3DQEBCwUAA4IBAQCbIj+d
vDTFJmdfhGTn7SPW7I+3wyMvtO7Y78dOO/CSgAuZPjjK+3YDVk6i1IsLgePoa43S
EvwYjOXjM/PT4cBaMyunTvzARzKsZuKSUI1t+o26YodLQKKTRZvn82/yQcadcWG7
FSphnKKxdVbcXxEro4Wt1gUb6mI1DtlcZcZBbR2DSj/W1f3EadKd604ZRW4sYiXR
Rk9DemvaccNd5huvYnLLbyTmDHjwvZ3jWKpHnmIdg+XrhrHzzRQKg0UUjZ5Ut6Ze
DV6PnuH8xU1ZOeX2/YYVkJZDto8MrXZw1FO4/RZ99+qWWyyqMcWRwwxS/LLL6aAv
YiGCI/Qs5GmGzDrd
-----END CERTIFICATE-----
"""

let retiredBundledTAKServer = """
-----BEGIN CERTIFICATE-----
MIIEFDCCAvygAwIBAgIUd56k3g03sIJYhCALwc94S+dIRfYwDQYJKoZIhvcNAQEL
BQAwgYAxCzAJBgNVBAYTAlVTMRMwEQYDVQQIDApDYWxpZm9ybmlhMRYwFAYDVQQH
DA1TYW4gRnJhbmNpc2NvMRMwEQYDVQQKDApNZXNodGFzdGljMRMwEQYDVQQLDApU
QUsgU2VydmVyMRowGAYDVQQDDBFNZXNodGFzdGljIFRBSyBDQTAeFw0yNTEyMzEx
OTQwMDJaFw0yODA0MDQxOTQwMDJaMHgxCzAJBgNVBAYTAlVTMRMwEQYDVQQIDApD
YWxpZm9ybmlhMRYwFAYDVQQHDA1TYW4gRnJhbmNpc2NvMRMwEQYDVQQKDApNZXNo
dGFzdGljMRMwEQYDVQQLDApUQUsgU2VydmVyMRIwEAYDVQQDDAlsb2NhbGhvc3Qw
ggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDH8f5YzNYml36FtXl38UCe
IWk3EtJSRE3qrs0Zo2tzaZhEtUIooBZHPyVYBnEacEzZpbp1FTe2ZE2/R8unZSbS
5TULiVbf8o4KUTGh/wteAJP7TX+b8CQAxTfynQfUJjQlWVhRNvGJ7raWSQRTq2sl
rP0+rMqzRqFRv/XMicbaYk8QjK//qneARuZwxkKAkHR6kuwLLdtrCi/tkfMUmttA
91EE3bhOU+XtXff842+AR8lthrxMKGrRlQL1prhk8ij0PrQ8mjLepMYDurnn1+vW
KLEGXu4sPuZtQOeR2XBLsboleNZJMd3LptXLDg/51PkAkFc/BeQdVSPa72PIkTj5
AgMBAAGjgYwwgYkwHwYDVR0jBBgwFoAUUXv6PUWo/dxattgKzUja6bMntwMwCQYD
VR0TBAIwADALBgNVHQ8EBAMCBaAwEwYDVR0lBAwwCgYIKwYBBQUHAwEwGgYDVR0R
BBMwEYIJbG9jYWxob3N0hwR/AAABMB0GA1UdDgQWBBQp0pbsUFPTjL3TYNwt/SYv
lTYinjANBgkqhkiG9w0BAQsFAAOCAQEAiAlBdBPi+m/jBen9OTfYbr2YZfTjFQ1y
+aP20iZqB1hZ/P1OdfS5FpYhLrQ08NKvNkfueZF3Juo5Hs/dlm/H5FRkTRyn6TEy
zLhboXHvUkL3mQ8nv4IY+WGXg80P7WZaQHwpeSwc83Kgi1FhThfi/mD5yY3DZbD5
SXfYBUjFaIzPyFc9T2CnWbiCjKA/gaOskMI74VQg7oxqzks6llUtKigdCnhxmcCM
hNXhK+KI1Pt5Be2qomsSPlXT8kmaAQqkZwIsfuHK8VxV+VREOsXgAoWhhVIqXnjN
9IzPIcvAiDqAt3xaaGH0rHsEg906tDbxrINmGI4540ZBAwamk8PPxg==
-----END CERTIFICATE-----
"""

func takPEM(_ der: Data) -> Data {
	Data("-----BEGIN CERTIFICATE-----\n\(der.base64EncodedString(options: .lineLength64Characters))\n-----END CERTIFICATE-----\n".utf8)
}

func takCertificateData(_ certificate: SecCertificate) -> Data {
	SecCertificateCopyData(certificate) as Data
}

/// A manager on Keychain names no other test or the app uses; erased by the caller.
func isolatedTAKCertificateManager() -> TAKCertificateManager {
	TAKCertificateManager(namespace: "test.tak.\(UUID().uuidString)")
}

/// Makes a manager's Keychain adds fail (as a full or locked Keychain would) once a number of
/// them have gone through.
final class TAKKeychainAdds: @unchecked Sendable {
	private let lock = NSLock()
	private var remaining = Int.max

	/// The next `count` adds go through; the ones after fail.
	func fail(after count: Int) {
		lock.withLock { remaining = count }
	}

	func allow() {
		lock.withLock { remaining = .max }
	}

	func add(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
		let fails = lock.withLock { () -> Bool in
			guard remaining > 0 else { return true }
			remaining -= 1
			return false
		}
		return fails ? errSecIO : SecItemAdd(attributes, result)
	}
}

/// A manager on its own Keychain names whose adds go through `adds`.
func isolatedTAKCertificateManager(namespace: String = "test.tak.\(UUID().uuidString)", adds: TAKKeychainAdds) -> TAKCertificateManager {
	TAKCertificateManager(namespace: namespace, keychainAdd: { adds.add($0, $1) })
}

/// How many Keychain items of a class carry `label`.
func takKeychainCount(_ itemClass: CFString, label: String) -> Int {
	var result: CFTypeRef?
	let status = SecItemCopyMatching([
		kSecClass as String: itemClass,
		kSecAttrLabel as String: label,
		kSecReturnAttributes as String: true,
		kSecMatchLimit as String: kSecMatchLimitAll
	] as CFDictionary, &result)
	return status == errSecSuccess ? ((result as? [[String: Any]])?.count ?? 0) : 0
}

/// A set's server identity as a .p12, password "server-password".
func takServerP12(_ set: TAKGeneratedCertificates) throws -> Data {
	try PKCS12Encoder.identity(
		privateKey: set.serverPrivateKey, certificate: set.serverCertificate, chain: [set.caCertificate],
		friendlyName: "server", password: "server-password"
	)
}

/// The certificate the server presents.
func takServerCertificate(_ manager: TAKCertificateManager) -> Data? {
	guard let identity = manager.getServerIdentity() else { return nil }
	var certificate: SecCertificate?
	SecIdentityCopyCertificate(identity, &certificate)
	return certificate.map(takCertificateData)
}

@Suite("TAK certificate manager", .serialized)
struct TAKCertificateManagerTests {

	@Test func makesItsCertificatesOnceAndKeepsThem() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		#expect(!manager.hasGeneratedCertificates)
		#expect(manager.getServerIdentity() == nil)
		#expect(try manager.clientTrustAnchors().isEmpty)

		#expect(try manager.ensureGeneratedCertificates())
		#expect(manager.hasGeneratedCertificates)
		let identity = try #require(manager.getServerIdentity())
		let anchors = try manager.clientTrustAnchors()
		#expect(anchors.count == 1)

		// Asked again: nothing new.
		#expect(try manager.ensureGeneratedCertificates() == false)
		#expect(try manager.clientTrustAnchors().map(takCertificateData) == anchors.map(takCertificateData))

		// The identity's certificate is the server's, signed by the CA.
		var certificate: SecCertificate?
		SecIdentityCopyCertificate(identity, &certificate)
		let serverDER = takCertificateData(try #require(certificate))
		#expect(takTrustEvaluates(serverDER, anchor: takCertificateData(anchors[0]), policy: SecPolicyCreateSSL(true, "127.0.0.1" as CFString)))
	}

	@Test func keepsItemsToThisDeviceOnly() throws {
		let namespace = "test.tak.\(UUID().uuidString)"
		let manager = TAKCertificateManager(namespace: namespace)
		defer { manager.eraseAll() }
		try manager.ensureGeneratedCertificates()

		let thisDeviceOnly = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
		var found = 0
		for itemClass in [kSecClassKey, kSecClassCertificate] {
			var result: CFTypeRef?
			let status = SecItemCopyMatching([
				kSecClass as String: itemClass,
				kSecAttrLabel as String: "\(namespace).generated.server",
				kSecReturnAttributes as String: true
			] as CFDictionary, &result)
			#expect(status == errSecSuccess)
			let attributes = try #require(result as? [String: Any])
			#expect(attributes[kSecAttrAccessible as String] as? String == thisDeviceOnly)
			found += 1
		}
		var result: CFTypeRef?
		let status = SecItemCopyMatching([
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: namespace,
			kSecMatchLimit as String: kSecMatchLimitAll,
			kSecReturnAttributes as String: true
		] as CFDictionary, &result)
		#expect(status == errSecSuccess)
		let records = try #require(result as? [[String: Any]])
		#expect(!records.isEmpty)
		#expect(records.allSatisfy { $0[kSecAttrAccessible as String] as? String == thisDeviceOnly })
		#expect(found == 2)
	}

	@Test func makesNewOnesWhenTheyExpire() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		try manager.ensureGeneratedCertificates()
		let before = try manager.clientTrustAnchors().map(takCertificateData)
		let expires = try #require(manager.status().expiresAt)

		#expect(try manager.ensureGeneratedCertificates(now: expires.addingTimeInterval(-3600)))
		#expect(try manager.clientTrustAnchors().map(takCertificateData) != before)
	}

	/// A month ahead, so someone who opens the app now and then gets the new data package to
	/// iTAK before the old one stops working; not a day ahead.
	@Test func renewsAMonthBeforeTheyExpire() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		try manager.ensureGeneratedCertificates()
		let expires = try #require(manager.generatedCertificatesExpireAt)
		let day: TimeInterval = 24 * 3600
		#expect(TAKCertificateManager.renewalMargin == 30 * day)
		#expect(try manager.ensureGeneratedCertificates(now: expires.addingTimeInterval(-31 * day)) == false)
		#expect(try manager.ensureGeneratedCertificates(now: expires.addingTimeInterval(-29 * day)))
		#expect(try #require(manager.generatedCertificatesExpireAt) > expires.addingTimeInterval(600 * day))
	}

	@Test func dataPackageMatchesWhatTheServerAccepts() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		#expect(throws: TAKCertificateError.self) { try manager.dataPackageCertificates() }
		try manager.ensureGeneratedCertificates()

		let package = try manager.dataPackageCertificates()
		let imported = takPKCS12Import(package.client, password: package.clientPassword)
		#expect(imported.status == errSecSuccess)
		let identity = try #require(imported.items.first?[kSecImportItemIdentity as String]) as! SecIdentity // swiftlint:disable:this force_cast
		var certificate: SecCertificate?
		SecIdentityCopyCertificate(identity, &certificate)
		let clientDER = takCertificateData(try #require(certificate))
		let anchor = takCertificateData(try #require(try manager.clientTrustAnchors().first))
		#expect(takTrustEvaluates(clientDER, anchor: anchor, policy: SecPolicyCreateSSL(false, nil)))
		#expect(takPKCS12Import(package.truststore, password: package.truststorePassword).status == errSecSuccess)
	}

	/// Once a CA is imported, only its clients are accepted: the generated one stops working.
	@Test func importedCARetiresTheGeneratedClient() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		try manager.ensureGeneratedCertificates()
		let generatedCA = try #require(try manager.clientTrustAnchors().first)
		let own = try TAKTestCertificates.second.get()

		try manager.importClientCACertificate(from: takPEM(own.caCertificate))
		let anchors = try manager.clientTrustAnchors().map(takCertificateData)
		#expect(anchors == [own.caCertificate])
		#expect(!anchors.contains(takCertificateData(generatedCA)))

		// The data package can't carry the generated client any more.
		#expect(throws: TAKCertificateError.self) { try manager.dataPackageCertificates() }
		#expect(throws: TAKCertificateError.self) { try manager.importCustomClientP12(data: own.clientPKCS12, password: "wrong") }
		try manager.importCustomClientP12(data: own.clientPKCS12, password: own.clientPassword)
		let package = try manager.dataPackageCertificates()
		#expect(package.client == own.clientPKCS12)
		#expect(package.clientPassword == own.clientPassword)

		// Removing the CAs brings the generated client back.
		manager.deleteClientCACertificates()
		manager.deleteCustomClientP12()
		#expect(try manager.clientTrustAnchors().map(takCertificateData) == [takCertificateData(generatedCA)])
	}

	@Test func importedServerIdentityIsUsedAndItsKeyStaysOutOfTheDataPackage() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		try manager.ensureGeneratedCertificates()
		let own = try TAKTestCertificates.second.get()
		let serverP12 = try PKCS12Encoder.identity(
			privateKey: own.serverPrivateKey, certificate: own.serverCertificate, chain: [own.caCertificate],
			friendlyName: "server", password: "own-password"
		)

		try manager.importServerIdentity(from: serverP12, password: "own-password")
		#expect(manager.hasCustomServerCertificate())
		let identity = try #require(manager.getServerIdentity())
		var certificate: SecCertificate?
		SecIdentityCopyCertificate(identity, &certificate)
		let serverCertificate = try #require(certificate)
		#expect(takCertificateData(serverCertificate) == own.serverCertificate)

		// The truststore carries the certificates, not the server's key.
		let package = try manager.dataPackageCertificates()
		#expect(package.truststore != serverP12)
		let truststore = takPKCS12Import(package.truststore, password: package.truststorePassword)
		#expect(truststore.status == errSecSuccess)
		#expect(truststore.items.allSatisfy { $0[kSecImportItemIdentity as String] == nil })
		let carried = try #require(try takTruststoreCertificates(package.truststore, password: package.truststorePassword))
		#expect(Set(carried) == [own.serverCertificate, own.caCertificate])

		manager.removeCustomServerCertificate()
		#expect(!manager.hasCustomServerCertificate())
		#expect(manager.getServerIdentity() != nil)
	}

	@Test func resetMakesANewSetAndDropsImports() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		try manager.ensureGeneratedCertificates()
		let before = try manager.clientTrustAnchors().map(takCertificateData)
		let oldPackage = try manager.dataPackageCertificates()
		let own = try TAKTestCertificates.second.get()
		try manager.importClientCACertificate(from: takPEM(own.caCertificate))

		try manager.resetCertificates()
		let after = try manager.clientTrustAnchors().map(takCertificateData)
		#expect(after.count == 1)
		#expect(after != before)
		#expect(after != [own.caCertificate])
		#expect(manager.getClientCACertificates().isEmpty)
		// The old package's client no longer chains to what's accepted.
		let oldClient = takPKCS12Import(oldPackage.client, password: oldPackage.clientPassword)
		let oldIdentity = try #require(oldClient.items.first?[kSecImportItemIdentity as String]) as! SecIdentity // swiftlint:disable:this force_cast
		var certificate: SecCertificate?
		SecIdentityCopyCertificate(oldIdentity, &certificate)
		let oldClientCertificate = try #require(certificate)
		#expect(!takTrustEvaluates(takCertificateData(oldClientCertificate), anchor: after[0], policy: SecPolicyCreateSSL(false, nil)))
	}

	@Test func eraseAllLeavesNothing() throws {
		let namespace = "test.tak.\(UUID().uuidString)"
		let manager = TAKCertificateManager(namespace: namespace)
		try manager.ensureGeneratedCertificates()
		let own = try TAKTestCertificates.second.get()
		try manager.importClientCACertificate(from: takPEM(own.caCertificate))
		try manager.importCustomClientP12(data: own.clientPKCS12, password: own.clientPassword)

		manager.eraseAll()
		#expect(!manager.hasGeneratedCertificates)
		#expect(manager.getServerIdentity() == nil)
		#expect(try manager.clientTrustAnchors().isEmpty)
		#expect(!manager.hasCustomClientP12())
		for itemClass in [kSecClassKey, kSecClassCertificate, kSecClassIdentity] {
			var result: CFTypeRef?
			let status = SecItemCopyMatching([
				kSecClass as String: itemClass,
				kSecAttrLabel as String: "\(namespace).generated.server",
				kSecReturnRef as String: true
			] as CFDictionary, &result)
			#expect(status == errSecItemNotFound)
		}
		var result: CFTypeRef?
		let status = SecItemCopyMatching([
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: namespace,
			kSecReturnAttributes as String: true
		] as CFDictionary, &result)
		#expect(status == errSecItemNotFound)
	}

	/// Earlier versions loaded the shipped CA under the same label as imported CAs.
	@Test func retiredBundledCAIsRemovedButImportedOnesStay() throws {
		// The app's own manager takes out what an earlier version left in this simulator's
		// Keychain; a certificate already in the Keychain under another name can't be added again.
		_ = TAKCertificateManager.shared
		var everything: CFTypeRef?
		SecItemCopyMatching([
			kSecClass as String: kSecClassCertificate,
			kSecMatchLimit as String: kSecMatchLimitAll,
			kSecReturnRef as String: true
		] as CFDictionary, &everything)
		#expect(!((everything as? [SecCertificate]) ?? []).contains(where: TAKCertificateManager.isRetiredBundledCA))

		let namespace = "test.tak.\(UUID().uuidString)"
		let before = TAKCertificateManager(namespace: namespace)
		defer { before.eraseAll() }
		let own = try TAKTestCertificates.second.get()
		// As an earlier version stored it; it can't be imported any more.
		let retired = try #require(try TAKCertificateManager.certificates(fromPEM: Data(retiredBundledTAKCA.utf8)).first)
		#expect(SecItemAdd([
			kSecClass as String: kSecClassCertificate,
			kSecValueRef as String: retired,
			kSecAttrLabel as String: "\(namespace).client.ca",
			kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
		] as CFDictionary, nil) == errSecSuccess)
		try before.importClientCACertificate(from: takPEM(own.caCertificate))
		#expect(before.getClientCACertificates().count == 2)
		#expect(before.getClientCACertificates().contains(where: TAKCertificateManager.isRetiredBundledCA))

		// What the next launch does.
		let after = TAKCertificateManager(namespace: namespace)
		let remaining = after.getClientCACertificates()
		#expect(remaining.map(takCertificateData) == [own.caCertificate])
		#expect(!remaining.contains(where: TAKCertificateManager.isRetiredBundledCA))
	}

	/// Their keys are public: the old CA can't come back as an accepted CA, alone or with others.
	@Test func retiredBundledCertificatesCantBeImported() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		let own = try TAKTestCertificates.second.get()
		#expect(throws: TAKCertificateError.self) { try manager.importClientCACertificate(from: Data(retiredBundledTAKCA.utf8)) }
		#expect(throws: TAKCertificateError.self) {
			try manager.importClientCACertificate(from: takPEM(own.caCertificate) + Data(retiredBundledTAKCA.utf8))
		}
		#expect(manager.getClientCACertificates().isEmpty)

		let retired = try #require(try TAKCertificateManager.certificates(fromPEM: Data(retiredBundledTAKCA.utf8)).first)
		#expect(TAKCertificateManager.isRetiredBundledCertificate(retired))
		#expect(throws: TAKCertificateError.self) { try TAKCertificateManager.refuseRetiredBundledCertificates([retired]) }
		let ownCA = try #require(SecCertificateCreateWithData(nil, own.caCertificate as CFData))
		try TAKCertificateManager.refuseRetiredBundledCertificates([ownCA])
	}

	/// The shipped server and client certificates themselves are recognised, so a .p12 or PEM
	/// holding either is refused. The client's fingerprint was once mistyped, here and in the app,
	/// so this test pinned the same wrong value and couldn't fail.
	@Test func retiredBundledLeavesAreTheOldAppsCertificates() throws {
		// Measured with OpenSSL on client.p12 and server.p12 in commits 2a9f3d57, 4d7cb6df and
		// d9e16914: `git show <commit>:Meshtastic/Resources/Certificates/client.p12 |
		// openssl pkcs12 -passin pass:meshtastic -nokeys -clcerts | openssl x509 -outform DER | shasum -a 256`
		#expect(TAKCertificateManager.retiredBundledLeafFingerprints == [
			"6575f2a3dbc0d95375c51428260f64a7a271276e56a4284cdc3e834106e130e4",
			"c57325d9bb1c963d89c4116146e187d4c01930287910ff6f1ef5542ae46c3ddb"
		])
		let retired = TAKCertificateManager.retiredBundledLeafFingerprints.union(TAKCertificateManager.retiredBundledCAFingerprints)
		#expect(retired.allSatisfy { $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) } })

		// Each certificate, hashed here rather than by the app.
		for pem in [retiredBundledTAKClient, retiredBundledTAKServer, retiredBundledTAKCA] {
			let certificate = try #require(try TAKCertificateManager.certificates(fromPEM: Data(pem.utf8)).first)
			let fingerprint = SHA256.hash(data: takCertificateData(certificate)).map { String(format: "%02x", $0) }.joined()
			#expect(retired.contains(fingerprint))
			#expect(TAKCertificateManager.isRetiredBundledCertificate(certificate))
		}

		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		for pem in [retiredBundledTAKClient, retiredBundledTAKServer] {
			#expect(throws: TAKCertificateError.self) { try manager.importClientCACertificate(from: Data(pem.utf8)) }
		}
		#expect(manager.getClientCACertificates().isEmpty)
	}

	/// Made while the clock was 45 days ahead: once it's right they aren't valid yet, so they're
	/// made again, and the new server certificate is valid now.
	@Test func aSetMadeWhileTheClockWasAheadIsReplaced() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		try manager.ensureGeneratedCertificates(now: Date().addingTimeInterval(45 * 24 * 3600))
		let aheadServer = try #require(takServerCertificate(manager))
		let aheadCA = takCertificateData(try #require(try manager.clientTrustAnchors().first))
		let serverPolicy = SecPolicyCreateSSL(true, "127.0.0.1" as CFString)
		#expect(!takTrustEvaluates(aheadServer, anchor: aheadCA, policy: serverPolicy))
		#expect(manager.generatedCertificatesNeedRenewal())
		#expect(!manager.hasUsableGeneratedCertificates())

		#expect(try manager.ensureGeneratedCertificates())
		#expect(!manager.generatedCertificatesNeedRenewal())
		#expect(manager.hasUsableGeneratedCertificates())
		let server = try #require(takServerCertificate(manager))
		let ca = takCertificateData(try #require(try manager.clientTrustAnchors().first))
		#expect(server != aheadServer)
		#expect(takTrustEvaluates(server, anchor: ca, policy: serverPolicy))
	}

	/// A renewal the Keychain won't store leaves the set in use, still valid, rather than none;
	/// one it stores replaces it, and nothing of the old set is left.
	@Test func aRenewalThatCantBeStoredKeepsTheCurrentSet() throws {
		let adds = TAKKeychainAdds()
		let namespace = "test.tak.\(UUID().uuidString)"
		let manager = isolatedTAKCertificateManager(namespace: namespace, adds: adds)
		defer { manager.eraseAll() }
		try manager.ensureGeneratedCertificates()
		let server = try #require(takServerCertificate(manager))
		let anchors = try manager.clientTrustAnchors().map(takCertificateData)
		let client = try manager.dataPackageCertificates().client
		let expires = try #require(manager.generatedCertificatesExpireAt)
		let dueSoon = expires.addingTimeInterval(-29 * 24 * 3600)
		let label = "\(namespace).generated.server"

		// The key fails, then the certificate.
		for stored in [0, 1] {
			adds.fail(after: stored)
			#expect(throws: TAKCertificateError.self) { try manager.ensureGeneratedCertificates(now: dueSoon) }
			#expect(manager.generatedCertificatesExpireAt == expires)
			#expect(takServerCertificate(manager) == server)
			#expect(try manager.clientTrustAnchors().map(takCertificateData) == anchors)
			#expect(try manager.dataPackageCertificates().client == client)
			#expect(manager.hasUsableGeneratedCertificates())
			#expect(takKeychainCount(kSecClassKey, label: label) == 1)
			#expect(takKeychainCount(kSecClassCertificate, label: label) == 1)
		}

		adds.allow()
		#expect(try manager.ensureGeneratedCertificates(now: dueSoon))
		#expect(takServerCertificate(manager) != server)
		#expect(try manager.clientTrustAnchors().map(takCertificateData) != anchors)
		#expect(takKeychainCount(kSecClassKey, label: label) == 1)
		#expect(takKeychainCount(kSecClassCertificate, label: label) == 1)
	}

	/// Another server .p12 replaces the one in use, leaving nothing of it; the same one again
	/// changes nothing; one the Keychain won't store leaves the one in use as it was.
	@Test func anImportedServerIdentityReplacesTheOneInUseOnlyOnceStored() throws {
		let adds = TAKKeychainAdds()
		let namespace = "test.tak.\(UUID().uuidString)"
		let manager = isolatedTAKCertificateManager(namespace: namespace, adds: adds)
		defer { manager.eraseAll() }
		try manager.ensureGeneratedCertificates()
		let first = try TAKCertificateFactory.make()
		let second = try TAKCertificateFactory.make()
		let label = "\(namespace).server.identity.custom"
		func expectSecondInUse(_ step: String) throws {
			#expect(takServerCertificate(manager) == second.serverCertificate, "\(step)")
			#expect(takKeychainCount(kSecClassKey, label: label) == 1, "\(step)")
			#expect(takKeychainCount(kSecClassCertificate, label: label) == 1, "\(step)")
			let package = try manager.dataPackageCertificates()
			let carried = try #require(try takTruststoreCertificates(package.truststore, password: package.truststorePassword))
			#expect(Set(carried) == [second.serverCertificate, second.caCertificate], "\(step)")
		}

		try manager.importServerIdentity(from: try takServerP12(first), password: "server-password")
		try manager.importServerIdentity(from: try takServerP12(second), password: "server-password")
		try expectSecondInUse("replaced")
		try manager.importServerIdentity(from: try takServerP12(second), password: "server-password")
		try expectSecondInUse("imported again")

		// The key goes in and the certificate fails, then the key fails.
		for stored in [1, 0] {
			adds.fail(after: stored)
			#expect(throws: TAKCertificateError.self) {
				try manager.importServerIdentity(from: try takServerP12(first), password: "server-password")
			}
			try expectSecondInUse("store failed after \(stored)")
		}
	}

	/// A server .p12 whose certificate is already an accepted CA can't be the server's too. The
	/// import used to remove the server certificate in use first, then find nothing to use.
	@Test func aServerCertificateThatIsAlreadyAnAcceptedCAIsRefused() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		let inUse = try TAKCertificateFactory.make()
		let other = try TAKCertificateFactory.make()
		try manager.importServerIdentity(from: try takServerP12(inUse), password: "server-password")
		try manager.importClientCACertificate(from: takPEM(other.serverCertificate))

		#expect(throws: TAKCertificateError.self) {
			try manager.importServerIdentity(from: try takServerP12(other), password: "server-password")
		}
		#expect(manager.hasCustomServerCertificate())
		#expect(takServerCertificate(manager) == inUse.serverCertificate)
		#expect(manager.getClientCACertificates().map(takCertificateData) == [other.serverCertificate])
	}

	/// A PEM goes in whole or not at all: a server certificate among its CAs, or a Keychain error
	/// part way, leaves no CA from it behind.
	@Test func aPEMIsImportedWholeOrNotAtAll() throws {
		let adds = TAKKeychainAdds()
		let manager = isolatedTAKCertificateManager(adds: adds)
		defer { manager.eraseAll() }
		let server = try TAKCertificateFactory.make()
		let first = try TAKCertificateFactory.make()
		let second = try TAKCertificateFactory.make()
		let cas = takPEM(first.caCertificate) + takPEM(second.caCertificate)

		// A good CA, then the imported server's own certificate.
		try manager.importServerIdentity(from: try takServerP12(server), password: "server-password")
		#expect(throws: TAKCertificateError.self) {
			try manager.importClientCACertificate(from: takPEM(first.caCertificate) + takPEM(server.serverCertificate))
		}
		#expect(manager.getClientCACertificates().isEmpty)
		#expect(takServerCertificate(manager) == server.serverCertificate)

		// A good CA, then the generated server's certificate.
		manager.removeCustomServerCertificate()
		try manager.ensureGeneratedCertificates()
		let generated = try #require(takServerCertificate(manager))
		#expect(throws: TAKCertificateError.self) {
			try manager.importClientCACertificate(from: takPEM(first.caCertificate) + takPEM(generated))
		}
		#expect(manager.getClientCACertificates().isEmpty)
		#expect(takServerCertificate(manager) == generated)

		// The first CA goes in, the second fails: the first is taken out again.
		adds.fail(after: 1)
		#expect(throws: TAKCertificateError.self) { try manager.importClientCACertificate(from: cas) }
		#expect(manager.getClientCACertificates().isEmpty)

		adds.allow()
		try manager.importClientCACertificate(from: cas)
		#expect(Set(manager.getClientCACertificates().map(takCertificateData)) == [first.caCertificate, second.caCertificate])
	}

	/// Earlier versions stored imports readable after the first unlock, free to move to another
	/// device through a backup. Loading moves them to this device only.
	@Test func earlierImportsAreKeptToThisDevice() throws {
		let namespace = "test.tak.\(UUID().uuidString)"
		let own = try TAKCertificateFactory.make()
		let serverP12 = try PKCS12Encoder.identity(
			privateKey: own.serverPrivateKey, certificate: own.serverCertificate, chain: [own.caCertificate],
			friendlyName: "server", password: "server-password"
		)
		let earlier = kSecAttrAccessibleAfterFirstUnlock
		let serverIdentity = try takImportedIdentity(serverP12, password: "server-password")
		#expect(SecItemAdd([
			kSecValueRef as String: serverIdentity,
			kSecAttrLabel as String: "\(namespace).server.identity.custom",
			kSecAttrAccessible as String: earlier
		] as CFDictionary, nil) == errSecSuccess)
		let ca = try #require(SecCertificateCreateWithData(nil, own.caCertificate as CFData))
		#expect(SecItemAdd([
			kSecClass as String: kSecClassCertificate,
			kSecValueRef as String: ca,
			kSecAttrLabel as String: "\(namespace).client.ca",
			kSecAttrAccessible as String: earlier
		] as CFDictionary, nil) == errSecSuccess)
		let records: [String: Data] = [
			"tak.custom.client.p12.data": own.clientPKCS12,
			"tak.custom.client.p12.password": Data(own.clientPassword.utf8),
			"tak.custom.server.p12.data": serverP12,
			"tak.custom.server.p12.password": Data("server-password".utf8)
		]
		for (account, data) in records {
			#expect(SecItemAdd([
				kSecClass as String: kSecClassGenericPassword,
				kSecAttrService as String: namespace,
				kSecAttrAccount as String: account,
				kSecAttrAccessible as String: earlier,
				kSecValueData as String: data
			] as CFDictionary, nil) == errSecSuccess)
		}

		let manager = TAKCertificateManager(namespace: namespace)
		defer { manager.eraseAll() }

		let thisDeviceOnly = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
		func accessibility(_ query: [String: Any]) throws -> [String] {
			var result: CFTypeRef?
			var search = query
			search[kSecMatchLimit as String] = kSecMatchLimitAll
			search[kSecReturnAttributes as String] = true
			#expect(SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess)
			let items = try #require(result as? [[String: Any]])
			return items.compactMap { $0[kSecAttrAccessible as String] as? String }
		}
		// The client .p12, its password and the truststore made from the old server .p12.
		let passwords = try accessibility([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: namespace])
		#expect(passwords.count == 3)
		#expect(passwords.allSatisfy { $0 == thisDeviceOnly })
		for label in ["\(namespace).server.identity.custom", "\(namespace).client.ca"] {
			#expect(try accessibility([kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: label]) == [thisDeviceOnly], "\(label)")
		}
		var serverKey: SecKey?
		SecIdentityCopyPrivateKey(try #require(manager.getServerIdentity()), &serverKey)
		#expect(try accessibility([kSecClass as String: kSecClassKey, kSecValueRef as String: try #require(serverKey)]) == [thisDeviceOnly])

		// The old server .p12, key and all, is gone; the data package still works without it.
		let package = try manager.dataPackageCertificates()
		#expect(package.client == own.clientPKCS12)
		let carried = try #require(try takTruststoreCertificates(package.truststore, password: package.truststorePassword))
		#expect(Set(carried) == [own.serverCertificate, own.caCertificate])
	}

	/// Clear App Data while a set is being made: it doesn't wait, and the set isn't kept after it.
	@Test func clearAppDataDuringGenerationKeepsNothing() async throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }

		// Erased before the work got going (a start whose task hadn't run yet).
		let eraseCount = manager.eraseCount
		manager.eraseAll()
		#expect(throws: TAKCertificateError.self) { try manager.ensureGeneratedCertificates(eraseCount: eraseCount) }
		#expect(!manager.hasGeneratedCertificates)
		#expect(throws: TAKCertificateError.self) { try manager.resetCertificates(eraseCount: eraseCount) }
		#expect(!manager.hasGeneratedCertificates)

		// Erased while the keys are being made.
		let during = manager.eraseCount
		let generation = Task.detached { try manager.ensureGeneratedCertificates(eraseCount: during) }
		try await Task.sleep(nanoseconds: 20_000_000)
		let started = Date()
		manager.eraseAll()
		let waited = Date().timeIntervalSince(started)
		_ = try? await generation.value
		#expect(!manager.hasGeneratedCertificates)
		#expect(manager.getServerIdentity() == nil)
		// Keys take far longer than this; erasing only waits for a store already under way.
		#expect(waited < 0.5)
	}

	/// The Keychain keeps one copy of a certificate whatever its label.
	@Test func aCertificateAlreadyInTheKeychainStillBecomesAnAcceptedCA() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		let own = try TAKCertificateFactory.make()
		let ca = try #require(SecCertificateCreateWithData(nil, own.caCertificate as CFData))
		let elsewhere = "test.tak.elsewhere.\(UUID().uuidString)"
		defer { SecItemDelete([kSecClass as String: kSecClassCertificate, kSecValueRef as String: ca] as CFDictionary) }
		#expect(SecItemAdd([
			kSecClass as String: kSecClassCertificate,
			kSecValueRef as String: ca,
			kSecAttrLabel as String: elsewhere
		] as CFDictionary, nil) == errSecSuccess)

		try manager.importClientCACertificate(from: takPEM(own.caCertificate))
		#expect(manager.getClientCACertificates().map(takCertificateData) == [own.caCertificate])
		#expect(try manager.clientTrustAnchors().map(takCertificateData) == [own.caCertificate])
		// Imported again: still one.
		try manager.importClientCACertificate(from: takPEM(own.caCertificate))
		#expect(manager.getClientCACertificates().count == 1)
	}

	/// A self-signed server certificate can't also be an accepted CA: one Keychain item can't be
	/// both, so the import says so instead of quietly doing nothing.
	@Test func theServerCertificateCantAlsoBeAnAcceptedCA() throws {
		let manager = isolatedTAKCertificateManager()
		defer { manager.eraseAll() }
		let own = try TAKCertificateFactory.make()
		let serverP12 = try PKCS12Encoder.identity(
			privateKey: own.serverPrivateKey, certificate: own.serverCertificate, chain: [own.caCertificate],
			friendlyName: "server", password: "server-password"
		)
		try manager.importServerIdentity(from: serverP12, password: "server-password")
		#expect(throws: TAKCertificateError.self) { try manager.importClientCACertificate(from: takPEM(own.serverCertificate)) }
		#expect(manager.getClientCACertificates().isEmpty)
		#expect(manager.hasCustomServerCertificate())
	}

	@Test func pemWithSeveralCertificatesImportsEach() throws {
		let first = try TAKTestCertificates.first.get()
		let second = try TAKTestCertificates.second.get()
		let pem = takPEM(first.caCertificate) + takPEM(second.caCertificate)
		let certificates = try TAKCertificateManager.certificates(fromPEM: pem)
		#expect(certificates.map(takCertificateData) == [first.caCertificate, second.caCertificate])
		#expect(throws: TAKCertificateError.self) { try TAKCertificateManager.certificates(fromPEM: Data("not a certificate".utf8)) }
	}
}
