import Foundation

struct ExternalVolumeUsage: Codable, Equatable {
    static let monitorLimit = 4
    let id: String?
    let name: String
    let totalBytes: Int64
    let freeBytes: Int64
    var mountPath: String? = nil

    private enum CodingKeys: String, CodingKey {
        case id, name, totalBytes, freeBytes
    }

    var selectionKey: String {
        if let id { return "uuid:" + id }
        return "mount:" + (mountPath ?? name)
    }

    func freeBytes(in sample: UsageSample) -> Int64? {
        guard let id else { return nil }
        return sample.externalVolumes?.first { $0.id == id }?.freeBytes
    }

    static func mounted() -> [Self] {
        let keys: [URLResourceKey] = [
            .volumeIsLocalKey, .volumeIsInternalKey, .volumeUUIDStringKey,
            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey
        ]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]
        ) ?? []
        let volumes: [Self] = urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.volumeIsLocal == true, values.volumeIsInternal == false,
                  let total = values.volumeTotalCapacity, total > 0,
                  let free = values.volumeAvailableCapacity, free >= 0 else { return nil }
            return Self(
                id: values.volumeUUIDString,
                name: values.volumeName ?? url.lastPathComponent,
                totalBytes: Int64(total), freeBytes: Int64(free), mountPath: url.path
            )
        }
        return monitored(volumes)
    }

    static func monitored(_ volumes: [Self]) -> [Self] {
        let sorted = volumes.sorted { ($0.name, $0.selectionKey) < ($1.name, $1.selectionKey) }
        var seen = Set<String>()
        return Array(sorted.filter { seen.insert($0.selectionKey).inserted }.prefix(monitorLimit))
    }
}

enum MemoryPressureLevel: Int32, Codable {
    // XNU exports NOTE_MEMORYSTATUS_PRESSURE_* values through this sysctl.
    case normal = 1
    case warning = 2
    case critical = 4

    var chartLevel: Double {
        switch self {
        case .normal: return 0
        case .warning: return 1
        case .critical: return 2
        }
    }
}

struct CPUTicks {
    let user: UInt32
    let system: UInt32
    let idle: UInt32
    let nice: UInt32

    func usageFraction(since previous: Self) -> Double? {
        // Mach exports cumulative 32-bit counters. Subtract before widening so wraparound preserves the interval.
        let active = UInt64(user &- previous.user) + UInt64(system &- previous.system) + UInt64(nice &- previous.nice)
        let total = active + UInt64(idle &- previous.idle)
        guard total > 0 else { return nil }
        return Double(active) / Double(total)
    }
}

struct UsageSample: Codable, Equatable {
    let timestamp: Date
    let diskFreeBytes: Int64
    let memoryReclaimableFraction: Double
    var bootTime: Date? = nil
    var swapUsedBytes: Int64? = nil
    var swapTotalBytes: Int64? = nil
    var systemObservationNotes: [String]? = nil
    var externalVolumes: [ExternalVolumeUsage]? = nil
    var memoryPressure: MemoryPressureLevel? = nil
    var cpuUsageFraction: Double? = nil
}

enum GraphRange: Int, CaseIterable {
    case twoHours = 2
    case oneDay = 24
    case sevenDays = 168

    var title: String {
        switch self {
        case .twoHours: return "2時間"
        case .oneDay: return "24時間"
        case .sevenDays: return "7日間"
        }
    }

    var duration: TimeInterval { TimeInterval(rawValue * 60 * 60) }
}

struct AxisScale: Equatable {
    let lower: Int
    let upper: Int
    let step: Int

    var ticks: [Int] {
        guard step > 0, upper >= lower else { return [] }
        return stride(from: lower, through: upper, by: step).map { $0 }
    }

    func labeledTicks(maxCount: Int) -> [Int] {
        let allTicks = ticks
        guard maxCount > 0 else { return [] }
        if maxCount == 1 { return allTicks.first.map { [$0] } ?? [] }
        guard allTicks.count > maxCount else { return allTicks }
        let strideSize = Int(ceil(Double(allTicks.count - 1) / Double(maxCount - 1)))
        var result = Swift.stride(from: 0, to: allTicks.count, by: strideSize).map { allTicks[$0] }
        if result.last != allTicks.last {
            if result.count == maxCount { result.removeLast() }
            result.append(allTicks.last!)
        }
        return result
    }

    static func nice(
        values: [Double],
        minimumSpan: Int,
        targetIntervals: Int = 4,
        bounds: ClosedRange<Int>? = nil
    ) -> AxisScale {
        let finite = values.filter(\.isFinite)
        let observedMinimum = finite.min() ?? 0
        let observedMaximum = finite.max() ?? Double(minimumSpan)
        let center = (observedMinimum + observedMaximum) / 2
        let span = max(observedMaximum - observedMinimum, Double(minimumSpan))
        let rawMinimum = center - span / 2
        let rawMaximum = center + span / 2
        let step = niceIntegerStep(span / Double(max(1, targetIntervals)))

        var lower = Int(floor(rawMinimum / Double(step))) * step
        var upper = Int(ceil(rawMaximum / Double(step))) * step
        if lower == upper { upper += step }

        if let bounds {
            lower = max(bounds.lowerBound, lower)
            upper = min(bounds.upperBound, upper)
            if upper <= lower {
                lower = bounds.lowerBound
                upper = min(bounds.upperBound, lower + max(step, minimumSpan))
            }
        }
        return AxisScale(lower: lower, upper: upper, step: step)
    }

    func addingHeadroom(above: Bool) -> AxisScale {
        if above {
            let (newUpper, overflow) = upper.addingReportingOverflow(step)
            return AxisScale(lower: lower, upper: overflow ? upper : newUpper, step: step)
        }
        // A storage free-space axis cannot extend below zero.
        return AxisScale(lower: max(0, lower - step), upper: upper, step: step)
    }

    private static func niceIntegerStep(_ rawStep: Double) -> Int {
        guard rawStep > 1 else { return 1 }
        let magnitude = pow(10, floor(log10(rawStep)))
        let normalized = rawStep / magnitude
        let multiplier: Double
        if normalized <= 1 { multiplier = 1 }
        else if normalized <= 2 { multiplier = 2 }
        else if normalized <= 5 { multiplier = 5 }
        else { multiplier = 10 }
        return max(1, Int(multiplier * magnitude))
    }
}

struct CacheDelta: Codable, Equatable {
    let name: String
    let bytes: Int64
}

struct DiskDropEpisode: Codable, Equatable, Identifiable {
    let id: UUID
    let startedAt: Date
    var endedAt: Date
    let freeBeforeBytes: Int64
    var freeAfterBytes: Int64
    var sampleCount: Int
    var cacheDeltas: [CacheDelta]

    var droppedBytes: Int64 { max(0, freeBeforeBytes - freeAfterBytes) }
    var duration: TimeInterval { max(0, endedAt.timeIntervalSince(startedAt)) }
}

struct DiskDropTracker {
    let thresholdBytes: Int64
    let mergeInterval: TimeInterval
    private(set) var activeEpisode: DiskDropEpisode?

    init(thresholdBytes: Int64 = 2 * 1_073_741_824, mergeInterval: TimeInterval = 90) {
        self.thresholdBytes = thresholdBytes
        self.mergeInterval = mergeInterval
    }

    mutating func observe(
        at date: Date,
        before: Int64,
        after: Int64,
        cacheDeltas: [CacheDelta] = []
    ) -> DiskDropEpisode? {
        let isDrop = before - after >= thresholdBytes
        guard isDrop else {
            if let activeEpisode, date.timeIntervalSince(activeEpisode.endedAt) > mergeInterval {
                self.activeEpisode = nil
                return activeEpisode
            }
            return nil
        }

        if var activeEpisode,
           date.timeIntervalSince(activeEpisode.endedAt) <= mergeInterval {
            activeEpisode.endedAt = date
            activeEpisode.freeAfterBytes = min(activeEpisode.freeAfterBytes, after)
            activeEpisode.sampleCount += 1
            activeEpisode.cacheDeltas = mergedCacheDeltas(activeEpisode.cacheDeltas, cacheDeltas)
            self.activeEpisode = activeEpisode
            return activeEpisode
        }

        let episode = DiskDropEpisode(
            id: UUID(),
            startedAt: date,
            endedAt: date,
            freeBeforeBytes: before,
            freeAfterBytes: after,
            sampleCount: 1,
            cacheDeltas: cacheDeltas.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
        )
        activeEpisode = episode
        return episode
    }

    private func mergedCacheDeltas(_ lhs: [CacheDelta], _ rhs: [CacheDelta]) -> [CacheDelta] {
        var totals = Dictionary(uniqueKeysWithValues: lhs.map { ($0.name, $0.bytes) })
        for delta in rhs where delta.bytes > 0 {
            totals[delta.name] = max(totals[delta.name, default: 0], delta.bytes)
        }
        return totals.map(CacheDelta.init(name:bytes:)).sorted { $0.bytes > $1.bytes }
    }
}

func cacheDeltas(
    before: [(name: String, bytes: Int64)],
    after: [(name: String, bytes: Int64)]
) -> [CacheDelta] {
    let baseline = Dictionary(uniqueKeysWithValues: before.map { ($0.name, $0.bytes) })
    return after.compactMap { entry in
        let delta = entry.bytes - baseline[entry.name, default: entry.bytes]
        return delta > 0 ? CacheDelta(name: entry.name, bytes: delta) : nil
    }.sorted { $0.bytes > $1.bytes }
}

func parseLegacyDiskDropReading(_ line: Substring, date: (String) -> Date?) -> (Date, Int64, Int64)? {
    let gib: Int64 = 1_073_741_824
    let fields = line.split(separator: " ")
    guard fields.count >= 3, let timestamp = date(String(fields[0])),
          let beforeField = fields.first(where: { $0.hasPrefix("free_before_gib=") }),
          let afterField = fields.first(where: { $0.hasPrefix("free_after_gib=") }),
          let before = Int64(beforeField.dropFirst("free_before_gib=".count)),
          let after = Int64(afterField.dropFirst("free_after_gib=".count)),
          (0...Int64.max / gib).contains(before), (0...Int64.max / gib).contains(after) else { return nil }
    return (timestamp, before * gib, after * gib)
}

func parseLegacyDiskDropEpisodes(_ text: String) -> [DiskDropEpisode] {
    let iso = ISO8601DateFormatter()
    var tracker = DiskDropTracker()
    var episodesByID: [UUID: DiskDropEpisode] = [:]

    for line in text.split(separator: "\n") {
        guard let (date, before, after) = parseLegacyDiskDropReading(line, date: iso.date(from:)),
              let episode = tracker.observe(at: date, before: before, after: after) else { continue }
        episodesByID[episode.id] = episode
    }
    return episodesByID.values.sorted { $0.startedAt < $1.startedAt }
}


// Rolling peak-to-current loss and valley-to-current gain, independently evaluated per horizon.
// Readings are filesystem free space, not bytes attributed to a writer.
struct DiskTrendRule: Equatable {
    let name: String
    let seconds: TimeInterval
    let thresholdBytes: Int64
    static let defaults: [DiskTrendRule] = [
        .init(name: "30秒で2 GiB", seconds: 30, thresholdBytes: 2 * 1_073_741_824),
        .init(name: "10分で5 GiB", seconds: 600, thresholdBytes: 5 * 1_073_741_824),
        .init(name: "30分で8 GiB", seconds: 1800, thresholdBytes: 8 * 1_073_741_824),
        .init(name: "6時間で10 GiB", seconds: 21600, thresholdBytes: 10 * 1_073_741_824),
        .init(name: "24時間で20 GiB", seconds: 86400, thresholdBytes: 20 * 1_073_741_824),
        .init(name: "7日で10 GiB", seconds: 604800, thresholdBytes: 10 * 1_073_741_824)
    ]
}

enum DiskTrendDirection: String, Codable, CaseIterable {
    case decrease, increase

    func change(from before: Int64, to after: Int64) -> Int64 {
        self == .decrease ? before - after : after - before
    }
}

struct DiskTrendEvent: Codable, Equatable {
    let id: UUID
    let rule: String
    let startedAt: Date
    let observedAt: Date
    let freeBeforeBytes: Int64
    let freeAfterBytes: Int64
    let observationGapSeconds: TimeInterval
    var direction: DiskTrendDirection? = nil
    var bootTimeBefore: Date? = nil
    var bootTimeAfter: Date? = nil
    var effectiveDirection: DiskTrendDirection {
        direction ?? (freeAfterBytes > freeBeforeBytes ? .increase : .decrease)
    }
    var changedBytes: Int64 { effectiveDirection.change(from: freeBeforeBytes, to: freeAfterBytes) }
    var crossedBoot: Bool? {
        guard let bootTimeBefore, let bootTimeAfter else { return nil }
        return abs(bootTimeAfter.timeIntervalSince(bootTimeBefore)) > 1
    }
    var droppedBytes: Int64 { freeBeforeBytes - freeAfterBytes }
}

struct DiskTrendDetector {
    private(set) var history: [UsageSample]
    private var lastEmitted: [String: DiskTrendEvent] = [:]
    let rules: [DiskTrendRule]

    init(history: [UsageSample] = [], previousEvents: [DiskTrendEvent] = [], rules: [DiskTrendRule] = DiskTrendRule.defaults) {
        self.history = Array(history.sorted { $0.timestamp < $1.timestamp }.suffix(80640))
        self.rules = rules
        for event in previousEvents.sorted(by: { $0.observedAt < $1.observedAt }) {
            lastEmitted[Self.key(event.rule, event.effectiveDirection)] = event
        }
        // Reconstruct rearming from durable readings after the last saved event.
        // A recovery is meaningful even if a later drop could not be persisted.
        // Monotonic peak queues keep restart work linear in the retained history.
        for rule in rules {
            for direction in DiskTrendDirection.allCases {
                let key = Self.key(rule.name, direction)
                guard let prior = lastEmitted[key] else { continue }
                var extremes: [Int] = []
                var head = 0
                for i in self.history.indices {
                    let sample = self.history[i]
                    let cutoff = sample.timestamp.addingTimeInterval(-rule.seconds - 2)
                    while head < extremes.count && self.history[extremes[head]].timestamp < cutoff { head += 1 }
                    while extremes.count > head && direction.change(
                        from: self.history[extremes.last!].diskFreeBytes, to: sample.diskFreeBytes
                    ) <= 0 { extremes.removeLast() }
                    extremes.append(i)
                    if sample.timestamp > prior.observedAt,
                       direction.change(from: self.history[extremes[head]].diskFreeBytes,
                                        to: sample.diskFreeBytes) < rule.thresholdBytes / 2 {
                        lastEmitted.removeValue(forKey: key)
                        break
                    }
                }
            }
        }
    }

    private static func key(_ rule: String, _ direction: DiskTrendDirection) -> String {
        direction.rawValue + ":" + rule
    }

    mutating func observePersisting(_ sample: UsageSample, persist: ([DiskTrendEvent]) throws -> Void) throws -> [DiskTrendEvent] {
        var next = self
        let events = next.observe(sample)
        if !events.isEmpty { try persist(events) }
        self = next
        return events
    }

    mutating func observe(_ sample: UsageSample) -> [DiskTrendEvent] {
        // Do not infer chronology if wall-clock time moved backwards.
        if let last = history.last, sample.timestamp <= last.timestamp { return [] }
        let gap = history.last.map { sample.timestamp.timeIntervalSince($0.timestamp) } ?? 0
        let longest = rules.map(\.seconds).max() ?? 604800
        history.removeAll { $0.timestamp < sample.timestamp.addingTimeInterval(-longest - 2) }
        var result: [DiskTrendEvent] = []
        for rule in rules {
            // Two seconds accommodates timer jitter; gaps remain explicit in the event.
            let cutoff = sample.timestamp.addingTimeInterval(-rule.seconds - 2)
            let window = history.filter { $0.timestamp >= cutoff }
            for direction in DiskTrendDirection.allCases {
                guard let extreme = window.max(by: {
                    direction == .decrease ? $0.diskFreeBytes < $1.diskFreeBytes : $0.diskFreeBytes > $1.diskFreeBytes
                }) else { continue }
                let key = Self.key(rule.name, direction)
                let change = direction.change(from: extreme.diskFreeBytes, to: sample.diskFreeBytes)
                guard change >= rule.thresholdBytes else {
                    if change < rule.thresholdBytes / 2 { lastEmitted.removeValue(forKey: key) }
                    continue
                }
                if let prior = lastEmitted[key] {
                    let materiallyWorse = change >= prior.changedBytes + 2 * 1_073_741_824
                    let newWindow = extreme.timestamp > prior.observedAt && sample.timestamp.timeIntervalSince(prior.observedAt) >= rule.seconds
                    if !materiallyWorse && !newWindow { continue }
                }
                let event = DiskTrendEvent(id: UUID(), rule: rule.name, startedAt: extreme.timestamp,
                                          observedAt: sample.timestamp, freeBeforeBytes: extreme.diskFreeBytes,
                                          freeAfterBytes: sample.diskFreeBytes, observationGapSeconds: gap,
                                          direction: direction, bootTimeBefore: extreme.bootTime,
                                          bootTimeAfter: sample.bootTime)
                lastEmitted[key] = event
                result.append(event)
            }
        }
        history.append(sample)
        if history.count > 80640 { history.removeFirst(history.count - 80640) }
        return result
    }
}

enum BoundedJSONLog {
    static func load<T: Decodable>(_ type: T.Type, from url: URL, maxBytes: Int = 8 * 1024 * 1024) throws -> [T] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maxBytes else { throw CocoaError(.fileReadTooLarge) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([T].self, from: Data(contentsOf: url))
    }

    static func append<T: Codable>(_ values: [T], to url: URL, maxCount: Int, maxBytes: Int) throws {
        guard maxCount > 0, maxBytes > 0 else { throw CocoaError(.fileWriteUnknown) }
        var all = try load(T.self, from: url, maxBytes: maxBytes)
        all.append(contentsOf: values)
        all = Array(all.suffix(maxCount))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(all)
        while data.count > maxBytes && all.count > 1 {
            all.removeFirst(max(1, all.count / 4))
            data = try encoder.encode(all)
        }
        guard data.count <= maxBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}


// A failed read/rotation never replaces the original history with empty data.
enum BoundedLineLog {
    static func append(_ line: String, to url: URL, maxCount: Int, maxBytes: Int) throws {
        guard maxCount > 0, maxBytes > 0, let addition = line.data(using: .utf8), addition.count <= maxBytes else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let exists = FileManager.default.fileExists(atPath: url.path)
        let size = exists ? ((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0) : 0
        if size + addition.count > maxBytes {
            let original = try Data(contentsOf: url)
            guard let text = String(data: original, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
            var lines = Array((text + line).split(separator: "\n").suffix(maxCount))
            var data = Data((lines.joined(separator: "\n") + "\n").utf8)
            while data.count > maxBytes && lines.count > 1 {
                lines.removeFirst(max(1, lines.count / 8))
                data = Data((lines.joined(separator: "\n") + "\n").utf8)
            }
            guard data.count <= maxBytes else { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        } else if exists {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: addition)
        } else {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try addition.write(to: url, options: .withoutOverwriting)
        }
    }
}
