//
//  TAKServerConfig.swift
//  Pangea
//
//  Created by niccellular 12/26/25
//

import SwiftUI
import UniformTypeIdentifiers
import OSLog
@preconcurrency import SwiftData
import MeshtasticProtobufs

enum CertificateImportType {
	/// A server identity from the user's own CA.
	case serverP12
	/// A client identity from the user's own CA, for the data package.
	case clientP12
	/// CA certificates whose clients are accepted.
	case pem
}

struct TAKServerConfig: View {
	@Environment(\.modelContext) private var context
	@EnvironmentObject var accessoryManager: AccessoryManager

	@Query(filter: #Predicate<ChannelEntity> { $0.role > 0 },
		   sort: \ChannelEntity.index)
	private var channels: [ChannelEntity]

	@StateObject private var takServer = TAKServerManager.shared
	@AppStorage("expertModeEnabled") private var expertModeEnabled = false
	@Environment(\.dismiss) private var dismiss
	@State private var showingFileImporter = false
	@State private var importType: CertificateImportType = .serverP12
	@State private var p12Password = ""
	@State private var showingPasswordPrompt = false
	@State private var pendingP12Data: Data?
	@State private var pendingP12Type: CertificateImportType = .serverP12
	@State private var importError: String?
	@State private var showingImportError = false
	@State private var showingFileExporter = false
	@State private var dataPackageURL: URL?
	@State private var showingFixWarning = false
	@State private var isFixingChannel = false
	@State private var showShareChannels = false
	@State private var showShareChannelsAlert = false
	@State private var connectedNode: NodeInfoEntity?
	@State private var isWarningExpanded = true
	@State private var certificateStatus: TAKCertificateManager.Status?
	@State private var showingResetConfirmation = false
	@State private var isWorkingOnCertificates = false
	@State private var isPreparingPackage = false

	private let certManager = TAKCertificateManager.shared

	var body: some View {
		// TAK is for teams, so it's part of Expert Mode; a link can still land here without it.
		if expertModeEnabled {
			serverForm
		} else {
			Form {
				Section {
					Text("TAK is part of Expert Mode. To use it, turn on Expert Mode in Settings → App Settings.")
				}
			}
			.navigationTitle("TAK Server")
		}
	}

	private var serverForm: some View {
		Form {
			if !takServer.primaryChannelIssues.isEmpty {
				primaryChannelWarningSection
			}
			TAKIdentitySection(node: connectedNode)
			serverStatusSection
			serverConfigSection
			certificatesSection
			dataPackageSection
		}
		.navigationTitle("TAK Server")
		.onAppear {
			takServer.checkPrimaryChannelValidity()
			if let nodeNum = accessoryManager.activeDeviceNum {
				connectedNode = getNodeInfo(id: nodeNum, context: context)
			}
			refreshCertificateStatus()
		}
		.onChange(of: takServer.isRunning) { _, _ in
			// The first start makes the certificates.
			refreshCertificateStatus()
		}
		.alert("Fix Primary Channel?", isPresented: $showingFixWarning) {
			Button("Cancel", role: .cancel) {}
			Button("Fix Channel", role: .destructive) {
				fixPrimaryChannel()
			}
		} message: {
			Text("This will change your primary channel to:\n• Name: TAK\n• Encryption: New 256-bit AES key\n• LoRa preset: Short Fast (recommended for TAK)\n\nThis is required for TAK Server to work properly. Any existing channel sharing links will become invalid.")
		}
		.alert("Reset TAK Certificates?", isPresented: $showingResetConfirmation) {
			Button("Cancel", role: .cancel) {}
			Button("Reset", role: .destructive) {
				resetCertificates()
			}
		} message: {
			Text("Pangea makes a new certificate authority, server and client certificate, and removes any certificates you imported. TAK apps set up with an earlier data package can't connect until you give them the new one.")
		}
		.fileImporter(
			isPresented: $showingFileImporter,
			allowedContentTypes: importType == .pem ? [UTType(filenameExtension: "pem") ?? .plainText] : [UTType(filenameExtension: "p12") ?? .pkcs12, .pkcs12],
			allowsMultipleSelection: false
		) { result in
			switch importType {
			case .serverP12, .clientP12:
				handleP12Import(result, type: importType)
			case .pem:
				handlePEMImport(result)
			}
		}
		.alert("Enter P12 Password", isPresented: $showingPasswordPrompt) {
			SecureField("Password", text: $p12Password)
			Button("Import") {
				importP12WithPassword()
			}
			Button("Cancel", role: .cancel) {
				p12Password = ""
				pendingP12Data = nil
			}
		} message: {
			Text("Enter the password for the PKCS#12 file")
		}
		.alert("Import Error", isPresented: $showingImportError) {
			Button("OK", role: .cancel) {}
		} message: {
			Text(importError ?? String(localized: "Unknown error"))
		}
		.alert("Channel Fixed!", isPresented: $showShareChannelsAlert) {
			Button("Share with TAK Buddies") {
				showShareChannels = true
			}
			Button("Later", role: .cancel) {}
		} message: {
			Text("Your channel has been configured for TAK. To share the QR code: go to Settings > Share QR Code")
		}
		.fileExporter(
			isPresented: $showingFileExporter,
			document: dataPackageURL.map { ZipDocument(url: $0) },
			contentTypes: [.zip],
			defaultFilename: TAKDataPackageGenerator.fileName,
			onCompletion: dataPackageSaved,
			onCancellation: discardDataPackage
		)
		.navigationDestination(isPresented: $showShareChannels) {
			if let node = connectedNode {
				ShareChannels(node: node)
			}
		}
	}

	// MARK: - Primary Channel Warning Section

	private var primaryChannelWarningSection: some View {
		Section {
			DisclosureGroup(isExpanded: $isWarningExpanded) {
				VStack(alignment: .leading, spacing: 12) {
					if takServer.readOnlyMode {
						Text("Your primary channel is using the default settings (no name or default encryption key). TAK Server is running in read-only mode.")
							.font(.subheadline)
							.foregroundColor(.secondary)
					}

					Text("You can fix this yourself by changing your primary channel:")
						.font(.subheadline)

					VStack(alignment: .leading, spacing: 4) {
						Label("Set a channel name", systemImage: "1.circle.fill")
						Label("Use a 256-bit encryption key", systemImage: "2.circle.fill")
					}
					.font(.caption)
					.foregroundColor(.secondary)

					Divider()

					Button {
						showingFixWarning = true
					} label: {
						Label("Auto-Fix Channel", systemImage: "wand.and.stars")
							.frame(maxWidth: .infinity)
					}
					.buttonStyle(.borderedProminent)
					.tint(.accentFill)
					.controlSize(.large)
					.disabled(isFixingChannel)

					Text("Or fix it yourself in Channels settings, then return here.")
						.font(.caption)
						.foregroundColor(.secondary)
						.multilineTextAlignment(.center)
						.frame(maxWidth: .infinity)
				}
				.padding(.vertical, 8)
			} label: {
				HStack {
					Image(systemName: "exclamationmark.triangle.fill")
						.foregroundColor(.orange)
					Text("TAK Cannot Be Used on Public Channel")
						.font(.headline)
				}
			}
		} header: {
			Text("Warning")
		}
	}

	// MARK: - Server Status Section

	private var serverStatusSection: some View {
		Section {
			HStack {
				Label {
					Text("Status")
				} icon: {
					Circle()
						.fill(takServer.isRunning ? .green : .gray)
						.frame(width: 10, height: 10)
				}
				Spacer()
				Text(takServer.statusDescription)
					.foregroundColor(.secondary)
			}
			.accessibilityElement(children: .combine)

			if let error = takServer.lastError {
				HStack {
					Image(systemName: "exclamationmark.triangle.fill")
						.foregroundColor(.orange)
					Text(error)
						.font(.caption)
						.foregroundColor(.orange)
				}
				.accessibilityElement(children: .combine)
			}

			if let node = connectedNode,
			   let role = node.user?.role,
			   let deviceRole = DeviceRoles(rawValue: Int(role)),
			   deviceRole != .tak && deviceRole != .takTracker {
				HStack {
					Image(systemName: "exclamationmark.triangle.fill")
						.foregroundColor(.orange)
					Text("Device role is \"\(deviceRole.name)\". Consider setting to TAK or TAK Tracker for optimal operation.")
						.font(.caption)
						.foregroundColor(.orange)
				}
				.accessibilityElement(children: .combine)
			}
		} header: {
			Text("Server Status")
		}
	}

	// MARK: - Server Configuration Section

	private var serverConfigSection: some View {
		Section {
			Toggle(isOn: $takServer.enabled) {
				Label("Enable TAK Server", systemImage: "antenna.radiowaves.left.and.right")
			}
			.toggleStyle(.switch)

			HStack {
				Label("Port", systemImage: "number")
				Spacer()
				Text("8089")
					.foregroundColor(.secondary)
			}

			HStack {
				Label("Security", systemImage: "lock.fill")
				Spacer()
				Text("mTLS")
					.foregroundColor(.secondary)
			}

			Toggle(isOn: $takServer.userReadOnlyMode) {
				VStack(alignment: .leading, spacing: 2) {
					Text("Read-Only Mode")
					Text("Pangea -> TAK works, TAK -> Pangea blocked")
						.font(.caption)
						.foregroundColor(.secondary)
				}
			}
			.toggleStyle(.switch)
			.disabled(takServer.readOnlyMode)

			Toggle(isOn: $takServer.meshToCotEnabled) {
				VStack(alignment: .leading, spacing: 2) {
					Text("Mesh to CoT Converter")
					Text("Bridge Pangea positions, nodes, waypoints, and messages to TAK/CoT format")
						.font(.caption)
						.foregroundColor(.secondary)
				}
			}
			.toggleStyle(.switch)
			if !channels.isEmpty {
				Picker(selection: $takServer.channel) {
					ForEach(channels, id: \.index) { channel in
						channelLabel(channel)
							.tag(Int(channel.index))
					}
				} label: {
					Label("TAK Channel Index", systemImage: "bubble.left.and.bubble.right")
				}
			}

			if takServer.isRunning {
				Button {
					Task {
						try? await takServer.restart()
					}
				} label: {
					Label("Restart Server", systemImage: "arrow.clockwise")
				}
			}
		} header: {
			Text("Configuration")
		} footer: {
			Text("Secure mTLS connection on port 8089. Both server and client certificates are required. TAK Channel Index selects the channel index where TAK messages will be sent.")
		}
	}

	// MARK: - Certificates Section

	private var certificatesSection: some View {
		Section {
			if takServer.certificatesRenewed {
				Label("Pangea made new TAK certificates in place of ones that were about to expire or weren't valid yet. Download the new data package below and import it in iTAK; the old one no longer connects.", systemImage: "exclamationmark.triangle.fill")
					.font(.caption)
					.foregroundColor(.orange)
			}
			// This install's own set
			VStack(alignment: .leading, spacing: 4) {
				Label("Pangea Certificates", systemImage: "key.fill")
				if let made = certificateStatus?.generatedAt, let expires = certificateStatus?.expiresAt {
					Text("Made on this device \(made.formatted(date: .abbreviated, time: .omitted)). Valid until \(expires.formatted(date: .abbreviated, time: .omitted)).")
						.font(.caption)
						.foregroundColor(.secondary)
					if made.addingTimeInterval(-TAKCertificateFactory.backdate) > Date() {
						Text("These aren't valid yet: the clock was ahead when they were made. Pangea makes new ones when the server next starts, when you open Pangea while it runs, or when you download the data package. Then import the new data package in iTAK.")
							.font(.caption)
							.foregroundColor(.orange)
					} else if expires <= Date().addingTimeInterval(TAKCertificateManager.renewalMargin) {
						Text("These expire soon. Pangea makes new ones when the server next starts, when you open Pangea while it runs, or when you download the data package. Then import the new data package in iTAK.")
							.font(.caption)
							.foregroundColor(.orange)
					}
				} else {
					Text("Made on this device the first time the server starts.")
						.font(.caption)
						.foregroundColor(.secondary)
				}
			}
			.padding(.vertical, 4)

			// Server certificate
			VStack(alignment: .leading, spacing: 8) {
				Label("Server Certificate", systemImage: "server.rack")
				if let custom = certificateStatus?.customServer {
					Text("Imported: \(custom)")
						.font(.caption)
						.foregroundColor(.secondary)
				} else {
					Text("Pangea's, made on this device")
						.font(.caption)
						.foregroundColor(.secondary)
				}

				HStack {
					Button {
						importType = .serverP12
						showingFileImporter = true
					} label: {
						Text("Import Server .p12")
					}
					.buttonStyle(.bordered)

					if certificateStatus?.customServer != nil {
						Button {
							certManager.removeCustomServerCertificate()
							certificatesChanged()
						} label: {
							Text("Use Pangea's")
						}
						.buttonStyle(.bordered)
					}
				}
			}
			.padding(.vertical, 4)

			// Which TAK apps are accepted
			VStack(alignment: .leading, spacing: 8) {
				Label("Accepted Clients", systemImage: "person.badge.shield.checkmark")
				let importedCAs = certificateStatus?.importedCAs ?? []
				if importedCAs.isEmpty {
					Text("TAK apps set up with this device's data package")
						.font(.caption)
						.foregroundColor(.secondary)
				} else {
					ForEach(importedCAs, id: \.self) { info in
						Text(info)
							.font(.caption)
							.foregroundColor(.secondary)
					}
					Text("Only clients signed by these CAs can connect. The client certificate in Pangea's data package no longer works.")
						.font(.caption)
						.foregroundColor(.orange)
					Group {
						if certificateStatus?.hasCustomClient == true {
							Text("Data packages carry your imported client .p12.")
						} else {
							Text("Import a client .p12 signed by your CA to put in data packages.")
						}
					}
					.font(.caption)
					.foregroundColor(.secondary)
				}

				HStack {
					Button {
						importType = .pem
						showingFileImporter = true
					} label: {
						if importedCAs.isEmpty {
							Text("Import CA .pem")
						} else {
							Text("Add CA")
						}
					}
					.buttonStyle(.bordered)

					if !importedCAs.isEmpty {
						Button {
							importType = .clientP12
							showingFileImporter = true
						} label: {
							Text("Import Client .p12")
						}
						.buttonStyle(.bordered)

						Button(role: .destructive) {
							certManager.deleteClientCACertificates()
							certManager.deleteCustomClientP12()
							certificatesChanged()
						} label: {
							Text("Delete All")
						}
						.buttonStyle(.bordered)
					}
				}
			}
			.padding(.vertical, 4)

			Button(role: .destructive) {
				showingResetConfirmation = true
			} label: {
				Label("Reset TAK Certificates", systemImage: "arrow.triangle.2.circlepath")
			}
			.disabled(isWorkingOnCertificates)
		} header: {
			Text("TLS Certificates")
		} footer: {
			Text("Pangea makes its own certificate authority, server and client certificates on this device. They're kept in this device's keychain and never leave it, except in a data package you save. Only TAK apps set up with that data package can connect. Reset TAK Certificates makes new ones; TAK apps then need the new data package.")
		}
	}

	// MARK: - Data Package Section

	private var dataPackageSection: some View {
		Section {
			Button {
				generateAndShareDataPackage()
			} label: {
				HStack {
					Label("Download TAK Server Data Package", systemImage: "arrow.down.doc.fill")
					if isPreparingPackage {
						Spacer()
						ProgressView()
					}
				}
			}
			.disabled(isPreparingPackage)
		} header: {
			Text("Client Configuration")
		} footer: {
			Text("Save the .zip, then import it in iTAK on this device. It points iTAK at 127.0.0.1:8089 and carries the CA, a client certificate and its password. Anyone with the file can connect to this server, so don't send it to anyone.")
		}
	}

	// MARK: - Channel Label
	@ViewBuilder
	private func channelLabel(_ channel: ChannelEntity) -> some View {
		if channel.name?.isEmpty ?? false {
			if channel.role == 1 {
				Text(String("Primary Channel"))
			} else {
				Text(String("Channel \(channel.index)"))
			}
		} else {
			Text(String(channel.name ?? "Channel \(channel.index)"))
		}
	}

	// MARK: - Certificates

	private func refreshCertificateStatus() {
		certificateStatus = certManager.status()
	}

	/// After an import or removal: a running server picks up the change.
	private func certificatesChanged() {
		refreshCertificateStatus()
		Task {
			await takServer.restartIfRunning()
		}
	}

	private func resetCertificates() {
		isWorkingOnCertificates = true
		let manager = certManager
		// Clear App Data meanwhile throws the new set away rather than keeping it.
		let eraseCount = manager.eraseCount
		Task {
			do {
				// Three new RSA keys: off the main thread.
				try await Task.detached(priority: .userInitiated) {
					try manager.resetCertificates(eraseCount: eraseCount)
				}.value
			} catch {
				importError = error.localizedDescription
				showingImportError = true
			}
			await takServer.restartIfRunning()
			refreshCertificateStatus()
			isWorkingOnCertificates = false
		}
	}

	// MARK: - Import Handlers

	private func handleP12Import(_ result: Result<[URL], Error>, type: CertificateImportType) {
		switch result {
		case .success(let urls):
			guard let url = urls.first else { return }

			guard url.startAccessingSecurityScopedResource() else {
				importError = String(localized: "Couldn't open the file.")
				showingImportError = true
				return
			}
			defer { url.stopAccessingSecurityScopedResource() }

			do {
				pendingP12Data = try Data(contentsOf: url)
				pendingP12Type = type
				p12Password = ""
				showingPasswordPrompt = true
			} catch {
				importError = String(localized: "Couldn't read the file: \(error.localizedDescription)")
				showingImportError = true
			}

		case .failure(let error):
			importError = error.localizedDescription
			showingImportError = true
		}
	}

	private func importP12WithPassword() {
		guard let data = pendingP12Data else { return }

		do {
			switch pendingP12Type {
			case .clientP12:
				try certManager.importCustomClientP12(data: data, password: p12Password)
			default:
				try certManager.importServerIdentity(from: data, password: p12Password)
			}
			certificatesChanged()
		} catch {
			importError = error.localizedDescription
			showingImportError = true
			refreshCertificateStatus()
		}

		p12Password = ""
		pendingP12Data = nil
	}

	private func handlePEMImport(_ result: Result<[URL], Error>) {
		switch result {
		case .success(let urls):
			guard let url = urls.first else { return }

			guard url.startAccessingSecurityScopedResource() else {
				importError = String(localized: "Couldn't open the file.")
				showingImportError = true
				return
			}
			defer { url.stopAccessingSecurityScopedResource() }

			do {
				let data = try Data(contentsOf: url)
				try certManager.importClientCACertificate(from: data)
				certificatesChanged()
			} catch {
				importError = error.localizedDescription
				showingImportError = true
				refreshCertificateStatus()
			}

		case .failure(let error):
			importError = error.localizedDescription
			showingImportError = true
		}
	}

	private func fixPrimaryChannel() {
		isFixingChannel = true
		Task {
			let success = await takServer.autoFixPrimaryChannel()
			await MainActor.run {
				isFixingChannel = false
				if success {
					takServer.userReadOnlyMode = false
					showShareChannelsAlert = true
				} else {
					importError = String(localized: "Couldn't fix the primary channel. Make sure your radio is connected.")
					showingImportError = true
				}
			}
		}
	}

	// MARK: - Data Package Generation

	private func generateAndShareDataPackage() {
		isPreparingPackage = true
		let manager = certManager
		Task {
			do {
				// Before the server's first start there are no certificates yet, and ones due for
				// renewal are made again (with the same notice as the server gives).
				try await takServer.ensureCertificatesForDataPackage(certificates: manager)
				dataPackageURL = try TAKDataPackageGenerator.shared.generateDataPackage(certificates: manager)
				refreshCertificateStatus()
				showingFileExporter = true
			} catch {
				importError = error.localizedDescription
				showingImportError = true
			}
			isPreparingPackage = false
		}
	}

	private func dataPackageSaved(_ result: Result<URL, Error>) {
		switch result {
		case .success(let url):
			Logger.tak.info("Data package saved to: \(url.path)")
			takServer.dataPackageWasSaved()
		case .failure(let error as CocoaError) where error.code == .userCancelled:
			// Cancelling isn't an error.
			break
		case .failure(let error):
			importError = String(localized: "Couldn't save the data package: \(error.localizedDescription)")
			showingImportError = true
		}
		discardDataPackage()
	}

	/// The package holds a client key and its password: don't leave a copy behind, whether it
	/// was saved or not.
	private func discardDataPackage() {
		if let sourceURL = dataPackageURL {
			try? FileManager.default.removeItem(at: sourceURL)
		}
		dataPackageURL = nil
	}
}

// MARK: - Zip Document for File Exporter

struct ZipDocument: FileDocument {
	static var readableContentTypes: [UTType] { [.zip] }

	let data: Data

	init(url: URL) {
		self.data = (try? Data(contentsOf: url)) ?? Data()
	}

	init(configuration: ReadConfiguration) throws {
		self.data = configuration.file.regularFileContents ?? Data()
	}

	func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
		FileWrapper(regularFileWithContents: data)
	}
}

// MARK: - TAK Identity Section (firmware module config: team / role)
//
// Embedded at the top of the TAK Server screen so users can configure the
// firmware-level Team color and Member Role (sent on the wire with every PLI)
// in the same place as the in-app TAK Server controls. Replaces the separate
// TAKModuleConfig screen for the common path; TAKModuleConfig still exists
// for nodes that aren't the locally-connected one.

struct TAKIdentitySection: View {
	@Environment(\.modelContext) private var context
	@EnvironmentObject private var accessoryManager: AccessoryManager

	let node: NodeInfoEntity?

	@State private var team: Int = Int(Team.unspecifedColor.rawValue)
	@State private var role: Int = Int(MemberRole.unspecifed.rawValue)
	@State private var hasChanges: Bool = false
	@State private var isSaving: Bool = false
	@State private var saveError: String?

	private var selectedTeam: Team { Team(rawValue: team) ?? .unspecifedColor }
	private var selectedRole: MemberRole { MemberRole(rawValue: role) ?? .unspecifed }

	private var deviceRole: DeviceRoles? {
		guard let raw = node?.deviceConfig?.role ?? node?.user?.role else { return nil }
		return DeviceRoles(rawValue: Int(raw))
	}

	private var canEdit: Bool { accessoryManager.isConnected && node?.takConfig != nil }

	var body: some View {
		Section(header: Text("TAK Identity")) {
			if let deviceRole, deviceRole != .tak && deviceRole != .takTracker {
				Text("These settings only apply when the device role is TAK or TAK Tracker.")
					.font(.callout)
					.foregroundColor(.orange)
			}

			if accessoryManager.isConnected, node?.takConfig == nil {
				HStack(spacing: 12) {
					ProgressView()
					Text("Loading TAK config from the node.")
						.foregroundColor(.secondary)
				}
			}

			VStack(alignment: .leading) {
				Picker("Team", selection: $team) {
					ForEach(Team.allCases, id: \.rawValue) { teamOption in
						Text(Self.teamTitle(teamOption)).tag(teamOption.rawValue)
					}
				}
				.pickerStyle(DefaultPickerStyle())
				Text(Self.teamHelpText(selectedTeam))
					.foregroundColor(.gray)
					.font(.callout)
			}

			VStack(alignment: .leading) {
				Picker("Role", selection: $role) {
					ForEach(MemberRole.allCases, id: \.rawValue) { roleOption in
						Text(Self.roleTitle(roleOption)).tag(roleOption.rawValue)
					}
				}
				.pickerStyle(DefaultPickerStyle())
				Text(Self.roleHelpText(selectedRole))
					.foregroundColor(.gray)
					.font(.callout)
			}

			if hasChanges {
				Button {
					Task { await saveIdentity() }
				} label: {
					HStack {
						if isSaving {
							ProgressView()
								.padding(.trailing, 4)
						}
						Text(isSaving ? "Saving…" : "Save TAK Identity")
					}
					.frame(maxWidth: .infinity)
				}
				.disabled(isSaving)
			}

			if let saveError {
				Text(saveError)
					.foregroundColor(.red)
					.font(.callout)
			}
		}
		.disabled(!canEdit)
		.onAppear {
			resyncFromNode()
			requestTakConfigIfNeeded()
		}
		.onChange(of: node?.takConfig?.team) { _, _ in resyncFromNode() }
		.onChange(of: node?.takConfig?.role) { _, _ in resyncFromNode() }
		.onChange(of: accessoryManager.isConnected) { _, isConnected in
			if isConnected { requestTakConfigIfNeeded() }
		}
		.onChange(of: team) { _, newTeam in
			hasChanges = newTeam != Int(node?.takConfig?.team ?? Int32(Team.unspecifedColor.rawValue))
				|| role != Int(node?.takConfig?.role ?? Int32(MemberRole.unspecifed.rawValue))
		}
		.onChange(of: role) { _, newRole in
			hasChanges = team != Int(node?.takConfig?.team ?? Int32(Team.unspecifedColor.rawValue))
				|| newRole != Int(node?.takConfig?.role ?? Int32(MemberRole.unspecifed.rawValue))
		}
	}

	// Without this, a first-time user with no prior TAK config on the node
	// sees a perma-spinner: the section is `.disabled(!canEdit)` while
	// takConfig is nil, but nothing ever fires the admin request. The old
	// `TAKModuleConfig` screen did this in `.onAppear`; mirror the behavior
	// here so the embedded section converges on the same payload.
	private func requestTakConfigIfNeeded() {
		guard accessoryManager.isConnected,
			  let deviceNum = accessoryManager.activeDeviceNum,
			  let node,
			  node.num == deviceNum,
			  node.takConfig == nil,
			  let connectedNode = getNodeInfo(id: deviceNum, context: context),
			  let fromUser = connectedNode.user,
			  let toUser = node.user else { return }
		Task {
			do {
				Logger.mesh.info("⚙️ TAKIdentitySection: requesting empty TAK module config from node")
				try await accessoryManager.requestTAKModuleConfig(fromUser: fromUser, toUser: toUser)
			} catch {
				Logger.mesh.error("🚨 TAKIdentitySection: TAK module config request failed: \(error.localizedDescription)")
			}
		}
	}

	private func resyncFromNode() {
		team = Int(node?.takConfig?.team ?? Int32(Team.unspecifedColor.rawValue))
		role = Int(node?.takConfig?.role ?? Int32(MemberRole.unspecifed.rawValue))
		hasChanges = false
	}

	@MainActor
	private func saveIdentity() async {
		// Resolve the local (sender) and target (receiver) users separately so
		// the user gets a precise message when any of these lookups fails.
		// All three guards trigger only when the UI was already showing as
		// connected (otherwise the pickers are disabled), so a generic
		// "Not connected" was misleading — these failures mean the node
		// metadata isn't yet populated in SwiftData even though the link is up.
		guard let connectedNode = getNodeInfo(id: accessoryManager.activeDeviceNum ?? -1, context: context) else {
			saveError = String(localized: "Your radio's details haven't loaded yet. Try reconnecting.")
			return
		}
		guard let fromUser = connectedNode.user else {
			saveError = String(localized: "Your radio hasn't sent its user details yet.")
			return
		}
		guard let toUser = node?.user else {
			saveError = String(localized: "This node hasn't sent its user details yet.")
			return
		}

		isSaving = true
		saveError = nil

		var config = ModuleConfig.TAKConfig()
		config.team = selectedTeam
		config.role = selectedRole

		do {
			_ = try await accessoryManager.saveTAKModuleConfig(config: config, fromUser: fromUser, toUser: toUser)
			hasChanges = false
		} catch {
			Logger.mesh.error("🚨 TAK Identity save failed: \(error.localizedDescription)")
			saveError = error.localizedDescription
		}
		isSaving = false
	}

	// MARK: Display helpers (duplicated from TAKModuleConfig to keep this view self-contained)

	fileprivate static func teamTitle(_ team: Team) -> String {
		switch team {
		case .unspecifedColor: return "Default (Cyan)"
		case .white: return "White"
		case .yellow: return "Yellow"
		case .orange: return "Orange"
		case .magenta: return "Magenta"
		case .red: return "Red"
		case .maroon: return "Maroon"
		case .purple: return "Purple"
		case .darkBlue: return "Dark Blue"
		case .blue: return "Blue"
		case .cyan: return "Cyan"
		case .teal: return "Teal"
		case .green: return "Green"
		case .darkGreen: return "Dark Green"
		case .brown: return "Brown"
		case .UNRECOGNIZED: return "Unknown"
		}
	}

	fileprivate static func roleTitle(_ role: MemberRole) -> String {
		switch role {
		case .unspecifed: return "Default (Team Member)"
		case .teamMember: return "Team Member"
		case .teamLead: return "Team Lead"
		case .hq: return "HQ"
		case .sniper: return "Sniper"
		case .medic: return "Medic"
		case .forwardObserver: return "Forward Observer"
		case .rto: return "RTO"
		case .k9: return "K9"
		case .UNRECOGNIZED: return "Unknown"
		}
	}

	fileprivate static func teamHelpText(_ team: Team) -> String {
		switch team {
		case .unspecifedColor: return "Default uses Cyan."
		case .UNRECOGNIZED: return "Unknown team color."
		default: return "Shown to TAK clients as the \(teamTitle(team)) team color."
		}
	}

	fileprivate static func roleHelpText(_ role: MemberRole) -> String {
		switch role {
		case .unspecifed: return "Default uses Team Member."
		case .UNRECOGNIZED: return "Unknown TAK role."
		default: return "Shown to TAK clients as the \(roleTitle(role)) role."
		}
	}
}
