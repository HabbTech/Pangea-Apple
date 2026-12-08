//
//  TAKCertificateTests.swift
//  MeshtasticTests
//
//  The per-install TAK certificates: the DER pieces, the PKCS#12 key derivation,
//  the generated certificates under Apple's own TLS checks, and the .p12 files
//  read back with SecPKCS12Import.
//

import CommonCrypto
import CryptoKit
import Foundation
import Security
import Testing

@testable import Meshtastic

/// One generated set shared by these tests: three RSA keys take a moment each.
enum TAKTestCertificates {
	static let first = Result { try TAKCertificateFactory.make() }
	static let second = Result { try TAKCertificateFactory.make() }
	/// For the TLS suite, which runs alongside the manager's: the Keychain holds one copy of a
	/// certificate, so two suites importing the same CA would take it from each other.
	static let third = Result { try TAKCertificateFactory.make() }
}

/// The DER elements one after another in `data`: tag, contents, and the whole element.
func takDERElements(_ data: Data) throws -> [(tag: UInt8, content: Data, element: Data)] {
	let bytes = [UInt8](data)
	var elements: [(tag: UInt8, content: Data, element: Data)] = []
	var offset = 0
	while offset < bytes.count {
		let start = offset
		let tag = bytes[offset]
		guard offset + 1 < bytes.count else { throw CocoaError(.fileReadCorruptFile) }
		var length = Int(bytes[offset + 1])
		offset += 2
		if length & 0x80 != 0 {
			let count = length & 0x7F
			guard count <= 4, offset + count <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
			length = bytes[offset..<(offset + count)].reduce(0) { $0 << 8 | Int($1) }
			offset += count
		}
		guard offset + length <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
		elements.append((tag, Data(bytes[offset..<(offset + length)]), Data(bytes[start..<(offset + length)])))
		offset += length
	}
	return elements
}

/// The bags in a .p12 from `PKCS12Encoder`, read back by hand, encrypted contents decrypted:
/// each bag's type and, for certificate bags, the certificate. SecPKCS12Import only hands back
/// identities, so it can't show what a truststore holds.
func takPKCS12Bags(_ p12: Data, password: String) throws -> [(type: Data, certificate: Data?)] {
	func only(_ data: Data) throws -> (tag: UInt8, content: Data, element: Data) {
		let elements = try takDERElements(data)
		guard elements.count == 1 else { throw CocoaError(.fileReadCorruptFile) }
		return elements[0]
	}
	let pfx = try takDERElements(try only(p12).content)
	let authSafeInfo = try takDERElements(pfx[1].content)
	// The AuthenticatedSafe's ContentInfos.
	let authSafe = try only(try only(authSafeInfo[1].content).content).content
	var bags: [(type: Data, certificate: Data?)] = []
	for contentInfo in try takDERElements(authSafe) {
		let parts = try takDERElements(contentInfo.content)
		let safeContents: Data
		if parts[0].element == DER.oid("1.2.840.113549.1.7.6") {
			// EncryptedData: version, then data type, algorithm (salt, iterations) and [0] bytes.
			let encryptedContentInfo = try takDERElements(try takDERElements(try only(parts[1].content).content)[1].content)
			let parameters = try takDERElements(try takDERElements(encryptedContentInfo[1].content)[1].content)
			let salt = try only(parameters[0].element).content
			let iterations = try only(parameters[1].element).content.reduce(0) { $0 << 8 | Int($1) }
			let key = PKCS12Encoder.deriveKey(password: password, salt: salt, id: 1, iterations: iterations, length: kCCKeySize3DES)
			let iv = PKCS12Encoder.deriveKey(password: password, salt: salt, id: 2, iterations: iterations, length: kCCBlockSize3DES)
			let encrypted = encryptedContentInfo[2].content
			var output = Data(count: encrypted.count + kCCBlockSize3DES)
			let capacity = output.count
			var written = 0
			let status = output.withUnsafeMutableBytes { out in
				encrypted.withUnsafeBytes { input in
					key.withUnsafeBytes { keyBytes in
						iv.withUnsafeBytes { ivBytes in
							CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithm3DES), CCOptions(kCCOptionPKCS7Padding),
									keyBytes.baseAddress, key.count, ivBytes.baseAddress,
									input.baseAddress, encrypted.count, out.baseAddress, capacity, &written)
						}
					}
				}
			}
			guard status == CCCryptorStatus(kCCSuccess) else { throw CocoaError(.fileReadCorruptFile) }
			safeContents = output.prefix(written)
		} else {
			safeContents = try only(parts[1].content).content
		}
		for bag in try takDERElements(try only(safeContents).content) {
			let fields = try takDERElements(bag.content)
			var certificate: Data?
			if fields[0].element == DER.oid("1.2.840.113549.1.12.10.1.3") {
				let certBag = try takDERElements(try only(fields[1].content).content)
				certificate = try only(certBag[1].content).content
			}
			bags.append((fields[0].element, certificate))
		}
	}
	return bags
}

/// A truststore holds certificates and nothing else.
func takTruststoreCertificates(_ p12: Data, password: String) throws -> [Data]? {
	let bags = try takPKCS12Bags(p12, password: password)
	guard bags.allSatisfy({ $0.type == DER.oid("1.2.840.113549.1.12.10.1.3") }) else { return nil }
	return bags.compactMap(\.certificate)
}

func hex(_ data: Data) -> String {
	data.map { String(format: "%02X", $0) }.joined()
}

/// Evaluates `leaf` against `anchor` alone, as the TAK server and a TAK app do.
func takTrustEvaluates(_ leaf: Data, anchor: Data, policy: SecPolicy, at date: Date? = nil) -> Bool {
	guard let leafCertificate = SecCertificateCreateWithData(nil, leaf as CFData),
		  let anchorCertificate = SecCertificateCreateWithData(nil, anchor as CFData) else { return false }
	var trust: SecTrust?
	guard SecTrustCreateWithCertificates(leafCertificate, policy, &trust) == errSecSuccess, let trust else { return false }
	SecTrustSetAnchorCertificates(trust, [anchorCertificate] as CFArray)
	SecTrustSetAnchorCertificatesOnly(trust, true)
	if let date {
		SecTrustSetVerifyDate(trust, date as CFDate)
	}
	return SecTrustEvaluateWithError(trust, nil)
}

func takPKCS12Import(_ data: Data, password: String) -> (status: OSStatus, items: [[String: Any]]) {
	var items: CFArray?
	let status = SecPKCS12Import(data as CFData, [kSecImportExportPassphrase as String: password] as CFDictionary, &items)
	return (status, (items as? [[String: Any]]) ?? [])
}

@Suite("TAK DER encoding")
struct TAKDEREncodingTests {

	@Test func lengthsUseShortAndLongForms() {
		#expect(DER.length(0) == Data([0x00]))
		#expect(DER.length(127) == Data([0x7F]))
		#expect(DER.length(128) == Data([0x81, 0x80]))
		#expect(DER.length(256) == Data([0x82, 0x01, 0x00]))
		#expect(DER.length(70_000) == Data([0x83, 0x01, 0x11, 0x70]))
	}

	@Test func integersStayPositiveAndMinimal() {
		#expect(DER.integer(0) == Data([0x02, 0x01, 0x00]))
		#expect(DER.integer(3) == Data([0x02, 0x01, 0x03]))
		#expect(DER.integer(2048) == Data([0x02, 0x02, 0x08, 0x00]))
		// A set top bit gets a zero in front so it doesn't read as negative.
		#expect(DER.integer(unsigned: Data([0x00, 0x00, 0x80])) == Data([0x02, 0x02, 0x00, 0x80]))
	}

	@Test func objectIdentifiersEncodeAsInX690() {
		// sha256WithRSAEncryption, as every certificate carries it.
		#expect(hex(DER.oid("1.2.840.113549.1.1.11")) == "06092A864886F70D01010B")
		#expect(hex(DER.oid("2.5.29.17")) == "0603551D11")
	}

	@Test func keyUsageDropsTrailingZeroBits() {
		// digitalSignature + keyEncipherment: 1010 0000, five unused bits.
		#expect(hex(DER.namedBits([0, 2])) == "030205A0")
		// digitalSignature + keyCertSign + cRLSign: 1000 0110, one unused bit.
		#expect(hex(DER.namedBits([0, 5, 6])) == "03020186")
	}

	@Test func timesSwitchToGeneralizedTimeIn2050() {
		let utc = DER.time(Date(timeIntervalSince1970: 1_800_000_000))      // 2027
		let generalized = DER.time(Date(timeIntervalSince1970: 2_600_000_000)) // 2052
		#expect(utc.first == 0x17)
		#expect(String(decoding: utc.dropFirst(2), as: UTF8.self) == "270115080000Z")
		#expect(generalized.first == 0x18)
		#expect(String(decoding: generalized.dropFirst(2), as: UTF8.self).hasPrefix("2052"))
	}
}

@Suite("TAK PKCS#12 key derivation")
struct TAKPKCS12KeyDerivationTests {

	// Known answers from the published PKCS#12 test vectors, confirmed with OpenSSL's PKCS12KDF.
	@Test func matchesPublishedVectors() {
		let salt = Data([0x0A, 0x58, 0xCF, 0x64, 0x53, 0x0D, 0x82, 0x3F])
		#expect(hex(PKCS12Encoder.deriveKey(password: "smeg", salt: salt, id: 1, iterations: 1, length: 24))
				== "8AAAE6297B6CB04642AB5B077851284EB7128F1A2A7FBCA3")
		#expect(hex(PKCS12Encoder.deriveKey(password: "smeg", salt: salt, id: 2, iterations: 1, length: 8))
				== "79993DFE048D3B76")
		let macSalt = Data([0x3D, 0x83, 0xC0, 0xE4, 0x54, 0x6A, 0xC1, 0x40])
		#expect(hex(PKCS12Encoder.deriveKey(password: "smeg", salt: macSalt, id: 3, iterations: 1, length: 20))
				== "8D967D88F6CAA9D714800AB3D48051D63F73A312")
		let queegSalt = Data([0x05, 0xDE, 0xC9, 0x59, 0xAC, 0xFF, 0x72, 0xF7])
		#expect(hex(PKCS12Encoder.deriveKey(password: "queeg", salt: queegSalt, id: 1, iterations: 1000, length: 24))
				== "ED2034E36328830FF09DF1E1A07DD357185DAC0D4F9EB3D4")
	}

	/// Longer than one SHA-1 output, so the input blocks get updated between rounds.
	@Test func matchesOpenSSLAcrossSeveralBlocks() {
		let salt = Data([1, 2, 3, 4, 5, 6, 7, 8])
		#expect(hex(PKCS12Encoder.deriveKey(password: "Pangea123", salt: salt, id: 1, iterations: 2048, length: 70))
				== "B81B4FED072912E68A857E5118D42F1A39F8AF9E879C8D62B5192F2EA545DAF4A6B9A256C4530E5A6D0CAAF19DB48F657E09B4307F1D3CDEA181D1560DCB89F78F2858C90DDF")
	}

	@Test func passwordsAreLongRandomAndXMLSafe() throws {
		let first = try PKCS12Encoder.randomPassword()
		let second = try PKCS12Encoder.randomPassword()
		#expect(first.count == 24)
		#expect(first != second)
		#expect(first.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
	}
}

@Suite("TAK generated certificates")
struct TAKGeneratedCertificateTests {

	@Test func eachInstallGetsItsOwnCA() throws {
		let first = try TAKTestCertificates.first.get()
		let second = try TAKTestCertificates.second.get()
		#expect(first.caCertificate != second.caCertificate)
		#expect(first.clientPassword != second.clientPassword)
		#expect(first.clientPKCS12 != second.clientPKCS12)
	}

	@Test func keysAreRSA2048() throws {
		let set = try TAKTestCertificates.first.get()
		for der in [set.caCertificate, set.serverCertificate, set.clientCertificate] {
			let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
			let key = try #require(SecCertificateCopyKey(certificate))
			let attributes = try #require(SecKeyCopyAttributes(key) as? [String: Any])
			#expect(attributes[kSecAttrKeyType as String] as? String == kSecAttrKeyTypeRSA as String)
			#expect(attributes[kSecAttrKeySizeInBits as String] as? Int == 2048)
		}
	}

	/// Apple's TLS server policy also checks the SAN, the serverAuth purpose, the key size and the
	/// 825-day limit, so passing it is what iTAK's own check needs.
	@Test func serverCertificatePassesApplesTLSServerChecks() throws {
		let set = try TAKTestCertificates.first.get()
		#expect(takTrustEvaluates(set.serverCertificate, anchor: set.caCertificate, policy: SecPolicyCreateSSL(true, "127.0.0.1" as CFString)))
		#expect(takTrustEvaluates(set.serverCertificate, anchor: set.caCertificate, policy: SecPolicyCreateSSL(true, "localhost" as CFString)))
		// Only the names it was made for.
		#expect(!takTrustEvaluates(set.serverCertificate, anchor: set.caCertificate, policy: SecPolicyCreateSSL(true, "192.168.1.10" as CFString)))
		// And only from its own CA.
		let other = try TAKTestCertificates.second.get()
		#expect(!takTrustEvaluates(set.serverCertificate, anchor: other.caCertificate, policy: SecPolicyCreateSSL(true, "127.0.0.1" as CFString)))
	}

	@Test func clientCertificateIsForClientsOnly() throws {
		let set = try TAKTestCertificates.first.get()
		#expect(takTrustEvaluates(set.clientCertificate, anchor: set.caCertificate, policy: SecPolicyCreateSSL(false, nil)))
		// Its purpose is clientAuth, so it can't stand in for the server.
		#expect(!takTrustEvaluates(set.clientCertificate, anchor: set.caCertificate, policy: SecPolicyCreateSSL(true, "127.0.0.1" as CFString)))
		let other = try TAKTestCertificates.second.get()
		#expect(!takTrustEvaluates(set.clientCertificate, anchor: other.caCertificate, policy: SecPolicyCreateSSL(false, nil)))
	}

	@Test func validityIsSane() throws {
		let set = try TAKTestCertificates.first.get()
		let lifetime = set.expiresAt.timeIntervalSince(set.createdAt)
		#expect(lifetime <= 825 * 24 * 3600)
		#expect(lifetime >= 365 * 24 * 3600)
		// Valid now, not after it expires.
		#expect(takTrustEvaluates(set.clientCertificate, anchor: set.caCertificate, policy: SecPolicyCreateSSL(false, nil), at: Date()))
		#expect(!takTrustEvaluates(set.clientCertificate, anchor: set.caCertificate, policy: SecPolicyCreateSSL(false, nil),
								   at: set.expiresAt.addingTimeInterval(3600)))
	}

	@Test func clientPKCS12RoundTripsThroughSecPKCS12Import() throws {
		let set = try TAKTestCertificates.first.get()
		let imported = takPKCS12Import(set.clientPKCS12, password: set.clientPassword)
		#expect(imported.status == errSecSuccess)
		let item = try #require(imported.items.first)
		let identityValue = try #require(item[kSecImportItemIdentity as String])
		let identity = identityValue as! SecIdentity // swiftlint:disable:this force_cast

		var certificate: SecCertificate?
		#expect(SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess)
		#expect((certificate.map { SecCertificateCopyData($0) as Data }) == set.clientCertificate)
		// The CA comes along in the chain.
		let chain = (item[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
		#expect(chain.map { SecCertificateCopyData($0) as Data }.contains(set.caCertificate))

		// The private key is the one the certificate names: sign with it, check with the certificate.
		var privateKey: SecKey?
		#expect(SecIdentityCopyPrivateKey(identity, &privateKey) == errSecSuccess)
		let message = Data("pangea".utf8)
		let key = try #require(privateKey)
		let signature = try #require(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, nil) as Data?)
		let clientCertificate = try #require(certificate)
		let publicKey = try #require(SecCertificateCopyKey(clientCertificate))
		#expect(SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, signature as CFData, nil))
	}

	@Test func wrongPasswordIsRefused() throws {
		let set = try TAKTestCertificates.first.get()
		#expect(takPKCS12Import(set.clientPKCS12, password: "meshtastic").status == errSecAuthFailed)
		#expect(takPKCS12Import(set.truststorePKCS12, password: "meshtastic").status == errSecAuthFailed)
	}

	@Test func truststoreOpensWithItsPasswordAndHasNoKey() throws {
		let set = try TAKTestCertificates.first.get()
		let imported = takPKCS12Import(set.truststorePKCS12, password: set.truststorePassword)
		#expect(imported.status == errSecSuccess)
		#expect(imported.items.allSatisfy { $0[kSecImportItemIdentity as String] == nil })
		// It holds the CA, and only the CA: no key bag, no other certificate.
		#expect(try takTruststoreCertificates(set.truststorePKCS12, password: set.truststorePassword) == [set.caCertificate])
		// The reader isn't fooled by the client file, which has a key and two certificates.
		#expect(try takTruststoreCertificates(set.clientPKCS12, password: set.clientPassword) == nil)
		let clientBags = try takPKCS12Bags(set.clientPKCS12, password: set.clientPassword)
		#expect(clientBags.compactMap(\.certificate) == [set.clientCertificate, set.caCertificate])
	}

	@Test func usesTheLegacyAlgorithmsEveryTAKClientReads() throws {
		let set = try TAKTestCertificates.first.get()
		let tripleDES = DER.oid("1.2.840.113549.1.12.1.3")
		let sha1 = DER.oid("1.3.14.3.2.26")
		for file in [set.clientPKCS12, set.truststorePKCS12] {
			#expect(file.range(of: tripleDES) != nil)
			#expect(file.range(of: sha1) != nil)
			// Not the newer PBES2 scheme some older readers can't open.
			#expect(file.range(of: DER.oid("1.2.840.113549.1.5.13")) == nil)
		}
	}
}
