//
//  DownloadHistoryStore.swift
//  Siphon
//

import Foundation

@preconcurrency @MainActor
public final class DownloadHistoryStore {
    private let userDefaults: UserDefaults
    private let log: CoreLogSink
    private let historyKey: String
    public static let maxHistoryCount = 500

    public init(userDefaults: UserDefaults = .standard, historyKey: String = UserDefaultsKeys.downloadHistory, log: @escaping CoreLogSink = CoreLog.unified) {
        self.log = log
        self.userDefaults = userDefaults
        self.historyKey = historyKey
    }

    public func loadHistory() -> [HistoricDownload] {
        guard let data = userDefaults.data(forKey: historyKey) else { return [] }
        let decoder = JSONDecoder()
        // Fast path: Attempt direct batch decoding of valid history arrays.
        // Avoids O(N) Foundation object deserializations, intermediate Data allocations,
        // and per-item JSONDecoder invocations when history is uncorrupted.
        if let decoded = try? decoder.decode([HistoricDownload].self, from: data) {
            return decoded
        }
        // Fallback path: If batch decoding fails (e.g. malformed or corrupted entry),
        // deserialize item-by-item to salvage valid history items and purge bad ones.
        do {
            guard let rawItems = try JSONSerialization.jsonObject(with: data) as? [Any] else {
                log("Failed to restore download history: unexpected JSON root type.", .warning)
                return []
            }
            var decoded: [HistoricDownload] = []
            var skippedCount = 0
            decoded.reserveCapacity(rawItems.count)
            for rawItem in rawItems {
                guard JSONSerialization.isValidJSONObject(rawItem),
                      let itemData = try? JSONSerialization.data(withJSONObject: rawItem),
                      let item = try? decoder.decode(HistoricDownload.self, from: itemData) else {
                    skippedCount += 1
                    continue
                }
                decoded.append(item)
            }
            if skippedCount > 0 {
                log("Skipped invalid download history entries while restoring history.", .warning)
                do {
                    let repairedData = try JSONEncoder().encode(decoded)
                    userDefaults.set(repairedData, forKey: historyKey)
                } catch {
                    log("Failed to persist repaired download history: \(error.localizedDescription)", .error)
                }
            }
            return decoded
        } catch {
            log("Failed to restore download history: \(error.localizedDescription)", .error)
            return []
        }
    }

    /// CFPreferences refuses values of 4 MiB and larger, which silently loses the
    /// whole history. Stay below it.
    static let maxEncodedHistoryBytes = 3_500_000

    public func saveHistory(_ history: [HistoricDownload]) {
        do {
            var encoded = try JSONEncoder().encode(history)
            if encoded.count > Self.maxEncodedHistoryBytes {
                // Drop logs from the oldest finished entries until it fits. Paused and
                // file-exists entries are live work and keep theirs.
                var trimmed = history
                // Re-encoding every 50 entries keeps this linear in the history size.
                var stripped = 0
                for index in trimmed.indices where trimmed[index].status != .paused && trimmed[index].status != .fileExists {
                    trimmed[index].log = ""
                    stripped += 1
                    if stripped % 50 == 0 {
                        encoded = try JSONEncoder().encode(trimmed)
                        if encoded.count <= Self.maxEncodedHistoryBytes { break }
                    }
                }
                if encoded.count > Self.maxEncodedHistoryBytes { encoded = try JSONEncoder().encode(trimmed) }
                if encoded.count > Self.maxEncodedHistoryBytes {
                    // Live entries alone are too large: their logs go too, so the
                    // entries themselves still persist.
                    for index in trimmed.indices { trimmed[index].log = "" }
                    encoded = try JSONEncoder().encode(trimmed)
                }
                if encoded.count > Self.maxEncodedHistoryBytes {
                    // Playlists keep every file path, so entries alone can pass the limit.
                    // Drop the oldest finished ones; writing it oversized would lose every later save.
                    trimmed = try Self.droppingOldestFinished(trimmed, toFit: Self.maxEncodedHistoryBytes)
                    encoded = try JSONEncoder().encode(trimmed)
                    log("Download history still exceeded the limit; dropped the oldest finished entries.", .warning)
                }
                log("Download history exceeded the preferences size limit; trimmed old logs.", .warning)
            }
            userDefaults.set(encoded, forKey: historyKey)
        } catch {
            log("Failed to encode download history: \(error.localizedDescription)", .error)
        }
    }

    /// History is oldest-first. A compact JSON array is its elements plus one
    /// byte per separator and bracket, so each entry is measured once.
    static func droppingOldestFinished(_ history: [HistoricDownload], toFit limit: Int) throws -> [HistoricDownload] {
        let encoder = JSONEncoder()
        let sizes = try history.map { try encoder.encode($0).count }
        var total = sizes.reduce(history.count + 1, +)
        var drop = Set<Int>()
        for index in history.indices where total > limit
            && history[index].status != .paused && history[index].status != .fileExists {
            drop.insert(index)
            total -= sizes[index] + 1
        }
        return history.indices.filter { !drop.contains($0) }.map { history[$0] }
    }

    public func addToHistory(_ download: Download, history: inout [HistoricDownload], skipSave: Bool = false) {
        let historic = HistoricDownload(download: download)

        // Upsert: remove existing if present
        if let index = history.firstIndex(where: { $0.id == download.id }) {
            history.remove(at: index)
        }
        history.append(historic)

        if history.count > Self.maxHistoryCount {
            // Paused jobs are live, resumable work with scratch data on disk, and
            // filename collisions still await the user's choice. Neither is
            // history: evict the oldest finished entries instead.
            var excess = history.count - Self.maxHistoryCount
            history.removeAll { entry in
                guard excess > 0, entry.status != .paused, entry.status != .fileExists else { return false }
                excess -= 1
                return true
            }
        }

        if !skipSave {
            saveHistory(history)
        }
    }

    public static func restoreDownloads(from history: [HistoricDownload], existingDownloads: [Download]) -> [Download] {
        // History is stored oldest-first and `downloads` is in queue (arrival)
        // order, so restore chronologically: new jobs append after it.
        let restored = history.map { $0.toDownload() }
        var result = existingDownloads
        var existingIds = Set(result.lazy.map { $0.id })

        for download in restored {
            download.options.rawCookies = nil // Purge any legacy session cookies from restored history
            if download.title.isEmpty || download.title == Download.fetchingPlaceholder {
                download.title = download.displayTitle
            }
            if !existingIds.contains(download.id) {
                switch download.status {
                case .downloading, .fetching, .processing, .queued:
                    download.status = .stopped
                default:
                    break
                }
                result.append(download)
                existingIds.insert(download.id)
            }
        }
        return result
    }
}
