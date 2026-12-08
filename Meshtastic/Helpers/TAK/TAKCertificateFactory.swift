//
//  TAKCertificateFactory.swift
//  Pangea
//
//  Makes this install's own TAK certificates: a certificate authority, the
//  local TAK server's certificate and a client certificate for TAK apps, all
//  RSA 2048 with SHA-256 signatures. RSA is what ATAK, iTAK and WinTAK all take
//  for client certificates and truststores (the TAK Server scripts make RSA
//  2048 too); support for EC certificates varies between clients and versions.
//
//  iOS has no API that builds an X.509 certificate, so the parts are encoded
//  with `DER` and signed with SecKeyCreateSignature.
//

import CryptoKit
import Foundation
import Security

/// One set of generated TAK certificates. The CA's private key isn't kept: once the two
/// certificates are signed nothing else is, so nothing can make another client later.
struct TAKGeneratedCertificates {
	let caCertificate: Data
	let serverCertificate: Data
	let serverPrivateKey: SecKey
	let clientCertificate: Data
	/// The client identity for the data package, and its password.
	let clientPKCS12: Data
	let clientPassword: String
	/// The CA certificate alone, for the data package's `caLocation`, and its password.
	let truststorePKCS12: Data
	let truststorePassword: String
	let createdAt: Date
	/// When the server and client certificates expire (the CA lasts longer).
	let expiresAt: Date
}

enum TAKCertificateFactory {

	static let rsaKeySize = 2048
	static let caLifetime: TimeInterval = 10 * 365 * 24 * 3600
	/// Apple refuses TLS server certificates valid for more than 825 days; two years stays under it.
	static let leafLifetime: TimeInterval = 730 * 24 * 3600
	/// Starts an hour early, so a clock that's slightly behind doesn't see "not yet valid".
	static let backdate: TimeInterval = 3600

	static let serverHostName = "localhost"
	static let serverAddress: [UInt8] = [127, 0, 0, 1]
	static let clientFriendlyName = "Pangea TAK Client"
	static let truststoreFriendlyName = "Pangea TAK CA"

	enum GenerationError: LocalizedError {
		case keyGeneration(String)
		case signing(String)
		case publicKey

		var errorDescription: String? {
			switch self {
			case .keyGeneration(let reason): return String(localized: "Couldn't make a key: \(reason)")
			case .signing(let reason): return String(localized: "Couldn't sign a certificate: \(reason)")
			case .publicKey: return String(localized: "Couldn't read a public key.")
			}
		}
	}

	private enum OID {
		static let rsaEncryption = "1.2.840.113549.1.1.1"
		static let sha256WithRSAEncryption = "1.2.840.113549.1.1.11"
		static let commonName = "2.5.4.3"
		static let organization = "2.5.4.10"
		static let subjectKeyIdentifier = "2.5.29.14"
		static let keyUsage = "2.5.29.15"
		static let subjectAltName = "2.5.29.17"
		static let basicConstraints = "2.5.29.19"
		static let authorityKeyIdentifier = "2.5.29.35"
		static let extendedKeyUsage = "2.5.29.37"
		static let serverAuth = "1.3.6.1.5.5.7.3.1"
		static let clientAuth = "1.3.6.1.5.5.7.3.2"
	}

	/// Key usage bits (RFC 5280 4.2.1.3).
	private enum KeyUsage {
		static let digitalSignature = 0
		static let keyEncipherment = 2
		static let keyCertSign = 5
		static let cRLSign = 6
	}

	// MARK: - Making a set

	/// Makes a new CA, server and client, with fresh keys and passwords. Takes a second or two:
	/// call it off the main thread.
	static func make(now: Date = Date()) throws -> TAKGeneratedCertificates {
		let notBefore = now.addingTimeInterval(-backdate)
		let caNotAfter = now.addingTimeInterval(caLifetime)
		let leafNotAfter = now.addingTimeInterval(leafLifetime)

		// A random tag in the CA's name tells one install's CA from another's in a TAK app's list.
		let installTag = try PKCS12Encoder.randomBytes(4).map { String(format: "%02X", $0) }.joined()
		let caName = name(commonName: "Pangea TAK CA \(installTag)")

		let caKey = try makeRSAKey()
		let caPublicKey = try publicKeyBits(caKey)
		let caKeyID = keyIdentifier(caPublicKey)
		let caCertificate = try certificate(
			subject: caName, issuer: caName,
			publicKey: caPublicKey, signingKey: caKey,
			notBefore: notBefore, notAfter: caNotAfter,
			extensions: [
				extensionField(OID.basicConstraints, critical: true, DER.sequence([DER.boolean(true), DER.integer(0)])),
				extensionField(OID.keyUsage, critical: true, DER.namedBits([KeyUsage.digitalSignature, KeyUsage.keyCertSign, KeyUsage.cRLSign])),
				extensionField(OID.subjectKeyIdentifier, critical: false, DER.octetString(caKeyID))
			]
		)

		let serverKey = try makeRSAKey()
		let serverPublicKey = try publicKeyBits(serverKey)
		let serverCertificate = try certificate(
			subject: name(commonName: "Pangea TAK Server \(installTag)"), issuer: caName,
			publicKey: serverPublicKey, signingKey: caKey,
			notBefore: notBefore, notAfter: leafNotAfter,
			extensions: leafExtensions(publicKey: serverPublicKey, issuerKeyID: caKeyID, purpose: OID.serverAuth) + [
				// The address the server listens on, and its name. Apple's TLS checks only read these.
				extensionField(OID.subjectAltName, critical: false, DER.sequence([
					DER.implicitPrimitive(2, Data(serverHostName.utf8)),
					DER.implicitPrimitive(7, Data(serverAddress))
				]))
			]
		)

		let clientKey = try makeRSAKey()
		let clientPublicKey = try publicKeyBits(clientKey)
		let clientCertificate = try certificate(
			subject: name(commonName: "Pangea TAK Client \(installTag)"), issuer: caName,
			publicKey: clientPublicKey, signingKey: caKey,
			notBefore: notBefore, notAfter: leafNotAfter,
			extensions: leafExtensions(publicKey: clientPublicKey, issuerKeyID: caKeyID, purpose: OID.clientAuth)
		)

		let clientPassword = try PKCS12Encoder.randomPassword()
		let clientPKCS12 = try PKCS12Encoder.identity(
			privateKey: clientKey, certificate: clientCertificate, chain: [caCertificate],
			friendlyName: clientFriendlyName, password: clientPassword
		)
		let truststorePassword = try PKCS12Encoder.randomPassword()
		let truststorePKCS12 = try PKCS12Encoder.truststore(
			certificates: [caCertificate], friendlyName: truststoreFriendlyName, password: truststorePassword
		)

		return TAKGeneratedCertificates(
			caCertificate: caCertificate,
			serverCertificate: serverCertificate,
			serverPrivateKey: serverKey,
			clientCertificate: clientCertificate,
			clientPKCS12: clientPKCS12,
			clientPassword: clientPassword,
			truststorePKCS12: truststorePKCS12,
			truststorePassword: truststorePassword,
			createdAt: now,
			expiresAt: leafNotAfter
		)
	}

	// MARK: - Certificates

	private static func certificate(
		subject: Data, issuer: Data,
		publicKey: Data, signingKey: SecKey,
		notBefore: Date, notAfter: Date,
		extensions: [Data]
	) throws -> Data {
		let signatureAlgorithm = DER.sequence([DER.oid(OID.sha256WithRSAEncryption), DER.null])
		let tbsCertificate = DER.sequence([
			DER.explicit(0, DER.integer(2)), // v3
			DER.integer(unsigned: try serialNumber()),
			signatureAlgorithm,
			issuer,
			DER.sequence([DER.time(notBefore), DER.time(notAfter)]),
			subject,
			subjectPublicKeyInfo(publicKey),
			DER.explicit(3, DER.sequence(extensions))
		])
		var error: Unmanaged<CFError>?
		guard let signature = SecKeyCreateSignature(signingKey, .rsaSignatureMessagePKCS1v15SHA256, tbsCertificate as CFData, &error) as Data? else {
			throw GenerationError.signing(error?.takeRetainedValue().localizedDescription ?? String(localized: "unknown"))
		}
		return DER.sequence([tbsCertificate, signatureAlgorithm, DER.bitString(signature)])
	}

	private static func leafExtensions(publicKey: Data, issuerKeyID: Data, purpose: String) -> [Data] {
		[
			extensionField(OID.basicConstraints, critical: true, DER.sequence([])),
			extensionField(OID.keyUsage, critical: true, DER.namedBits([KeyUsage.digitalSignature, KeyUsage.keyEncipherment])),
			extensionField(OID.extendedKeyUsage, critical: false, DER.sequence([DER.oid(purpose)])),
			extensionField(OID.subjectKeyIdentifier, critical: false, DER.octetString(keyIdentifier(publicKey))),
			extensionField(OID.authorityKeyIdentifier, critical: false, DER.sequence([DER.implicitPrimitive(0, issuerKeyID)]))
		]
	}

	private static func extensionField(_ oid: String, critical: Bool, _ value: Data) -> Data {
		var parts = [DER.oid(oid)]
		if critical {
			parts.append(DER.boolean(true))
		}
		parts.append(DER.octetString(value))
		return DER.sequence(parts)
	}

	private static func name(commonName: String) -> Data {
		DER.sequence([
			DER.set([DER.sequence([DER.oid(OID.organization), DER.utf8String("Pangea")])]),
			DER.set([DER.sequence([DER.oid(OID.commonName), DER.utf8String(commonName)])])
		])
	}

	private static func subjectPublicKeyInfo(_ publicKey: Data) -> Data {
		DER.sequence([
			DER.sequence([DER.oid(OID.rsaEncryption), DER.null]),
			DER.bitString(publicKey)
		])
	}

	/// RFC 5280's first method: the SHA-1 of the public key bits.
	private static func keyIdentifier(_ publicKey: Data) -> Data {
		Data(Insecure.SHA1.hash(data: publicKey))
	}

	/// 16 random bytes, positive and without a leading zero byte.
	private static func serialNumber() throws -> Data {
		var serial = try PKCS12Encoder.randomBytes(16)
		serial[serial.startIndex] = (serial[serial.startIndex] & 0x7F) | 0x40
		return serial
	}

	// MARK: - Keys

	/// An RSA key pair that lives only in memory; the caller keeps what it needs.
	static func makeRSAKey() throws -> SecKey {
		let attributes: [String: Any] = [
			kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
			kSecAttrKeySizeInBits as String: rsaKeySize,
			kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false]
		]
		var error: Unmanaged<CFError>?
		guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
			throw GenerationError.keyGeneration(error?.takeRetainedValue().localizedDescription ?? String(localized: "unknown"))
		}
		return key
	}

	/// The PKCS#1 RSAPublicKey that goes in a certificate's subjectPublicKey.
	private static func publicKeyBits(_ privateKey: SecKey) throws -> Data {
		guard let publicKey = SecKeyCopyPublicKey(privateKey),
			  let bits = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
			throw GenerationError.publicKey
		}
		return bits
	}
}
