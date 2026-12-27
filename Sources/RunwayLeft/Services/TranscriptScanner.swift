import Foundation
import simd

/// Incrementally tallies today's Claude Code activity from the JSONL
/// transcripts under `~/.claude/projects`.
///
/// Transcripts are append-only, so each file is read from the byte offset
/// where the previous pass stopped, and files whose size and modification
/// date are unchanged are skipped outright. Only newline-terminated lines are
/// consumed; a half-written trailing line stays unread until the next pass.
///
/// Message IDs are de-duplicated across the whole day, not per file: a resumed
/// session replays earlier turns into a new transcript with the same IDs. That
/// makes per-file totals impossible to subtract, so if any file shrinks or
/// disappears the day is re-scanned from scratch. The cache is keyed by the
/// local calendar day and cleared at rollover.
///
/// Not thread-safe: `UsageManager` serializes refreshes on one background queue.
final class TranscriptScanner {
    struct DayStats: Equatable {
        var date: String
        var tokensByModel: [String: Int64] = [:]
        var messageCount = 0
        var toolCallCount = 0
        var sessionCount = 0

        var totalTokens: Int64 { tokensByModel.values.reduce(0, +) }
    }

    private struct DayAccumulator {
        var tokensByModel: [String: Int64] = [:]
        var messageCount = 0
        var toolCallCount = 0
        var sessionIDs = Set<String>()
        var seenMessageIDs = Set<String>()
    }

    private struct FileState {
        var offset: UInt64 = 0
        var size: UInt64 = 0
        var modified: Date = .distantPast
    }

    private struct Candidate {
        let path: String
        let size: UInt64
        let modified: Date
    }

    let directory: String
    private var dayStart: Date?
    private var files: [String: FileState] = [:]
    private var day = DayAccumulator()

    /// Work done by the most recent `scan`, for tests and diagnostics.
    private(set) var lastPassBytes = 0
    private(set) var lastPassFilesRead = 0
    private(set) var lastPassWasFullRescan = false

    private let chunkSize: Int
    private var utcCutoff: [UInt8] = []
    private let decoder = JSONDecoder()
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plain = Date.ISO8601FormatStyle()

    init(directory: String, chunkSize: Int = 1024 * 1024) {
        precondition(chunkSize > 0)
        self.directory = directory
        self.chunkSize = chunkSize
    }

    /// Returns today's totals, or nil when no message was recorded today.
    func scan(now: Date = Date(), calendar: Calendar = .current) -> DayStats? {
        let startOfDay = calendar.startOfDay(for: now)
        let today = DayFormat.string(from: now, calendar: calendar)

        lastPassBytes = 0
        lastPassFilesRead = 0
        lastPassWasFullRescan = false

        if dayStart != startOfDay {
            reset()
            dayStart = startOfDay
            utcCutoff = Array(Self.plain.format(startOfDay).utf8.prefix(19))
        }

        let candidates = collectCandidates(modifiedSince: startOfDay)
        let candidateSizes = Dictionary(uniqueKeysWithValues: candidates.map { ($0.path, $0.size) })

        // A vanished or truncated file invalidates the day's de-duplication.
        let invalidated = files.contains { path, state in
            guard let size = candidateSizes[path] else { return true }
            return size < state.offset
        }
        if invalidated {
            reset()
            lastPassWasFullRescan = true
        }

        for candidate in candidates {
            if let existing = files[candidate.path], existing.size == candidate.size, existing.modified == candidate.modified {
                continue
            }

            var state = files[candidate.path] ?? FileState()

            guard let handle = FileHandle(forReadingAtPath: candidate.path) else { continue }
            defer { try? handle.close() }

            if state.offset > 0 {
                guard (try? handle.seek(toOffset: state.offset)) != nil else { continue }
            }

            lastPassFilesRead += 1
            // Stop at the size we observed, even if a writer is still appending.
            var remaining = candidate.size - state.offset
            var partial = Data()
            while remaining > 0 {
                let read = autoreleasepool {
                    guard let chunk = try? handle.read(upToCount: Int(min(UInt64(chunkSize), remaining))),
                          !chunk.isEmpty else { return 0 }
                    consume(chunk, partial: &partial, startOfDay: startOfDay)
                    return chunk.count
                }
                guard read > 0 else { break }
                lastPassBytes += read
                remaining -= UInt64(read)
            }
            // Commit only complete records. A short read also leaves the file
            // eligible for another pass, even if its metadata doesn't change.
            state.size = candidate.size - remaining
            state.offset = state.size - UInt64(partial.count)
            state.modified = candidate.modified
            files[candidate.path] = state
        }

        guard day.messageCount > 0 else { return nil }

        return DayStats(
            date: today,
            tokensByModel: day.tokensByModel,
            messageCount: day.messageCount,
            toolCallCount: day.toolCallCount,
            sessionCount: day.sessionIDs.count
        )
    }

    private func reset() {
        files.removeAll()
        day = DayAccumulator()
    }

    private func collectCandidates(modifiedSince startOfDay: Date) -> [Candidate] {
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: directory),
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var result: [Candidate] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "jsonl" else { continue }
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let modified = values.contentModificationDate,
                  modified >= startOfDay else { continue }
            result.append(Candidate(path: url.path, size: UInt64(values.fileSize ?? 0), modified: modified))
        }
        // Stable order keeps which file "wins" a duplicated message ID deterministic.
        return result.sorted { $0.path < $1.path }
    }

    /// Scan contiguous bytes for LF. Only a record crossing a chunk boundary
    /// needs a separate buffer. Keep the final incomplete line out of the totals.
    private func consume(_ data: Data, partial: inout Data, startOfDay: Date) {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var start = 0
            while let newline = memchr(base + start, 0x0A, bytes.count - start) {
                let end = base.distance(to: newline)
                if !partial.isEmpty {
                    partial.append(data[start..<end])
                    parse(partial, startOfDay: startOfDay)
                    partial = Data()
                } else if end > start, mayBeCurrent(base + start, count: end - start) {
                    parse(data[start..<end], startOfDay: startOfDay)
                }
                start = end + 1
            }
            if start < bytes.count { partial.append(data[start...]) }
        }
    }

    /// A resumed transcript can contain days of old messages. Reject a line
    /// only when ALL timestamp keys (including nested ones) are absent or old.
    /// Claude writes UTC to milliseconds. Other spellings and escaped keys go
    /// through the decoder, which always makes the final inclusion decision.
    private func mayBeCurrent(_ line: UnsafeRawPointer, count: Int) -> Bool {
        let key: StaticString = #""timestamp""#
        let keyLength = key.utf8CodeUnitCount
        var i = 0
        while i + keyLength <= count {
            let width = min(16, count - i - keyLength + 1)
            if width == 16 && !Self.hasKeyCandidate(line + i) {
                i += width
                continue
            }
            for j in i..<(i + width) {
                let p = line + j
                if memcmp(p, #"\u"#, 2) == 0 { return true }
                guard memcmp(p, key.utf8Start, keyLength) == 0 else { continue }
                // Compare YYYY-MM-DDTHH:mm:ss with local midnight expressed
                // in UTC. The cutoff is a whole second, so ties must be parsed.
                let value = p + keyLength
                guard count - j - keyLength >= 27,
                      memcmp(value, #":""#, 2) == 0,
                      memcmp(value + 25, #"Z""#, 2) == 0,
                      utcCutoff.count == 19,
                      memcmp(value + 2, utcCutoff, 19) < 0 else { return true }
            }
            i += width
        }
        return false
    }

    /// Check 16 possible starts at once. XOR gives a zero byte for each
    /// matching character. A zero in all three positions could be "timestamp"
    /// and a Unicode escape could encode part of a key. The caller guarantees
    /// enough bytes for a full key at each position, including the last one.
    private static func hasKeyCandidate(_ p: UnsafeRawPointer) -> Bool {
        let first = p.loadUnaligned(as: SIMD16<UInt8>.self)
        let second = (p + 1).loadUnaligned(as: SIMD16<UInt8>.self)
        let atOffset8 = (p + 8).loadUnaligned(as: SIMD16<UInt8>.self)
        let key = (first ^ UInt8(ascii: #"""#)) | (second ^ UInt8(ascii: "t")) | (atOffset8 ^ UInt8(ascii: "m"))
        let escape = (first ^ UInt8(ascii: #"\"#)) | (second ^ UInt8(ascii: "u"))
        return simd_reduce_min(key) == 0 || simd_reduce_min(escape) == 0
    }

    // Decode just the counters and identifiers. In particular, never turn tool
    // input, output or conversation text into a tree of Foundation objects.
    private struct Record: Decodable {
        let type: String
        let timestamp: String
        let isMeta: Bool?
        let isSidechain: Bool?
        let sessionId: String?
        let message: Message?

        enum CodingKeys: CodingKey { case type, timestamp, isMeta, isSidechain, sessionId, message }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            type = try fields.decode(String.self, forKey: .type)
            timestamp = try fields.decode(String.self, forKey: .timestamp)
            isMeta = try? fields.decodeIfPresent(Bool.self, forKey: .isMeta)
            isSidechain = try? fields.decodeIfPresent(Bool.self, forKey: .isSidechain)
            sessionId = try? fields.decodeIfPresent(String.self, forKey: .sessionId)
            message = type == "assistant" ? try? fields.decode(Message.self, forKey: .message) : nil
        }
    }

    private struct Message: Decodable {
        struct Block: Decodable { let type: String? }
        struct Usage: Decodable {
            let input_tokens: Int64?
            let output_tokens: Int64?
            let cache_creation_input_tokens: Int64?
        }
        let model: String?
        let id: String?
        let content: [Block]?
        let usage: Usage?

        enum CodingKeys: CodingKey { case model, id, content, usage }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            model = try? fields.decode(String.self, forKey: .model)
            id = try? fields.decode(String.self, forKey: .id)
            content = try? fields.decode([Block].self, forKey: .content)
            usage = try? fields.decode(Usage.self, forKey: .usage)
        }
    }

    private func parse(_ line: Data, startOfDay: Date) {
        guard let record = try? decoder.decode(Record.self, from: line),
              record.type == "user" || record.type == "assistant",
              record.isMeta != true,
              let timestamp = (try? Self.fractional.parse(record.timestamp)) ?? (try? Self.plain.parse(record.timestamp)),
              timestamp >= startOfDay else { return }

        day.messageCount += 1
        if record.isSidechain != true, let sessionID = record.sessionId {
            day.sessionIDs.insert(sessionID)
        }
        guard record.type == "assistant", let message = record.message else { return }
        for block in message.content ?? [] where block.type == "tool_use" {
            day.toolCallCount += 1
        }

        guard let usage = message.usage, let model = message.model else { return }
        if let id = message.id, !day.seenMessageIDs.insert(id).inserted { return }
        let input = usage.input_tokens ?? 0
        let output = usage.output_tokens ?? 0
        let cacheCreate = usage.cache_creation_input_tokens ?? 0
        // Excludes cache_read_input_tokens, matching stats-cache.json's daily totals.
        day.tokensByModel[model, default: 0] += input + output + cacheCreate
    }
}
