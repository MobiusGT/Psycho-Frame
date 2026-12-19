/// Reason a capability is limited or unavailable.
public enum CapabilityStatusReason: Sendable, Hashable, Codable {
    /// The linked archive excludes GPL-only code.
    case buildFlavorExcludesGPL
    /// The host disabled this capability.
    case disabledByConfiguration
    /// The current input lacks a prerequisite.
    case unsupportedBySource
    /// A required hardware feature is absent.
    case missingHardwareSupport
    /// No compatible renderer is available.
    case rendererUnavailable
    /// Additional diagnostic supplied by the evaluator.
    case other(String)
}

/// Furthest confirmed stage of capability availability.
public enum CapabilityAvailabilityState: Sendable, Hashable, Codable {
    /// Present in the build.
    case compiled
    /// Machine requirements were verified.
    case availableOnMachine
    /// Input prerequisites were verified.
    case supportedForSource
    /// Requested by the host after prerequisite checks.
    case enabledByHost
    /// Currently operating.
    case active
    /// Operating with a known limitation.
    case reducedFunctionality(reason: CapabilityStatusReason)
    /// Cannot operate in the current context.
    case unavailable(reason: CapabilityStatusReason)
}

/// Point-in-time availability for a single capability, without probing or allocating resources.
public struct CapabilityReport: Sendable, Hashable, Codable {
    /// Capability being evaluated.
    public let capability: PsychoFrameCapability
    /// Last verified stage or limiting condition.
    public let state: CapabilityAvailabilityState

    /// Evaluates build, machine, source and host gates in order. A nil probe stops evaluation
    /// at the last verified stage. Only an explicitly active implementation can report degradation.
    public init(_ capability: PsychoFrameCapability, buildFlavor: PsychoFrameBuildFlavor = PsychoFrame.buildFlavor,
                machineAvailable: Bool? = nil, sourceSupported: Bool? = nil,
                configuration: PsychoFrameConfiguration? = nil, active: Bool = false,
                limitation: CapabilityStatusReason? = nil) {
        self.capability = capability
        if capability.requiresGPLFlavor && buildFlavor != .gpl {
            state = .unavailable(reason: .buildFlavorExcludesGPL)
        } else if machineAvailable == nil {
            state = .compiled
        } else if machineAvailable == false {
            state = .unavailable(reason: limitation ?? .missingHardwareSupport)
        } else if sourceSupported == nil {
            state = .availableOnMachine
        } else if sourceSupported == false {
            state = .unavailable(reason: .unsupportedBySource)
        } else if let configuration {
            if !configuration.enabledCapabilities.contains(capability) {
                state = .unavailable(reason: .disabledByConfiguration)
            } else if active {
                state = limitation.map { .reducedFunctionality(reason: $0) } ?? .active
            } else {
                state = .enabledByHost
            }
        } else {
            state = .supportedForSource
        }
    }
}
