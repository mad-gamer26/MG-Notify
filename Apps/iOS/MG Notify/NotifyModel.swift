import AVFoundation
import Combine
import Foundation
import Network
import os
import UserNotifications

@MainActor
final class MGNotifyModel: NSObject, ObservableObject {
    static let shared = MGNotifyModel()
    private static let logger = Logger(subsystem: "com.matthewdovi.MG-Notify", category: "notifications")
    private static let sharedDefaults = SoundLibrary.sharedDefaults

    let serverURL = Platform.server
    let portalURL = "https://notify.mad-gamer.com"

    @Published var email = UserDefaults.standard.string(forKey: "email") ?? ""
    @Published var password = ""
    @Published var authScreenMode: AuthScreenMode = .signIn
    @Published var permissionStatus = "Not requested"
    /// Critical notifications break through silent mode and Focus on this device.
    @Published var criticalAlerts = MGNotifyModel.sharedDefaults.bool(forKey: "criticalAlerts")
    @Published var criticalVolume = MGNotifyModel.sharedDefaults.object(forKey: "criticalVolume") as? Double ?? 1.0
    /// What iOS says about critical alerts for this app.
    @Published var criticalAlertSetting: UNNotificationSetting = .notSupported
    @Published var isNotificationPermissionDenied = false
    @Published var deviceToken = ""
    @Published var notifications: [AccountNotification] = []
    @Published var importedSounds: [String] = []
    @Published var selectedSound = MGNotifyModel.sharedDefaults.string(forKey: "selectedSound")
        ?? UserDefaults.standard.string(forKey: "selectedSound")
        ?? "default"
    @Published var isAuthenticated = false
    @Published var isBusy = false
    @Published var isVerifyingStoredSession = false
    @Published var accountVerificationFailed = false
    @Published var remoteSignOutNotice = false
    @Published var emailVerificationRequired = false
    @Published var hasInternetConnection = true
    @Published var navigationResetToken = UUID()
    @Published var devicesRefreshToken = UUID()
    @Published var apiKeysRefreshToken = UUID()
    @Published var notificationsRefreshToken = UUID()
    /// An email notification the person tapped, opened once it's in the list.
    @Published var emailNotificationToOpen: String?
    @Published var authErrorMessage = ""
    @Published var verificationMessage = ""
    /// The active account's optional display name; empty when it has none.
    @Published private(set) var displayName = UserDefaults.standard.string(forKey: "displayName") ?? ""
    @Published private(set) var savedAccounts: [SavedAccount] = MGNotifyModel.loadSavedAccounts()
    @Published private(set) var isAddingAccount = false
    /// Notifications that were unread when this visit to the app saw them: shown as "New" until the app is left.
    @Published private(set) var newNotificationIDs: Set<String> = []
    private var markSeenTask: Task<Void, Never>?
    /// Emails opened this visit: seen, even if a reload started before that says otherwise.
    private var openedEmailIDs: Set<String> = []

    private(set) var sessionToken = UserDefaults.standard.string(forKey: "sessionToken") ?? ""
    private(set) var accountID = UserDefaults.standard.string(forKey: "accountID") ?? ""
    private var sessionTokenBeforeAddingAccount: String?
    let deviceID: String
    private var audioPlayer: AVAudioPlayer?
    private var didAttemptLaunchBootstrap = false
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "MGNotify.NetworkMonitor")
    private var isDeletingAccountLocally = false
    /// One live connection per signed-in account while the app is active.
    private var eventStreamTasks: [String: Task<Void, Never>] = [:]
    private var liveUpdatesWanted = false
    /// Notifications already announced, so a push and a stream event aren't both spoken.
    private var announcedNotificationIDs: [String] = []

    override init() {
        let defaults = UserDefaults.standard
        if let existingID = defaults.string(forKey: "deviceID"), !existingID.isEmpty {
            deviceID = existingID
        } else {
            let newID = UUID().uuidString.lowercased()
            defaults.set(newID, forKey: "deviceID")
            deviceID = newID
        }
        super.init()
        migrateSoundStorageIfNeeded()
        selectedSound = Self.sharedDefaults.string(forKey: "selectedSound")
            ?? defaults.string(forKey: "selectedSound")
            ?? selectedSound
        isAuthenticated = !sessionToken.isEmpty && !email.isEmpty
        if savedAccounts.isEmpty, isAuthenticated {
            upsertActiveSavedAccount()
        } else if !isAuthenticated, let account = savedAccounts.first {
            sessionToken = account.sessionToken
            accountID = account.accountID
            email = account.email
            isAuthenticated = true
            saveSettings()
        }
        refreshPermissionStatus()
        reloadImportedSounds()
        startNetworkMonitoring()
    }

    func performLaunchChecksIfNeeded() async {
        guard !didAttemptLaunchBootstrap else {
            return
        }
        didAttemptLaunchBootstrap = true
        isVerifyingStoredSession = true
        defer {
            isVerifyingStoredSession = false
        }
        guard await checkServerHealth() else {
            resetNavigationHierarchy()
            accountVerificationFailed = true
            return
        }
        startLiveUpdates()
        guard !sessionToken.isEmpty, !email.isEmpty else {
            accountVerificationFailed = false
            return
        }
        await verifyStoredSession(showLoadingState: false)
    }

    func retryServerConnection() async {
        isVerifyingStoredSession = true
        defer {
            isVerifyingStoredSession = false
        }
        guard await checkServerHealth() else {
            resetNavigationHierarchy()
            accountVerificationFailed = true
            return
        }
        accountVerificationFailed = false
        startLiveUpdates()
        if !sessionToken.isEmpty, !email.isEmpty {
            await verifyStoredSession(showLoadingState: false)
        }
    }

    func refreshServerAndSession() async {
        guard await checkServerHealth() else {
            resetNavigationHierarchy()
            accountVerificationFailed = true
            stopLiveUpdates()
            return
        }
        accountVerificationFailed = false
        startLiveUpdates()
        if !sessionToken.isEmpty, !email.isEmpty {
            await verifyStoredSession(showLoadingState: false)
        }
    }

    func verifyStoredSession(showLoadingState: Bool = true) async {
        guard !sessionToken.isEmpty, !email.isEmpty else {
            return
        }
        if showLoadingState {
            isVerifyingStoredSession = true
        }
        defer {
            if showLoadingState {
                isVerifyingStoredSession = false
            }
        }
        do {
            let response: AuthMeResponse = try await sendRequestWithoutBody(
                path: "/auth/me",
                method: "GET",
                authenticated: true
            )
            applyAccount(response.account)
            isAuthenticated = true
            accountVerificationFailed = false
            remoteSignOutNotice = false
            emailVerificationRequired = !response.account.email_verified
            authErrorMessage = ""
            verificationMessage = ""
            saveSettings()
            if emailVerificationRequired {
                notifications = []
                resetNavigationHierarchy()
            }
            await completeSignedInSetup()
        } catch {
            if !remoteSignOutNotice {
                resetNavigationHierarchy()
                accountVerificationFailed = true
            }
        }
    }

    /// The account fields the server sends (sign-in, /auth/me, events).
    private func applyAccount(_ account: AccountResponse) {
        email = account.email
        accountID = account.account_id
        displayName = account.display_name ?? ""
    }

    /// What to call the active account: its display name, or else its email.
    var accountName: String { displayName.isEmpty ? email : displayName }

    /// Sets (or, when blank, removes) the active account's display name.
    func setDisplayName(_ name: String) async throws {
        let response: AuthMeResponse = try await sendRequest(
            path: "/account/display-name",
            method: "POST",
            body: DisplayNameRequest(display_name: name.trimmingCharacters(in: .whitespacesAndNewlines)),
            authenticated: true
        )
        applyAccount(response.account)
        saveSettings()
    }

    func refreshPermissionStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                self?.permissionStatus = settings.authorizationStatus.displayText
                self?.isNotificationPermissionDenied = settings.authorizationStatus == .denied
                self?.criticalAlertSetting = settings.criticalAlertSetting
            }
        }
    }

    // MARK: Critical alerts

    /// Turns critical alerts on or off for this device (every account on it).
    /// Turning on asks iOS first; it's only on when iOS allows it.
    func setCriticalAlerts(_ on: Bool) async {
        if on {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound, .criticalAlert])
            let setting = await UNUserNotificationCenter.current().notificationSettings().criticalAlertSetting
            criticalAlertSetting = setting
            guard setting == .enabled else {
                criticalAlerts = false
                announce(setting == .notSupported
                    ? "Critical alerts aren't available in this version of MG Notify yet."
                    : "Critical alerts are turned off for MG Notify in \(Platform.settingsName).")
                return
            }
        }
        criticalAlerts = on
        Self.sharedDefaults.set(on, forKey: "criticalAlerts")
        await saveCriticalSetting()
        announce(on ? "Critical alerts on" : "Critical alerts off")
    }

    func saveCriticalVolume() async {
        Self.sharedDefaults.set(criticalVolume, forKey: "criticalVolume")
        await saveCriticalSetting()
    }

    /// iOS turned critical alerts off in Settings: stop asking the server for them.
    func checkCriticalStillAllowed() async {
        let setting = await UNUserNotificationCenter.current().notificationSettings().criticalAlertSetting
        criticalAlertSetting = setting
        if criticalAlerts && setting != .enabled {
            criticalAlerts = false
            Self.sharedDefaults.set(false, forKey: "criticalAlerts")
            await saveCriticalSetting()
        }
    }

    private func saveCriticalSetting() async {
        let body = DeviceCriticalRequest(device_id: deviceID, critical_alerts: criticalAlerts, critical_volume: criticalVolume)
        for account in savedAccounts where !isActiveAccount(account) {
            let _: DeviceRegistrationResponse? = try? await sendRequest(
                path: "/devices/critical", method: "POST", body: body,
                authenticated: true, remoteSignOutOn401: false, sessionToken: account.sessionToken
            )
        }
        guard isAuthenticated, !emailVerificationRequired else { return }
        await runRequest {
            let _: DeviceRegistrationResponse = try await self.sendRequest(path: "/devices/critical", method: "POST", body: body, authenticated: true)
        }
    }

    /// Titles of test notifications sent from this app in the last two
    /// minutes: they show as real banners, not announced.
    private var pendingTests: [String: Date] = [:]

    static func testTitle(priority: Int) -> String { priority == 2 ? "Critical alert test" : "Time-sensitive test" }

    /// Whether a notification is one of this app's tests, still expected.
    func isPendingTest(title: String) -> Bool {
        pendingTests = pendingTests.filter { $0.value.timeIntervalSinceNow > -120 }
        return pendingTests[title] != nil
    }

    /// Sends this account a test notification at a priority.
    func sendTest(priority: Int) async {
        pendingTests[Self.testTitle(priority: priority)] = .now
        await runRequest {
            let _: TestNotifyResponse = try await self.sendRequest(
                path: "/account/notify", method: "POST",
                body: TestNotifyRequest(
                    title: Self.testTitle(priority: priority),
                    message: "This is how a \(priority == 2 ? "critical" : "time-sensitive") notification arrives.",
                    priority: priority
                ),
                authenticated: true
            )
        }
    }

    private func announce(_ text: String) {
        Platform.announce(text)
    }

    func openNotificationSettings() {
        Platform.openNotificationSettings()
    }

    func login() async {
        guard !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        guard !password.isEmpty else {
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let response: LoginResponse = try await self.sendRequest(
                path: "/auth/login",
                method: "POST",
                body: LoginRequest(email: self.email, password: self.password)
            )
            self.sessionToken = response.session.session_token
            self.applyAccount(response.account)
            self.isAuthenticated = true
            self.isAddingAccount = false
            self.sessionTokenBeforeAddingAccount = nil
            self.authScreenMode = .signIn
            self.accountVerificationFailed = false
            self.remoteSignOutNotice = false
            self.emailVerificationRequired = !response.account.email_verified
            self.authErrorMessage = ""
            self.verificationMessage = ""
            self.password = ""
            self.saveSettings()
            if self.emailVerificationRequired {
                self.notifications = []
                self.resetNavigationHierarchy()
            }
            await self.completeSignedInSetup()
        } catch {
            authErrorMessage = error.localizedDescription
        }
    }

    func registerAccount() async {
        guard !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        guard !password.isEmpty else {
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let response: LoginResponse = try await self.sendRequest(
                path: "/auth/register",
                method: "POST",
                body: LoginRequest(email: self.email, password: self.password)
            )
            self.sessionToken = response.session.session_token
            self.applyAccount(response.account)
            self.isAuthenticated = true
            self.isAddingAccount = false
            self.sessionTokenBeforeAddingAccount = nil
            self.authScreenMode = .signIn
            self.accountVerificationFailed = false
            self.remoteSignOutNotice = false
            self.emailVerificationRequired = !response.account.email_verified
            self.authErrorMessage = ""
            self.verificationMessage = ""
            self.password = ""
            self.saveSettings()
            if self.emailVerificationRequired {
                self.notifications = []
                self.resetNavigationHierarchy()
            }
            await self.completeSignedInSetup()
        } catch {
            authErrorMessage = error.localizedDescription
        }
    }

    func resendVerificationEmail() async {
        guard isAuthenticated, !sessionToken.isEmpty else {
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let _: AcceptedResponse = try await sendRequestWithoutBody(
                path: "/auth/resend-verification",
                method: "POST",
                authenticated: true
            )
            authErrorMessage = ""
            verificationMessage = "A new verification email has been sent."
        } catch {
            verificationMessage = ""
            authErrorMessage = error.localizedDescription
        }
    }

    func requestPasswordReset() async {
        guard !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        isBusy = true
        defer { isBusy = false }
        authErrorMessage = ""
        verificationMessage = ""
        do {
            let _: EmptyResponse = try await sendRequest(
                path: "/auth/request-password-reset",
                method: "POST",
                body: PasswordResetRequest(email: email)
            )
            verificationMessage = "If that address has an account, an email to reset its password is on the way."
        } catch {
            authErrorMessage = error.localizedDescription
        }
    }

    func logout() async {
        guard !sessionToken.isEmpty else {
            forgetLocalAccountData()
            return
        }
        await runRequest {
            _ = try? await self.sendRequestWithoutBody(
                path: "/devices/\(self.deviceID)",
                method: "DELETE",
                authenticated: true
            ) as EmptyResponse

            _ = try? await self.sendRequestWithoutBody(
                path: "/auth/logout",
                method: "POST",
                authenticated: true
            ) as EmptyResponse

            self.forgetLocalAccountData()
        }
    }

    func forgetLocalAccountData() {
        let forgottenSessionToken = sessionToken
        isDeletingAccountLocally = false
        isAddingAccount = false
        sessionTokenBeforeAddingAccount = nil
        sessionToken = ""
        accountID = ""
        email = ""
        displayName = ""
        password = ""
        notifications = []
        deviceToken = ""
        isAuthenticated = false
        accountVerificationFailed = false
        remoteSignOutNotice = false
        emailVerificationRequired = false
        authErrorMessage = ""
        verificationMessage = ""
        stopLiveUpdates()
        resetNavigationHierarchy()
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "sessionToken")
        defaults.removeObject(forKey: "email")
        defaults.removeObject(forKey: "accountID")
        defaults.removeObject(forKey: "displayName")
        removeSavedAccount(withSessionToken: forgottenSessionToken)
        if let nextAccount = savedAccounts.first {
            Task {
                await switchToAccount(nextAccount)
            }
        }
    }

    func switchToAccount(_ account: SavedAccount) async {
        isAddingAccount = false
        sessionTokenBeforeAddingAccount = nil
        sessionToken = account.sessionToken
        accountID = account.accountID
        email = account.email
        displayName = account.displayName
        password = ""
        notifications = []
        newNotificationIDs = []
        openedEmailIDs = []
        isAuthenticated = true
        accountVerificationFailed = false
        remoteSignOutNotice = false
        emailVerificationRequired = false
        authErrorMessage = ""
        verificationMessage = ""
        saveSettings()
        resetNavigationHierarchy()
        startLiveUpdates()
        await verifyStoredSession()
    }

    func startAddingAccount() {
        guard !isAddingAccount else {
            return
        }
        sessionTokenBeforeAddingAccount = sessionToken
        isAddingAccount = true
        sessionToken = ""
        accountID = ""
        email = ""
        displayName = ""
        password = ""
        notifications = []
        isAuthenticated = false
        emailVerificationRequired = false
        authScreenMode = .signIn
        authErrorMessage = ""
        verificationMessage = ""
        resetNavigationHierarchy()
    }

    func cancelAddingAccount() async {
        let previousSessionToken = sessionTokenBeforeAddingAccount
        guard let account = savedAccounts.first(where: { $0.sessionToken == previousSessionToken }) ?? savedAccounts.first else {
            isAddingAccount = false
            sessionTokenBeforeAddingAccount = nil
            return
        }
        await switchToAccount(account)
    }

    func isActiveAccount(_ account: SavedAccount) -> Bool {
        !sessionToken.isEmpty && account.sessionToken == sessionToken
    }

    func signOutSavedAccount(_ account: SavedAccount) async {
        if isActiveAccount(account) {
            await logout()
            return
        }
        await runRequest {
            _ = try? await self.sendRequestWithoutBody(
                path: "/devices/\(self.deviceID)",
                method: "DELETE",
                authenticated: true,
                remoteSignOutOn401: false,
                sessionToken: account.sessionToken
            ) as EmptyResponse

            _ = try? await self.sendRequestWithoutBody(
                path: "/auth/logout",
                method: "POST",
                authenticated: true,
                remoteSignOutOn401: false,
                sessionToken: account.sessionToken
            ) as EmptyResponse

            self.removeSavedAccount(withSessionToken: account.sessionToken)
        }
    }

    func handleRemoteSignOut() {
        if isDeletingAccountLocally {
            forgetLocalAccountData()
            return
        }
        guard isAuthenticated || !sessionToken.isEmpty || !email.isEmpty else {
            return
        }
        isAuthenticated = false
        isBusy = false
        isVerifyingStoredSession = false
        accountVerificationFailed = false
        remoteSignOutNotice = true
        emailVerificationRequired = false
        authErrorMessage = ""
        verificationMessage = ""
        notifications = []
        deviceToken = ""
        stopLiveUpdates()
        resetNavigationHierarchy()
    }

    func updateDeviceToken(_ token: String) {
        deviceToken = token
        Task {
            if isAuthenticated {
                await registerCurrentDevice()
                if !emailVerificationRequired {
                    await fetchNotifications()
                }
            }
            await registerOtherSavedAccountDevices()
        }
    }

    func updateRegistrationError(_: Error) {
    }

    func receiveNotification(userInfo: [AnyHashable: Any], openedByUser: Bool = false) async -> PushHandlingResult {
        if openedByUser,
           let payload = userInfo["mg_notify"] as? [String: Any],
           payload["email"] as? Bool == true,
           let notificationID = payload["notification_id"] as? String, !notificationID.isEmpty {
            emailNotificationToOpen = notificationID
        }
        if let pushAccountID = pushAccountID(from: userInfo), !accountID.isEmpty, pushAccountID != accountID {
            return await receiveNotificationForOtherAccount(
                accountID: pushAccountID,
                userInfo: userInfo,
                openedByUser: openedByUser
            )
        }
        // With the app open, the live connection has usually brought the same
        // change already; only refetch what it hasn't.
        let isStreaming = liveUpdatesWanted && eventStreamTasks[sessionToken] != nil
        if let event = pushEvent(from: userInfo) {
            let isRefreshOnly = [.devicesUpdated, .apiKeysUpdated, .notificationsUpdated].contains(event)
            if !(isStreaming && isRefreshOnly) {
                handlePushEvent(event)
            }
            return .remoteEvent
        }
        guard isAuthenticated else {
            return .ignored
        }
        let pushedID = (userInfo["mg_notify"] as? [String: Any])?["notification_id"] as? String
        if pushedID == nil || !notifications.contains(where: { $0.notification_id == pushedID }) {
            await fetchNotifications()
        }
        return .refreshed
    }

    func registerCurrentDevice() async {
        guard isAuthenticated else {
            return
        }
        guard !deviceToken.isEmpty else {
            return
        }
        await runRequest {
            let _: DeviceRegistrationResponse = try await self.sendRequest(
                path: "/devices/register",
                method: "POST",
                body: DeviceRegistrationRequest(
                    device_id: self.deviceID,
                    device_name: Platform.deviceName,
                    apns_token: self.deviceToken,
                    apns_environment: Platform.pushEnvironment(),
                    platform: Platform.name,
                    notification_sound: self.selectedSound
                ),
                authenticated: true
            )
        }
    }

    func registerOtherSavedAccountDevices() async {
        guard !deviceToken.isEmpty else {
            return
        }
        for account in savedAccounts where !isActiveAccount(account) {
            do {
                let _: DeviceRegistrationResponse = try await sendRequest(
                    path: "/devices/register",
                    method: "POST",
                    body: DeviceRegistrationRequest(
                        device_id: deviceID,
                        device_name: Platform.deviceName,
                        apns_token: deviceToken,
                        apns_environment: Platform.pushEnvironment(),
                        platform: Platform.name,
                        notification_sound: selectedSound
                    ),
                    authenticated: true,
                    remoteSignOutOn401: false,
                    sessionToken: account.sessionToken
                )
            } catch RequestError.server(statusCode: 401, _) {
                removeSavedAccount(withSessionToken: account.sessionToken)
            } catch {
            }
        }
    }

    func saveSelectedSound() async {
        saveSelectedSoundPreference()
        for account in savedAccounts where !isActiveAccount(account) {
            let _: DeviceRegistrationResponse? = try? await sendRequest(
                path: "/devices/sound",
                method: "POST",
                body: DeviceSoundRequest(
                    device_id: deviceID,
                    notification_sound: selectedSound
                ),
                authenticated: true,
                remoteSignOutOn401: false,
                sessionToken: account.sessionToken
            )
        }
        guard isAuthenticated else {
            return
        }
        guard !emailVerificationRequired else {
            return
        }
        await runRequest {
            let _: DeviceRegistrationResponse = try await self.sendRequest(
                path: "/devices/sound",
                method: "POST",
                body: DeviceSoundRequest(
                    device_id: self.deviceID,
                    notification_sound: self.selectedSound
                ),
                authenticated: true
            )
        }
    }

    func previewSoundSelection() {
        audioPlayer?.stop()
        audioPlayer = nil

        switch selectedSound {
        case "__none__":
            return
        case "default":
            return
        default:
            playImportedSound(named: selectedSound)
        }
    }

    /// Plays an imported sound.
    private func playImportedSound(named name: String) {
        audioPlayer?.stop()
        audioPlayer = nil
        let url = SoundLibrary.soundsDirectory().appending(path: name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        do {
            try Platform.prepareToPlay()
            let player = try AVAudioPlayer(contentsOf: url)
            player.prepareToPlay()
            player.play()
            audioPlayer = player
        } catch {
        }
    }

    func fetchNotifications() async {
        guard isAuthenticated else {
            return
        }
        guard !emailVerificationRequired else {
            return
        }
        await runRequest {
            let response: NotificationsResponse = try await self.sendRequestWithoutBody(
                path: "/notifications",
                method: "GET",
                authenticated: true
            )
            self.notifications = response.notifications.map { notification in
                var notification = notification
                if self.openedEmailIDs.contains(notification.notification_id) {
                    notification.seen = true
                }
                return notification
            }
            self.newNotificationIDs.formUnion(self.notifications.filter { !$0.seen }.map(\.notification_id))
        }
    }

    func deleteNotification(notificationID: String) async {
        guard isAuthenticated else {
            return
        }
        guard !emailVerificationRequired else {
            return
        }
        await runRequest {
            let _: EmptyResponse = try await self.sendRequestWithoutBody(
                path: "/notifications/\(notificationID)",
                method: "DELETE",
                authenticated: true
            )
            self.notifications.removeAll { $0.notification_id == notificationID }
        }
    }

    func clearNotifications() async {
        guard isAuthenticated else {
            return
        }
        guard !emailVerificationRequired else {
            return
        }
        await runRequest {
            let _: ClearNotificationsResponse = try await self.sendRequestWithoutBody(
                path: "/notifications",
                method: "DELETE",
                authenticated: true
            )
            self.notifications = []
        }
    }

    func loadAccountDevices() async throws -> [AccountDevice] {
        let response: AccountDevicesResponse = try await sendRequestWithoutBody(
            path: "/devices",
            method: "GET",
            authenticated: true
        )
        return response.devices
    }

    func signOutManagedDevice(deviceID: String) async throws {
        let _: SignOutDevicesResponse = try await sendRequestWithoutBody(
            path: "/devices/\(deviceID)/sign-out",
            method: "POST",
            authenticated: true
        )
        if deviceID == self.deviceID {
            handleRemoteSignOut()
        }
    }

    func signOutOtherManagedDevices() async throws {
        let _: SignOutDevicesResponse = try await sendRequestWithoutBody(
            path: "/devices/sign-out-other",
            method: "POST",
            authenticated: true
        )
    }

    func loadAPIKeys() async throws -> [ManagedAPIKey] {
        let response: APIKeysResponse = try await sendRequestWithoutBody(
            path: "/api-keys",
            method: "GET",
            authenticated: true
        )
        return response.api_keys
    }

    func createManagedAPIKey(label: String) async throws -> ManagedAPIKey {
        let response: CreateAPIKeyResponse = try await sendRequest(
            path: "/api-keys/create",
            method: "POST",
            body: CreateAPIKeyRequest(label: label)
        , authenticated: true)
        return response.api_key
    }

    func deleteManagedAPIKey(keyID: String) async throws {
        let _: DeleteAPIKeysResponse = try await sendRequest(
            path: "/api-keys/delete",
            method: "POST",
            body: DeleteAPIKeyRequest(key_id: keyID),
            authenticated: true
        )
    }

    func deleteAllManagedAPIKeys() async throws {
        let _: DeleteAPIKeysResponse = try await sendRequestWithoutBody(
            path: "/api-keys/delete-all",
            method: "POST",
            authenticated: true
        )
    }

    func changeAccountEmail(to newEmail: String, password: String) async throws {
        let response: AuthMeResponse = try await sendRequest(
            path: "/account/change-email",
            method: "POST",
            body: ChangeEmailRequest(new_email: newEmail, password: password),
            authenticated: true,
            remoteSignOutOn401: false
        )
        applyAccount(response.account)
        emailVerificationRequired = !response.account.email_verified
        notifications = []
        saveSettings()
        resetNavigationHierarchy()
    }

    func changeAccountPassword(currentPassword: String, newPassword: String) async throws {
        let _: PasswordChangedResponse = try await sendRequest(
            path: "/account/change-password",
            method: "POST",
            body: ChangePasswordRequest(current_password: currentPassword, new_password: newPassword),
            authenticated: true,
            remoteSignOutOn401: false
        )
        handleRemoteSignOut()
    }

    func deleteAccount(password: String) async throws {
        isDeletingAccountLocally = true
        do {
            let _: EmptyResponse = try await sendRequest(
                path: "/account/delete",
                method: "POST",
                body: DeleteAccountRequest(password: password),
                authenticated: true,
                remoteSignOutOn401: false
            )
            forgetLocalAccountData()
        } catch {
            if !isDeletingAccountLocally, sessionToken.isEmpty, email.isEmpty {
                return
            }
            isDeletingAccountLocally = false
            throw error
        }
    }

    func reloadImportedSounds() {
        if let sharedSelectedSound = Self.sharedDefaults.string(forKey: "selectedSound") {
            selectedSound = sharedSelectedSound
        }
        let directory = SoundLibrary.soundsDirectory()
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        importedSounds = urls
            .filter { $0.hasDirectoryPath == false }
            .map(\.lastPathComponent)
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        if selectedSound != "__none__" && selectedSound != "default" && !importedSounds.contains(selectedSound) {
            selectedSound = "default"
        }
    }

    /// Adds a sound (converted to CAF if iPhone can't play it as it is);
    /// false if it's longer than 30 seconds or not audio iOS can read.
    func importSound(from url: URL) async throws -> Bool {
        do {
            _ = try await SoundLibrary.importSound(from: url)
        } catch is SoundLibrary.ImportError {
            return false
        }
        reloadImportedSounds()
        return true
    }

    func importSounds(from urls: [URL]) async -> Bool {
        var didImportAtLeastOne = false
        for url in urls {
            do {
                let didImport = try await importSound(from: url)
                didImportAtLeastOne = didImportAtLeastOne || didImport
            } catch {
            }
        }
        return didImportAtLeastOne
    }

    func deleteImportedSound(named name: String) {
        let fileManager = FileManager.default
        let url = SoundLibrary.soundsDirectory().appending(path: name)
        if fileManager.fileExists(atPath: url.path) {
            try? fileManager.removeItem(at: url)
        }
        if selectedSound == name {
            selectedSound = "default"
            saveSelectedSoundPreference()
            if isAuthenticated {
                Task {
                    await saveSelectedSound()
                }
            }
        }
        reloadImportedSounds()
    }

    func deleteAllImportedSounds() {
        let fileManager = FileManager.default
        for name in importedSounds {
            let url = SoundLibrary.soundsDirectory().appending(path: name)
            if fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
        }
        selectedSound = "default"
        saveSelectedSoundPreference()
        reloadImportedSounds()
        if isAuthenticated {
            Task {
                await saveSelectedSound()
            }
        }
    }

    func soundOptions() -> [SoundOption] {
        var options = [
            SoundOption(id: "__none__", title: "No Sound"),
            SoundOption(id: "default", title: "System Default"),
        ]
        options.append(contentsOf: importedSounds.map { sound in
            SoundOption(
                id: sound,
                title: URL(fileURLWithPath: sound).deletingPathExtension().lastPathComponent
            )
        })
        return options
    }

    func selectedSoundTitle() -> String {
        soundOptions().first(where: { $0.id == selectedSound })?.title ?? "System Default"
    }

    func pendingSoundImports() -> [PendingSoundImport] {
        let directory = ensurePendingSoundsDirectory()
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.hasDirectoryPath == false }
            .map { PendingSoundImport(url: $0) }
            .sorted { $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending }
    }

    func addPendingSoundImports(selectSingleImportedSound: Bool) async {
        let pendingSounds = pendingSoundImports()
        guard !pendingSounds.isEmpty else {
            return
        }

        let destinationDirectory = SoundLibrary.soundsDirectory()
        let fileManager = FileManager.default
        var importedFileNames: [String] = []

        for pendingSound in pendingSounds {
            let destinationURL = destinationDirectory.appending(path: pendingSound.fileName)
            do {
                if fileManager.fileExists(atPath: destinationURL.path) {
                    try fileManager.removeItem(at: destinationURL)
                }
                try fileManager.copyItem(at: pendingSound.url, to: destinationURL)
                importedFileNames.append(pendingSound.fileName)
            } catch {
            }
        }

        clearPendingSoundImports()
        reloadImportedSounds()

        if selectSingleImportedSound, importedFileNames.count == 1 {
            selectedSound = importedFileNames[0]
            await saveSelectedSound()
        }
    }

    func clearPendingSoundImports() {
        let directory = ensurePendingSoundsDirectory()
        try? FileManager.default.removeItem(at: directory)
        Self.sharedDefaults.set(false, forKey: "pendingOpenAddSounds")
    }

    func consumePendingOpenAddSounds() -> Bool {
        let shouldOpen = Self.sharedDefaults.bool(forKey: "pendingOpenAddSounds")
        Self.sharedDefaults.set(false, forKey: "pendingOpenAddSounds")
        return shouldOpen
    }

    func consumePendingSelectedSoundSync() -> Bool {
        let shouldSync = Self.sharedDefaults.bool(forKey: "pendingSelectedSoundSync")
        Self.sharedDefaults.set(false, forKey: "pendingSelectedSoundSync")
        return shouldSync
    }

    func consumePendingOpenSounds() -> Bool {
        let shouldOpen = Self.sharedDefaults.bool(forKey: "pendingOpenSounds")
        Self.sharedDefaults.set(false, forKey: "pendingOpenSounds")
        return shouldOpen
    }

    private func completeSignedInSetup() async {
        await ensurePushSetup()
        await registerCurrentDevice()
        if !emailVerificationRequired {
            await fetchNotifications()
        }
        await registerOtherSavedAccountDevices()
    }

    private func checkServerHealth() async -> Bool {
        do {
            let _: HealthResponse = try await sendRequestWithoutBody(
                path: "/health",
                method: "GET"
            )
            return true
        } catch {
            return false
        }
    }

    /// Opens a live connection to the server's event stream (GET /events) for
    /// every signed-in account while the app is active, so changes made
    /// anywhere show up at once. Nothing is polled; a dropped connection leads
    /// to one health check.
    func startLiveUpdates() {
        liveUpdatesWanted = true
        syncEventStreams()
    }

    func stopLiveUpdates() {
        liveUpdatesWanted = false
        for task in eventStreamTasks.values {
            task.cancel()
        }
        eventStreamTasks.removeAll()
    }

    private func syncEventStreams() {
        var tokens = Set(savedAccounts.map(\.sessionToken))
        if isAuthenticated, !sessionToken.isEmpty {
            tokens.insert(sessionToken)
        }
        for (token, task) in eventStreamTasks where !tokens.contains(token) {
            task.cancel()
            eventStreamTasks[token] = nil
        }
        for token in tokens where eventStreamTasks[token] == nil {
            eventStreamTasks[token] = Task { [weak self] in
                await self?.runEventStream(token: token)
            }
        }
    }

    /// One account's stream: reconnects by itself, and hands each event to
    /// handleStreamEvent. A "ready" after a reconnect carries "reconnected".
    private func runEventStream(token: String) async {
        let configuration = URLSessionConfiguration.default
        // The server sends a keep-alive every 20 seconds.
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var failures = 0
        var connectedBefore = false
        while !Task.isCancelled {
            guard let baseURL = URL(string: serverURL) else { return }
            var request = URLRequest(url: baseURL.appending(path: "events"))
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            do {
                let (bytes, response) = try await session.bytes(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 {
                    await handleStreamEvent(token: token, name: "unauthorized", data: [:])
                    return
                }
                guard status == 200 else {
                    throw URLError(.badServerResponse)
                }
                failures = 0
                var eventName: String?
                // The server always sends "event:" then "data:" for each event.
                for try await line in bytes.lines {
                    if line.hasPrefix("event:") {
                        eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    } else if line.hasPrefix("data:"), let name = eventName {
                        eventName = nil
                        let text = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        var data = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
                        if name == "ready" {
                            data["reconnected"] = connectedBefore
                            connectedBefore = true
                        }
                        await handleStreamEvent(token: token, name: name, data: data)
                        if name == "signed_out" || name == "account_deleted" {
                            return
                        }
                    }
                }
            } catch {
                if Task.isCancelled { return }
            }
            if Task.isCancelled { return }
            failures += 1
            await handleStreamEvent(token: token, name: "disconnected", data: ["failures": failures])
            try? await Task.sleep(for: .seconds(min(30, 1 << min(failures - 1, 5))))
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from object: Any?) -> T? {
        guard let object, JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func handleStreamEvent(token: String, name: String, data: [String: Any]) async {
        let isActive = isAuthenticated && token == sessionToken
        switch name {
        case "ready", "account_updated":
            guard let account = decode(AccountResponse.self, from: data["account"]) else { return }
            guard isActive else {
                updateSavedAccount(token: token, account: account)
                return
            }
            let wasVerificationRequired = emailVerificationRequired
            applyAccount(account)
            emailVerificationRequired = !account.email_verified
            saveSettings()
            if emailVerificationRequired, !wasVerificationRequired {
                notifications = []
                resetNavigationHierarchy()
            } else if !emailVerificationRequired, wasVerificationRequired || (data["reconnected"] as? Bool ?? false) {
                // Newly verified, or back after a dropped connection: catch up.
                await fetchNotifications()
                devicesRefreshToken = UUID()
                apiKeysRefreshToken = UUID()
            }
        case "notification":
            guard let notification = decode(AccountNotification.self, from: data["notification"]) else { return }
            if isActive, !notifications.contains(where: { $0.notification_id == notification.notification_id }) {
                notifications.insert(notification, at: 0)
                if !notification.seen {
                    newNotificationIDs.insert(notification.notification_id)
                }
            }
            let owner = savedAccounts.first { $0.sessionToken == token }?.accountID ?? accountID
            announceNotification(
                accountID: owner,
                notificationID: notification.notification_id,
                title: notification.displayTitle,
                message: notification.message,
                email: notification.isEmailNotification,
                priority: notification.priority ?? 0
            )
        case "notification_deleted":
            if isActive, let id = data["notification_id"] as? String {
                notifications.removeAll { $0.notification_id == id }
            }
        case "notifications_cleared":
            if isActive {
                notifications = []
            }
        case "notifications_seen":
            if isActive, let ids = data["notification_ids"] as? [String] {
                for index in notifications.indices where ids.contains(notifications[index].notification_id) {
                    notifications[index].seen = true
                }
            }
        case "devices_updated":
            if isActive { devicesRefreshToken = UUID() }
        case "api_keys_updated":
            if isActive { apiKeysRefreshToken = UUID() }
        case "resync":
            if isActive {
                await fetchNotifications()
                devicesRefreshToken = UUID()
                apiKeysRefreshToken = UUID()
            }
        case "signed_out", "account_deleted", "unauthorized":
            // The stream has ended itself; just forget it.
            eventStreamTasks[token] = nil
            if isActive {
                handleRemoteSignOut()
            } else {
                removeSavedAccount(withSessionToken: token)
            }
        case "disconnected":
            guard isActive, (data["failures"] as? Int) == 1, hasInternetConnection else { return }
            if !(await checkServerHealth()) {
                resetNavigationHierarchy()
                accountVerificationFailed = true
                stopLiveUpdates()
            }
        default:
            break
        }
    }

    /// The notification list is on screen: once it has been for a moment,
    /// unread notifications are marked seen everywhere, and the app badge is
    /// set to what's still unread on this device (all its accounts). They
    /// stay marked "New" here until the app is left. With `syncBadge`, the
    /// server is asked even when nothing here is unread, to correct the badge.
    func scheduleMarkSeen(syncBadge: Bool = false) {
        markSeenTask?.cancel()
        markSeenTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled else { return }
            guard Platform.isActive, isAuthenticated, !emailVerificationRequired else { return }
            guard syncBadge || notifications.contains(where: { !$0.seen }) else { return }
            guard let response: MarkSeenResponse = try? await sendRequest(
                path: "/notifications/mark-seen",
                method: "POST",
                body: MarkSeenRequest(),
                authenticated: true
            ) else {
                return
            }
            for index in notifications.indices {
                notifications[index].seen = true
            }
            if let badge = response.badge {
                try? await UNUserNotificationCenter.current().setBadgeCount(badge)
            }
        }
    }

    /// An email was opened: it counts as seen straight away, here and
    /// everywhere else, and loses its "New" marker.
    func markEmailSeen(_ notificationID: String) {
        openedEmailIDs.insert(notificationID)
        newNotificationIDs.remove(notificationID)
        guard let index = notifications.firstIndex(where: { $0.notification_id == notificationID }), !notifications[index].seen else {
            return
        }
        notifications[index].seen = true
        Task {
            guard let response: MarkSeenResponse = try? await sendRequest(
                path: "/notifications/mark-seen",
                method: "POST",
                body: MarkSeenRequest(notification_ids: [notificationID]),
                authenticated: true
            ) else {
                return
            }
            if let badge = response.badge {
                try? await UNUserNotificationCenter.current().setBadgeCount(badge)
            }
        }
    }

    /// The list left the screen (an email opened over it, say): nothing more counts as seen.
    func cancelMarkSeen() {
        markSeenTask?.cancel()
    }

    /// Leaving the app: next time, only notifications that are new by then are marked.
    func forgetNewMarkers() {
        markSeenTask?.cancel()
        newNotificationIDs = []
        openedEmailIDs = []
    }

    /// Another signed-in account's email or display name changed.
    private func updateSavedAccount(token: String, account: AccountResponse) {
        guard let index = savedAccounts.firstIndex(where: { $0.sessionToken == token }) else { return }
        let updated = SavedAccount(
            accountID: account.account_id,
            email: account.email,
            sessionToken: token,
            displayName: account.display_name ?? ""
        )
        guard updated != savedAccounts[index] else { return }
        savedAccounts[index] = updated
        persistSavedAccounts()
    }

    /// A push that arrived while the app is in front: announced instead of shown.
    func announcePush(userInfo: [AnyHashable: Any]) {
        guard
            let aps = userInfo["aps"] as? [String: Any],
            let alert = aps["alert"] as? [String: Any]
        else {
            return
        }
        let payload = userInfo["mg_notify"] as? [String: Any]
        let title = alert["title"] as? String ?? ""
        let body = alert["body"] as? String ?? ""
        let email = payload?["email"] as? Bool ?? false
        let displayTitle = decode(
            AccountNotification.self,
            from: ["notification_id": "", "title": title, "message": body, "created_at": "", "email": email]
        )?.displayTitle ?? title
        announceNotification(
            accountID: payload?["account_id"] as? String ?? accountID,
            notificationID: payload?["notification_id"] as? String,
            title: displayTitle,
            message: body,
            email: email,
            priority: (payload?["priority"] as? NSNumber)?.intValue ?? 0
        )
    }

    /// While the app is open, a new notification is spoken ("New notification
    /// in <account>: <title>, <message>", naming the account only when several
    /// are signed in) and its sound played, instead of showing a banner. Each
    /// one is announced once, however it arrived.
    private func announceNotification(accountID ownerID: String, notificationID: String?, title: String, message: String, email: Bool, priority: Int = 0) {
        guard Platform.isActive else { return }
        // A test from the Critical Alerts screen shows as a real banner instead.
        guard !isPendingTest(title: title) else { return }
        // Lowest goes into the list silently.
        guard priority > -2 else { return }
        if let notificationID, !notificationID.isEmpty {
            guard !announcedNotificationIDs.contains(notificationID) else { return }
            announcedNotificationIDs.append(notificationID)
            if announcedNotificationIDs.count > 200 {
                announcedNotificationIDs.removeFirst()
            }
        }
        let place = savedAccounts.count > 1
            ? " in " + (savedAccounts.first { $0.accountID == ownerID }?.name ?? accountName)
            : ""
        let kind = priority == 2 ? "Critical notification" : priority == 1 ? "Time-sensitive notification" : "New notification"
        let text = "\(kind)\(place): \(title), \(email ? "email" : message)"
        Self.logger.debug("Announcing: \(text, privacy: .private)")
        Platform.announce(text, queued: true)
        // Low is quiet; critical's own sound is played by iOS (see willPresent).
        if priority >= 0 && !(priority == 2 && criticalAlerts) {
            playNotificationSound()
        }
    }

    /// The chosen sound for a notification arriving while the app is open.
    func playNotificationSound() {
        play(sound: selectedSound)
    }

    func play(sound: String) {
        switch sound {
        case "__none__":
            return
        case "default":
            Platform.playDefaultSound()
        default:
            playImportedSound(named: sound)
        }
    }

    private func ensurePushSetup() async {
        #if DEBUG
        // Automated testing in the simulator, which can't answer the permission prompt.
        if ProcessInfo.processInfo.arguments.contains("-MGNotifySkipNotificationPrompt") {
            refreshPermissionStatus()
            return
        }
        #endif
        let status = await notificationAuthorizationStatus()
        switch status {
        case .notDetermined:
            let granted = await requestAuthorization()
            refreshPermissionStatus()
            if granted {
                Platform.registerForPushes()
            }
        case .authorized, .provisional, .ephemeral:
            Platform.registerForPushes()
        case .denied:
            refreshPermissionStatus()
        @unknown default:
            refreshPermissionStatus()
        }
    }

    private func notificationAuthorizationStatus() async -> UNAuthorizationStatus {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                continuation.resume(returning: settings.authorizationStatus)
            }
        }
    }

    private func requestAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
                continuation.resume(returning: granted)
            }
        }
    }

    private func ensurePendingSoundsDirectory() -> URL {
        let fileManager = FileManager.default
        let pendingSoundsDirectory = SoundLibrary.libraryDirectory().appending(path: "PendingSoundImports", directoryHint: .isDirectory)
        if !fileManager.fileExists(atPath: pendingSoundsDirectory.path) {
            try? fileManager.createDirectory(at: pendingSoundsDirectory, withIntermediateDirectories: true)
        }
        return pendingSoundsDirectory
    }

    private func migrateSoundStorageIfNeeded() {
        #if os(iOS)
        let defaults = UserDefaults.standard
        if Self.sharedDefaults.string(forKey: "selectedSound") == nil,
           let standardSelectedSound = defaults.string(forKey: "selectedSound") {
            Self.sharedDefaults.set(standardSelectedSound, forKey: "selectedSound")
        }

        let fileManager = FileManager.default
        guard let sharedLibraryDirectory = fileManager
            .containerURL(forSecurityApplicationGroupIdentifier: SoundLibrary.appGroupIdentifier)?
            .appending(path: "Library", directoryHint: .isDirectory)
        else {
            return
        }

        let legacySoundsDirectory = fileManager.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appending(path: "Sounds", directoryHint: .isDirectory)
        let sharedSoundsDirectory = sharedLibraryDirectory.appending(path: "Sounds", directoryHint: .isDirectory)
        guard let legacySoundURLs = try? fileManager.contentsOfDirectory(at: legacySoundsDirectory, includingPropertiesForKeys: nil) else {
            return
        }

        // Sounds used to live in the app's own Library/Sounds. They're copied
        // across only when the shared folder doesn't exist yet (the first
        // launch after moving); after that the old folder holds only stale
        // copies, and copying "missing" ones would bring back deleted sounds.
        // So it's removed once its sounds are safe in the shared folder.
        var copyFailed = false
        if !fileManager.fileExists(atPath: sharedSoundsDirectory.path) {
            try? fileManager.createDirectory(at: sharedSoundsDirectory, withIntermediateDirectories: true)
            for legacySoundURL in legacySoundURLs where !legacySoundURL.hasDirectoryPath {
                let destinationURL = sharedSoundsDirectory.appending(path: legacySoundURL.lastPathComponent)
                do {
                    try fileManager.copyItem(at: legacySoundURL, to: destinationURL)
                } catch {
                    copyFailed = true
                }
            }
        }
        if !copyFailed {
            try? fileManager.removeItem(at: legacySoundsDirectory)
        }
        #endif
    }

    private func saveSelectedSoundPreference() {
        Self.sharedDefaults.set(selectedSound, forKey: "selectedSound")
        UserDefaults.standard.set(selectedSound, forKey: "selectedSound")
    }

    private func saveSettings() {
        let defaults = UserDefaults.standard
        defaults.set(email, forKey: "email")
        defaults.set(sessionToken, forKey: "sessionToken")
        defaults.set(accountID, forKey: "accountID")
        defaults.set(displayName, forKey: "displayName")
        upsertActiveSavedAccount()
        saveSelectedSoundPreference()
    }

    private static func loadSavedAccounts() -> [SavedAccount] {
        guard let data = UserDefaults.standard.data(forKey: "savedAccounts") else {
            return []
        }
        return (try? JSONDecoder().decode([SavedAccount].self, from: data)) ?? []
    }

    private func persistSavedAccounts() {
        if let data = try? JSONEncoder().encode(savedAccounts) {
            UserDefaults.standard.set(data, forKey: "savedAccounts")
        }
        if liveUpdatesWanted {
            syncEventStreams()
        }
    }

    private func upsertActiveSavedAccount() {
        guard !sessionToken.isEmpty, !email.isEmpty else {
            return
        }
        let account = SavedAccount(accountID: accountID, email: email, sessionToken: sessionToken, displayName: displayName)
        if let index = savedAccounts.firstIndex(where: {
            $0.sessionToken == sessionToken || (!accountID.isEmpty && $0.accountID == accountID)
        }) {
            savedAccounts[index] = account
        } else {
            savedAccounts.append(account)
        }
        persistSavedAccounts()
    }

    private func removeSavedAccount(withSessionToken token: String) {
        guard !token.isEmpty else {
            return
        }
        savedAccounts.removeAll { $0.sessionToken == token }
        persistSavedAccounts()
    }

    private func runRequest(action: @escaping () async throws -> Void) async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await action()
        } catch {
        }
    }

    private func sendRequest<RequestBody: Encodable, ResponseBody: Decodable>(
        path: String,
        method: String,
        body: RequestBody,
        authenticated: Bool = false,
        remoteSignOutOn401: Bool = true,
        sessionToken overrideSessionToken: String? = nil
    ) async throws -> ResponseBody {
        var request = try makeRequest(
            path: path,
            method: method,
            authenticated: authenticated,
            sessionToken: overrideSessionToken
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        return try decodeResponse(
            data: data,
            response: response,
            remoteSignOutOn401: remoteSignOutOn401,
            appliesToActiveAccount: overrideSessionToken == nil
        )
    }

    private func sendRequestWithoutBody<ResponseBody: Decodable>(
        path: String,
        method: String,
        authenticated: Bool = false,
        remoteSignOutOn401: Bool = true,
        sessionToken overrideSessionToken: String? = nil
    ) async throws -> ResponseBody {
        let request = try makeRequest(
            path: path,
            method: method,
            authenticated: authenticated,
            sessionToken: overrideSessionToken
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        return try decodeResponse(
            data: data,
            response: response,
            remoteSignOutOn401: remoteSignOutOn401,
            appliesToActiveAccount: overrideSessionToken == nil
        )
    }

    private func makeRequest(
        path: String,
        method: String,
        authenticated: Bool,
        sessionToken overrideSessionToken: String? = nil
    ) throws -> URLRequest {
        guard let baseURL = URL(string: serverURL) else {
            throw RequestError.invalidURL
        }
        let url = baseURL.appending(path: path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        var request = URLRequest(url: url)
        request.httpMethod = method
        if authenticated {
            let token = overrideSessionToken ?? sessionToken
            guard !token.isEmpty else {
                throw RequestError.missingSession
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func decodeResponse<ResponseBody: Decodable>(
        data: Data,
        response: URLResponse,
        remoteSignOutOn401: Bool,
        appliesToActiveAccount: Bool = true
    ) throws -> ResponseBody {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw RequestError.invalidResponse
        }
        guard (200 ... 299).contains(httpResponse.statusCode) else {
            let serverError = try? JSONDecoder().decode(ServerErrorResponse.self, from: data)
            let detailText = serverError?.detailText ?? "Unknown server error"
            guard appliesToActiveAccount else {
                throw RequestError.server(statusCode: httpResponse.statusCode, detail: detailText)
            }
            if httpResponse.statusCode == 401, remoteSignOutOn401, !sessionToken.isEmpty {
                handleRemoteSignOut()
            } else if httpResponse.statusCode == 403, detailText == "Email verification is required" {
                emailVerificationRequired = true
                accountVerificationFailed = false
                remoteSignOutNotice = false
                notifications = []
                verificationMessage = ""
                resetNavigationHierarchy()
            }
            throw RequestError.server(statusCode: httpResponse.statusCode, detail: detailText)
        }
        return try JSONDecoder().decode(ResponseBody.self, from: data)
    }

    private func pushEvent(from userInfo: [AnyHashable: Any]) -> MGNotifyPushEvent? {
        guard
            let payload = userInfo["mg_notify"] as? [String: Any],
            let rawEvent = payload["event"] as? String
        else {
            return nil
        }
        return MGNotifyPushEvent(rawValue: rawEvent)
    }

    private func pushAccountID(from userInfo: [AnyHashable: Any]) -> String? {
        guard
            let payload = userInfo["mg_notify"] as? [String: Any],
            let accountID = payload["account_id"] as? String,
            !accountID.isEmpty
        else {
            return nil
        }
        return accountID
    }

    private func receiveNotificationForOtherAccount(
        accountID otherAccountID: String,
        userInfo: [AnyHashable: Any],
        openedByUser: Bool
    ) async -> PushHandlingResult {
        let otherAccount = savedAccounts.first { $0.accountID == otherAccountID }
        if let event = pushEvent(from: userInfo) {
            if let otherAccount, event == .signedOut || event == .accountDeleted {
                removeSavedAccount(withSessionToken: otherAccount.sessionToken)
            }
            return .remoteEvent
        }
        guard openedByUser, let otherAccount else {
            return .ignored
        }
        await switchToAccount(otherAccount)
        return .refreshed
    }

    private func handlePushEvent(_ event: MGNotifyPushEvent) {
        switch event {
        case .signedOut, .accountDeleted:
            handleRemoteSignOut()
        case .devicesUpdated:
            devicesRefreshToken = UUID()
        case .apiKeysUpdated:
            apiKeysRefreshToken = UUID()
        case .notificationsUpdated:
            notificationsRefreshToken = UUID()
        case .emailVerified, .emailVerificationRequired:
            Task {
                await verifyStoredSession(showLoadingState: false)
            }
        }
    }

    private func resetNavigationHierarchy() {
        navigationResetToken = UUID()
    }

    private func startNetworkMonitoring() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let hasInternetConnection = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.hasInternetConnection = hasInternetConnection
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }
}

struct SavedAccount: Codable, Identifiable, Hashable {
    let accountID: String
    let email: String
    let sessionToken: String
    /// Optional; empty when the account has none.
    var displayName: String = ""

    var id: String { sessionToken }

    /// What to call the account: its display name, or else its email.
    var name: String { displayName.isEmpty ? email : displayName }

    init(accountID: String, email: String, sessionToken: String, displayName: String = "") {
        self.accountID = accountID
        self.email = email
        self.sessionToken = sessionToken
        self.displayName = displayName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accountID = try container.decode(String.self, forKey: .accountID)
        email = try container.decode(String.self, forKey: .email)
        sessionToken = try container.decode(String.self, forKey: .sessionToken)
        // Saved before display names existed.
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? ""
    }
}

enum PushHandlingResult {
    case ignored
    case refreshed
    case remoteEvent
}

enum MGNotifyPushEvent: String {
    case signedOut = "signed_out"
    case accountDeleted = "account_deleted"
    case devicesUpdated = "devices_updated"
    case apiKeysUpdated = "api_keys_updated"
    case notificationsUpdated = "notifications_updated"
    case emailVerified = "email_verified"
    case emailVerificationRequired = "email_verification_required"
}
