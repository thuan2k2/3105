import SwiftUI

struct RepositoryMoreView: View {
    @Environment(\\.appLanguage) private var language

    @Binding var filesTabSession: FilesTabSession
    let developerModeEnabled: Bool
    let onOpenSettings: () -> Void
    let onOpenLogs: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        RepositoryNewView(
                            onOpenSettings: onOpenSettings,
                            onOpenLogs: onOpenLogs
                        )
                    } label: {
                        Label(language.text("tab.new"), systemImage: "clock.fill")
                    }

                    NavigationLink {
                        RepositorySourcesView(
                            onOpenSettings: onOpenSettings,
                            onOpenLogs: onOpenLogs
                        )
                    } label: {
                        Label(language.text("tab.sources"), systemImage: "shippingbox.fill")
                    }

                    NavigationLink {
                        RepositoryHomeView(
                            mode: .legacyFeed,
                            onOpenSettings: onOpenSettings,
                            onOpenLogs: onOpenLogs
                        )
                    } label: {
                        Label(language.text("more.background_trash"), systemImage: "archivebox")
                    }

                    NavigationLink {
                        RepositorySearchView(
                            onOpenSettings: onOpenSettings,
                            onOpenLogs: onOpenLogs
                        )
                    } label: {
                        Label(language.text("tab.search"), systemImage: "magnifyingglass")
                    }
                } header: {
                    Text(language.text("tab.more"))
                }

                if developerModeEnabled {
                    Section {
                        NavigationLink {
                            AppDataBrowserView(
                                tabSession: $filesTabSession,
                                onOpenSettings: onOpenSettings,
                                onOpenLogs: onOpenLogs
                            )
                        } label: {
                            Label(language.text("tab.files"), systemImage: "folder.fill")
                        }
                    } header: {
                        Text(language.text("more.external_menu"))
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(language.text("tab.more"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                AppUtilityToolbar(
                    language: language,
                    onOpenSettings: onOpenSettings,
                    onOpenLogs: onOpenLogs
                )
            }
        }
    }
}
