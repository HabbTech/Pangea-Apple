//
//  DEREncoder.swift
//  Pangea
//
//  The small part of ASN.1 DER that the TAK certificates and PKCS#12 files need.
//  iOS has no API that builds an X.509 certificate or a PKCS#12 file, so
//  TAKCertificateFactory and PKCS12Encoder put them together from these parts.
//

import Foundation

enum DER {

	// MARK: - Framing

	/// One element: tag, length, contents.
	static func element(_ tag: UInt8, _ contents: Data) -> Data {
		var out = Data([tag])
		out.append(length(contents.count))
		out.append(contents)
		return out
	}

	/// Short form below 128 bytes, long form (count of length bytes, then the length) above.
	static func length(_ count: Int) -> Data {
		guard count >= 0x80 else { return Data([UInt8(count)]) }
		var bytes: [UInt8] = []
		var remaining = count
		while remaining > 0 {
			bytes.insert(UInt8(remaining & 0xFF), at: 0)
			remaining >>= 8
		}
		return Data([0x80 | UInt8(bytes.count)] + bytes)
	}

	static func sequence(_ items: [Data]) -> Data {
		element(0x30, items.reduce(into: Data()) { $0.append($1) })
	}

	/// DER sorts the members of a SET OF by their encoding.
	static func set(_ items: [Data]) -> Data {
		let sorted = items.sorted { $0.lexicographicallyPrecedes($1) }
		return element(0x31, sorted.reduce(into: Data()) { $0.append($1) })
	}

	/// `[n] EXPLICIT`: the tag wraps a whole encoded element.
	static func explicit(_ number: UInt8, _ inner: Data) -> Data {
		element(0xA0 | number, inner)
	}

	/// `[n] IMPLICIT` on a primitive type: the tag replaces the type's own.
	static func implicitPrimitive(_ number: UInt8, _ contents: Data) -> Data {
		element(0x80 | number, contents)
	}

	// MARK: - Primitive types

	static let null = Data([0x05, 0x00])

	static func boolean(_ value: Bool) -> Data {
		element(0x01, Data([value ? 0xFF : 0x00]))
	}

	static func integer(_ value: Int) -> Data {
		precondition(value >= 0, "only non-negative integers are needed here")
		var bytes: [UInt8] = []
		var remaining = value
		repeat {
			bytes.insert(UInt8(remaining & 0xFF), at: 0)
			remaining >>= 8
		} while remaining > 0
		return integer(unsigned: Data(bytes))
	}

	/// A non-negative big-endian integer: leading zeros dropped, and one put back when the
	/// top bit is set so it doesn't read as negative.
	static func integer(unsigned bytes: Data) -> Data {
		var trimmed = Data(bytes.drop { $0 == 0 })
		if trimmed.isEmpty {
			trimmed = Data([0])
		} else if let first = trimmed.first, first & 0x80 != 0 {
			trimmed.insert(0, at: 0)
		}
		return element(0x02, trimmed)
	}

	static func octetString(_ bytes: Data) -> Data {
		element(0x04, bytes)
	}

	static func bitString(_ bytes: Data, unusedBits: UInt8 = 0) -> Data {
		element(0x03, Data([unusedBits]) + bytes)
	}

	/// A BIT STRING of named bits (key usage), numbered from the most significant bit of the
	/// first byte. DER drops trailing zero bits and says how many bits of the last byte are unused.
	static func namedBits(_ bits: [Int]) -> Data {
		guard let highest = bits.max() else { return bitString(Data()) }
		var bytes = [UInt8](repeating: 0, count: highest / 8 + 1)
		for bit in bits {
			bytes[bit / 8] |= 0x80 >> UInt8(bit % 8)
		}
		return bitString(Data(bytes), unusedBits: UInt8(7 - highest % 8))
	}

	static func oid(_ dotted: String) -> Data {
		let arcs = dotted.split(separator: ".").compactMap { UInt64($0) }
		precondition(arcs.count >= 2, "an object identifier has at least two arcs")
		var body = base128(arcs[0] * 40 + arcs[1])
		for arc in arcs.dropFirst(2) {
			body.append(base128(arc))
		}
		return element(0x06, body)
	}

	private static func base128(_ value: UInt64) -> Data {
		var bytes: [UInt8] = [UInt8(value & 0x7F)]
		var remaining = value >> 7
		while remaining > 0 {
			bytes.insert(UInt8(remaining & 0x7F) | 0x80, at: 0)
			remaining >>= 7
		}
		return Data(bytes)
	}

	static func utf8String(_ string: String) -> Data {
		element(0x0C, Data(string.utf8))
	}

	static func ia5String(_ string: String) -> Data {
		element(0x16, Data(string.utf8))
	}

	/// UTF-16 big-endian, as PKCS#12 friendly names use.
	static func bmpString(_ string: String) -> Data {
		var bytes = Data()
		for unit in string.utf16 {
			bytes.append(UInt8(unit >> 8))
			bytes.append(UInt8(unit & 0xFF))
		}
		return element(0x1E, bytes)
	}

	/// X.509 times: UTCTime through 2049, GeneralizedTime from 2050 (RFC 5280 4.1.2.5).
	static func time(_ date: Date) -> Data {
		var calendar = Calendar(identifier: .gregorian)
		calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
		let year = calendar.component(.year, from: date)
		let formatter = DateFormatter()
		formatter.calendar = calendar
		formatter.locale = Locale(identifier: "en_US_POSIX")
		formatter.timeZone = calendar.timeZone
		if (1950...2049).contains(year) {
			formatter.dateFormat = "yyMMddHHmmss'Z'"
			return element(0x17, Data(formatter.string(from: date).utf8))
		}
		formatter.dateFormat = "yyyyMMddHHmmss'Z'"
		return element(0x18, Data(formatter.string(from: date).utf8))
	}
}
