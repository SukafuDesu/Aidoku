//
//  JellyfinSync.swift
//  Aidoku
//
//  Uploads downloaded chapters (CBZ) to a Jellyfin server that runs the Manga Sync plugin.
//

import AidokuRunner
import Foundation
import Security
import SwiftUI

// MARK: Keychain

enum JellyfinKeychain {
    private static let service = "jellyfin-sync-api-key"

    static func get() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else { return "" }
        return value
    }

    static func set(_ value: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}

// MARK: Client

final class JellyfinSync: @unchecked Sendable {
    static let shared = JellyfinSync()

    static let urlKey = "Jellyfin.url"
    static let autoKey = "Jellyfin.autoSync"

    struct SyncError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private var observer: NSObjectProtocol?

    var baseURL: URL? {
        let raw = (UserDefaults.standard.string(forKey: Self.urlKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        return URL(string: raw.hasSuffix("/") ? String(raw.dropLast()) : raw)
    }

    var isConfigured: Bool { baseURL != nil && !JellyfinKeychain.get().isEmpty }

    /// Start listening for finished downloads (call once at launch).
    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .downloadFinished, object: nil, queue: nil) { note in
            guard UserDefaults.standard.bool(forKey: Self.autoKey), JellyfinSync.shared.isConfigured,
                  let download = note.object as? Download else { return }
            Task.detached { await JellyfinSync.shared.upload(download: download) }
        }
    }

    private func request(_ path: String, query: [URLQueryItem] = [], method: String = "GET") throws -> URLRequest {
        guard let base = baseURL, var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw SyncError(message: "Server address is not set.")
        }
        comps.queryItems = query.isEmpty ? nil : query
        guard let url = comps.url else { throw SyncError(message: "Bad server address.") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("MediaBrowser Token=\"\(JellyfinKeychain.get())\"", forHTTPHeaderField: "Authorization")
        return req
    }

    private func check(_ response: URLResponse, _ data: Data = Data()) throws {
        guard let http = response as? HTTPURLResponse else { throw SyncError(message: "No response.") }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw SyncError(message: "Server said \(http.statusCode). \(body.prefix(120))")
        }
    }

    /// Returns a human-readable status.
    func ping() async throws -> String {
        let (data, response) = try await URLSession.shared.data(for: request("MangaSync/Ping"))
        try check(response, data)
        struct Ping: Decodable { let configured: Bool; let reachable: Bool }
        let ping = try JSONDecoder().decode(Ping.self, from: data)
        if !ping.configured { return "Connected, but the plugin has no library folder set." }
        if !ping.reachable { return "Connected, but the server can't see the library folder." }
        return "Connected. Library folder found."
    }

    func existingChapters(series: String) async throws -> Set<String> {
        let (data, response) = try await URLSession.shared.data(
            for: request("MangaSync/Chapters", query: [URLQueryItem(name: "series", value: series)])
        )
        try check(response, data)
        return Set(try JSONDecoder().decode([String].self, from: data))
    }

    func upload(fileURL: URL, series: String, fileName: String) async throws {
        var req = try request(
            "MangaSync/Upload",
            query: [URLQueryItem(name: "series", value: series), URLQueryItem(name: "file", value: fileName)],
            method: "POST"
        )
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 600
        let (data, response) = try await URLSession.shared.upload(for: req, fromFile: fileURL)
        try check(response, data)
    }

    // MARK: Naming

    static func fileName(series: String, chapter: AidokuRunner.Chapter?, fallbackKey: String) -> String {
        let label: String
        if let number = chapter?.chapterNumber {
            let formatted = number == number.rounded() ? String(format: "%03d", Int(number)) : String(format: "%05.1f", number)
            label = "Chapter \(formatted)"
        } else if let volume = chapter?.volumeNumber {
            let formatted = volume == volume.rounded() ? String(format: "%02d", Int(volume)) : String(volume)
            label = "Vol \(formatted)"
        } else {
            label = chapter?.title ?? fallbackKey
        }
        return "\(series) - \(label).cbz"
    }

    // MARK: Uploading downloads

    func upload(download: Download) async {
        let series = download.manga.title
        let name = Self.fileName(series: series, chapter: download.chapter, fallbackKey: download.chapterIdentifier.chapterKey)
        guard let file = await DownloadManager.shared.getCompressedFile(for: download.chapterIdentifier) else { return }
        defer {
            // getCompressedFile makes a temporary zip when the chapter isn't stored as a CBZ.
            if file.path.hasPrefix(NSTemporaryDirectory()) { try? FileManager.default.removeItem(at: file) }
        }
        do {
            try await upload(fileURL: file, series: series, fileName: name)
        } catch {
            LogManager.logger.error("Jellyfin upload failed: \(error.localizedDescription)")
        }
    }

    /// Uploads every downloaded chapter the server doesn't have yet. Returns (uploaded, failed).
    func syncAll(progress: @escaping @Sendable (String) -> Void) async -> (Int, Int) {
        var uploaded = 0
        var failed = 0
        let library = await DownloadManager.shared.getAllDownloadedManga()
        for manga in library {
            let series = manga.displayTitle
            progress(series)
            let existing = (try? await existingChapters(series: series)) ?? []
            let chapters = await DownloadManager.shared.getDownloadedChapters(for: manga.mangaIdentifier)
            for info in chapters {
                let name = Self.fileName(series: series, chapter: info.chapter, fallbackKey: info.chapterId)
                if existing.contains(name) { continue }
                let id = ChapterIdentifier(sourceKey: manga.sourceId, mangaKey: manga.mangaId, chapterKey: info.chapterId)
                guard let file = await DownloadManager.shared.getCompressedFile(for: id) else { failed += 1; continue }
                do {
                    try await upload(fileURL: file, series: series, fileName: name)
                    uploaded += 1
                } catch {
                    failed += 1
                }
                if file.path.hasPrefix(NSTemporaryDirectory()) { try? FileManager.default.removeItem(at: file) }
            }
        }
        return (uploaded, failed)
    }
}

// MARK: View

struct JellyfinSyncView: View {
    @AppStorage(JellyfinSync.urlKey) private var url = ""
    @AppStorage(JellyfinSync.autoKey) private var autoSync = false
    @State private var apiKey = JellyfinKeychain.get()
    @State private var status = ""
    @State private var busy = false

    var body: some View {
        Form {
            Section(header: Text("Server"), footer: Text("Needs the Manga Sync plugin on your Jellyfin server and an admin API key.")) {
                TextField("https://your-server", text: $url)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField("API key", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: apiKey) { JellyfinKeychain.set($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
            Section {
                Toggle("Upload new downloads automatically", isOn: $autoSync)
                Button("Test connection") { run { try await JellyfinSync.shared.ping() } }
                Button("Upload all downloads now") {
                    busy = true
                    status = "Starting…"
                    Task {
                        let (ok, bad) = await JellyfinSync.shared.syncAll { name in
                            Task { @MainActor in status = "Checking \(name)…" }
                        }
                        status = "Uploaded \(ok), failed \(bad)."
                        busy = false
                    }
                }
            }
            .disabled(busy)
            if !status.isEmpty {
                Section { Text(status).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Jellyfin Sync")
    }

    private func run(_ work: @escaping () async throws -> String) {
        busy = true
        status = "Working…"
        Task {
            do { status = try await work() } catch { status = error.localizedDescription }
            busy = false
        }
    }
}
