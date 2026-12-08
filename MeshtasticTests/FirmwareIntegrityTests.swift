//
//  FirmwareIntegrityTests.swift
//  MeshtasticTests
//
//  The firmware folder is Documents, which the Files app and Finder file sharing can write.
//  A firmware file counts as downloaded only when the app fetched it and its bytes have not
//  changed since. These tests plant files the way someone with the unlocked phone could and
//  check they are never offered for install or flashed, and that a real download still works.
//

import Testing
import Foundation
import CryptoKit
import SwiftData
import MeshtasticProtobufs
@testable import Meshtastic

/// Answers every request with `body` and a 200. Not `final`: the hooks are class-method
/// overrides, which SwiftLint's `static_over_final_class` rule would otherwise flag.
class FirmwareDownloadStubProtocol: URLProtocol {
	static let body = Data("genuine firmware image".utf8)

	override class func canInit(with request: URLRequest) -> Bool { true }
	override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

	override func startLoading() {
		guard let url = request.url,
		      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
			client?.urlProtocol(self, didFailWithError: URLError(.badURL))
			return
		}
		client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
		client?.urlProtocol(self, didLoad: Self.body)
		client?.urlProtocolDidFinishLoading(self)
	}

	override func stopLoading() {}
}

@Suite("Firmware download integrity", .serialized)
struct FirmwareIntegrityTests {

	private func makeDirectory() throws -> URL {
		let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
			"FirmwareIntegrityTests-\(UUID().uuidString)",
			isDirectory: true
		)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		return directory
	}

	private func makeSuiteName() -> String {
		"FirmwareIntegrityTests-\(UUID().uuidString)"
	}

	// MARK: - Records

	@Test func fileWithNoRecordIsNotTrusted() throws {
		let directory = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let suite = makeSuiteName()
		defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
		let integrity = FirmwareIntegrity(suiteName: suite, storageURL: directory)

		let planted = directory.appendingPathComponent("firmware-heltec-v3-2.7.26.54e0d8d.bin")
		try Data("planted".utf8).write(to: planted)

		#expect(!integrity.isTrusted(planted))
	}

	@Test func recordedFileIsTrustedUntilItChanges() throws {
		let directory = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let suite = makeSuiteName()
		defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
		let integrity = FirmwareIntegrity(suiteName: suite, storageURL: directory)

		let file = directory.appendingPathComponent("firmware-heltec-v3-2.7.26.54e0d8d.bin")
		try Data("genuine".utf8).write(to: file)
		integrity.record(digest: try FirmwareIntegrity.sha256Hex(ofFileAt: file), forFileName: file.lastPathComponent)
		#expect(integrity.isTrusted(file))

		try Data("replaced".utf8).write(to: file)
		#expect(!integrity.isTrusted(file))
	}

	@Test func forgetDropsTheRecord() throws {
		let directory = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let suite = makeSuiteName()
		defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
		let integrity = FirmwareIntegrity(suiteName: suite, storageURL: directory)

		let file = directory.appendingPathComponent("firmware-rak4631-2.7.26.54e0d8d.uf2")
		try Data("genuine".utf8).write(to: file)
		integrity.record(digest: try FirmwareIntegrity.sha256Hex(ofFileAt: file), forFileName: file.lastPathComponent)
		integrity.forget(fileName: file.lastPathComponent)

		#expect(integrity.recordedDigest(forFileName: file.lastPathComponent) == nil)
		#expect(!integrity.isTrusted(file))
	}

	@Test func streamedHashMatchesInMemoryHash() throws {
		let directory = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		// Larger than one read chunk, so the streaming path runs more than once.
		let data = Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
		let file = directory.appendingPathComponent("firmware-big-1.2.3.bin")
		try data.write(to: file)
		#expect(try FirmwareIntegrity.sha256Hex(ofFileAt: file) == FirmwareIntegrity.sha256Hex(of: data))
		#expect(FirmwareIntegrity.sha256Hex(of: Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
	}

	// MARK: - Before flashing

	@Test func flashCheckRefusesUnrecordedOrChangedBytesInTheFirmwareFolder() throws {
		let directory = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let suite = makeSuiteName()
		defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
		let integrity = FirmwareIntegrity(suiteName: suite, storageURL: directory)

		let file = directory.appendingPathComponent("firmware-rak4631-2.7.26.54e0d8d-ota.zip")
		let genuine = Data("genuine".utf8)
		try genuine.write(to: file)

		// No record yet: a planted file.
		#expect(throws: FirmwareIntegrity.IntegrityError.self) {
			try integrity.checkBeforeFlash(data: genuine, from: file)
		}

		integrity.record(digest: FirmwareIntegrity.sha256Hex(of: genuine), forFileName: file.lastPathComponent)
		try integrity.checkBeforeFlash(data: genuine, from: file)

		#expect(throws: FirmwareIntegrity.IntegrityError.self) {
			try integrity.checkBeforeFlash(data: Data("swapped".utf8), from: file)
		}
	}

	@Test func flashCheckByDigestMatchesTheESP32Path() throws {
		let directory = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let suite = makeSuiteName()
		defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
		let integrity = FirmwareIntegrity(suiteName: suite, storageURL: directory)

		let file = directory.appendingPathComponent("firmware-heltec-v3-2.7.26.54e0d8d.bin")
		let genuine = Data("genuine".utf8)
		integrity.record(digest: FirmwareIntegrity.sha256Hex(of: genuine), forFileName: file.lastPathComponent)

		let genuineDigest = Data(SHA256.hash(data: genuine))
		try integrity.checkBeforeFlash(digest: genuineDigest, from: file)

		let otherDigest = Data(SHA256.hash(data: Data("evil".utf8)))
		#expect(throws: FirmwareIntegrity.IntegrityError.self) {
			try integrity.checkBeforeFlash(digest: otherDigest, from: file)
		}
	}

	@Test func fileThePickerChoseOutsideTheFirmwareFolderIsLeftToTheUser() throws {
		let directory = try makeDirectory()
		let elsewhere = try makeDirectory()
		defer {
			try? FileManager.default.removeItem(at: directory)
			try? FileManager.default.removeItem(at: elsewhere)
		}
		let suite = makeSuiteName()
		defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
		let integrity = FirmwareIntegrity(suiteName: suite, storageURL: directory)

		let picked = elsewhere.appendingPathComponent("custom-build.bin")
		#expect(!integrity.requiresRecord(picked))
		try integrity.checkBeforeFlash(data: Data("custom".utf8), from: picked)

		// A subfolder of the firmware folder is not the firmware folder either.
		#expect(!integrity.requiresRecord(directory.appendingPathComponent("sub/firmware-x-1.2.3.bin")))
		#expect(integrity.requiresRecord(directory.appendingPathComponent("firmware-x-1.2.3.bin")))
	}

	// MARK: - Listing

	@MainActor
	@Test func plantedLocalFileIsListedAsNotVerifiedAndCanBeDeleted() throws {
		let directory = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let suite = makeSuiteName()
		defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
		let integrity = FirmwareIntegrity(suiteName: suite, storageURL: directory)

		let target = "integritytest-\(UUID().uuidString.prefix(8).lowercased())"
		let planted = directory.appendingPathComponent("firmware-\(target)-0.0.999998.bin")
		try Data("planted".utf8).write(to: planted)
		let downloaded = directory.appendingPathComponent("firmware-\(target)-0.0.999999.bin")
		try Data("genuine".utf8).write(to: downloaded)
		integrity.record(digest: try FirmwareIntegrity.sha256Hex(ofFileAt: downloaded), forFileName: downloaded.lastPathComponent)

		let hardware = DeviceHardwareEntity()
		hardware.platformioTarget = target
		hardware.architecture = "esp32-s3"
		let viewModel = FirmwareViewModel(
			forHardware: hardware,
			platformioTarget: target,
			localFirmwareStorageURL: directory,
			integrity: integrity,
			automaticallyRefresh: false
		)
		viewModel.refresh()

		// Listed under Downloaded so it can be deleted, but never as installable.
		let unverified = try #require(viewModel.downloadedFirmware(includeInProgressDownloads: true).first { $0.localUrl == planted })
		#expect(unverified.status != .downloaded)
		#expect(unverified.hasUnverifiedCopy)
		#expect(!unverified.confirmStillDownloaded())
		#expect(!viewModel.downloadedFirmware(includeInProgressDownloads: false).contains { $0.localUrl == planted })
		// A fresh copy is offered while the release may have one. Once the release is found to
		// have no build for it (a custom build), the row offers only deleting it.
		#expect(unverified.canDownload)
		unverified.status = .unavailable
		#expect(!unverified.canDownload)
		#expect(unverified.hasUnverifiedCopy)

		let listed = try #require(viewModel.firmwareFiles.first { $0.localUrl == downloaded })
		#expect(listed.status == .downloaded)
		#expect(!listed.hasUnverifiedCopy)

		viewModel.delete([unverified])
		#expect(!FileManager.default.fileExists(atPath: planted.path))
		#expect(!viewModel.firmwareFiles.contains { $0.localUrl == planted })
	}

	@Test func listingReusesTheLastCheckUntilTheFileChanges() throws {
		let directory = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let suite = makeSuiteName()
		defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
		let integrity = FirmwareIntegrity(suiteName: suite, storageURL: directory)

		let file = directory.appendingPathComponent("firmware-heltec-v3-2.7.26.54e0d8d.bin")
		try Data("genuine".utf8).write(to: file)
		integrity.record(digest: try FirmwareIntegrity.sha256Hex(ofFileAt: file), forFileName: file.lastPathComponent)
		#expect(integrity.isTrusted(file))
		#expect(integrity.isTrusted(file))

		// Same length, new bytes: the write moves the modification date, so the cache misses.
		Thread.sleep(forTimeInterval: 0.01)
		try Data("swapped".utf8).write(to: file)
		#expect(!integrity.isTrusted(file))
		#expect(!integrity.isTrusted(file, usingCache: false))

		// Put back exactly: trusted again.
		Thread.sleep(forTimeInterval: 0.01)
		try Data("genuine".utf8).write(to: file)
		#expect(integrity.isTrusted(file))
	}

	@MainActor
	@Test func installCheckSendsAChangedFileBackToDownload() throws {
		let directory = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let suite = makeSuiteName()
		defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
		let integrity = FirmwareIntegrity(suiteName: suite, storageURL: directory)

		let file = directory.appendingPathComponent("firmware-integritytest-0.0.999999.bin")
		try Data("genuine".utf8).write(to: file)
		integrity.record(digest: try FirmwareIntegrity.sha256Hex(ofFileAt: file), forFileName: file.lastPathComponent)

		let firmware = try FirmwareFile(localFile: file, fallbackArchitecture: .esp32S3, integrity: integrity)
		#expect(firmware.status == .downloaded)
		#expect(firmware.confirmStillDownloaded())

		try Data("swapped".utf8).write(to: file)
		#expect(!firmware.confirmStillDownloaded())
		#expect(firmware.status == .notDownloaded)
		#expect(integrity.recordedDigest(forFileName: file.lastPathComponent) == nil)
	}

	@MainActor
	@Test func deletingADownloadForgetsItsRecord() throws {
		let directory = try makeDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let suite = makeSuiteName()
		defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
		let integrity = FirmwareIntegrity(suiteName: suite, storageURL: directory)

		let target = "integritytest-\(UUID().uuidString.prefix(8).lowercased())"
		let file = directory.appendingPathComponent("firmware-\(target)-0.0.999999.bin")
		try Data("genuine".utf8).write(to: file)
		integrity.record(digest: try FirmwareIntegrity.sha256Hex(ofFileAt: file), forFileName: file.lastPathComponent)

		let hardware = DeviceHardwareEntity()
		hardware.platformioTarget = target
		hardware.architecture = "esp32-s3"
		let viewModel = FirmwareViewModel(
			forHardware: hardware,
			platformioTarget: target,
			localFirmwareStorageURL: directory,
			integrity: integrity,
			automaticallyRefresh: false
		)
		viewModel.refresh()
		let listed = try #require(viewModel.firmwareFiles.first { $0.localUrl == file })
		viewModel.delete([listed])

		#expect(integrity.recordedDigest(forFileName: file.lastPathComponent) == nil)
		// A file dropped back under the same name is not trusted again.
		try Data("genuine".utf8).write(to: file)
		#expect(!integrity.isTrusted(file))
	}

	// MARK: - Catalog releases and the real download path

	/// Catalog rows always resolve to the real Documents folder, so this test writes there under
	/// a unique target name and removes the file afterwards.
	@MainActor
	@Test func catalogReleaseNeedsADownloadAndTheDownloadIsTrusted() async throws {
		let suite = makeSuiteName()
		defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
		let integrity = FirmwareIntegrity(suiteName: suite)

		let hardware = DeviceHardwareEntity()
		hardware.platformioTarget = "integritytest-\(UUID().uuidString.prefix(8).lowercased())"
		hardware.architecture = "esp32-s3"
		let release = FirmwareReleaseEntity()
		release.versionId = "v2.7.99.abcdef0"
		release.releaseType = ReleaseType.stable.rawValue

		let firmware = try FirmwareFile(firmware: release, hardware: hardware, type: .bin, integrity: integrity)
		defer { try? FileManager.default.removeItem(at: firmware.localUrl) }

		// A file planted under the release's exact name does not make it "downloaded".
		try Data("planted".utf8).write(to: firmware.localUrl)
		let plantedRow = try FirmwareFile(firmware: release, hardware: hardware, type: .bin, integrity: integrity)
		#expect(plantedRow.status == .notDownloaded)
		#expect(!plantedRow.confirmStillDownloaded())

		// The ordinary download replaces it and is trusted from then on.
		let configuration = URLSessionConfiguration.ephemeral
		configuration.protocolClasses = [FirmwareDownloadStubProtocol.self]
		let session = URLSession(configuration: configuration)
		try await plantedRow.download(using: session)
		#expect(plantedRow.status == .downloaded)
		#expect(try Data(contentsOf: firmware.localUrl) == FirmwareDownloadStubProtocol.body)
		#expect(integrity.recordedDigest(forFileName: firmware.localUrl.lastPathComponent)
			== FirmwareIntegrity.sha256Hex(of: FirmwareDownloadStubProtocol.body))
		#expect(plantedRow.confirmStillDownloaded())
		try integrity.checkBeforeFlash(data: FirmwareDownloadStubProtocol.body, from: firmware.localUrl)

		// The next list refresh still shows it as downloaded.
		let relisted = try FirmwareFile(firmware: release, hardware: hardware, type: .bin, integrity: integrity)
		#expect(relisted.status == .downloaded)

		// Overwriting it afterwards sends it back to Download.
		try Data("planted".utf8).write(to: firmware.localUrl)
		let tamperedRow = try FirmwareFile(firmware: release, hardware: hardware, type: .bin, integrity: integrity)
		#expect(tamperedRow.status == .notDownloaded)
	}
}
