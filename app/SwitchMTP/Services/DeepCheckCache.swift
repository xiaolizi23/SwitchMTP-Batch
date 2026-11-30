// SwitchMTP Batch — a macOS MTP client for Nintendo Switch running DBI.
// Copyright (C) 2025 fratei
//
// This program is free software; you can redistribute it and/or modify it
// under the terms of the GNU General Public License version 2 as published by
// the Free Software Foundation.
//
// Cached deep-verification conclusions between launches, keyed on a cheap
// file fingerprint rather than a full byte hash. A same-name, same-size file
// that was replaced (re-downloaded, repacked) gets a different fingerprint
// because its mtime and/or container entry table differ, so a stale green
// verdict is never handed to the swapped-in package.

import Darwin
import Foundation

/// Cheap identity fingerprint for one package. Uses stat(2) plus the entry
/// table the structural pass already parsed; no package bytes are read here.
///
/// `mtime` is kept at nanosecond resolution and `ctime`/`inode` are included
/// because a same-size file can be replaced within the same second on APFS.
/// The old second-resolution key would then hand the replacement the previous
/// file's verdict. Writing the file always bumps ctime, so a swap cannot keep
/// both keys equal.
struct PackageFingerprint: Equatable, Sendable {
    let size: Int64
    let mtimeNS: Int64
    let ctimeNS: Int64
    let inode: UInt64
    let entryKey: String

    var cacheKey: String { "\(size)|\(mtimeNS)|\(ctimeNS)|\(inode)|\(entryKey)" }

    /// Pre-1.7.43 key: size + second-resolution mtime + entry table. Kept only
    /// so an unchanged file can reuse the conclusion it had before the
    /// fingerprint was strengthened; lookup migrates it to `cacheKey`.
    var legacyCacheKey: String {
        "\(size)|\(mtimeNS / 1_000_000_000)|\(entryKey)"
    }

    static func make(for package: InstallPackage) -> PackageFingerprint? {
        guard let report = package.report else { return nil }
        let entryKey = report.entries
            .map { "\($0.name):\($0.offset):\($0.size)" }
            .joined(separator: ",")

        var info = stat()
        let statOK = package.url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return stat(path, &info) == 0
        }

        if statOK {
            let mtime = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000
                + Int64(info.st_mtimespec.tv_nsec)
            let ctime = Int64(info.st_ctimespec.tv_sec) * 1_000_000_000
                + Int64(info.st_ctimespec.tv_nsec)
            return PackageFingerprint(size: Int64(info.st_size),
                                      mtimeNS: mtime,
                                      ctimeNS: ctime,
                                      inode: UInt64(info.st_ino),
                                      entryKey: entryKey)
        }

        // Fall back to Foundation if stat fails for an exotic mount; the
        // fingerprint is weaker there, but still includes the entry table.
        let values = try? package.url.resourceValues(
            forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey])
        let attributes = try? FileManager.default.attributesOfItem(atPath: package.url.path)
        let size = values?.fileSize.map(Int64.init) ?? package.fileSize
        let mtime = Int64(((values?.contentModificationDate ?? .now).timeIntervalSince1970) * 1_000_000_000)
        let ctime = Int64(((values?.creationDate ?? .now).timeIntervalSince1970) * 1_000_000_000)
        let inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return PackageFingerprint(size: size,
                                  mtimeNS: mtime,
                                  ctimeNS: ctime,
                                  inode: inode,
                                  entryKey: entryKey)
    }
}

/// On-disk note, kept free of any UUID so the JSON stays small and diffable.
struct NoteDTO: Codable, Sendable {
    var severity: String
    var title: String
    var detail: String
}

struct NCADTO: Codable, Sendable {
    var name: String
    var signature: String
    var hash: String
    var keyRevision: String?
    var note: String?
    var isTitleKeyMissing: Bool
    var unknownKeyGeneration: Bool
    var hardHashFail: Bool
    var levelHashFail: Bool
    var contentUnconfirmed: Bool
    var partialHash: Bool
    var failedLevels: [Int]
    /// Optional so caches written before the layered-cartridge work still decode.
    var titleID: String?
    var contentLabel: String?
    var sectionsBeyondEOF: [Int]?
    var patchBaseResolved: Bool?
}

struct CachedDeepResult: Codable, Sendable {
    var state: String
    var detail: String
    var notes: [NoteDTO]
    var ncas: [NCADTO]
    var checkedAt: Date
    var keyset: String
    /// 结论对应的安装包绝对路径。旧版缓存没有此字段，解码为 nil。
    /// 用于“忘记此包”时把同一文件在不同指纹下的旧结论一起清掉。
    var sourcePath: String?
    /// Control NCA NACP 里的点分显示版本；旧版缓存没有此字段，解码为 nil。
    var displayVersion: String?
}

struct CacheDocument: Codable, Sendable {
    var entries: [String: CachedDeepResult]
}

/// Persisted deep-check conclusions. Only the deep axis is cached; the quick
/// structural verdict is recomputed on every scan because it is nearly free.
final class DeepCheckCache {
    static let shared = DeepCheckCache()

    private var entries: [String: CachedDeepResult] = [:]
    private let storeURL: URL

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        storeURL = base
            .appendingPathComponent("SwitchMTP Batch", isDirectory: true)
            .appendingPathComponent("DeepCheckCache.json")
        load()
        prune()
    }

    /// Stable fingerprint for the active keyset. Only path + size + mtime are
    /// recorded; key material never enters the cache. A different keyset
    /// invalidates every cached conclusion.
    static func keysetFingerprint(path: String?) -> String {
        guard let path, FileManager.default.isReadableFile(atPath: path) else { return "" }
        let values = try? URL(fileURLWithPath: path).resourceValues(
            forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize.map(Int64.init) ?? -1
        let mtime = Int64((values?.contentModificationDate ?? .now).timeIntervalSince1970)
        return "\(path)|\(size)|\(mtime)"
    }

    func result(for fingerprint: PackageFingerprint, keyset: String) -> CachedDeepResult? {
        if let cached = entries[fingerprint.cacheKey], cached.keyset == keyset {
            return cached
        }
        // Migrate a conclusion written under the old weaker key. The file is
        // still the same object (same size, second-level mtime and entry table),
        // so keeping it avoids one full re-read after the fingerprint change.
        if let cached = entries[fingerprint.legacyCacheKey], cached.keyset == keyset {
            entries.removeValue(forKey: fingerprint.legacyCacheKey)
            entries[fingerprint.cacheKey] = cached
            persist()
            return cached
        }
        return nil
    }

    func store(state: DeepCheckState,
               detail: String,
               notes: [CheckNote],
               ncas: [DeepVerifier.NCACheck],
               keyset: String,
               displayVersion: String? = nil,
               sourcePath: String? = nil,
               for fingerprint: PackageFingerprint) {
        let result = CachedDeepResult(
            state: state.rawValue,
            detail: detail,
            notes: notes.map { NoteDTO(severity: $0.severity.rawValue, title: $0.title, detail: $0.detail) },
            ncas: ncas.map { nca in
                NCADTO(
                    name: nca.name,
                    signature: nca.signature.rawValue,
                    hash: nca.hash.rawValue,
                    keyRevision: nca.keyRevision,
                    note: nca.note,
                    isTitleKeyMissing: nca.isTitleKeyMissing,
                    unknownKeyGeneration: nca.unknownKeyGeneration,
                    hardHashFail: nca.hardHashFail,
                    levelHashFail: nca.levelHashFail,
                    contentUnconfirmed: nca.contentUnconfirmed,
                    partialHash: nca.partialHash,
                    failedLevels: nca.failedLevels,
                    titleID: nca.titleID,
                    contentLabel: nca.contentLabel,
                    sectionsBeyondEOF: nca.sectionsBeyondEOF,
                    patchBaseResolved: nca.patchBaseResolved)
            },
            checkedAt: Date(),
            keyset: keyset,
            sourcePath: sourcePath,
            displayVersion: displayVersion)
        entries[fingerprint.cacheKey] = result
        persist()
        if entries.count > 400 { prune() }
    }

    /// Restore a cached result into a package's deep state. The notes the quick
    /// structural pass wrote this scan are kept; the cached deep notes are appended.
    func apply(_ cached: CachedDeepResult, to package: inout InstallPackage) {
        // `package.notes` can already contain a previous deep result when a
        // cache is re-applied after a rescan. Take the structural issues from
        // the report instead so old deep notes are not stacked again.
        let quickNotes = package.report?.issues ?? package.notes
        package.deepState = DeepCheckState(rawValue: cached.state) ?? .unavailable
        package.deepNCAs = cached.ncas.map { dto in
            var nca = DeepVerifier.NCACheck(name: dto.name)
            nca.signature = DeepVerifier.NCACheck.Verdict(rawValue: dto.signature) ?? .unknown
            nca.hash = DeepVerifier.NCACheck.Verdict(rawValue: dto.hash) ?? .unknown
            nca.keyRevision = dto.keyRevision
            nca.note = dto.note
            nca.isTitleKeyMissing = dto.isTitleKeyMissing
            nca.unknownKeyGeneration = dto.unknownKeyGeneration
            nca.hardHashFail = dto.hardHashFail
            nca.levelHashFail = dto.levelHashFail
            nca.contentUnconfirmed = dto.contentUnconfirmed
            nca.partialHash = dto.partialHash
            nca.failedLevels = dto.failedLevels
            nca.titleID = dto.titleID
            nca.contentLabel = dto.contentLabel
            nca.sectionsBeyondEOF = dto.sectionsBeyondEOF ?? []
            nca.patchBaseResolved = dto.patchBaseResolved ?? false
            return nca
        }
        let deepNotes = cached.notes.map {
            CheckNote(severity: CheckSeverity(rawValue: $0.severity) ?? .note,
                      title: $0.title, detail: $0.detail)
        }
        package.notes = quickNotes + deepNotes
        package.displayVersion = cached.displayVersion
        package.deepCheckedAt = cached.checkedAt
        package.deepFromCache = true
        package.deepProgress = 1
        package.deepPhase = nil
    }

    /// Number of cached conclusions, the file's on-disk size, and the oldest /
    /// newest `checkedAt`. Used by the cache panel; never triggers a deep pass.
    struct Stats: Sendable {
        var count: Int
        var bytes: Int64
        var oldest: Date?
        var newest: Date?
    }

    func stats() -> Stats {
        let oldest: Date? = entries.values.map(\.checkedAt).min()
        let newest: Date? = entries.values.map(\.checkedAt).max()
        let bytes = (try? FileManager.default.attributesOfItem(atPath: storeURL.path)[.size])
            .flatMap { ($0 as? NSNumber)?.int64Value } ?? 0
        return Stats(count: entries.count, bytes: bytes, oldest: oldest, newest: newest)
    }

    /// Drops conclusions older than 90 days and keeps at most 400 newest
    /// entries. Expensive checks are worth reusing, but the JSON must not grow
    /// forever as libraries come and go.
    @discardableResult
    func prune() -> Int {
        let cutoff = Date().addingTimeInterval(-90 * 24 * 60 * 60)
        let expired = entries.values.filter { $0.checkedAt < cutoff }.count
        var changed = expired > 0
        entries = entries.filter { $0.value.checkedAt >= cutoff }

        let limit = 400
        if entries.count > limit {
            let newest = entries
                .sorted { $0.value.checkedAt > $1.value.checkedAt }
                .prefix(limit)
            entries = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
            changed = true
        }
        if changed { persist() }
        return expired
    }

    /// Drops every cached conclusion. Used when the keyset is removed, and as
    /// the backing for a manual "re-check" action.
    func invalidateAll() {
        entries.removeAll()
        persist()
    }

    /// Drops conclusions derived under a different keyset; keeps the current one.
    func invalidateKeyset(_ keyset: String) {
        entries = entries.filter { $0.value.keyset == keyset }
        persist()
    }

    /// Remove every cached conclusion for one package: the current
    /// fingerprint plus any older fingerprint of the same file. Without this,
    /// an earlier conclusion can survive a file change and reappear in the
    /// cache panel after the user chooses "forget this package".
    func invalidate(fingerprint: PackageFingerprint, path: String? = nil) {
        entries.removeValue(forKey: fingerprint.cacheKey)
        if let path {
            entries = entries.filter { key, value in
                guard let storedPath = value.sourcePath else {
                    // 旧缓存没有路径，只能按同 size + 同条目表识别同一个包。
                    let parts = key.split(separator: "|", maxSplits: 1,
                                          omittingEmptySubsequences: false)
                    return parts.count != 2
                        || String(parts[0]) != String(fingerprint.size)
                        || String(parts[1]).hasSuffix("|\(fingerprint.entryKey)") == false
                }
                return storedPath != path
            }
        }
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let doc = try? JSONDecoder().decode(CacheDocument.self, from: data) else { return }
        entries = doc.entries
    }

    private func persist() {
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: storeURL)
            return
        }
        do {
            try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(CacheDocument(entries: entries)).write(to: storeURL, options: .atomic)
        } catch {
            // A cache write failing must never break a scan or install.
        }
    }
}
