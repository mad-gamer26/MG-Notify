import AudioToolbox
import AVFoundation
import Combine
import Network
import os
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import WebKit

struct ContentView: View {
    @StateObject private var model = MGNotifyModel.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isSearching) private var isSearching
    @FocusState private var isNotificationSearchFocused: Bool
    @State private var showingSettings = false
    @State private var showingSounds = false
    @State private var showingAddSounds = false
    @State private var copyTargetNotification: AccountNotification?
    @State private var selectedEmailNotification: AccountNotification?
    @State private var showingClearNotificationsConfirmation = false
    @State private var notificationSearchText = ""
    @State private var showPassword = false
    /// The app went to the background (not just covered by Control Center or
    /// a banner), so its live connections were closed and need reopening.
    @State private var wasInBackground = false

    var body: some View {
        NavigationStack {
            Group {
                if !model.hasInternetConnection {
                    offlineView
                } else if model.isVerifyingStoredSession {
                    ProgressView()
                } else if model.remoteSignOutNotice {
                    remoteSignOutView
                } else if model.accountVerificationFailed {
                    verificationFailedView
                } else if model.isAuthenticated, model.emailVerificationRequired {
                    emailVerificationRequiredView
                } else if model.isAuthenticated {
                    signedInView
                } else {
                    loginView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(backgroundGradient)
            .navigationTitle("MG Notify")
            .task {
                await model.performLaunchChecksIfNeeded()
                openAddSoundsIfPending()
                openSoundsIfPending()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    model.refreshPermissionStatus()
                    model.reloadImportedSounds()
                    openAddSoundsIfPending()
                    openSoundsIfPending()
                    // A sound shared to the share extension on its own became
                    // the notification sound; tell the server.
                    if model.consumePendingSelectedSoundSync() {
                        Task {
                            await model.saveSelectedSound()
                        }
                    }
                    // Back from the background: the connections were closed,
                    // so reopen them and catch up on what they'd have brought.
                    // Back from being briefly covered, they're still open.
                    if wasInBackground {
                        wasInBackground = false
                        Task {
                            await model.refreshServerAndSession()
                            model.devicesRefreshToken = UUID()
                            model.apiKeysRefreshToken = UUID()
                        }
                    }
                    if isNotificationListInView {
                        model.scheduleMarkSeen(syncBadge: true)
                    }
                } else if newPhase == .background {
                    wasInBackground = true
                    model.stopLiveUpdates()
                    model.forgetNewMarkers()
                }
            }
            .onChange(of: model.hasInternetConnection) { _, hasInternetConnection in
                if hasInternetConnection, scenePhase == .active {
                    Task {
                        await model.retryServerConnection()
                    }
                } else if !hasInternetConnection {
                    model.stopLiveUpdates()
                }
            }
            .navigationDestination(isPresented: $showingSettings) {
                SettingsView(model: model)
            }
            .navigationDestination(isPresented: $showingAddSounds) {
                AddSoundsView(model: model) {
                    showingAddSounds = false
                    showingSounds = true
                }
            }
            .navigationDestination(isPresented: $showingSounds) {
                SoundsView(model: model)
            }
        }
        .id(model.navigationResetToken)
        .onChange(of: model.navigationResetToken) { _, _ in
            showingSettings = false
            showingSounds = false
            showingAddSounds = false
            copyTargetNotification = nil
            selectedEmailNotification = nil
        }
        .onChange(of: model.isAuthenticated) { _, isAuthenticated in
            if isAuthenticated {
                showPassword = false
            }
        }
        .onChange(of: model.authErrorMessage) { _, message in
            announceBannerMessage(message)
        }
        .onChange(of: model.verificationMessage) { _, message in
            announceBannerMessage(message)
        }
        .onOpenURL { url in
            handleOpenURL(url)
        }
    }

    private var loginView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(model.isAddingAccount ? "Add Account" : "Welcome to MG Notify")
                    .font(.largeTitle.bold())
                    .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 14) {
                    Picker("Account", selection: $model.authScreenMode) {
                        ForEach(AuthScreenMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: model.authScreenMode) { _, _ in
                        model.authErrorMessage = ""
                    }
                    TextField("Email", text: $model.email)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    if model.authScreenMode != .forgotPassword {
                        if showPassword {
                            TextField("Password", text: $model.password)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder)
                        } else {
                            SecureField("Password", text: $model.password)
                                .textFieldStyle(.roundedBorder)
                        }
                        Toggle("Show Password", isOn: $showPassword)
                        if model.authScreenMode == .createAccount {
                            Text("Your password must be at least 8 characters.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !model.authErrorMessage.isEmpty {
                        Text(model.authErrorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    switch model.authScreenMode {
                    case .signIn:
                        actionButton(
                            "Sign In",
                            isEnabled: !model.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !model.password.isEmpty
                        ) {
                            Task {
                                await model.login()
                            }
                        }
                    case .createAccount:
                        actionButton(
                            "Create Account",
                            isEnabled: !model.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !model.password.isEmpty
                        ) {
                            Task {
                                await model.registerAccount()
                            }
                        }
                    case .forgotPassword:
                        actionButton(
                            "Send Reset Email",
                            isEnabled: !model.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ) {
                            Task {
                                await model.requestPasswordReset()
                            }
                        }
                    }
                }
                .padding(20)
                .background(cardBackground)
                if model.isAddingAccount {
                    Button("Cancel") {
                        Task {
                            await model.cancelAddingAccount()
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .disabled(model.isBusy)
                }
            }
            .padding(20)
        }
    }

    private var offlineView: some View {
        VStack(spacing: 18) {
            Text("An internet connection is required to use MG Notify. Please connect to the internet and try again.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(24)
    }

    private var signedInView: some View {
        List {
            if model.isNotificationPermissionDenied, !isNotificationsSearchActive {
                notificationPermissionBannerSection
            }

            if !isNotificationsSearchActive {
                Section {
                    Menu {
                        ForEach(model.savedAccounts) { account in
                            Button {
                                guard !model.isActiveAccount(account) else {
                                    return
                                }
                                Task {
                                    await model.switchToAccount(account)
                                }
                            } label: {
                                if model.isActiveAccount(account) {
                                    Label(account.name, systemImage: "checkmark")
                                } else {
                                    Text(account.name)
                                }
                                if !account.displayName.isEmpty {
                                    Text(account.email)
                                }
                            }
                        }
                        Divider()
                        Button {
                            model.startAddingAccount()
                        } label: {
                            Label("Add Account", systemImage: "plus")
                        }
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Account")
                                    .font(.title2.weight(.semibold))
                                Text(model.accountName)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Account")
                            .accessibilityValue(model.accountName)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .foregroundStyle(.primary)
                        .padding(.vertical, 4)
                    }
                    .accessibilityHint("Switch accounts or add another account")
                }
            }

            if model.notifications.isEmpty {
                Section {
                    Text("No notifications yet.")
                        .foregroundStyle(.secondary)
                }
            } else {
                if !isNotificationsSearchActive {
                    notificationCountSection
                }
                notificationListSection
            }
        }
        .scrollContentBackground(.hidden)
        .modifier(
            SearchBarModifier(
                isEnabled: !model.notifications.isEmpty,
                searchText: $notificationSearchText,
                isFocused: $isNotificationSearchFocused,
                prompt: "Search notifications"
            )
        )
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    showingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
            }

            if !model.notifications.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        showingClearNotificationsConfirmation = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("Delete All Notifications")
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $selectedEmailNotification) { notification in
            EmailNotificationDetailView(notification: notification)
                .onAppear { model.markEmailSeen(notification.notification_id) }
        }
        // A tapped email notification opens straight to the email, as soon
        // as it's in the list (after switching account or loading, if need be).
        .onAppear(perform: openTappedEmail)
        .onReceive(model.$emailNotificationToOpen) { _ in DispatchQueue.main.async(execute: openTappedEmail) }
        .onReceive(model.$notifications) { _ in DispatchQueue.main.async(execute: openTappedEmail) }
        .confirmationDialog(
            "Copy Notification",
            isPresented: Binding(
                get: { copyTargetNotification != nil },
                set: { isPresented in
                    if !isPresented {
                        copyTargetNotification = nil
                    }
                }
            ),
            titleVisibility: Visibility.visible
        ) {
            if let notification = copyTargetNotification {
                Button("Copy Rich Text") {
                    copyRichText(for: notification)
                }
                Button("Copy Plain Text") {
                    copyPlainText(for: notification)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Are you sure you wish to delete all your notifications?",
            isPresented: $showingClearNotificationsConfirmation,
            titleVisibility: Visibility.visible
        ) {
            Button("Delete All Notifications", role: .destructive) {
                Task {
                    await model.clearNotifications()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .task {
            await model.fetchNotifications()
        }
        .task(id: model.notificationsRefreshToken) {
            await model.fetchNotifications()
        }
        .onChange(of: model.notifications.count) { _, count in
            if count == 0 {
                notificationSearchText = ""
            }
        }
        // The list is on screen: what's unread here counts as seen.
        .onChange(of: model.notifications.filter { !$0.seen }.count, initial: true) { _, unread in
            if unread > 0, isNotificationListInView {
                model.scheduleMarkSeen()
            }
        }
        .onChange(of: isNotificationListInView) { _, inView in
            if inView {
                model.scheduleMarkSeen()
            } else {
                model.cancelMarkSeen()
            }
        }
    }

    private func openTappedEmail() {
        guard
            let id = model.emailNotificationToOpen,
            let notification = model.notifications.first(where: { $0.notification_id == id })
        else {
            return
        }
        model.emailNotificationToOpen = nil
        showingSettings = false
        showingSounds = false
        showingAddSounds = false
        copyTargetNotification = nil
        selectedEmailNotification = notification
    }

    /// The notification list is what's on screen (nothing pushed or presented over it).
    private var isNotificationListInView: Bool {
        model.isAuthenticated && !model.emailVerificationRequired && !showingSettings && !showingSounds
            && !showingAddSounds && selectedEmailNotification == nil
    }

    private var filteredNotifications: [AccountNotification] {
        let query = notificationSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return model.notifications
        }
        return model.notifications.filter { notification in
            notification.title.localizedCaseInsensitiveContains(query) ||
                notification.message.localizedCaseInsensitiveContains(query) ||
                notification.formattedDate.localizedCaseInsensitiveContains(query)
        }
    }

    private var notificationCountText: String {
        let count = model.notifications.count
        let noun = count == 1 ? "notification." : "notifications."
        return "You currently have \(count) \(noun)"
    }

    private var isNotificationsSearchActive: Bool {
        isSearching || isNotificationSearchFocused || !notificationSearchText.isEmpty
    }

    private var notificationPermissionBannerSection: some View {
        Section {
            HStack(alignment: .center, spacing: 12) {
                Text("You did not allow the notification permission, so you will not get push notifications. Go to Settings to enable.")
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                Button("Go to Settings") {
                    model.openNotificationSettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityHidden(true)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("You did not allow the notification permission, so you will not get push notifications. Go to Settings to enable.")
            .accessibilityAction(named: Text("Go to Settings")) {
                model.openNotificationSettings()
            }
        }
    }

    private var notificationCountSection: some View {
        Section {
            Text(notificationCountText)
                .foregroundStyle(.secondary)
        }
    }

    private var notificationListSection: some View {
        Group {
            if isNotificationsSearchActive {
                Section {
                    if filteredNotifications.isEmpty {
                        Text("No matching notifications.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredNotifications) { notification in
                            notificationRow(for: notification)
                        }
                    }
                }
            } else {
                Section("Notifications") {
                    if filteredNotifications.isEmpty {
                        Text("No matching notifications.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredNotifications) { notification in
                            notificationRow(for: notification)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func notificationRow(for notification: AccountNotification) -> some View {
        if notification.isEmailNotification {
            Button {
                selectedEmailNotification = notification
            } label: {
                NotificationRow(notification: notification, isNew: model.newNotificationIDs.contains(notification.notification_id))
            }
            .buttonStyle(.plain)
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                deleteNotificationButton(for: notification)
            }
        } else {
            NotificationRow(notification: notification, isNew: model.newNotificationIDs.contains(notification.notification_id))
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button {
                        copyTargetNotification = notification
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    deleteNotificationButton(for: notification)
                }
        }
    }

    private func deleteNotificationButton(for notification: AccountNotification) -> some View {
        Button(role: .destructive) {
            Task {
                await model.deleteNotification(notificationID: notification.notification_id)
            }
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    private func announceBannerMessage(_ message: String) {
        guard !message.isEmpty else {
            return
        }
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    private func handleOpenURL(_ url: URL) {
        guard url.scheme == "mgnotify" else {
            return
        }

        if url.host == "add-sounds" {
            openAddSoundsFromExternalImport()
        } else if url.host == "sounds" {
            openSoundsFromExternalImport()
        }
    }

    private func openAddSoundsIfPending() {
        guard model.consumePendingOpenAddSounds() else {
            return
        }
        openAddSoundsFromExternalImport()
    }

    private func openAddSoundsFromExternalImport() {
        showingSettings = false
        showingSounds = false
        showingAddSounds = false
        Task { @MainActor in
            await Task.yield()
            showingAddSounds = true
        }
    }

    private func openSoundsIfPending() {
        guard model.consumePendingOpenSounds() else {
            return
        }
        openSoundsFromExternalImport()
    }

    private func openSoundsFromExternalImport() {
        model.reloadImportedSounds()
        showingSettings = false
        showingSounds = false
        Task { @MainActor in
            await Task.yield()
            showingSounds = true
        }
        if model.consumePendingSelectedSoundSync() {
            Task {
                await model.saveSelectedSound()
            }
        }
    }

    private var emailVerificationRequiredView: some View {
        VStack(spacing: 20) {
            Text("Verify your email")
                .font(.title2.weight(.semibold))
            Text("You need to verify your email in order to use MG Notify.")
                .multilineTextAlignment(.center)
            Text("Check the inbox for \(model.email) and follow the verification link.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if !model.verificationMessage.isEmpty {
                Text(model.verificationMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if !model.authErrorMessage.isEmpty {
                Text(model.authErrorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            actionButton("Resend Verification Email") {
                Task {
                    await model.resendVerificationEmail()
                }
            }
            Button("Sign Out") {
                Task {
                    await model.logout()
                }
            }
            .buttonStyle(.plain)
        }
        .padding(24)
    }

    private func copyRichText(for notification: AccountNotification) {
        UIPasteboard.general.setItems([
            [
                UTType.html.identifier: notification.richHTMLForCopy,
                UTType.utf8PlainText.identifier: notification.plainTextForCopy,
            ],
        ])
        copyTargetNotification = nil
    }

    private func copyPlainText(for notification: AccountNotification) {
        UIPasteboard.general.string = notification.plainTextForCopy
        copyTargetNotification = nil
    }

    private var verificationFailedView: some View {
        VStack(spacing: 20) {
            Text("Server unreachable")
                .font(.title2.weight(.semibold))
            Text("MG Notify could not reach the server. Please try again.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            actionButton("Try Again") {
                Task {
                    await model.retryServerConnection()
                }
            }
        }
        .padding(24)
    }

    private var remoteSignOutView: some View {
        VStack(spacing: 20) {
            Text("You have been signed out.")
                .font(.title2.weight(.semibold))
            Text("Please log in again.")
                .foregroundStyle(.secondary)
            actionButton("OK") {
                model.forgetLocalAccountData()
            }
        }
        .padding(24)
    }

    private func headerCard(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.largeTitle.bold())
            Text(subtitle)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(cardBackground)
    }

    private var backgroundGradient: some View {
        LinearGradient(
            colors: [
                Color(red: 0.95, green: 0.97, blue: 0.99),
                Color(red: 0.88, green: 0.92, blue: 0.96),
                Color(red: 0.98, green: 0.94, blue: 0.90),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }

    private var cardBackground: some ShapeStyle {
        .regularMaterial
    }

    private func actionButton(_ title: String, isEnabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                if model.isBusy {
                    ProgressView()
                        .tint(.white)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .disabled(model.isBusy || !isEnabled)
    }
}

struct NotificationRow: View {
    let notification: AccountNotification
    /// Unread when this visit to the app began.
    var isNew = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(notification.displayTitle)
                    .font(.headline)
                if let level = notification.priorityName {
                    Text(level)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(notification.priority == 2 ? .red : .secondary)
                }
                if isNew {
                    Text("New")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.accentColor, in: Capsule())
                }
            }
            if !notification.isEmailNotification {
                Text(notification.renderedMessage)
                    .font(.body)
            }
            Text(notification.formattedDate)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .tint(.blue)
        .accessibilityElement(children: .combine)
        // Spelled out, so the priority is always read (right after the title).
        .accessibilityLabel(spokenText)
    }

    /// Title, priority, New, message (links kept), date.
    private var spokenText: Text {
        let before = [
            notification.displayTitle,
            notification.priorityName.map { $0 == "Time-Sensitive" ? "Time-sensitive" : $0 },
            isNew ? "New" : nil,
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        let message = notification.isEmailNotification ? Text("Email") : Text(notification.renderedMessage)
        return Text(before + ", ") + message + Text(", " + notification.formattedDate)
    }
}

struct EmailNotificationDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let notification: AccountNotification

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    EmailNotificationDetailRow(
                        label: "Sender Name",
                        value: notification.emailSenderName
                    )
                    EmailNotificationDetailRow(
                        label: "Sender Address",
                        value: notification.emailSenderAddress.isEmpty ? "Unknown" : notification.emailSenderAddress
                    )
                    EmailNotificationDetailRow(
                        label: "Subject",
                        value: notification.emailSubject
                    )
                    EmailNotificationDetailRow(
                        label: "Date",
                        value: notification.formattedDate
                    )
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding()

                Divider()

                EmailNotificationWebView(html: notification.emailDocument)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close")
                }

                ToolbarItem(placement: .principal) {
                    Text(notification.emailSubject)
                        .font(.headline)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                }
            }
        }
    }
}

private struct EmailNotificationDetailRow: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}

struct EmailNotificationWebView: UIViewRepresentable {
    let html: String

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        return webView
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        webView.loadHTMLString(html, baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard
                navigationAction.navigationType == .linkActivated,
                let url = navigationAction.request.url
            else {
                decisionHandler(.allow)
                return
            }

            UIApplication.shared.open(url)
            decisionHandler(.cancel)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: MGNotifyModel
    @State private var showingSignOutConfirmation = false

    var body: some View {
        List {
            Section {
                NavigationLink {
                    SoundsView(model: model)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Notification Sound")
                        Text(model.selectedSoundTitle())
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                NavigationLink {
                    CriticalAlertsView(model: model)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Critical Alerts")
                        Text(model.criticalAlerts ? "On" : "Off")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                NavigationLink {
                    AccountsView(model: model)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Accounts")
                        Text(model.accountName)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                NavigationLink("Account Settings") {
                    AccountSettingsView(model: model)
                }

                Button("Sign Out", role: .destructive) {
                    showingSignOutConfirmation = true
                }

                NavigationLink("About") {
                    AboutView()
                }
            }
        }
        .navigationTitle("Settings")
        .confirmationDialog(
            "Are you sure you wish to sign out?",
            isPresented: $showingSignOutConfirmation,
            titleVisibility: Visibility.visible
        ) {
            Button("Sign Out", role: .destructive) {
                Task {
                    await model.logout()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct AccountsView: View {
    @ObservedObject var model: MGNotifyModel
    @State private var accountPendingSignOut: SavedAccount?

    var body: some View {
        List {
            Section {
                ForEach(model.savedAccounts) { account in
                    Button {
                        guard !model.isActiveAccount(account) else {
                            return
                        }
                        Task {
                            await model.switchToAccount(account)
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.name)
                                    .foregroundStyle(.primary)
                                if !account.displayName.isEmpty {
                                    Text(account.email)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if model.isActiveAccount(account) {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                    .accessibilityAddTraits(model.isActiveAccount(account) ? .isSelected : [])
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            accountPendingSignOut = account
                        } label: {
                            Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                    .accessibilityAction(named: Text("Sign Out")) {
                        accountPendingSignOut = account
                    }
                }
            } footer: {
                Text("This device receives notifications for every account you are signed in to. Tap an account to switch to it.")
            }

            Section {
                Button {
                    model.startAddingAccount()
                } label: {
                    Label("Add Account", systemImage: "plus")
                }
            }
        }
        .navigationTitle("Accounts")
        .confirmationDialog(
            "Are you sure you wish to sign out of \(accountPendingSignOut?.email ?? "this account")?",
            isPresented: Binding(
                get: { accountPendingSignOut != nil },
                set: { isPresented in
                    if !isPresented {
                        accountPendingSignOut = nil
                    }
                }
            ),
            titleVisibility: Visibility.visible
        ) {
            if let account = accountPendingSignOut {
                Button("Sign Out", role: .destructive) {
                    Task {
                        await model.signOutSavedAccount(account)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct AboutView: View {
    @Environment(\.openURL) private var openURL

    private var appVersionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String

        switch (version, build) {
        case let (version?, build?) where !version.isEmpty && !build.isEmpty:
            return "Version \(version) Build \(build)"
        case let (version?, _) where !version.isEmpty:
            return "Version \(version) Build unavailable"
        case let (_, build?) where !build.isEmpty:
            return "Version unavailable Build \(build)"
        default:
            return "Version unavailable Build unavailable"
        }
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("MG Notify")
                        .font(.headline)
                    Text(appVersionText)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            Section {
                Button("Open Web Portal") {
                    if let portalURL = URL(string: "https://notify.mad-gamer.com") {
                        openURL(portalURL)
                    }
                }

                Button("Email Developer") {
                    if let emailURL = URL(string: "mailto:mattdovi@icloud.com") {
                        openURL(emailURL)
                    }
                }
            }
        }
        .navigationTitle("About")
    }
}

struct AccountSettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: MGNotifyModel
    @State private var devices: [AccountDevice] = []
    @State private var apiKeys: [ManagedAPIKey] = []
    @State private var apiKeyLabel = "Default"
    @State private var showingCreateAPIKeyPrompt = false
    @State private var newEmail = ""
    @State private var emailPassword = ""
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var deletePassword = ""
    @State private var errorMessage = ""
    @State private var isWorking = false
    @State private var showDevicesSection = false
    @State private var showAPIKeysSection = false
    @State private var showChangeEmailSection = false
    @State private var showDisplayNameSection = false
    @State private var displayNameText = ""
    @State private var showChangePasswordSection = false
    @State private var showDeleteAccountSection = false
    @State private var showEmailPassword = false
    @State private var showChangePasswordFields = false
    @State private var showDeletePassword = false
    @State private var showingSignOutOtherDevicesConfirmation = false
    @State private var showingDeleteAllAPIKeysConfirmation = false

    var body: some View {
        List {
            if !errorMessage.isEmpty {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                }
            }

            Section {
                DisclosureGroup("Devices", isExpanded: $showDevicesSection) {
                    if otherDevices.isEmpty {
                        Text("No other devices registered.")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Sign Out Other Devices", role: .destructive) {
                            showingSignOutOtherDevicesConfirmation = true
                        }

                        ForEach(otherDevices) { device in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(device.device_name)
                                    .font(.headline)
                                Text("\(device.platform) • \(device.last_ip_address)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text(device.formattedLastSeen)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    Task {
                                        await performAction {
                                            try await model.signOutManagedDevice(deviceID: device.device_id)
                                            devices = devices.filter { $0.device_id != device.device_id }
                                        }
                                    }
                                } label: {
                                    Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                                }
                            }
                        }
                    }
                }
            }

            Section {
                DisclosureGroup("API Keys", isExpanded: $showAPIKeysSection) {
                    Button("Create API Key") {
                        apiKeyLabel = "Default"
                        showingCreateAPIKeyPrompt = true
                    }

                    if apiKeys.isEmpty {
                        Text("No API keys yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Delete All API Keys", role: .destructive) {
                            showingDeleteAllAPIKeysConfirmation = true
                        }

                        ForEach(apiKeys) { apiKey in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(apiKey.label)
                                    .font(.headline)
                                Text(apiKey.api_key)
                                    .font(.footnote.monospaced())
                                    .textSelection(.enabled)
                            }
                            .accessibilityElement(children: .combine)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button {
                                    UIPasteboard.general.string = apiKey.api_key
                                } label: {
                                    Label("Copy", systemImage: "doc.on.doc")
                                }
                                Button(role: .destructive) {
                                    Task {
                                        await performAction {
                                            try await model.deleteManagedAPIKey(keyID: apiKey.key_id)
                                            apiKeys = apiKeys.filter { $0.key_id != apiKey.key_id }
                                        }
                                    }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }

            Section {
                DisclosureGroup("Display Name", isExpanded: $showDisplayNameSection) {
                    TextField("Display name (optional)", text: $displayNameText)
                        .textInputAutocapitalization(.words)
                        .onChange(of: displayNameText) { _, text in
                            if text.count > 60 {
                                displayNameText = String(text.prefix(60))
                            }
                        }
                    Text("Shown instead of your email in the account menu and in announcements.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Save Display Name") {
                        Task {
                            await performAction {
                                try await model.setDisplayName(displayNameText)
                            }
                        }
                    }
                    .disabled(displayNameText.trimmingCharacters(in: .whitespacesAndNewlines) == model.displayName)
                }
            }

            Section {
                DisclosureGroup("Change Email", isExpanded: $showChangeEmailSection) {
                    TextField("New email", text: $newEmail)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        .autocorrectionDisabled()
                    if showEmailPassword {
                        TextField("Current password", text: $emailPassword)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField("Current password", text: $emailPassword)
                    }
                    Toggle("Show Password", isOn: $showEmailPassword)
                    Button("Change Email") {
                        Task {
                            await performAction {
                                try await model.changeAccountEmail(to: newEmail, password: emailPassword)
                            }
                        }
                    }
                    .disabled(newEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || emailPassword.isEmpty)
                }
            }

            Section {
                DisclosureGroup("Change Password", isExpanded: $showChangePasswordSection) {
                    if showChangePasswordFields {
                        TextField("Current password", text: $currentPassword)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField("Current password", text: $currentPassword)
                    }
                    if showChangePasswordFields {
                        TextField("New password", text: $newPassword)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField("New password", text: $newPassword)
                    }
                    Toggle("Show Password", isOn: $showChangePasswordFields)
                    Button("Change Password") {
                        Task {
                            await performAction {
                                try await model.changeAccountPassword(currentPassword: currentPassword, newPassword: newPassword)
                            }
                        }
                    }
                    .disabled(currentPassword.isEmpty || newPassword.isEmpty)
                }
            }

            Section {
                DisclosureGroup("Delete Account", isExpanded: $showDeleteAccountSection) {
                    if showDeletePassword {
                        TextField("Confirm password", text: $deletePassword)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField("Confirm password", text: $deletePassword)
                    }
                    Toggle("Show Password", isOn: $showDeletePassword)
                    Button("Delete Account", role: .destructive) {
                        Task {
                            await performAction {
                                try await model.deleteAccount(password: deletePassword)
                            }
                        }
                    }
                    .disabled(deletePassword.isEmpty)
                }
            }
        }
        .navigationTitle("Account Settings")
        .onAppear {
            displayNameText = model.displayName
        }
        .alert("Create API Key", isPresented: $showingCreateAPIKeyPrompt) {
            TextField("Key label", text: $apiKeyLabel)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                Task {
                    await performAction {
                        let createdKey = try await model.createManagedAPIKey(
                            label: apiKeyLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Default" : apiKeyLabel
                        )
                        apiKeys.insert(createdKey, at: 0)
                    }
                }
            }
        } message: {
            Text("Enter a label for this API key.")
        }
        .confirmationDialog(
            "Are you sure you wish to sign out other devices?",
            isPresented: $showingSignOutOtherDevicesConfirmation,
            titleVisibility: Visibility.visible
        ) {
            Button("Sign Out Other Devices", role: .destructive) {
                Task {
                    await performAction {
                        try await model.signOutOtherManagedDevices()
                        devices = devices.filter { $0.device_id == model.deviceID }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Are you sure you wish to delete all API keys?",
            isPresented: $showingDeleteAllAPIKeysConfirmation,
            titleVisibility: Visibility.visible
        ) {
            Button("Delete All API Keys", role: .destructive) {
                Task {
                    await performAction {
                        try await model.deleteAllManagedAPIKeys()
                        apiKeys = []
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .task {
            await reloadData()
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else {
                return
            }
            await reloadData()
        }
        .task(id: model.devicesRefreshToken) {
            await reloadDevices()
        }
        .task(id: model.apiKeysRefreshToken) {
            await reloadAPIKeys()
        }
        .onChange(of: errorMessage) { _, message in
            guard !message.isEmpty else {
                return
            }
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }

    private func reloadData() async {
        guard !isWorking else {
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            async let loadedDevices = model.loadAccountDevices()
            async let loadedAPIKeys = model.loadAPIKeys()
            devices = try await loadedDevices
            apiKeys = try await loadedAPIKeys
            errorMessage = ""
        } catch {
            setErrorMessage(for: error)
        }
    }

    private func performAction(action: @escaping () async throws -> Void) async {
        guard !isWorking else {
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            try await action()
            errorMessage = ""
            if model.isAuthenticated, !model.emailVerificationRequired {
                devices = try await model.loadAccountDevices()
                apiKeys = try await model.loadAPIKeys()
            }
        } catch {
            setErrorMessage(for: error)
        }
    }

    private func reloadDevices() async {
        guard !isWorking else {
            return
        }
        guard model.isAuthenticated, !model.emailVerificationRequired else {
            return
        }
        do {
            devices = try await model.loadAccountDevices()
            errorMessage = ""
        } catch {
            setErrorMessage(for: error)
        }
    }

    private func reloadAPIKeys() async {
        guard !isWorking else {
            return
        }
        guard model.isAuthenticated, !model.emailVerificationRequired else {
            return
        }
        do {
            apiKeys = try await model.loadAPIKeys()
            errorMessage = ""
        } catch {
            setErrorMessage(for: error)
        }
    }

    private func setErrorMessage(for error: Error) {
        if error is CancellationError {
            return
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return
        }
        errorMessage = error.localizedDescription
    }

    private var otherDevices: [AccountDevice] {
        devices.filter { $0.device_id != model.deviceID }
    }
}

struct AddSoundsView: View {
    @ObservedObject var model: MGNotifyModel
    let didFinishAdding: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var pendingSounds: [PendingSoundImport] = []
    @State private var isAdding = false

    private var importDescription: String {
        if pendingSounds.count == 1 {
            return "You are about to add the following sound to MG Notify:"
        }
        return "You are about to add the following \(pendingSounds.count) sounds to MG Notify:"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Sounds")
                .font(.largeTitle.bold())
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(importDescription)
                .foregroundStyle(.secondary)

            List(pendingSounds) { sound in
                Text(sound.displayName)
            }
            .listStyle(.plain)

            Button {
                addSounds()
            } label: {
                HStack {
                    Text("Add")
                    if isAdding {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(pendingSounds.isEmpty || isAdding)

            Button("Cancel") {
                model.clearPendingSoundImports()
                dismiss()
            }
            .frame(maxWidth: .infinity)
            .buttonStyle(.bordered)
        }
        .padding()
        .navigationTitle("Add Sounds")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            pendingSounds = model.pendingSoundImports()
        }
    }

    private func addSounds() {
        guard !pendingSounds.isEmpty else {
            return
        }

        isAdding = true
        Task {
            let shouldSelectImportedSound = pendingSounds.count == 1
            await model.addPendingSoundImports(selectSingleImportedSound: shouldSelectImportedSound)
            pendingSounds = []
            isAdding = false
            didFinishAdding()
        }
    }
}

struct SoundsView: View {
    @Environment(\.isSearching) private var isSearching
    @ObservedObject var model: MGNotifyModel
    @FocusState private var isSoundSearchFocused: Bool
    @State private var isImporting = false
    @State private var didPerformInitialScroll = false
    @State private var showingDeleteAllSoundsConfirmation = false
    @State private var soundSearchText = ""

    /// Anything iOS can read; it's converted if need be (see SoundLibrary).
    private static let supportedSoundTypes: [UTType] = [.audio]

    private var options: [SoundOption] {
        model.soundOptions()
    }

    private var filteredOptions: [SoundOption] {
        let searchableOptions = isSoundSearchActive
            ? options.filter { $0.id != "__none__" && $0.id != "default" }
            : options
        let query = soundSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return searchableOptions
        }
        return searchableOptions.filter { option in
            option.title.localizedCaseInsensitiveContains(query)
        }
    }

    private var isSoundSearchActive: Bool {
        isSearching || isSoundSearchFocused || !soundSearchText.isEmpty
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if !isSoundSearchActive {
                    Section {
                        Text("Imported sounds must be 30 seconds or less. Any sound longer than 30 seconds will be ignored.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                        if !model.importedSounds.isEmpty {
                            Text("You currently have \(model.importedSounds.count) added sound\(model.importedSounds.count == 1 ? "" : "s").")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if filteredOptions.isEmpty {
                    Section {
                        Text("No matching sounds.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(Array(filteredOptions.enumerated()), id: \.element.id) { _, option in
                        HStack {
                            Text(option.title)
                            Spacer()
                            if model.selectedSound == option.id {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            model.selectedSound = option.id
                            model.previewSoundSelection()
                            Task {
                                await model.saveSelectedSound()
                            }
                        }
                        .accessibilityAddTraits(model.selectedSound == option.id ? [.isSelected] : [])
                        .id(option.id)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            if model.importedSounds.contains(option.id) {
                                Button(role: .destructive) {
                                    model.deleteImportedSound(named: option.id)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Sounds")
            .navigationBarTitleDisplayMode(.inline)
            .modifier(
                SearchBarModifier(
                    isEnabled: !model.importedSounds.isEmpty,
                    searchText: $soundSearchText,
                    isFocused: $isSoundSearchFocused,
                    prompt: "Search sounds"
                )
            )
            .toolbar {
                if !model.importedSounds.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .destructive) {
                            showingDeleteAllSoundsConfirmation = true
                        } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel("Delete All")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isImporting = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add")
                }
            }
            .task {
                guard !didPerformInitialScroll else {
                    return
                }
                didPerformInitialScroll = true
                guard options.contains(where: { $0.id == model.selectedSound }) else {
                    return
                }
                await MainActor.run {
                    proxy.scrollTo(model.selectedSound, anchor: .center)
                }
            }
        }
        .confirmationDialog(
            "Are you sure you wish to delete all sounds?",
            isPresented: $showingDeleteAllSoundsConfirmation,
            titleVisibility: Visibility.visible
        ) {
            Button("Delete All", role: .destructive) {
                model.deleteAllImportedSounds()
            }
            Button("Cancel", role: .cancel) {}
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: Self.supportedSoundTypes,
            allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result {
                let scopedURLs = urls.map { url in
                    (url, url.startAccessingSecurityScopedResource())
                }
                Task {
                    defer {
                        for (url, didStartAccess) in scopedURLs where didStartAccess {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    let didImportAtLeastOne = await model.importSounds(from: scopedURLs.map(\.0))
                    if didImportAtLeastOne {
                        await model.saveSelectedSound()
                    }
                }
            }
        }
        .onAppear {
            model.reloadImportedSounds()
        }
        .onChange(of: model.importedSounds.count) { _, count in
            if count == 0 {
                soundSearchText = ""
            }
        }
    }
}

private struct SearchBarModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var searchText: String
    @FocusState.Binding var isFocused: Bool
    let prompt: String

    func body(content: Content) -> some View {
        if isEnabled {
            content
                .searchable(
                    text: $searchText,
                    placement: .automatic,
                    prompt: prompt
                )
                .searchFocused($isFocused)
        } else {
            content
        }
    }
}

#Preview {
    ContentView()
}


/// Whether critical notifications (priority 2) break through silent mode and
/// Focus on this device, and how loud they are.
struct CriticalAlertsView: View {
    @ObservedObject var model: MGNotifyModel
    @State private var volume = 1.0

    var body: some View {
        List {
            Section {
                Toggle("Critical Alerts", isOn: Binding(
                    get: { model.criticalAlerts },
                    set: { on in Task { await model.setCriticalAlerts(on) } }
                ))
                if model.criticalAlerts {
                    VStack(alignment: .leading) {
                        Text("Volume").accessibilityHidden(true)
                        Slider(value: $volume, in: 0.1...1, step: 0.1) { editing in
                            if !editing {
                                model.criticalVolume = volume
                                Task { await model.saveCriticalVolume() }
                            }
                        }
                        .accessibilityLabel("Volume")
                        .accessibilityValue("\(Int((volume * 100).rounded()))%")
                    }
                }
            } footer: {
                Text(footer)
            }
            if model.criticalAlertSetting == .disabled && !model.criticalAlerts {
                Section {
                    Button("Open iOS Settings") { model.openNotificationSettings() }
                }
            }
            Section {
                if model.criticalAlerts {
                    Button("Send a Test Critical Alert") { Task { await model.sendTest(priority: 2) } }
                }
                Button("Send a Test Time-Sensitive Notification") { Task { await model.sendTest(priority: 1) } }
            } footer: {
                Text("Sends a test to every device on this account.")
            }
        }
        .navigationTitle("Critical Alerts")
        .onAppear {
            volume = model.criticalVolume
            Task { await model.checkCriticalStillAllowed() }
        }
    }

    var footer: String {
        let what = "Notifications sent with priority 2 (critical) play their sound even when your iPhone is silenced or in a Focus, at this volume. When this is off, they arrive as time-sensitive notifications."
        switch model.criticalAlertSetting {
        case .notSupported where !model.criticalAlerts:
            return what + " Critical alerts aren't available in this version of MG Notify yet."
        case .disabled where !model.criticalAlerts:
            return what + " They're turned off for MG Notify in iOS Settings, under Notifications."
        default:
            return what
        }
    }
}
