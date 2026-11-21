import Foundation

/// Keeps the attached engine's render-path measurement in step with runtime
/// monitoring: an engine installs its taps only while monitoring is active,
/// and a detached engine drops them.
@MainActor
final class AudioMonitorEngineHooks {
    private var engine: AudioEngineService?
    private var isMonitoringActive = false

    init() {}

    func setEngine(_ engine: AudioEngineService?) {
        let previousEngine = self.engine
        self.engine = engine

        // Render-path measurement follows monitoring, never engine lifetime.
        if let previousEngine, !Self.isSameEngine(previousEngine, engine) {
            previousEngine.setRuntimeMonitoringActive(false)
        }
        engine?.setRuntimeMonitoringActive(isMonitoringActive)
    }

    func startMonitoring() {
        isMonitoringActive = true
        engine?.setRuntimeMonitoringActive(true)
    }

    func stopMonitoring() {
        isMonitoringActive = false
        engine?.setRuntimeMonitoringActive(false)
    }

    private static func isSameEngine(
        _ lhs: AudioEngineService,
        _ rhs: AudioEngineService?
    ) -> Bool {
        guard let rhs else { return false }
        return (lhs as AnyObject) === (rhs as AnyObject)
    }
}

extension AudioMonitorEngineHooks: AudioMonitorEngineHooking {}
