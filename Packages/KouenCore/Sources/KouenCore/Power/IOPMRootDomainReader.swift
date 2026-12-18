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
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }

        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "SleepDisabled" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            // Absent SleepDisabled property means normal sleep is enabled (`false`).
            return false
        }
        if let boolVal = prop as? Bool {
            return boolVal
        }
        if let numVal = prop as? NSNumber {
            return numVal.boolValue
        }
        return false
        #else
        return nil
        #endif
    }
}
