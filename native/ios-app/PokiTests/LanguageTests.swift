import SwiftUI
import UIKit
import XCTest
import UserNotifications
@testable import Poki

@MainActor
final class LanguageTests: XCTestCase {
    private var preference = "system"
    private var defaults: [String: Any] = [:]
    private let routingKeys = ["chat.provider", "chat.customURL", "chat.customModel", "custom.providers", "chat.customProvider", "chat.model.custom"]

    override func setUp() async throws {
        preference = AppLocalization.shared.preference
        for key in routingKeys { defaults[key] = UserDefaults.standard.object(forKey: key) }
    }

    override func tearDown() async throws {
        AppLocalization.shared.preference = preference
        for key in routingKeys { UserDefaults.standard.set(defaults[key], forKey: key) }
    }

    func testEachDeclaredLanguageIsOfferedExactlyOnce() throws {
        let declared = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleLocalizations") as? [String])
        XCTAssertFalse(declared.isEmpty)
        for language in declared where language != "Base" {
            XCTAssertEqual(AppLocalization.languages.filter { $0 == language }.count, 1, language)
        }
        XCTAssertFalse(AppLocalization.languages.contains("Base"))
    }

    func testSystemMatchingAndUnsupportedPreferenceFallback() {
        let supported = ["en", "zh-Hans", "zh-Hant"]
        XCTAssertEqual(AppLocalization.resolve("system", supported: supported, preferred: ["zh-Hant-TW"]), "zh-Hant")
        XCTAssertEqual(AppLocalization.resolve("removed-language", supported: supported, preferred: ["zh-Hans-CN"]), "zh-Hans")
        XCTAssertEqual(AppLocalization.resolve("system", supported: supported, preferred: ["fr-FR"]), "en")
        XCTAssertEqual(AppLocalization.resolve("en", supported: supported, preferred: ["zh-Hans"]), "en")
        XCTAssertEqual(AppLocalization.resolve("system", supported: supported + ["ar"], preferred: ["ar-SA"]), "ar")
        AppLocalization.shared.preference = AppLocalization.system
        XCTAssertEqual(AppLocalization.language, Bundle.main.preferredLocalizations.first)
    }

    func testResourcesStatusFontsAndSharedPreferenceChangeTogether() {
        let cases: [(String, String, String, AppLanguage)] = [
            ("en", "General", "Ready", .english),
            ("zh-Hans", "通用", "就绪", .simplifiedChinese),
            ("zh-Hant", "一般", "就緒", .traditionalChinese),
        ]
        for (language, general, ready, appLanguage) in cases {
            AppLocalization.shared.preference = language
            XCTAssertEqual(AppLocalization.text("General"), general)
            XCTAssertEqual(StatusWord.ready.text, ready)
            XCTAssertEqual(AppLocalization.bundle.localizedString(forKey: "General", value: nil, table: nil), general)
            XCTAssertEqual(AppLanguage.current, appLanguage)
            XCTAssertTrue(Typeface.usesAllo)
            XCTAssertEqual(ActivityTheme.usesAllo, language == "en")
            XCTAssertEqual(UserDefaults.standard.string(forKey: AppLocalization.key), language)
            XCTAssertEqual(SharedContainer.defaults.string(forKey: "effectiveUILanguage"), language)
            XCTAssertEqual(AppLocalization.locale.region, Locale.current.region)
        }
    }

    func testSplitViewStartupErrorsFollowTheSelectedLanguage() {
        AppLocalization.shared.preference = "en"
        XCTAssertEqual(ChatModel.splitViewPlanningMessage,
                       "Poki couldn't determine whether to use Split View. Try sending the task again.")
        let english = ChatModel.splitViewSetupMessage("com.apple.mobilesafari", "com.apple.mobilenotes")
        XCTAssertTrue(english.hasPrefix("Open Safari and Notes together"), english)

        AppLocalization.shared.preference = "zh-Hans"
        XCTAssertEqual(ChatModel.splitViewPlanningMessage, "Poki 无法判断是否需要分屏。请重新发送任务。")
        let simplified = ChatModel.splitViewSetupMessage("com.apple.mobilesafari", "com.apple.mobilenotes")
        XCTAssertTrue(simplified.contains("分屏打开 Safari浏览器 和 备忘录"), simplified)

        AppLocalization.shared.preference = "zh-Hant"
        XCTAssertEqual(ChatModel.splitViewPlanningMessage, "Poki 無法判斷是否需要分割顯示。請重新傳送任務。")
        let traditional = ChatModel.splitViewSetupMessage("com.apple.mobilesafari", "com.apple.mobilenotes")
        XCTAssertTrue(traditional.contains("分割顯示 Safari瀏覽器 和 備忘錄"), traditional)
    }

    func testKnownAppNamesFollowTheSelectedLanguage() {
        for (language, expected) in [("en", "Notes"), ("zh-Hans", "备忘录"), ("zh-Hant", "備忘錄")] {
            AppLocalization.shared.preference = language
            XCTAssertEqual(AppName.display("com.apple.mobilenotes"), expected)
            XCTAssertEqual(AppName.display("My Reader"), "My Reader")
            XCTAssertNil(AppName.display("org.example.unlisted"))
        }
    }

    func testDefaultShortcutCacheRefreshesWithoutChangingStoredRequests() {
        let store = HomeShortcutStore()
        AppLocalization.shared.preference = "en"
        store.refresh(sessions: [], routines: [])
        let english = store.shortcuts.map(\.text)
        AppLocalization.shared.preference = "zh-Hans"
        store.refresh(sessions: [], routines: [])
        XCTAssertNotEqual(store.shortcuts.map(\.text), english)
        XCTAssertTrue(store.shortcuts.contains { $0.text == "发消息" })
    }

    func testComposerNavigationTitlesFollowPokiLanguageInRetainedStacks() async throws {
        let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let cases: [(AnyView, String, String, String)] = [
            (AnyView(NavigationStack(path: .constant([true])) {
                Text("Settings")
                    .navigationDestination(for: Bool.self) { _ in ComposerSettingsView() }
            }), "Input Field", "输入框", "輸入框"),
            (AnyView(ComposerTaskSettings(kind: .model, approvalIconSize: 22, previewSelection: .constant(nil),
                                         openModelSetup: {})), "Model", "模型", "模型"),
        ]

        for (screen, english, simplified, traditional) in cases {
            AppLocalization.shared.preference = "zh-Hans"
            let window = UIWindow(windowScene: scene)
            // Keep the host locale English to exercise a language mismatch at the navigation bridge.
            let host = UIHostingController(rootView: screen.environment(app).environment(\.locale, Locale(identifier: "en")))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                previousWindow?.makeKey()
            }

            await assertNavigationTitle(simplified, in: window, screen: english)
            AppLocalization.shared.preference = "zh-Hant"
            await assertNavigationTitle(traditional, in: window, screen: english)
            AppLocalization.shared.preference = "en"
            await assertNavigationTitle(english, in: window, screen: english)
            XCTAssertTrue(window.rootViewController === host)
        }
    }

    private func assertNavigationTitle(_ expected: String, in window: UIWindow, screen: String,
                                       file: StaticString = #filePath, line: UInt = #line) async {
        func navigationTitle(in view: UIView) -> String? {
            if let bar = view as? UINavigationBar { return bar.topItem?.title }
            return view.subviews.lazy.compactMap { navigationTitle(in: $0) }.first
        }

        let deadline = Date().addingTimeInterval(2)
        repeat {
            window.layoutIfNeeded()
            if navigationTitle(in: window) == expected { return }
            try? await Task.sleep(for: .milliseconds(25))
        } while Date() < deadline
        XCTAssertEqual(navigationTitle(in: window), expected, screen, file: file, line: line)
    }

    func testLanguageSurvivesSettingsVaultRestoration() throws {
        let backup = try Keychain.read("settings.v1")
        defer {
            if let backup { try? Keychain.write(backup, account: "settings.v1") }
            else { Keychain.delete("settings.v1") }
        }
        AppLocalization.shared.preference = "zh-Hant"
        SettingsVault.save()
        UserDefaults.standard.removeObject(forKey: AppLocalization.key)
        SettingsVault.restore()
        XCTAssertEqual(UserDefaults.standard.string(forKey: AppLocalization.key), "zh-Hant")
    }

    func testNotificationActionsRefreshWithLanguageWithoutChangingTheirMeaning() async throws {
        let center = UNUserNotificationCenter.current()
        let original = await center.notificationCategories()
        defer { center.setNotificationCategories(original) }
        AppLocalization.shared.preference = "zh-Hant"
        await ApprovalNotice.registerActions().value
        let categories = await center.notificationCategories()
        let actions = try XCTUnwrap(categories.first { $0.identifier == ApprovalNotice.category }).actions
        let allow = try XCTUnwrap(actions.first { $0.identifier == ApprovalNotice.allow })
        XCTAssertEqual(allow.title, "允許")
        XCTAssertTrue(allow.options.contains(.authenticationRequired))
        XCTAssertTrue(actions.first { $0.identifier == ApprovalNotice.deny }?.options.contains(.destructive) == true)
    }

    func testLanguageRefreshPreservesApprovalAndActivityState() throws {
        let activity = ActivityController()
        let ask = PendingApproval(id: "language-test", app: "Notes", summary: "Original task", reason: "raw reason", expires: .distantFuture)
        activity.update { state in
            state.phase = .approval
            state.approval = ask
            state.headline = "Original task"
            state.plan = .init(steps: ["Original step"], current: 1)
            state.stepCount = 3
        }
        let before = activity.state
        AppLocalization.shared.preference = "zh-Hant"
        activity.languageChanged()
        var expected = before
        expected.uiLanguage = "zh-Hant"
        XCTAssertEqual(activity.state, expected)
        let encoded = try JSONEncoder().encode(before)
        XCTAssertEqual(try JSONDecoder().decode(PokiState.self, from: encoded), before)
    }

    func testUntouchedIntroductionUpdatesWithoutReplacingEntriesOrSession() {
        let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing())
        let chat = ChatModel(app: app)
        AppLocalization.shared.preference = "en"
        chat.newConversation()
        let before = chat.entries
        let session = chat.sessionID
        AppLocalization.shared.preference = "zh-Hans"
        chat.languageChanged()
        XCTAssertEqual(chat.sessionID, session)
        XCTAssertEqual(chat.entries.map(\.id), before.map(\.id))
        XCTAssertEqual(chat.entries.map(\.at), before.map(\.at))
        XCTAssertNotEqual(chat.entries[1].kind, before[1].kind)
    }

    /// A local scripted endpoint exercises the real request path. No provider or physical input.
    func testSwitchingDuringRequestKeepsRoutingTaskAndRecordedContent() async throws {
        let server = try FakeCompletions(replies: [FakeCompletions.text("Original model reply")])
        ModelKeys.customURL = "http://127.0.0.1:\(server.port)/v1"
        ModelKeys.customModel = "fake-model"
        ModelKeys.selectedProvider = .custom
        let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing())
        app.inProcessReadyForProbe()
        let chat = ChatModel(app: app, kind: .handoff, requester: "Test agent")
        let identity = chat.sessionID
        chat.send("Original user request")
        XCTAssertTrue(chat.running)
        let original = chat.entries
        AppLocalization.shared.preference = "zh-Hant"
        app.languageChanged()
        chat.languageChanged()
        XCTAssertTrue(chat.running)
        XCTAssertEqual(chat.entries, original)
        XCTAssertEqual(chat.sessionID, identity)
        XCTAssertEqual(ModelKeys.selectedProvider, .custom)
        XCTAssertEqual(ModelKeys.customModel, "fake-model")
        let deadline = ContinuousClock.now + .seconds(15)
        while chat.running, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(chat.running)
        XCTAssertEqual(server.requests.count, 1)
        let completed = chat.entries
        XCTAssertTrue(completed.contains { $0.kind == .poki("Original model reply") })
        AppLocalization.shared.preference = "en"
        chat.languageChanged()
        XCTAssertEqual(chat.entries, completed)
    }

    func testDiskImageDownloadFailureMessageFollowsTheSelectedLanguage() async throws {
        let directory = AppFiles.ddiDirectory
        let support = AppFiles.support
        let manager = FileManager.default
        let backup = directory.appendingPathExtension("language-test-backup")
        let existed = manager.fileExists(atPath: directory.path)
        if existed { try manager.moveItem(at: directory, to: backup) }
        try? manager.removeItem(at: support.appendingPathComponent("ddi.partial"))
        let originalPermissions = (try? manager.attributesOfItem(atPath: support.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o755
        defer {
            try? manager.setAttributes([.posixPermissions: originalPermissions], ofItemAtPath: support.path)
            try? manager.removeItem(at: directory)
            if existed { try? manager.moveItem(at: backup, to: directory) }
        }
        // Deny creating `ddi.partial` under Application Support/Poki so `download()` fails offline.
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: support.path)

        let expected: [(String, String)] = [
            ("zh-Hans", "下载开发者磁盘映像失败。请确认网络能访问 GitHub（开启代理或全局 VPN），然后点重新下载；也可以用电脑上的 Poki Setup 写入。"),
            ("en", "Failed to download the developer disk image. Make sure your network can reach GitHub (turn on a proxy or a global VPN), then tap Download Again. You can also write it from Poki Setup on your computer."),
            ("zh-Hant", "下載開發者磁碟映像失敗。請確認網路能存取 GitHub（開啟代理或全域 VPN），然後點一下重新下載；也可以用電腦上的 Poki Setup 寫入。"),
        ]
        for (language, text) in expected {
            AppLocalization.shared.preference = language
            let store = DiskImageStore(verifySynchronously: true)
            await store.download()
            XCTAssertEqual(store.state, .failed(text), language)
        }
    }
}
