import CoreBluetooth
import Intents
import OSLog
import SwiftUI
import Foundation
import MapKit

struct DeviceOnboarding: View {
	enum SetupGuide: Hashable {
		case notifications
		case location
		case bluetooth
		case localNetwork
		case siri
		case expertMode
		case pairRadio
		case profile
		case done
	}
	
	@EnvironmentObject var accessoryManager: AccessoryManager
	@ObservedObject private var locationsHandler: LocationsHandler = .shared
	@State var navigationPath: [SetupGuide] = []
	@State var locationStatus = LocationsHandler.shared.manager.authorizationStatus
	@AppStorage("provideLocation") private var provideLocation: Bool = false
	@AppStorage("provideLocationInterval") private var provideLocationInterval: Int = 30
	@Environment(\.dismiss) var dismiss
	/// The Title View
	var title: some View {
		VStack {
			Text("Welcome to Pangea")
				.font(.title.bold())
				.multilineTextAlignment(.center)
				.fixedSize(horizontal: false, vertical: true)
		}
	}
	
	var welcomeView: some View {
		VStack(spacing: 0) {
			ScrollView(.vertical) {
				VStack {
					// Title
					title
						.padding(.top)
					VStack(alignment: .leading, spacing: 16) {
						makeRow(
							icon: "message.badge.waveform",
							title: String(localized: "Message Without Cell Service"),
							subtitle: String(localized: "Pangea radios talk to each other directly, so you can chat where phones have no signal.")
						)
						makeRow(
							icon: "lock.shield",
							title: String(localized: "Private by Default"),
							subtitle: String(localized: "Your chats are encrypted. Pangea does not collect personal information; anonymous usage and crash data helps us improve the app.")
						)
						makeRow(
							icon: "bolt.horizontal.circle",
							title: String(localized: "Ready in Minutes"),
							subtitle: String(localized: "We'll pair your radio and set it up for you. No technical settings needed.")
						)
					}
					.padding(.horizontal)
					.padding(.bottom)
				}
			}
			.interactiveDismissDisabled()
			Button {
				Task {
					await goToNextStep(after: nil)
				}
			} label: {
				Text("Get started")
					.frame(maxWidth: 400)
			}
			.capsuleButtonStyle()
			.padding(.bottom)
		}
	}
	
	var notificationView: some View {
		VStack {
			ScrollView(.vertical) {
				VStack {
					Text("App Notifications")
						.font(.largeTitle.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
				}
				.padding(.horizontal)
				Spacer()
				VStack(alignment: .leading, spacing: 16) {
					Text("Send Notifications")
						.font(.title2.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
					makeRow(
						icon: "message",
						title: String(localized: "Incoming Messages"),
						subtitle: String(localized: "Know right away when someone messages you.")
					)
					#if !targetEnvironment(macCatalyst)
					makeRow(
						icon: "car.fill",
						title: String(localized: "Siri & CarPlay"),
						subtitle: String(localized: "Read and reply to messages hands-free. We'll ask for Siri access next.")
					)
					#endif
					makeRow(
						icon: "battery.25percent",
						title: String(localized: "Low Battery"),
						subtitle: String(localized: "Notifications for low battery alerts for the connected device.")
					)
					Text("Critical Alerts")
						.font(.title2.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
					makeRow(
						icon: "exclamationmark.triangle.fill",
						subtitle: String(localized: "Select packets sent as critical will ignore the mute switch and Do Not Disturb settings in the OS notification center.")
					)
				}
				.padding()
			}
			Spacer()
			Button {
				Task {
					await requestNotificationsPermissions()
					await requestSiriPermissions()
					await goToNextStep(after: .notifications)
				}
			} label: {
				Text("Configure notification permissions")
					.frame(maxWidth: 400)
			}
			.capsuleButtonStyle()
			.padding(.bottom)
		}
	}
	
	var locationView: some View {
		VStack {
			ScrollView(.vertical) {
				VStack {
					Text("Phone Location")
						.font(.largeTitle.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
				}
				.padding(.horizontal)
				VStack(alignment: .leading, spacing: 16) {
					Text(createLocationString())
						.font(.body.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
					makeRow(
						icon: "location",
						title: String(localized: "Share Location"),
						subtitle: String(localized: "Use your phone GPS to send locations to your node to instead of using a hardware GPS on your node.")
					)
					Toggle(isOn: $provideLocation ) {
						Label {
							Text("Enable Location Sharing")
						} icon: {
							Image(systemName: "location.circle")
						}
					}
					.fixedSize()
					.scaleEffect(0.85)
					.padding(.leading, 52)
					.tint(.accentColor)
					.onChange(of: provideLocation) {
						UserDefaults.provideLocationInterval = 30
						UserDefaults.enableSmartPosition = true
					}
					makeRow(
						icon: "location.fill",
						title: String(localized: "Continuous Location Updates"),
						subtitle: String(localized: "Keep the mesh map updated and send your position to the mesh even while using other apps.")
					)
					Toggle(isOn: $locationsHandler.backgroundActivity) {
						Label {
							Text("Enable Background Activity")
						} icon: {
							Image(systemName: "location.circle.fill")
						}
					}
					.fixedSize()
					.scaleEffect(0.85)
					.padding(.leading, 52)
					.tint(.accentColor)
					makeRow(
						icon: "lines.measurement.horizontal",
						title: String(localized: "Distance Measurements"),
						subtitle: String(localized: "Display the distance between your phone and other Pangea nodes with positions.")
					)
					makeRow(
						icon: "line.3.horizontal.decrease.circle",
						title: String(localized: "Distance Filters"),
						subtitle: String(localized: "Filter the node list and mesh map based on proximity to your phone.")
					)
					makeRow(
						icon: "mappin",
						title: String(localized: "Mesh Map Location"),
						subtitle: String(localized: "Enables the blue location dot for your phone in the mesh map.")
					)
				}
				.padding()
			}
			Spacer()
			Button {
				Task {
					await requestLocationPermissions()
					await goToNextStep(after: .location)
				}
			} label: {
				Text("Configure Location Permissions")
					.frame(maxWidth: 400)
			}
			.capsuleButtonStyle()
			.padding(.bottom)
		}
	}
	
	var localNetworkView: some View {
		VStack {
			ScrollView(.vertical) {
				VStack {
					Text("Local Network Access")
						.font(.largeTitle.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
				}
				.padding(.horizontal)
				VStack(alignment: .leading, spacing: 16) {
					Text(createLocalNetworkString())
						.font(.body.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
					makeRow(
						icon: "network",
						title: "Network-based Nodes".localized,
						subtitle: "The Pangea App can connect to and manage network-enabled nodes.".localized
					)
					makeRow(
						icon: "person.and.background.dotted",
						title: "Background Connections".localized,
						subtitle: "Background network connections are not supported and may disconnect when you leave the app.".localized
					)
					makeRow(
						icon: "arrow.trianglehead.2.clockwise",
						title: "Minimum Firmware Version".localized,
						subtitle: "For the best connection experience, minimum firmware version 2.7.4 is required.".localized
					)
				}
				.padding()
			}
			Spacer()
			Button {
				Task {
					await requestLocalNetworkPermissions()
					await goToNextStep(after: .localNetwork)
				}
			} label: {
				Text("Configure Local Network Access")
					.frame(maxWidth: 400)
			}
			.capsuleButtonStyle()
			.padding(.bottom)
		}
	}
	
	var bluetoothView: some View {
		VStack {
			ScrollView(.vertical) {
				VStack {
					Text("Bluetooth Connectivity")
						.font(.largeTitle.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
				}
				.padding(.horizontal)
				VStack(alignment: .leading, spacing: 16) {
					Text(createBluetoothString())
						.font(.body.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
					makeRow(
						icon: "custom.bluetooth",
						title: "Bluetooth Connected Nodes".localized,
						subtitle: "The most reliable messaging experience is with Bluetooth Low Energy connected nodes.".localized
					)
					makeRow(
						icon: "person.and.background.dotted",
						title: "Background Connections".localized,
						subtitle: "Bluetooth Low Energy supports background connections. When possible, the application will remain connected to these accessories while the app is in the background.".localized
					)
				}
				.padding()
			}
			Spacer()
			Button {
				Task {
					await requestBluetoothPermissions()
					await requestLocalNetworkPermissions()
					await goToNextStep(after: .bluetooth)
				}
			} label: {
				Text("Configure Bluetooth Connectivity")
					.frame(maxWidth: 400)
			}
			.capsuleButtonStyle()
			.padding(.bottom)
		}
	}
	
	var siriView: some View {
		VStack {
			ScrollView(.vertical) {
				VStack {
					Text("Siri, Shortcuts & CarPlay")
						.font(.largeTitle.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
				}
				.padding(.horizontal)
				VStack(alignment: .leading, spacing: 16) {
					Text(createSiriString())
						.font(.body.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
					makeRow(
						icon: "car.fill",
						title: String(localized: "CarPlay Messaging"),
						subtitle: String(localized: "Read and reply to Pangea channel and direct messages directly from your car's display using CarPlay.")
					)
					makeRow(
						icon: "message",
						title: String(localized: "Send a Group Message"),
						subtitle: String(localized: "\"Send a Pangea group message\" — send a message to a mesh channel.")
					)
					makeRow(
						icon: "bubble",
						title: String(localized: "Send a Direct Message"),
						subtitle: String(localized: "\"Send a Pangea direct message\" — send a private message to a node.")
					)
					makeRow(
						icon: "power",
						title: String(localized: "Shut Down / Restart Node"),
						subtitle: String(localized: "\"Shut down my Pangea node\" or \"Restart my Pangea node\".")
					)
					makeRow(
						icon: "antenna.radiowaves.left.and.right.slash",
						title: String(localized: "Disconnect Node"),
						subtitle: String(localized: "\"Disconnect Pangea\" — disconnect from the connected BLE node.")
					)
				}
				.padding()
			}
			Spacer()
			Button {
				Task {
					await requestSiriPermissions()
					await goToNextStep(after: .siri)
				}
			} label: {
				Text("Configure Siri & Shortcuts")
					.frame(maxWidth: 400)
			}
			.capsuleButtonStyle()
			.padding(.bottom)
		}
	}
	
	var expertModeView: some View {
		VStack(spacing: 0) {
			ScrollView(.vertical) {
				VStack(spacing: 20) {
					Text("How will you use Pangea?")
						.font(.largeTitle.bold())
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
						.padding(.top)
					modeChoice(
						expert: false,
						icon: "message",
						title: String(localized: "Standard"),
						subtitle: String(localized: "Chat, share your location and stay in touch. We set up your radio for you, with no technical settings.")
					)
					modeChoice(
						expert: true,
						icon: "wrench.and.screwdriver",
						title: String(localized: "Expert"),
						subtitle: String(localized: "Everything in Standard, plus the node list, connection details and every radio and module setting.")
					)
					Text("You can change this anytime in Settings → App Settings.")
						.font(.footnote)
						.foregroundStyle(.secondary)
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)
				}
				.frame(maxWidth: 500)
				.padding(.horizontal)
				.frame(maxWidth: .infinity)
			}
		}
	}

	/// One of the two choices on the mode screen. Tapping it sets Expert Mode and moves on.
	func modeChoice(expert: Bool, icon: String, title: String, subtitle: String) -> some View {
		Button {
			UserDefaults.expertModeEnabled = expert
			Task {
				await goToNextStep(after: .expertMode)
			}
		} label: {
			HStack(alignment: .center, spacing: 16) {
				Image(systemName: icon)
					.font(.title2)
					.foregroundStyle(Color.accentColor)
					.frame(width: 36)
					.accessibilityHidden(true)
				VStack(alignment: .leading, spacing: 4) {
					Text(title)
						.font(.headline)
						.foregroundStyle(.primary)
					Text(subtitle)
						.font(.subheadline)
						.foregroundStyle(.secondary)
						.fixedSize(horizontal: false, vertical: true)
				}
				.multilineTextAlignment(.leading)
				Spacer(minLength: 0)
				Image(systemName: "chevron.right")
					.font(.footnote.weight(.semibold))
					.foregroundStyle(.tertiary)
					.accessibilityHidden(true)
			}
			.padding()
			.frame(maxWidth: .infinity, minHeight: 44)
			.background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
			.overlay(
				RoundedRectangle(cornerRadius: 16, style: .continuous)
					.strokeBorder(Color(.separator), lineWidth: 0.5)
			)
			.contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
		}
		.buttonStyle(.plain)
		.accessibilityElement(children: .combine)
		.accessibilityAddTraits(.isButton)
	}

	var pairRadioView: some View {
		VStack(spacing: 0) {
			PairRadioView(finishIfAlreadyConnected: true) {
				navigationPath.append(.profile)
			}
			Button("I don't have my radio yet") {
				dismiss()
			}
			.font(.callout)
			.padding(.bottom)
		}
		.navigationBarBackButtonHidden()
	}

	var body: some View {
		NavigationStack(path: $navigationPath) {
			welcomeView
				.navigationDestination(for: SetupGuide.self) { guide in
					switch guide {
					case .notifications:
						notificationView
					case .location:
						locationView
					case .bluetooth:
						bluetoothView
					case .localNetwork:
						localNetworkView
					case .siri:
						siriView
					case .expertMode:
						expertModeView
					case .pairRadio:
						pairRadioView
					case .profile:
						SetupProfileView {
							navigationPath.append(.done)
						}
						.navigationBarBackButtonHidden()
					case .done:
						SetupDoneView {
							dismiss()
						}
						.navigationBarBackButtonHidden()
					}
				}
		}
		.toolbar(.hidden)
	}

	@ViewBuilder
	func makeCompactRow(icon: String, title: String, subtitle: String) -> some View {
		HStack(alignment: .center, spacing: 12) {
			Group {
				if icon.starts(with: "custom.") {
					Image(icon)
						.resizable()
						.symbolRenderingMode(.multicolor)
				} else {
					Image(systemName: icon)
						.resizable()
						.symbolRenderingMode(.multicolor)
				}
			}
			.aspectRatio(contentMode: .fit)
			.frame(width: 28, height: 28)
			.padding(.leading, 4)
			VStack(alignment: .leading, spacing: 1) {
				Text(title)
					.font(.footnote.weight(.semibold))
					.foregroundColor(.primary)
				Text(subtitle)
					.font(.caption)
					.foregroundColor(.secondary)
					.fixedSize(horizontal: false, vertical: true)
			}
		}
		.accessibilityElement(children: .combine)
	}

	@ViewBuilder
	func makeRow(
		icon: String,
		title: String = "",
		subtitle: String
	) -> some View {
		HStack(alignment: .center) {
			if icon.starts(with: "custom.") {
				Image(icon)
					.resizable()
					.symbolRenderingMode(.multicolor)
					.font(.subheadline)
					.aspectRatio(contentMode: .fit)
					.padding(.horizontal)
					.padding(.vertical, 8)
					.frame(width: 72, height: 60)
			} else {
				Image(systemName: icon)
					.resizable()
					.symbolRenderingMode(.multicolor)
					.font(.subheadline)
					.aspectRatio(contentMode: .fit)
					.padding(.horizontal)
					.padding(.vertical, 8)
					.frame(width: 72, height: 60)
			}
			VStack(alignment: .leading) {
				Text(title)
					.font(.footnote.weight(.semibold))
					.foregroundColor(.primary)
					.fixedSize(horizontal: false, vertical: true)
				Text(subtitle)
					.font(.footnote)
					.foregroundColor(.secondary)
					.fixedSize(horizontal: false, vertical: true)
			}.multilineTextAlignment(.leading)
		}.accessibilityElement(children: .combine)
	}
	// MARK: Navigation
	func nextStep(
		after step: SetupGuide?,
		notificationStatus: UNAuthorizationStatus,
		criticalAlertSetting: UNNotificationSetting,
		locationStatus: CLAuthorizationStatus
	) -> SetupGuide? {
		switch step {
		case .none:
			// Standard or Expert comes first; the rest of setup is the same for both.
			return .expertMode
		case .expertMode:
			if notificationStatus == .notDetermined && criticalAlertSetting == .notSupported {
				return .notifications
			}
			if locationStatus == .notDetermined || locationStatus == .restricted || locationStatus == .denied {
				return .location
			}
			return .bluetooth
		case .notifications:
			if locationStatus == .notDetermined || locationStatus == .restricted || locationStatus == .denied {
				return .location
			}
			return .bluetooth
		case .location:
			return .bluetooth
		case .bluetooth:
			return .pairRadio
		// No longer part of the standard flow.
		case .localNetwork, .siri:
			return .pairRadio
		case .pairRadio:
			return .profile
		case .profile:
			return .done
		case .done:
			return nil
		}
	}

	func goToNextStep(after step: SetupGuide?) async {
		let notificationSettings = await UNUserNotificationCenter.current().notificationSettings()
		locationStatus = LocationsHandler.shared.manager.authorizationStatus

		if let next = nextStep(
			after: step,
			notificationStatus: notificationSettings.authorizationStatus,
			criticalAlertSetting: notificationSettings.criticalAlertSetting,
			locationStatus: locationStatus
		) {
			navigationPath.append(next)
		} else if step == .done {
			dismiss()
		}
	}
	
	// MARK: Formatting
	func createBackgroundActivityString() -> AttributedString {
		var fullText = AttributedString("Pangea can track your location in the background to keep the mesh map updated and send your position to the mesh even when the app is not in the foreground. You can update this setting at any time from settings.")
		if let range = fullText.range(of: "settings") {
			fullText[range].link = URL(string: UIApplication.openSettingsURLString)!
			fullText[range].foregroundColor = .blue
		}
		return fullText
	}
	
	func createLocationString() -> AttributedString {
		var fullText = AttributedString(localized: "Pangea uses your phone's location to enable a number of features. You can update your location permissions at any time from settings.")
		if let range = fullText.range(of: String(localized: "settings")) {
			fullText[range].link = URL(string: UIApplication.openSettingsURLString)!
			fullText[range].foregroundColor = .blue
		}
		return fullText
	}
	
	func createLocalNetworkString() -> AttributedString {
		var fullText = AttributedString("Pangea accesses your local network to connect to TCP-based accessories.  You can update the local network permissions at any time from settings.")
		if let range = fullText.range(of: "settings") {
			fullText[range].link = URL(string: UIApplication.openSettingsURLString)!
			fullText[range].foregroundColor = .blue
		}
		return fullText
	}
	
	func createBluetoothString() -> AttributedString {
		var fullText = AttributedString("Pangea uses Bluetooth to connect to BLE-based accessories.  You can update the permissions at any time from settings.")
		if let range = fullText.range(of: "settings") {
			fullText[range].link = URL(string: UIApplication.openSettingsURLString)!
			fullText[range].foregroundColor = .blue
		}
		return fullText
	}
	
	func createSiriString() -> AttributedString {
		var fullText = AttributedString("Pangea supports Siri, Shortcuts, and CarPlay so you can send and receive messages hands-free. You can update Siri permissions at any time from settings.")
		if let range = fullText.range(of: "settings") {
			fullText[range].link = URL(string: UIApplication.openSettingsURLString)!
			fullText[range].foregroundColor = .blue
		}
		return fullText
	}
	
	// MARK: Permission Checks
	func requestNotificationsPermissions() async {
		let center = UNUserNotificationCenter.current()
		do {
			let success = try await center.requestAuthorization(options: [.alert, .badge, .sound, .criticalAlert])
			if success {
				Logger.services.info("Notification permissions are enabled")
			} else {
				Logger.services.info("Notification permissions denied")
			}
		} catch {
			Logger.services.error("Notification permissions error: \(error.localizedDescription)")
		}
	}
	
	func requestLocationPermissions() async {
		locationStatus = await LocationsHandler.shared.requestLocationAlwaysPermissions()
		if locationStatus != .notDetermined {
			Logger.services.info("Location permissions are enabled")
		} else {
			Logger.services.info("Location permissions denied")
		}
		await goToNextStep(after: .location)
	}
	
	func requestLocalNetworkPermissions() async {
		_ = await TCPTransport.requestLocalNetworkAuthorization()
	}
	
	func requestBluetoothPermissions() async {
		_ = await BluetoothAuthorizationHelper.requestBluetoothAuthorization()
	}
	
	func requestSiriPermissions() async {
		if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
			Logger.services.info("Skipping Siri permission request while running tests")
			return
		}
		#if targetEnvironment(macCatalyst)
		// No Siri or CarPlay messaging on Mac; the request never calls back there.
		return
		#else
		await withCheckedContinuation { continuation in
			INPreferences.requestSiriAuthorization { status in
				switch status {
				case .authorized:
					Logger.services.info("Siri permissions are enabled")
				case .denied:
					Logger.services.info("Siri permissions denied")
				default:
					Logger.services.info("Siri permissions status: \(status.rawValue)")
				}
				continuation.resume()
			}
		}
		#endif
	}

}

#Preview {
	DeviceOnboarding()
		.environmentObject(AccessoryManager.shared)
}
