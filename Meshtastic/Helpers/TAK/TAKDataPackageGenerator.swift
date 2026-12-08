//
//  TAKDataPackageGenerator.swift
//  Pangea
//
//  Created by niccellular 12/26/25
//

import Foundation
import OSLog

/// Generates TAK data packages (.zip) for configuring TAK clients
/// to connect to the Pangea TAK server
final class TAKDataPackageGenerator {

	static let shared = TAKDataPackageGenerator()

	private init() {}

	/// What the exported file is called.
	static let fileName = "Pangea_TAK_Server.zip"

	// The layout TAK Server's own connection packages use: the manifest under MANIFEST/, the
	// files under certs/. The pref file names the certificates as cert/<file>, where TAK apps
	// put them once imported.
	static let manifestPath = "MANIFEST/manifest.xml"
	static let prefPath = "certs/pangea-tak.pref"
	static let truststoreFile = "pangea-truststore.p12"
	static let clientFile = "pangea-client.p12"

	// MARK: - Data Package Generation

	/// Writes a data package that points a TAK app on this device at the server, with the
	/// certificates it needs: the CA to trust the server with, and a client certificate with
	/// its password. Anyone holding the file can connect, so it's written to the app's temporary
	/// folder and the caller deletes it once it's been shared.
	/// - Returns: the zip's location.
	func generateDataPackage(
		certificates: TAKCertificateManager = .shared,
		serverHost: String = "127.0.0.1",
		port: Int = TAKServerManager.defaultTLSPort,
		description: String = "Pangea TAK Server"
	) throws -> URL {
		let material = try certificates.dataPackageCertificates()
		let zip = Self.package(material, serverHost: serverHost, port: port, description: description)

		let fileManager = FileManager.default
		let folder = Self.temporaryFolder
		try? fileManager.removeItem(at: folder)
		try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
		let url = folder.appendingPathComponent(Self.fileName)
		try zip.write(to: url, options: [.atomic, .completeFileProtection])
		Logger.tak.info("Generated TAK data package (\(zip.count) bytes)")
		return url
	}

	/// The zip itself.
	static func package(
		_ material: TAKCertificateManager.DataPackageCertificates,
		serverHost: String,
		port: Int,
		description: String,
		uid: String = UUID().uuidString
	) -> Data {
		let pref = configPref(
			serverHost: serverHost, port: port, description: description,
			truststorePassword: material.truststorePassword, clientPassword: material.clientPassword
		)
		let manifest = manifest(uid: uid, description: description)
		return TAKZipWriter.archive([
			.init(path: manifestPath, data: Data(manifest.utf8)),
			.init(path: prefPath, data: Data(pref.utf8)),
			.init(path: "certs/\(truststoreFile)", data: material.truststore),
			.init(path: "certs/\(clientFile)", data: material.client)
		])
	}

	private static var temporaryFolder: URL {
		FileManager.default.temporaryDirectory.appendingPathComponent("TAK Data Package", isDirectory: true)
	}

	/// For Clear App Data, and for packages earlier versions left in Documents.
	static func removeLeftoverPackages() {
		let fileManager = FileManager.default
		try? fileManager.removeItem(at: temporaryFolder)
		if let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first {
			try? fileManager.removeItem(at: documents.appendingPathComponent("Meshtastic_TAK_Server.zip"))
		}
		try? fileManager.removeItem(at: fileManager.temporaryDirectory.appendingPathComponent("Meshtastic_TAK_Server"))
	}

	// MARK: - Pref File Generation

	static func configPref(
		serverHost: String,
		port: Int,
		description: String,
		truststorePassword: String,
		clientPassword: String
	) -> String {
		"""
		<?xml version='1.0' encoding='UTF-8' standalone='yes'?>
		<preferences>
		  <preference version="1" name="cot_streams">
		    <entry key="count" class="class java.lang.Integer">1</entry>
		    <entry key="description0" class="class java.lang.String">\(escapeXML(description))</entry>
		    <entry key="enabled0" class="class java.lang.Boolean">true</entry>
		    <entry key="connectString0" class="class java.lang.String">\(escapeXML(serverHost)):\(port):ssl</entry>
		  </preference>
		  <preference version="1" name="com.atakmap.app_preferences">
		    <entry key="displayServerConnectionWidget" class="class java.lang.Boolean">true</entry>
		    <entry key="caLocation" class="class java.lang.String">cert/\(truststoreFile)</entry>
		    <entry key="caPassword" class="class java.lang.String">\(escapeXML(truststorePassword))</entry>
		    <entry key="certificateLocation" class="class java.lang.String">cert/\(clientFile)</entry>
		    <entry key="clientPassword" class="class java.lang.String">\(escapeXML(clientPassword))</entry>
		  </preference>
		</preferences>

		"""
	}

	// MARK: - Manifest Generation

	static func manifest(uid: String, description: String) -> String {
		"""
		<MissionPackageManifest version="2">
		  <Configuration>
		    <Parameter name="uid" value="\(escapeXML(uid))"/>
		    <Parameter name="name" value="\(escapeXML(description))"/>
		    <Parameter name="onReceiveDelete" value="true"/>
		  </Configuration>
		  <Contents>
		    <Content ignore="false" zipEntry="\(prefPath)"/>
		    <Content ignore="false" zipEntry="certs/\(truststoreFile)"/>
		    <Content ignore="false" zipEntry="certs/\(clientFile)"/>
		  </Contents>
		</MissionPackageManifest>

		"""
	}

	// MARK: - Helper Methods

	private static func escapeXML(_ string: String) -> String {
		string.xmlEscaped
	}
}
