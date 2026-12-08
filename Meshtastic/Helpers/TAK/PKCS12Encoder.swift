//
//  PKCS12Encoder.swift
//  Pangea
//
//  Writes the .p12 files that go in a TAK data package: the client identity
//  (certificate + private key) and the truststore (the CA certificate only).
//
//  iOS can read PKCS#12 (SecPKCS12Import) but not write it. These use the
//  "legacy" scheme, pbeWithSHAAnd3-KeyTripleDES-CBC for both the certificates
//  and the key with a SHA-1 MAC, because that's the one every TAK client reads:
//  ATAK through Android's BouncyCastle keystore, iTAK and SecPKCS12Import, and
//  WinTAK through Windows. It's what `openssl pkcs12 -export -legacy` and the TAK
//  Server certificate scripts write. Its strength rests on the password, which
//  is long and random (see `randomPassword`).
//

import CommonCrypto
import CryptoKit
import Foundation
import Security

enum PKCS12Encoder {

	/// OpenSSL's default; well within what every reader accepts.
	static let iterations = 2048

	enum EncodingError: LocalizedError {
		case keyExport(String)
		case encryption(Int32)
		case randomBytes(OSStatus)

		var errorDescription: String? {
			switch self {
			case .keyExport(let reason): return String(localized: "Couldn't export the private key: \(reason)")
			case .encryption(let status): return String(localized: "Couldn't encrypt the certificate file (\(status))")
			case .randomBytes(let status): return String(localized: "Couldn't get random bytes (\(status))")
			}
		}
	}

	// MARK: - Object identifiers

	private enum OID {
		static let data = "1.2.840.113549.1.7.1"
		static let encryptedData = "1.2.840.113549.1.7.6"
		static let pbeWithSHAAnd3KeyTripleDESCBC = "1.2.840.113549.1.12.1.3"
		static let shroudedKeyBag = "1.2.840.113549.1.12.10.1.2"
		static let certBag = "1.2.840.113549.1.12.10.1.3"
		static let x509Certificate = "1.2.840.113549.1.9.22.1"
		static let friendlyName = "1.2.840.113549.1.9.20"
		static let localKeyID = "1.2.840.113549.1.9.21"
		static let sha1 = "1.3.14.3.2.26"
		static let rsaEncryption = "1.2.840.113549.1.1.1"
		/// Java's PKCS#12 keystore only treats a certificate without a key as trusted when it
		/// carries this (what `openssl pkcs12 -jdktrust` adds); other readers ignore it.
		static let oracleTrustedKeyUsage = "2.16.840.1.113894.746875.1.1"
		static let anyExtendedKeyUsage = "2.5.29.37.0"
	}

	// MARK: - Files

	/// A client identity: the certificate (then any CA certificates) and its RSA private key.
	static func identity(privateKey: SecKey, certificate: Data, chain: [Data] = [], friendlyName: String, password: String) throws -> Data {
		var error: Unmanaged<CFError>?
		guard let pkcs1 = SecKeyCopyExternalRepresentation(privateKey, &error) as Data? else {
			let reason = error?.takeRetainedValue().localizedDescription ?? String(localized: "unknown")
			throw EncodingError.keyExport(reason)
		}
		let privateKeyInfo = DER.sequence([
			DER.integer(0),
			DER.sequence([DER.oid(OID.rsaEncryption), DER.null]),
			DER.octetString(pkcs1)
		])

		// OpenSSL ties the key to its certificate with the certificate's SHA-1 as localKeyID.
		// SecPKCS12Import pairs them the same way.
		let localKeyID = Data(Insecure.SHA1.hash(data: certificate))
		let attributes = DER.set([
			DER.sequence([DER.oid(OID.friendlyName), DER.set([DER.bmpString(friendlyName)])]),
			DER.sequence([DER.oid(OID.localKeyID), DER.set([DER.octetString(localKeyID)])])
		])

		let keySalt = try randomBytes(8)
		let encryptedKey = try encrypt(privateKeyInfo, password: password, salt: keySalt)
		let keyBag = DER.sequence([
			DER.oid(OID.shroudedKeyBag),
			DER.explicit(0, DER.sequence([pbeAlgorithm(salt: keySalt), DER.octetString(encryptedKey)])),
			attributes
		])

		var certificateBags = [certificateBag(certificate, attributes: attributes)]
		certificateBags += chain.map { certificateBag($0, attributes: nil) }

		return try pfx(contents: [
			try encryptedContent(DER.sequence(certificateBags), password: password),
			plainContent(DER.sequence([keyBag]))
		], password: password)
	}

	/// A truststore: certificates only, each marked trusted, no key. What ATAK, iTAK and WinTAK
	/// load as `caLocation` to check the server they connect to.
	static func truststore(certificates: [Data], friendlyName: String, password: String) throws -> Data {
		let bags = certificates.enumerated().map { index, certificate in
			let name = certificates.count == 1 ? friendlyName : "\(friendlyName) \(index + 1)"
			let attributes = DER.set([
				DER.sequence([DER.oid(OID.friendlyName), DER.set([DER.bmpString(name)])]),
				DER.sequence([DER.oid(OID.oracleTrustedKeyUsage), DER.set([DER.oid(OID.anyExtendedKeyUsage)])])
			])
			return certificateBag(certificate, attributes: attributes)
		}
		return try pfx(contents: [try encryptedContent(DER.sequence(bags), password: password)], password: password)
	}

	/// 24 letters and digits from the system's secure random source: about 143 bits, and safe
	/// to put in a data package's XML pref file as is.
	static func randomPassword(length: Int = 24) throws -> String {
		let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
		var password = ""
		while password.count < length {
			for byte in try randomBytes(length) where password.count < length {
				// 248 is the largest multiple of 62 under 256; dropping the rest keeps every
				// character equally likely.
				guard byte < 248 else { continue }
				password.append(alphabet[Int(byte) % alphabet.count])
			}
		}
		return password
	}

	// MARK: - Structure

	private static func certificateBag(_ certificate: Data, attributes: Data?) -> Data {
		var parts = [
			DER.oid(OID.certBag),
			DER.explicit(0, DER.sequence([
				DER.oid(OID.x509Certificate),
				DER.explicit(0, DER.octetString(certificate))
			]))
		]
		if let attributes {
			parts.append(attributes)
		}
		return DER.sequence(parts)
	}

	private static func plainContent(_ safeContents: Data) -> Data {
		DER.sequence([DER.oid(OID.data), DER.explicit(0, DER.octetString(safeContents))])
	}

	private static func encryptedContent(_ safeContents: Data, password: String) throws -> Data {
		let salt = try randomBytes(8)
		let encrypted = try encrypt(safeContents, password: password, salt: salt)
		let encryptedData = DER.sequence([
			DER.integer(0),
			DER.sequence([
				DER.oid(OID.data),
				pbeAlgorithm(salt: salt),
				DER.implicitPrimitive(0, encrypted)
			])
		])
		return DER.sequence([DER.oid(OID.encryptedData), DER.explicit(0, encryptedData)])
	}

	/// The outer PFX: version 3, the contents, and a SHA-1 HMAC over them keyed from the password.
	private static func pfx(contents: [Data], password: String) throws -> Data {
		let authenticatedSafe = DER.sequence(contents)
		let macSalt = try randomBytes(8)
		let macKey = deriveKey(password: password, salt: macSalt, id: 3, iterations: iterations, length: 20)
		let mac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: authenticatedSafe, using: SymmetricKey(data: macKey)))
		return DER.sequence([
			DER.integer(3),
			DER.sequence([DER.oid(OID.data), DER.explicit(0, DER.octetString(authenticatedSafe))]),
			DER.sequence([
				DER.sequence([DER.sequence([DER.oid(OID.sha1), DER.null]), DER.octetString(mac)]),
				DER.octetString(macSalt),
				DER.integer(iterations)
			])
		])
	}

	private static func pbeAlgorithm(salt: Data) -> Data {
		DER.sequence([
			DER.oid(OID.pbeWithSHAAnd3KeyTripleDESCBC),
			DER.sequence([DER.octetString(salt), DER.integer(iterations)])
		])
	}

	// MARK: - Cryptography

	/// 3DES-CBC with PKCS#7 padding, key and IV derived from the password (IDs 1 and 2).
	private static func encrypt(_ plaintext: Data, password: String, salt: Data) throws -> Data {
		let key = deriveKey(password: password, salt: salt, id: 1, iterations: iterations, length: kCCKeySize3DES)
		let iv = deriveKey(password: password, salt: salt, id: 2, iterations: iterations, length: kCCBlockSize3DES)
		var output = Data(count: plaintext.count + kCCBlockSize3DES)
		let outputCapacity = output.count
		var written = 0
		let status = output.withUnsafeMutableBytes { outputBytes in
			plaintext.withUnsafeBytes { inputBytes in
				key.withUnsafeBytes { keyBytes in
					iv.withUnsafeBytes { ivBytes in
						CCCrypt(
							CCOperation(kCCEncrypt),
							CCAlgorithm(kCCAlgorithm3DES),
							CCOptions(kCCOptionPKCS7Padding),
							keyBytes.baseAddress, key.count,
							ivBytes.baseAddress,
							inputBytes.baseAddress, plaintext.count,
							outputBytes.baseAddress, outputCapacity,
							&written
						)
					}
				}
			}
		}
		guard status == CCCryptorStatus(kCCSuccess) else { throw EncodingError.encryption(status) }
		return output.prefix(written)
	}

	/// The PKCS#12 key derivation (RFC 7292 appendix B.2) with SHA-1: 20-byte hash, 64-byte block.
	/// `id` picks what's derived: 1 the encryption key, 2 the IV, 3 the MAC key.
	static func deriveKey(password: String, salt: Data, id: UInt8, iterations: Int, length: Int) -> Data {
		let blockSize = 64
		var passwordBytes = Data()
		for unit in password.utf16 {
			passwordBytes.append(UInt8(unit >> 8))
			passwordBytes.append(UInt8(unit & 0xFF))
		}
		passwordBytes.append(contentsOf: [0, 0])

		// Repeat the input to fill whole blocks.
		func fill(_ input: Data) -> Data {
			guard !input.isEmpty else { return Data() }
			let size = blockSize * ((input.count + blockSize - 1) / blockSize)
			var out = Data(capacity: size)
			while out.count < size {
				out.append(input.prefix(size - out.count))
			}
			return out
		}

		let diversifier = Data(repeating: id, count: blockSize)
		var input = [UInt8](fill(salt) + fill(passwordBytes))
		var result = Data()
		while result.count < length {
			var digest = Data(Insecure.SHA1.hash(data: diversifier + Data(input)))
			for _ in 1..<max(iterations, 1) {
				digest = Data(Insecure.SHA1.hash(data: digest))
			}
			result.append(digest)
			guard result.count < length else { break }
			// Each block of the input becomes (block + B + 1) mod 2^512, B being the digest repeated.
			let increment = [UInt8](fill(digest))
			for start in stride(from: 0, to: input.count, by: blockSize) {
				var carry = 1
				for offset in (0..<blockSize).reversed() {
					let sum = Int(input[start + offset]) + Int(increment[offset]) + carry
					input[start + offset] = UInt8(sum & 0xFF)
					carry = sum >> 8
				}
			}
		}
		return result.prefix(length)
	}

	static func randomBytes(_ count: Int) throws -> Data {
		var bytes = Data(count: count)
		let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
		guard status == errSecSuccess else { throw EncodingError.randomBytes(status) }
		return bytes
	}
}
