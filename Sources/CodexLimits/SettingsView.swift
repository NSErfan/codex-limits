import AppKit
import CodexWidgetKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var providers: UsageProviders
    @ObservedObject var appearance: AppearanceSettings
    @ObservedObject var login: ProviderLoginSession
    @Environment(\.colorScheme) private var scheme
    @AppStorage(UsageMonitor.safetyBufferKey) private var safetyBuffer = 3.0
    @AppStorage(LoginItem.preferenceKey) private var launchAtLogin = true
    @AppStorage(BackgroundCollection.preferenceKey) private var collectInBackground = false
    @State private var loginItemError: String?
    @State private var backgroundCollectionError: String?

    var body: some View {
        Form {
            Section("Providers") {
                ForEach(UsageProvider.allCases) { provider in
                    providerToggle(provider)
                }
                Text("Turned-off providers are hidden from the menu and aren’t checked, even in the background. Their saved history is kept, and their desktop widgets show that they’re off. Keep at least one provider on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Accounts") {
                ForEach(providers.enabledAccounts) { account in
                    accountSettings(account)
                }
                if providers.enabledAccounts.count > 1 {
                    Text("Use the arrows to change the order of accounts in the menu.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if providers.isEnabled(.codex) {
                    Toggle("Track a second Codex account", isOn: Binding(
                        get: { providers.isSecondCodexEnabled },
                        set: providers.setSecondCodexEnabled
                    ))
                    if providers.isSecondCodexEnabled {
                        Text("Sign in to Codex 2 with your other account. Desktop widgets show Codex.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(accountsCaption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Appearance") {
                Picker("Menu bar", selection: Binding(
                    get: { appearance.menuBarDisplayMode },
                    set: appearance.setMenuBarDisplayMode
                )) {
                    ForEach(MenuBarDisplayMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                Text("The usage percentage is always shown.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !menuBarWindowProviders.isEmpty {
                    ForEach(menuBarWindowProviders) { provider in
                        Picker("\(provider.displayName) usage window", selection: Binding(
                            get: { appearance.menuBarUsageWindow(for: provider) },
                            set: { appearance.setMenuBarUsageWindow($0, for: provider) }
                        )) {
                            ForEach(MenuBarUsageWindow.options(for: provider)) { selection in
                                Text(selection.title).tag(selection)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    Text("Automatic shows the account window with the lowest percentage remaining. A fixed window shows — when its usage is unavailable.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                AccentColorPicker(appearance: appearance)
            }

            Section("General") {
                Stepper(value: $safetyBuffer, in: 1 ... 10, step: 1) {
                    Text("Reserve: \(Int(safetyBuffer))%")
                }
                .onChange(of: safetyBuffer) { _, value in
                    providers.updateSafetyBuffer(value)
                }

                Text("Amount of this period’s allowance you want left at your pacing target.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Launch at login", isOn: Binding(
                    get: { launchAtLogin },
                    set: updateLaunchAtLogin
                ))

                if let loginItemError {
                    Text(loginItemError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Background updates") {
                Toggle("Check usage while the app is closed", isOn: Binding(
                    get: { collectInBackground },
                    set: updateBackgroundCollection
                ))

                Text("About every 15 minutes while your Mac is awake, records usage and checks for expiring banked resets on accounts with automatic use enabled.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if collectInBackground, BackgroundCollection.service.status == .requiresApproval {
                    Label(
                        "Allow Codex Limits to run in the background in System Settings to enable these updates.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if collectInBackground, BackgroundCollection.service.status != .enabled {
                    Label("Background updates aren’t running. Turn them off and on again to retry registration.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let backgroundCollectionError {
                    Text(backgroundCollectionError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("History sync") {
                AccountPicker(
                    selection: Binding(get: { providers.selectedAccount }, set: { providers.selectAccount($0) }),
                    options: providers.enabledAccounts
                )
                ProviderHistorySettings(monitor: providers.selectedMonitor)
            }
        }
        .formStyle(.grouped)
        .tint(appearance.accent.readableColor(scheme: scheme))
        .padding()
        .frame(width: 440)
        .frame(minHeight: 620, idealHeight: 800)
    }

    private var menuBarWindowProviders: [UsageProvider] {
        providers.enabledProviders.filter { MenuBarUsageWindow.options(for: $0).count > 1 }
    }

    private func accountSettings(_ account: UsageAccount) -> some View {
        ProviderAccountSettings(
            monitor: providers.monitor(forAccount: account),
            login: login,
            moveEarlier: account != providers.enabledAccounts.first ? { providers.moveAccount(account, .earlier) } : nil,
            moveLater: account != providers.enabledAccounts.last ? { providers.moveAccount(account, .later) } : nil
        )
    }

    private func providerToggle(_ provider: UsageProvider) -> some View {
        let isLastProviderOn = providers.enabledProviders == [provider]
        return Toggle(isOn: Binding(
            get: { providers.isEnabled(provider) },
            set: { providers.setEnabled($0, for: provider) }
        )) {
            Label {
                Text(provider.displayName)
            } icon: {
                ProviderIcon(provider: provider, size: 14)
            }
        }
        .disabled(isLastProviderOn)
        .help(isLastProviderOn ? "Keep at least one provider on." : "Show and check \(provider.displayName) usage.")
    }

    private var accountsCaption: String {
        let gitHubCLI = providers.isEnabled(.copilot) ? " Copilot uses the GitHub CLI (gh)." : ""
        return "Uses your existing CLI sign-ins.\(gitHubCLI) Sign in opens the official CLI in Terminal."
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled, SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            } else if !enabled, SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = enabled
            loginItemError = nil
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            loginItemError = "Couldn’t change whether Codex Limits opens at login. Try again."
        }
    }

    private func updateBackgroundCollection(_ enabled: Bool) {
        do {
            if enabled, BackgroundCollection.service.status != .enabled {
                try BackgroundCollection.service.register()
            } else if !enabled, BackgroundCollection.service.status == .enabled {
                try BackgroundCollection.service.unregister()
            }
            collectInBackground = enabled
            backgroundCollectionError = nil
        } catch {
            collectInBackground = BackgroundCollection.service.status == .enabled
            backgroundCollectionError = "Couldn’t change background updates. Try again."
        }
    }

}

enum BackgroundCollection {
    static let preferenceKey = "collectInBackground"
    static let agentPlistName = "com.github.nserfan.CodexLimits.collector.plist"

    static var service: SMAppService {
        SMAppService.agent(plistName: agentPlistName)
    }

    static func registerIfNeeded() {
        let defaults = UserDefaults.standard
        // An app update can leave the saved preference on without a registered agent.
        guard defaults.object(forKey: preferenceKey) == nil || defaults.bool(forKey: preferenceKey) else { return }
        // Registration pins the agent to this bundle's location, so a bare
        // `swift run` binary must not claim it before the installed app can.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        defaults.set(true, forKey: preferenceKey)
        let agent = service
        let status = agent.status
        guard status == .notRegistered || status == .notFound else { return }
        // Settings shows registration failures separately from the user's preference.
        try? agent.register()
    }
}

enum LoginItem {
    static let preferenceKey = "launchAtLogin"

    static func enableByDefault() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: preferenceKey) == nil else { return }
        do {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
            defaults.set(true, forKey: preferenceKey)
        } catch {
            defaults.set(false, forKey: preferenceKey)
        }
    }
}
