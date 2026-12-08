//
//  TAKZipWriter.swift
//  Pangea
//
//  Writes TAK data packages: a plain zip whose entries sit at exactly the paths
//  the manifest names (MANIFEST/manifest.xml, certs/…). Zipping a folder with
//  NSFileCoordinator puts everything under the folder's own name, which TAK
//  apps then can't match to the manifest. Entries are stored uncompressed; the
//  files are small, and every unzip reads stored entries.
//

import Foundation
import zlib

enum TAKZipWriter {

	struct Entry {
		let path: String
		let data: Data
	}

	static func archive(_ entries: [Entry], modified: Date = Date()) -> Data {
		let (time, date) = dosTimeAndDate(modified)
		var archive = Data()
		var centralDirectory = Data()

		for entry in entries {
			let name = Data(entry.path.utf8)
			let checksum = crc32(entry.data)
			let size = UInt32(entry.data.count)
			let offset = UInt32(archive.count)

			// Local file header
			archive.append(le32(0x0403_4B50))
			archive.append(le16(20))         // version needed: 2.0
			archive.append(le16(0x0800))     // names are UTF-8
			archive.append(le16(0))          // stored
			archive.append(le16(time))
			archive.append(le16(date))
			archive.append(le32(checksum))
			archive.append(le32(size))       // compressed size
			archive.append(le32(size))       // uncompressed size
			archive.append(le16(UInt16(name.count)))
			archive.append(le16(0))          // no extra field
			archive.append(name)
			archive.append(entry.data)

			// Central directory header
			centralDirectory.append(le32(0x0201_4B50))
			centralDirectory.append(le16(20)) // made by: 2.0
			centralDirectory.append(le16(20)) // version needed
			centralDirectory.append(le16(0x0800))
			centralDirectory.append(le16(0))
			centralDirectory.append(le16(time))
			centralDirectory.append(le16(date))
			centralDirectory.append(le32(checksum))
			centralDirectory.append(le32(size))
			centralDirectory.append(le32(size))
			centralDirectory.append(le16(UInt16(name.count)))
			centralDirectory.append(le16(0))  // extra field
			centralDirectory.append(le16(0))  // comment
			centralDirectory.append(le16(0))  // disk number
			centralDirectory.append(le16(0))  // internal attributes
			centralDirectory.append(le32(0))  // external attributes
			centralDirectory.append(le32(offset))
			centralDirectory.append(name)
		}

		let directoryOffset = UInt32(archive.count)
		archive.append(centralDirectory)

		// End of central directory
		archive.append(le32(0x0605_4B50))
		archive.append(le16(0))
		archive.append(le16(0))
		archive.append(le16(UInt16(entries.count)))
		archive.append(le16(UInt16(entries.count)))
		archive.append(le32(UInt32(centralDirectory.count)))
		archive.append(le32(directoryOffset))
		archive.append(le16(0))
		return archive
	}

	private static func crc32(_ data: Data) -> UInt32 {
		data.withUnsafeBytes { bytes in
			UInt32(zlib.crc32(0, bytes.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)))
		}
	}

	/// MS-DOS time and date, in local time as zip tools expect. The year has seven bits, 1980 to
	/// 2107, so a clock outside that range is held at the nearest end rather than overflowing.
	private static func dosTimeAndDate(_ date: Date) -> (UInt16, UInt16) {
		let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
		let year = min(max((parts.year ?? 1980) - 1980, 0), 127)
		let time = UInt16(((parts.hour ?? 0) << 11) | ((parts.minute ?? 0) << 5) | ((parts.second ?? 0) / 2))
		let day = UInt16((year << 9) | ((parts.month ?? 1) << 5) | (parts.day ?? 1))
		return (time, day)
	}

	private static func le16(_ value: UInt16) -> Data {
		Data([UInt8(value & 0xFF), UInt8(value >> 8)])
	}

	private static func le32(_ value: UInt32) -> Data {
		Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)])
	}
}
