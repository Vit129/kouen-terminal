# Python script and hook code review checklist

| Area | Check |
|---|---|
| Inputs and exits | Check empty, malformed, and missing input along the real CLI or hook entrypoint. CLI errors return a meaningful status and diagnostics. Hooks follow their documented allow or deny contract. |
| Paths and state | Use the shared path resolver. Check default and overridden locations, preserving unrelated state and supporting retries after partial writes. |
| Subprocesses | Keep argument boundaries, check the returned status, and keep credentials out of output. Tests use stubs for calls that could modify live state. |
| Hook protocol | Prompt context, denial, and silence match the registered event. Errors and diagnostics stay out of protocol output. Verify payload edge cases and session deduplication. |
| Verification | Run syntax checks and the nearest regression tests through the changed entrypoints. |

Use the reporting format in `rules/coding/review-report.md`.
