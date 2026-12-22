#if os(macOS)
import IOKit
import IOKit.pwr_mgt
#endif

extension DaemonAwakeCoordinator {
    /// Asks macOS to sleep now. Returns false when the request was refused, so the caller can retry.
    public static func defaultRequestSystemSleep() -> Bool {
        #if os(macOS)
        let connection = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
        guard connection != IO_OBJECT_NULL else { return false }
        defer { IOServiceClose(connection) }
        return IOPMSleepSystem(connection) == kIOReturnSuccess
        #else
        return false
        #endif
    }
}
