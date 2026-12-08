// Meshtastic/Views/Settings/HelpAndDocumentation/DocPageView.swift

import SwiftUI
import WebKit
import OSLog

/// Where a link on a documentation page may take the user.
enum DocLinkPolicy {
	/// The app screens the docs link to, as meshtastic:///<screen>/...
	static let appScreens: Set<String> = ["connect", "map", "messages", "nodes", "settings"]

	/// A tapped web link, or one of the app's own screens. Never a contact or channel link:
	/// those carry keys, and a docs page has no business adding one.
	static func opensOutside(_ url: URL, linkActivated: Bool, mainFrame: Bool) -> Bool {
		guard linkActivated, mainFrame else { return false }
		switch url.scheme?.lowercased() {
		case "https", "http":
			return url.host?.isEmpty == false
		case "meshtastic":
			let screen = url.pathComponents.dropFirst().first?.lowercased() ?? ""
			return (url.host ?? "").isEmpty && url.fragment == nil && appScreens.contains(screen)
		default:
			return false
		}
	}
}

// MARK: - WKWebView representable

private struct DocWebView: UIViewRepresentable {

	let htmlURL: URL?
	let htmlString: String?
	let baseURL: URL?
	/// Opens one of the app's own screens in this window. Upstream Meshtastic uses the same
	/// meshtastic: scheme, so handing the link to the system might open that app instead.
	let openAppScreen: @MainActor (URL) -> Void

	// Root of the bundled docs directory — grants WKWebView read access to all sibling pages and assets.
	private var docsRoot: URL {
		if let htmlURL {
			// For translated files in Application Support, go up to the html/ root
			// For bundled files, go up to docs/ root
			let parent = htmlURL.deletingLastPathComponent().deletingLastPathComponent()
			return parent
		}
		if let baseURL {
			return baseURL.deletingLastPathComponent()
		}
		return URL(fileURLWithPath: "/")
	}

	func makeUIView(context: Context) -> WKWebView {
		let config = WKWebViewConfiguration()
		// Translated pages are machine-written and may carry raw HTML. The docs need no script, so none runs.
		config.defaultWebpagePreferences.allowsContentJavaScript = false
		let webView = WKWebView(frame: .zero, configuration: config)
		webView.isOpaque = false
		webView.backgroundColor = .clear
		webView.scrollView.backgroundColor = .clear
		webView.accessibilityLabel = String(localized: "Documentation page", comment: "VoiceOver label for the documentation web view")
		webView.navigationDelegate = context.coordinator
		return webView
	}

	func updateUIView(_ webView: WKWebView, context: Context) {
		context.coordinator.openAppScreen = openAppScreen
		if let htmlString {
			// Translated content — load as HTML string with bundle base URL for CSS/images
			let currentContent = webView.url?.absoluteString ?? ""
			if currentContent.contains("translated") { return }
			webView.loadHTMLString(htmlString, baseURL: baseURL)
			Logger.docs.debug("DocWebView loading translated content")
		} else if let htmlURL {
			guard webView.url != htmlURL else { return }
			webView.loadFileURL(htmlURL, allowingReadAccessTo: docsRoot)
			Logger.docs.debug("DocWebView loading \(htmlURL.lastPathComponent)")
		}
	}

	func makeCoordinator() -> Coordinator {
		Coordinator(docsRoot: docsRoot, openAppScreen: openAppScreen)
	}

	// MARK: Coordinator

	final class Coordinator: NSObject, WKNavigationDelegate {
		let docsRoot: URL
		var openAppScreen: @MainActor (URL) -> Void

		init(docsRoot: URL, openAppScreen: @escaping @MainActor (URL) -> Void) {
			self.docsRoot = docsRoot
			self.openAppScreen = openAppScreen
		}

		func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
			guard let url = action.request.url else { return .allow }

			if url.isFileURL {
				if url.path.hasPrefix(docsRoot.path) {
					return .allow
				}
				Logger.docs.warning("Blocked file URL outside docs bundle: \(url.path)")
				return .cancel
			}

			// Allow about:blank (used by loadHTMLString)
			if url.scheme == "about" { return .allow }

			// Anything that leaves the page has to be a link the user tapped in it, not a redirect,
			// a frame, or a form the page set off by itself.
			guard DocLinkPolicy.opensOutside(url, linkActivated: action.navigationType == .linkActivated,
											 mainFrame: action.targetFrame?.isMainFrame ?? true) else {
				Logger.docs.warning("Blocked documentation navigation to \(url.scheme ?? "none", privacy: .public) link")
				return .cancel
			}
			if url.scheme?.lowercased() == "meshtastic" {
				openAppScreen(url)
			} else {
				await UIApplication.shared.open(url)
			}
			return .cancel
		}

		func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
			Logger.docs.debug("DocWebView finished loading \(webView.url?.lastPathComponent ?? "unknown")")
		}
	}
}

// MARK: - DocPageView

struct DocPageView: View {

	let page: DocPage

	@EnvironmentObject private var router: Router
	@State private var renderedFileURL: URL?
	@State private var translatedHTML: String?
	@State private var isTranslating = false
	@State private var translationTask: Task<Void, Never>?
	@State private var translatedTitle: String?

	private var translatedBaseURL: URL {
		// Keep relative links like ../assets/docs.css and ../assets/screenshots/... working.
		page.htmlURL.deletingLastPathComponent()
	}

	var body: some View {
		ZStack {
			if let renderedFileURL {
				// Best path: pre-rendered file on disk, loaded with loadFileURL — CSS works perfectly
				DocWebView(htmlURL: renderedFileURL, htmlString: nil, baseURL: nil, openAppScreen: openAppScreen)
			} else if let translatedHTML {
				DocWebView(htmlURL: nil, htmlString: translatedHTML, baseURL: translatedBaseURL, openAppScreen: openAppScreen)
			} else {
				DocWebView(htmlURL: page.htmlURL, htmlString: nil, baseURL: nil, openAppScreen: openAppScreen)
			}

			if isTranslating {
				VStack {
					ProgressView("Translating…")
						.padding(12)
						.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
					Spacer()
				}
				.padding(.top, 40)
			}
		}
		.ignoresSafeArea(edges: .bottom)
		.navigationTitle(translatedTitle ?? page.title)
		.navigationBarTitleDisplayMode(.inline)
		.askChirpyToolbar()
		.accessibilityLabel(String(localized: "\(translatedTitle ?? page.title) documentation page", comment: "VoiceOver label for a documentation page"))
		.accessibilityHint(String(localized: "Web view showing the \(translatedTitle ?? page.title) documentation", comment: "VoiceOver hint for the documentation web view"))
		.onAppear {
			startTranslation()
		}
		.onDisappear {
			translationTask?.cancel()
			translationTask = nil
		}
		.onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
			translationTask?.cancel()
			translatedHTML = nil
			translatedTitle = nil
			startTranslation()
		}
		.onReceive(NotificationCenter.default.publisher(for: DocTranslationService.languageBecameAvailableNotification)) { _ in
			// Language pack just installed — retry title if it wasn't translated yet
			if translatedTitle == nil {
				let languageCode = Bundle.main.documentationLanguageCode
				guard languageCode != "en" else { return }
				Task {
					await DocTranslationService.shared.clearUIStringCache()
					let title = await DocTranslationService.shared.translatedUIString(page.title, targetLanguage: languageCode)
					if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title != page.title {
						await MainActor.run { translatedTitle = title }
					}
				}
			}
		}
	}

	private func openAppScreen(_ url: URL) {
		router.route(url: url)
	}

	// MARK: - Translation Loading

	private func startTranslation() {
		let languageCode = Bundle.main.documentationLanguageCode
		guard languageCode != "en" else { return }

		// If DocBundle already loaded from translated folder, htmlURL points to translated file
		if DocBundle.shared.loadedLanguage != "en" {
			// Title is already translated in the page object
			translatedTitle = page.title
			return
		}

		translationTask = Task.detached(priority: .userInitiated) {
			// 1. Check for a pre-rendered HTML file on disk (fastest, CSS resolves perfectly)
			if let fileURL = await TranslationCache.shared.renderedHTMLFileURL(for: page, languageCode: languageCode) {
				let title = await DocTranslationService.shared.translatedUIString(page.title, targetLanguage: languageCode)
				await MainActor.run {
					renderedFileURL = fileURL
					if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title != page.title {
						translatedTitle = title
					}
				}
				Task.detached(priority: .utility) {
					await DocTranslationService.shared.prefetchAll()
				}
				return
			}

			// 2. Translate the page on the device
			await MainActor.run { isTranslating = true }

			async let htmlResult = DocTranslationService.shared.translatedHTMLString(for: page)
			async let titleResult = DocTranslationService.shared.translatedUIString(page.title, targetLanguage: languageCode)

			let html = await htmlResult
			let title = await titleResult

			await MainActor.run {
				isTranslating = false
				if let html {
					translatedHTML = html
				}
				if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title != page.title {
					translatedTitle = title
				}
			}

			// 3. Switch to rendered file now that translation has written it
			if html != nil {
				if let fileURL = await TranslationCache.shared.renderedHTMLFileURL(for: page, languageCode: languageCode) {
					await MainActor.run {
						renderedFileURL = fileURL
						translatedHTML = nil
					}
				}
				Task.detached(priority: .utility) {
					await DocTranslationService.shared.prefetchAll()
				}
			}
		}
	}
}


// MARK: - Ask Chirpy Toolbar

/// Adds the "Ask Chirpy" AI assistant toolbar button (iOS 26+) and its sheet.
/// Shared by the docs browser and every doc subpage so Chirpy is reachable
/// from anywhere in the documentation, not just the index.
struct AskChirpyToolbar: ViewModifier {
	@State private var isAIPresented = false

	func body(content: Content) -> some View {
		content
			.toolbar {
				ToolbarItem(placement: .primaryAction) {
					if #available(iOS 26, *) {
						Button {
							isAIPresented = true
						} label: {
							Label("Ask Chirpy", systemImage: "sparkles")
						}
						.accessibilityLabel(String(localized: "Ask Chirpy AI assistant", comment: "VoiceOver label for the Ask Chirpy toolbar button"))
					}
				}
			}
			.sheet(isPresented: $isAIPresented) {
				if #available(iOS 26, *) {
					AIDocAssistantView()
				}
			}
	}
}

extension View {
	/// Attaches the "Ask Chirpy" AI assistant button to the navigation toolbar.
	func askChirpyToolbar() -> some View {
		modifier(AskChirpyToolbar())
	}
}
