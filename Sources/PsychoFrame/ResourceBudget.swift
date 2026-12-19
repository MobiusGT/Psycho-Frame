import Foundation

/// Allocation class charged against a shared inspection budget.
public enum ResourceKind: String, Sendable, Hashable, Codable {
    /// Host-resident frame storage.
    case cpuFrameBuffer
    /// Texture memory.
    case gpuTexture
    /// Decoder surfaces or retained decoder memory.
    case decoderRetention
    /// Reconstructible cached content.
    case cache
    /// In-flight work, counted in requests.
    case request
}

/// Response to an explicit memory pressure notification.
public enum MemoryPressurePolicy: String, Sendable, Hashable, Codable {
    /// Keep all allocations.
    case ignore
    /// Discard evictable caches.
    case clearCaches
    /// Discard all evictable allocations.
    case evictAll
}

/// Limits for a shared inspection session. Byte limits exclude request counts.
public struct ResourceBudgetConfiguration: Sendable, Hashable {
    /// Maximum units per class, in bytes or request slots.
    public let limits: [ResourceKind: Int]
    /// Aggregate byte cap across all memory classes.
    public let totalBytes: Int
    /// Earliest classes are evicted first, oldest allocation first within a class.
    public let evictionOrder: [ResourceKind]
    /// Action when the host reports memory pressure.
    public let memoryPressurePolicy: MemoryPressurePolicy

    /// Sets nonnegative caps. Omitted classes follow the supplied order in default priority.
    public init(cpuFrameBytes: Int, gpuTextureBytes: Int, decoderRetentionBytes: Int, cacheBytes: Int,
                maxInFlightRequests: Int, totalBytes: Int = .max, evictionOrder: [ResourceKind] = [],
                memoryPressurePolicy: MemoryPressurePolicy = .clearCaches) {
        limits = [.cpuFrameBuffer: max(0, cpuFrameBytes), .gpuTexture: max(0, gpuTextureBytes),
                  .decoderRetention: max(0, decoderRetentionBytes), .cache: max(0, cacheBytes),
                  .request: max(0, maxInFlightRequests)]
        self.totalBytes = max(0, totalBytes)
        let defaults: [ResourceKind] = [.cache, .decoderRetention, .gpuTexture, .cpuFrameBuffer, .request]
        var seen = Set<ResourceKind>()
        self.evictionOrder = (evictionOrder + defaults).filter { seen.insert($0).inserted }
        self.memoryPressurePolicy = memoryPressurePolicy
    }
}

/// Atomic accounting view of all live reservations.
public struct ResourceBudgetSnapshot: Sendable, Hashable {
    /// Reserved bytes by class, with request slots counted separately under `.request`.
    public let usage: [ResourceKind: Int]
    /// Combined memory usage in bytes.
    public let totalBytes: Int
    /// Number of in-flight request slots held.
    public var inFlightRequests: Int { usage[.request, default: 0] }
}

/// Shared, explicitly created ledger. No pressure source or background work is installed.
public actor ResourceBudgetCoordinator {
    private struct Reservation {
        let id = UUID()
        let kind: ResourceKind
        let units: Int
        let onEvict: (@Sendable () -> Void)?
    }

    private let configuration: ResourceBudgetConfiguration
    private var reservations: [Reservation] = []

    /// Creates an empty ledger to share between inspection clients.
    public init(configuration: ResourceBudgetConfiguration) {
        self.configuration = configuration
    }

    /// Reports usage without exposing retained callbacks.
    public func snapshot() -> ResourceBudgetSnapshot {
        var usage: [ResourceKind: Int] = [:]
        var bytes = 0
        for entry in reservations {
            usage[entry.kind, default: 0] += entry.units
            if entry.kind != .request { bytes += entry.units }
        }
        return ResourceBudgetSnapshot(usage: usage, totalBytes: bytes)
    }

    /// Reserves bytes or request slots, returning a release token. Without a callback the allocation
    /// is pinned. Callbacks synchronously relinquish resources and must never block on this actor.
    /// A denied request leaves every reservation intact.
    public func reserve(_ kind: ResourceKind, units: Int = 1,
                        onEvict: (@Sendable () -> Void)? = nil) -> UUID? {
        guard units > 0, let limit = configuration.limits[kind], units <= limit else { return nil }
        let bytes = kind == .request ? 0 : units
        guard bytes <= configuration.totalBytes else { return nil }
        let current = snapshot()
        var classDeficit = current.usage[kind, default: 0] - (limit - units)
        var byteDeficit = current.totalBytes - (configuration.totalBytes - bytes)
        var victims: [Reservation] = []
        // Only same-class releases can satisfy a class cap. Avoid unrelated evictions.
        for entry in reservations where classDeficit > 0 && entry.kind == kind && entry.onEvict != nil {
            victims.append(entry)
            classDeficit -= entry.units
            if kind != .request { byteDeficit -= entry.units }
        }
        guard classDeficit <= 0 else { return nil }
        if byteDeficit > 0 {
            let selected = Set(victims.map(\.id))
            for entry in candidates where byteDeficit > 0 && entry.kind != .request && !selected.contains(entry.id) {
                victims.append(entry)
                byteDeficit -= entry.units
            }
        }
        guard byteDeficit <= 0 else { return nil }
        evict(victims)
        let entry = Reservation(kind: kind, units: units, onEvict: onEvict)
        reservations.append(entry)
        return entry.id
    }

    /// Releases a token voluntarily without invoking its eviction callback. Repeated releases are safe.
    public func release(_ token: UUID) {
        reservations.removeAll { $0.id == token }
    }

    /// Applies the configured policy to a pressure signal delivered by the host.
    public func handleMemoryPressure() {
        switch configuration.memoryPressurePolicy {
        case .ignore: break
        case .clearCaches: evict(candidates.filter { $0.kind == .cache })
        case .evictAll: evict(candidates)
        }
    }

    private var candidates: [Reservation] {
        configuration.evictionOrder.flatMap { kind in
            reservations.filter { $0.kind == kind && $0.onEvict != nil }
        }
    }

    private func evict(_ entries: [Reservation]) {
        guard !entries.isEmpty else { return }
        let ids = Set(entries.map(\.id))
        reservations.removeAll { ids.contains($0.id) }
        for entry in entries { entry.onEvict?() }
    }
}
