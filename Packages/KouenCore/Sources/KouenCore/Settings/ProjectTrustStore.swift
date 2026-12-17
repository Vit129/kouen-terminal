import Foundation
import KouenSettings
#if canImport(CryptoKit)
import CryptoKit
#endif

/// A trusted repository configuration entry: canonical repo path paired with the
/// SHA-256 hex digest of its `kouen.json` at the time of approval.
public struct TrustedProjectEntry: Codable, Sendable, Equatable {
    public var repoPath: String
    public var sha256: String
    public var trustedAt: Date

    public init(repoPath: String, sha256: String, trustedAt: Date = Date()) {
        self.repoPath = repoPath
        self.sha256 = sha256
        // Truncate to whole seconds to match ISO-8601 JSON round-trip precision.
        self.trustedAt = Date(timeIntervalSince1970: floor(trustedAt.timeIntervalSince1970))
    }
}

public enum ProjectTrustError: Error, LocalizedError, Sendable {
    case missingConfig(repoPath: String)
    case writeFailed(URL)

    public var errorDescription: String? {
        switch self {
        case let .missingConfig(repoPath):
            return "No kouen.json found in \(repoPath)"
        case let .writeFailed(url):
            return "Failed to write trust store at \(url.path)"
        }
    }
}

/// Persists trusted `(canonicalRepoPath, sha256(kouen.json))` pairs to `project-trust.json`
/// under Application Support, using `NSLock` + `flock` + atomic writes.
public final class ProjectTrustStore: @unchecked Sendable {
    public static let shared = ProjectTrustStore()

    private let lock = NSLock()
    private let fileURLOverride: URL?
    private let lockURLOverride: URL?

    public init(fileURL: URL? = nil, lockURL: URL? = nil) {
        self.fileURLOverride = fileURL
        self.lockURLOverride = lockURL
    }

    private var fileURL: URL { fileURLOverride ?? KouenPaths.projectTrustURL }
    private var lockURL: URL { lockURLOverride ?? KouenPaths.projectTrustLockURL }

    public static func canonicalRepoPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func configFileURL(in repoPath: String) -> URL {
        URL(fileURLWithPath: canonicalRepoPath(repoPath), isDirectory: true)
            .appendingPathComponent("kouen.json")
    }

    public static func configSHA256(forRepoPath repoPath: String) -> String? {
        let url = configFileURL(in: repoPath)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url)
        else { return nil }
        return sha256Hex(data)
    }

    /// Returns `true` when `repoPath`'s `kouen.json` (or `configDirectory`'s `kouen.json`, e.g.
    /// a worktree) matches a recorded `(canonicalRepoPath, sha256)` entry.
    public func isTrusted(repoPath: String, configDirectory: String? = nil) -> Bool {
        let canonical = Self.canonicalRepoPath(repoPath)
        let configRoot = configDirectory ?? canonical
        guard let hash = Self.configSHA256(forRepoPath: configRoot) else { return false }
        lock.lock()
        defer { lock.unlock() }
        return loadLocked(backupOnCorrupt: false).contains { $0.repoPath == canonical && $0.sha256 == hash }
    }

    /// Returns `true` when `kouen.json` exists in `configDirectory ?? repoPath`, defines a
    /// `setupScript` or `archiveScript` (or `runScript` when `includeRunScript` is `true`),
    /// and its hash is not currently trusted for `repoPath`.
    public func needsApproval(repoPath: String, configDirectory: String? = nil, includeRunScript: Bool = false) -> Bool {
        let configRoot = configDirectory ?? repoPath
        let configURL = Self.configFileURL(in: configRoot)
        guard FileManager.default.fileExists(atPath: configURL.path) else { return false }
        guard let config = ProjectConfig.load(from: configRoot) else { return false }
        let hasSetup = !(config.setupScript ?? "").isEmpty
        let hasArchive = !(config.archiveScript ?? "").isEmpty
        let hasRun = includeRunScript && !(config.runScript ?? "").isEmpty
        guard hasSetup || hasArchive || hasRun else { return false }
        return !isTrusted(repoPath: repoPath, configDirectory: configRoot)
    }

    @discardableResult
    public func trust(repoPath: String, configDirectory: String? = nil, now: Date = Date()) throws -> TrustedProjectEntry {
        let canonical = Self.canonicalRepoPath(repoPath)
        let configRoot = configDirectory ?? canonical
        guard let hash = Self.configSHA256(forRepoPath: configRoot) else {
            throw ProjectTrustError.missingConfig(repoPath: Self.canonicalRepoPath(configRoot))
        }
        let entry = TrustedProjectEntry(repoPath: canonical, sha256: hash, trustedAt: now)
        let saved: Bool = lock.withLock {
            KouenPaths.withFileLock(lockURL) {
                var entries = loadLocked(backupOnCorrupt: true)
                if let idx = entries.firstIndex(where: { $0.repoPath == canonical }) {
                    entries[idx] = entry
                } else {
                    entries.append(entry)
                }
                return saveLocked(entries)
            }
        }
        guard saved else { throw ProjectTrustError.writeFailed(fileURL) }
        return entry
    }

    @discardableResult
    public func untrust(repoPath: String) -> Bool {
        let canonical = Self.canonicalRepoPath(repoPath)
        return lock.withLock {
            KouenPaths.withFileLock(lockURL) {
                var entries = loadLocked(backupOnCorrupt: true)
                let before = entries.count
                entries.removeAll { $0.repoPath == canonical }
                guard entries.count != before else { return false }
                return saveLocked(entries)
            }
        }
    }

    public func list() -> [TrustedProjectEntry] {
        lock.withLock {
            loadLocked(backupOnCorrupt: false).sorted { $0.repoPath < $1.repoPath }
        }
    }

    // MARK: - Lock-held persistence

    private func loadLocked(backupOnCorrupt: Bool) -> [TrustedProjectEntry] {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url)
        else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let entries = try? decoder.decode([TrustedProjectEntry].self, from: data) {
            return entries
        }
        if backupOnCorrupt {
            KouenPaths.backupCorruptFile(at: url, label: "ProjectTrustStore")
        }
        return []
    }

    private func saveLocked(_ entries: [TrustedProjectEntry]) -> Bool {
        if fileURLOverride == nil {
            try? KouenPaths.ensureDirectories()
        } else {
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return false }
        return KouenPaths.atomicWrite(data, to: fileURL, label: "ProjectTrustStore")
    }

    private static func sha256Hex(_ data: Data) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #else
        return pureSwiftSHA256(data).map { String(format: "%02x", $0) }.joined()
        #endif
    }

    #if !canImport(CryptoKit)
    private static func pureSwiftSHA256(_ data: Data) -> [UInt8] {
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
        ]
        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ]
        var bytes = Array(data)
        let bitLen = UInt64(bytes.count) &* 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLen >> shift) & 0xff))
        }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] = (UInt32(bytes[j]) << 24) | (UInt32(bytes[j + 1]) << 16)
                    | (UInt32(bytes[j + 2]) << 8) | UInt32(bytes[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3]
            var e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
            h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
        }
        return h.flatMap { val in
            [UInt8((val >> 24) & 0xff), UInt8((val >> 16) & 0xff),
             UInt8((val >> 8) & 0xff), UInt8(val & 0xff)]
        }
    }
    #endif
}
