# macOS Swift code review checklist

| Area | Check |
|---|---|
| State ownership | Views observe the intended source of truth and retain model identity across updates. Temporary view recreation does not reset user state. |
| Main actor | SwiftUI and AppKit state changes stay on the main actor. File and network work does not block rendering or input. |
| AppKit bridging | Representables and coordinators unregister observers, delegates, and callbacks when dismantled. Changes do not bounce repeatedly between AppKit and SwiftUI. |
| Input and windows | Keyboard focus, menu commands, window lifetime, and drag/drop work after reopening a window and across the supported macOS versions. |
| Verification | Check logic with the actual XCTest target and verify affected views in a running window. Record the platform and commands used. |

Use the reporting format in `rules/coding/review-report.md`.
