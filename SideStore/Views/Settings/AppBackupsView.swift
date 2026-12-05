//
//  AppBackupsView.swift
//  SideStore
//
//  Ann's fork (2026-12-05): app backups used to be swept
//  up invisibly by the combined "Clear Data Cache"
//  button, all-or-nothing. They get their own page
//  instead: every backup folder listed — with the app's
//  name when the app is still known, its size and its
//  date — and deletable one by one or all at once.
//  Backups are only ever created manually (long-press an
//  app → Backup), so nothing here is regenerated behind
//  the user's back; a deleted backup is gone for good,
//  hence the confirmations.
//

import SwiftUI

struct AppBackupsView: View {

    private struct Entry: Identifiable, Sendable {
        /// The folder name: the app's resigned bundle
        /// identifier, plus a ".bak" suffix for the
        /// previous-backup rotation.
        let folderName: String
        let folderURL: URL
        let appName: String?
        let isPrevious: Bool
        let size: Int64
        let modified: Date?
        let isActivelyManaged: Bool

        var id: String { folderName }
        var title: String { appName ?? folderName }
        var sizeText: String {
            ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
    }

    @State private var entries: [Entry] = []
    @State private var isLoading = true
    @State private var pendingDelete: Entry?
    @State private var showDeleteAllConfirmation = false

    var body: some View {
        List {
            if isLoading && entries.isEmpty {
                ProgressView("Loading…")
            } else if entries.isEmpty {
                Text(NSLocalizedString("No Backups", comment: ""))
                    .foregroundColor(.secondary)
            } else {
                Section {
                    ForEach(entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.title)
                                .lineLimit(2)
                            Text(subtitle(for: entry))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 2)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if !entry.isActivelyManaged {
                                SwiftUI.Button(role: .destructive) {
                                    pendingDelete = entry
                                } label: {
                                    Text(NSLocalizedString("Delete", comment: ""))
                                }
                            }
                        }
                    }
                }

                Section {
                    SwiftUI.Button(role: .destructive) {
                        showDeleteAllConfirmation = true
                    } label: {
                        Text(NSLocalizedString("Delete All Backups", comment: ""))
                    }
                }
            }
        }
        .navigationTitle(NSLocalizedString("App Backups", comment: ""))
        .task {
            await load()
        }
        .alert(NSLocalizedString("Delete Backup", comment: ""), isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            SwiftUI.Button(role: .destructive) {
                if let entry = pendingDelete {
                    delete(entry)
                }
                pendingDelete = nil
            } label: {
                Text(NSLocalizedString("Delete", comment: ""))
            }
            SwiftUI.Button(role: .cancel) {
                pendingDelete = nil
            } label: {
                Text(NSLocalizedString("Cancel", comment: ""))
            }
        } message: {
            Text(String(format: NSLocalizedString("This will permanently delete the backup for %@.", comment: ""), pendingDelete?.title ?? ""))
        }
        .alert(NSLocalizedString("Delete All Backups", comment: ""), isPresented: $showDeleteAllConfirmation) {
            SwiftUI.Button(role: .destructive) {
                deleteAll()
            } label: {
                Text(NSLocalizedString("Delete", comment: ""))
            }
            SwiftUI.Button(role: .cancel) {} label: {
                Text(NSLocalizedString("Cancel", comment: ""))
            }
        } message: {
            Text(NSLocalizedString("This will permanently delete all app backups.", comment: ""))
        }
    }

    private func subtitle(for entry: Entry) -> String {
        var parts = [entry.sizeText]
        if let modified = entry.modified {
            parts.append(modified.formatted(date: .abbreviated, time: .omitted))
        }
        if entry.isPrevious {
            parts.append(NSLocalizedString("Previous backup", comment: ""))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Loading

    private func load() async {
        let names = await DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
            Dictionary(InstalledApp.all(in: context).map { ($0.resignedBundleIdentifier, $0.name) },
                       uniquingKeysWith: { first, _ in first })
        }
        let scanned = await Task.detached { Self.scan(appNames: names) }.value
        entries = scanned
        isLoading = false
    }

    nonisolated private static func scan(appNames: [String: String]) -> [Entry] {
        let fileManager = FileManager.default
        guard let backupsDirectory = fileManager.appBackupsDirectory,
              let folderURLs = try? fileManager.contentsOfDirectory(at: backupsDirectory, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey], options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles])
        else { return [] }

        var entries: [Entry] = []
        for folderURL in folderURLs {
            guard (try? folderURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            let folderName = folderURL.lastPathComponent
            let isPrevious = folderName.hasSuffix(".bak")
            let baseName = isPrevious ? String(folderName.dropLast(4)) : folderName
            entries.append(Entry(
                folderName: folderName,
                folderURL: folderURL,
                appName: appNames[baseName],
                isPrevious: isPrevious,
                size: CacheManager.shared.calculateSize(of: folderURL),
                modified: (try? folderURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                isActivelyManaged: AppManager.shared.isActivelyManagingApp(withBundleID: folderName)
            ))
        }
        // Heaviest first: the point of the page is seeing
        // what takes the space.
        return entries.sorted { $0.size > $1.size }
    }

    // MARK: - Deletion

    private func delete(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        Task {
            await Task.detached { try? FileManager.default.removeItem(at: entry.folderURL) }.value
            await load()
        }
    }

    private func deleteAll() {
        let deletable = entries.filter { !$0.isActivelyManaged }
        entries = entries.filter { $0.isActivelyManaged }
        Task {
            await Task.detached {
                for entry in deletable {
                    try? FileManager.default.removeItem(at: entry.folderURL)
                }
            }.value
            await load()
        }
    }
}
