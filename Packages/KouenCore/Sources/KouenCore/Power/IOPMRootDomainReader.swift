#if os(macOS)
import Foundation
import IOKit
#else
import Foundation
#endif

/// Reads the kernel's actual `IOPMrootDomain` `SleepDisabled` state without spawning `pmset -g`.
public enum IOPMRootDomainReader {
    public static func isSleepDisabled() -> Bool? {
        #if os(macOS)
        // Absent SleepDisabled property means normal sleep is enabled (`false`).
        return withRootDomain { boolProperty("SleepDisabled", of: $0) ?? false }
        #else
        return nil
        #endif
    }

    /// True when the lid is closed and macOS would normally sleep because of it
    /// (false in clamshell mode with an external display on AC power).
    public static func isClosedLidSleepExpected() -> Bool {
        #if os(macOS)
        return withRootDomain {
            boolProperty("AppleClamshellState", of: $0) == true
                && boolProperty("AppleClamshellCausesSleep", of: $0) == true
        } ?? false
        #else
        return false
        #endif
    }

    #if os(macOS)
    private static func withRootDomain<T>(_ body: (io_service_t) -> T) -> T? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        return body(service)
    }

    private static func boolProperty(_ name: String, of service: io_service_t) -> Bool? {
        let prop = IORegistryEntryCreateCFProperty(service, name as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (prop as? NSNumber)?.boolValue
    }
    #endif
}
