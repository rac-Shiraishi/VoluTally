import AppKit
import Foundation
import Darwin

struct ExternalVolumeUsage: Codable, Equatable {
    static let monitorLimit = 4
    // id is the legacy filesystem UUID. Only seriesID identifies a graph series.
    var id: String? = nil
    let name: String
    let totalBytes: Int64?
    let freeBytes: Int64?
    var mountPath: String? = nil
    var seriesID: UUID? = nil
    var observedAt: Date? = nil

    private enum CodingKeys: String, CodingKey {
        case id, name, totalBytes, freeBytes, seriesID
    }

    var displayName: String {
        if let observedAt {
            return "\(name) (\(observedAt.formatted(date: .abbreviated, time: .standard)), \(seriesID?.uuidString.prefix(8) ?? ""))"
        }
        if let mountPath { return name + " (" + URL(fileURLWithPath: mountPath).lastPathComponent + ")" }
        return name
    }

    var selectionKey: String {
        if let seriesID { return seriesID.uuidString }
        return "mount:" + (mountPath ?? name)
    }

    func observation(in sample: UsageSample) -> Self? {
        guard let seriesID else { return nil }
        return sample.externalVolumes?.first { $0.seriesID == seriesID }
    }

    func freeBytes(in sample: UsageSample) -> Int64? {
        observation(in: sample)?.freeBytes
    }

    struct Inventory {
        let volumes: [ExternalVolumeUsage]
        let unresolvedMountPaths: Set<String>

        var historyObservations: [ExternalVolumeUsage] {
            volumes.filter { $0.seriesID != nil }
        }
    }

    static func graphCandidates(current: [Self], samples: [UsageSample]) -> [Self] {
        var past: [Self] = []
        var seen = Set<UUID>()
        for sample in samples.reversed() {
            for volume in sample.externalVolumes ?? [] {
                guard volume.freeBytes != nil, let seriesID = volume.seriesID,
                      seen.insert(seriesID).inserted else { continue }
                past.append(Self(name: volume.name, totalBytes: nil, freeBytes: nil,
                                   seriesID: seriesID, observedAt: sample.timestamp))
            }
        }
        let active = distinct(current.filter { volume in
            guard let seriesID = volume.seriesID else { return false }
            return volume.freeBytes != nil || seen.contains(seriesID)
        })
        let activeIDs = Set(active.compactMap(\.seriesID))
        return active + past.filter { volume in
            volume.seriesID.map { !activeIDs.contains($0) } ?? false
        }
    }

    static func graphVolumes(candidates: [Self], hidden: Set<String>, preferred: String? = nil) -> [Self] {
        var visible = candidates.filter { !hidden.contains($0.selectionKey) }
        if let preferred, let index = visible.firstIndex(where: { $0.selectionKey == preferred }), index >= monitorLimit {
            let selected = visible.remove(at: index)
            visible.insert(selected, at: monitorLimit - 1)
        }
        return Array(visible.prefix(monitorLimit))
    }

    static func distinct(_ volumes: [Self]) -> [Self] {
        let sorted = volumes.sorted { ($0.name, $0.selectionKey) < ($1.name, $1.selectionKey) }
        var seen = Set<String>()
        return sorted.filter { seen.insert($0.selectionKey).inserted }
    }
}

/// The sampling queue owns every lease and drains kernel events before reusing a descriptor.
final class ExternalMountHistory {
    struct Reading {
        let name: String
        let totalBytes: Int64?
        let freeBytes: Int64?
    }

    struct Lease {
        let read: () -> Reading?
    }

    enum OpenResult {
        case monitored(Lease)
        case currentOnly(Reading)
        case excluded
        case unavailable
    }

    private struct Session {
        let lease: Lease
        let id = UUID()
        let startedAt = Date()
    }

    private var sessions: [String: Session] = [:]
    private let paths: () -> [String]?
    private let openMount: (String) -> OpenResult

    init(paths: @escaping () -> [String]? = {
        FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes])
            .map { $0.map(\.path) }
    }, openMount: @escaping (String) -> OpenResult = MountRoot.openMount) {
        self.paths = paths
        self.openMount = openMount
    }

    func invalidate(path: String?) {
        if let path { sessions.removeValue(forKey: path) }
        else { sessions.removeAll() }
    }

    func handleMountNotification(_ notification: Notification) {
        let path = (notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
        if notification.name == NSWorkspace.didRenameVolumeNotification {
            let oldPath = (notification.userInfo?[NSWorkspace.oldVolumeURLUserInfoKey] as? URL)?.path
            // Observation revalidates continuity for same-path renames and incomplete notifications.
            if let oldPath, let path, oldPath != path {
                invalidate(path: oldPath)
                invalidate(path: path)
            }
        } else {
            invalidate(path: notification.name == NSWorkspace.didWakeNotification ? nil : path)
        }
    }

    func observe() -> ExternalVolumeUsage.Inventory? {
        guard let paths = paths() else {
            invalidate(path: nil)
            return nil
        }
        let listed = Set(paths)
        sessions = sessions.filter { listed.contains($0.key) }
        var volumes: [ExternalVolumeUsage] = []
        var unresolved = Set<String>()
        for path in listed.sorted() {
            var session = sessions[path]
            var reading = session?.lease.read()
            if reading == nil {
                sessions.removeValue(forKey: path)
                session = nil
                switch openMount(path) {
                case .monitored(let lease):
                    let next = Session(lease: lease)
                    reading = next.lease.read()
                    if reading != nil {
                        sessions[path] = next
                        session = next
                    }
                case .currentOnly(let current): reading = current
                case .excluded: continue
                case .unavailable: break
                }
            }
            if let reading {
                volumes.append(ExternalVolumeUsage(name: reading.name, totalBytes: reading.totalBytes,
                                                   freeBytes: reading.freeBytes, mountPath: path,
                                                   seriesID: session?.id, observedAt: session?.startedAt))
            } else {
                unresolved.insert(path)
            }
        }
        return ExternalVolumeUsage.Inventory(volumes: ExternalVolumeUsage.distinct(volumes),
                                             unresolvedMountPaths: unresolved)
    }

    struct RootIdentity: Equatable {
        let device: dev_t
        let inode: ino_t

        init(device: dev_t, inode: ino_t) {
            self.device = device
            self.inode = inode
        }

        fileprivate init?(_ info: stat) {
            guard info.st_mode & UInt16(S_IFMT) == UInt16(S_IFDIR) else { return nil }
            self.init(device: info.st_dev, inode: info.st_ino)
        }
    }

    struct MountedFileSystem {
        let path: String
        let id: [UInt8]
        let isLocal: Bool
        let totalBytes: Int64?
        let freeBytes: Int64?

        func matches(_ other: Self) -> Bool {
            path == other.path && id == other.id && isLocal == other.isLocal
        }

        func reading(name: String) -> Reading {
            Reading(name: name, totalBytes: totalBytes, freeBytes: freeBytes)
        }
    }

    struct WatchedRoot {
        let identity: () -> RootIdentity?
        let fileSystem: () -> MountedFileSystem?
        let hasNoInvalidation: () -> Bool
    }

    static func inspectMount(
        _ path: String,
        identity: @escaping () -> RootIdentity?,
        fileSystem: @escaping () -> MountedFileSystem?,
        watch: () -> WatchedRoot?,
        classify: @escaping () -> (isInternal: Bool, name: String)?
    ) -> OpenResult {
        guard let firstIdentity = identity(),
              let firstFS = fileSystem(), firstFS.path == path,
              identity() == firstIdentity else { return .unavailable }
        guard firstFS.isLocal else { return .excluded }

        let watched = watch()
        guard let metadata = classify(),
              identity() == firstIdentity,
              let lastFS = fileSystem(), firstFS.matches(lastFS),
              identity() == firstIdentity else { return .unavailable }
        guard !metadata.isInternal else { return .excluded }
        guard let watched else { return .currentOnly(lastFS.reading(name: metadata.name)) }

        return .monitored(Lease(read: {
            guard watched.identity() == firstIdentity,
                  identity() == firstIdentity else { return nil }
            let descriptorFS = watched.fileSystem()
            let pathFS = fileSystem()
            let currentName = classify()?.name ?? metadata.name
            // Failed capacity queries leave a gap. A successful query that disagrees
            // with the admitted mount invalidates the lease even if the other query failed.
            guard descriptorFS.map(firstFS.matches) != false,
                  pathFS.map(firstFS.matches) != false,
                  watched.identity() == firstIdentity,
                  identity() == firstIdentity,
                  watched.hasNoInvalidation() else { return nil }
            if let descriptorFS, pathFS != nil {
                return descriptorFS.reading(name: currentName)
            }
            return Reading(name: currentName, totalBytes: nil, freeBytes: nil)
        }))
    }

    private final class MountRoot {
        private let fd: Int32
        private let queue: Int32

        private init(fd: Int32, queue: Int32) {
            self.fd = fd
            self.queue = queue
        }

        deinit {
            if queue >= 0 { close(queue) }
            close(fd)
        }

        static func openMount(_ path: String) -> OpenResult {
            inspectMount(path, identity: {
                var info = stat()
                return lstat(path, &info) == 0 ? RootIdentity(info) : nil
            }, fileSystem: {
                var info = statfs()
                return statfs(path, &info) == 0 ? snapshot(info) : nil
            }, watch: {
                watchRoot(path)
            }, classify: {
                let url = URL(fileURLWithPath: path, isDirectory: true)
                guard let info = try? url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeNameKey]),
                      let isInternal = info.volumeIsInternal else { return nil }
                return (isInternal, info.volumeName ?? url.lastPathComponent)
            })
        }

        private static func watchRoot(_ path: String) -> WatchedRoot? {
            let fd = Darwin.open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            let queue = kqueue()
            let root = MountRoot(fd: fd, queue: queue)
            var registration = kevent()
            registration.ident = UInt(fd)
            registration.filter = Int16(EVFILT_VNODE)
            registration.flags = UInt16(EV_ADD | EV_CLEAR)
            registration.fflags = UInt32(NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE)
            guard queue >= 0, fcntl(queue, F_SETFD, FD_CLOEXEC) == 0,
                  kevent(queue, &registration, 1, nil, 0, nil) == 0 else { return nil }
            return WatchedRoot(identity: {
                var info = stat()
                return fstat(root.fd, &info) == 0 ? RootIdentity(info) : nil
            }, fileSystem: {
                var info = statfs()
                return fstatfs(root.fd, &info) == 0 ? snapshot(info) : nil
            }, hasNoInvalidation: {
                var event = kevent()
                var timeout = timespec()
                return kevent(root.queue, nil, 0, &event, 1, &timeout) == 0
            })
        }

        private static func snapshot(_ info: statfs) -> MountedFileSystem {
            let path = withUnsafeBytes(of: info.f_mntonname) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            let blockSize = Int64(info.f_bsize)
            let total = Int64(exactly: info.f_blocks).map { $0.multipliedReportingOverflow(by: blockSize) }
            let free = Int64(exactly: info.f_bavail).map { $0.multipliedReportingOverflow(by: blockSize) }
            return MountedFileSystem(
                path: path,
                id: withUnsafeBytes(of: info.f_fsid) { Array($0) },
                isLocal: info.f_flags & UInt32(MNT_LOCAL) != 0,
                totalBytes: total.flatMap { !$0.overflow && $0.partialValue > 0 ? $0.partialValue : nil },
                freeBytes: free.flatMap { !$0.overflow && $0.partialValue >= 0 ? $0.partialValue : nil }
            )
        }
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
    let diskFreeBytes: Int64?
    let memoryReclaimableFraction: Double?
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
        self.history = Array(history.filter { $0.diskFreeBytes != nil }.sorted { $0.timestamp < $1.timestamp }.suffix(80640))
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
                        from: self.history[extremes.last!].diskFreeBytes!, to: sample.diskFreeBytes!
                    ) <= 0 { extremes.removeLast() }
                    extremes.append(i)
                    if sample.timestamp > prior.observedAt,
                       direction.change(from: self.history[extremes[head]].diskFreeBytes!,
                                        to: sample.diskFreeBytes!) < rule.thresholdBytes / 2 {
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
        guard let free = sample.diskFreeBytes else { return [] }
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
                    direction == .decrease ? $0.diskFreeBytes! < $1.diskFreeBytes! : $0.diskFreeBytes! > $1.diskFreeBytes!
                }) else { continue }
                let key = Self.key(rule.name, direction)
                let change = direction.change(from: extreme.diskFreeBytes!, to: free)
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
                                          observedAt: sample.timestamp, freeBeforeBytes: extreme.diskFreeBytes!,
                                          freeAfterBytes: free, observationGapSeconds: gap,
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
