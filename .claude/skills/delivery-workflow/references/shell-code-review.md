# Shell script code review checklist

| Area | Check |
|---|---|
| Arguments and paths | Quote paths and expansions, preserve argument boundaries, and test spaces and glob characters. Trace user-supplied arguments to commands that interpret flags or write files. |
| Failure handling | Check exit status through pipelines, conditionals, and subprocesses. Partial failure must give a truthful result and leave a safe retry. |
| Portable runtime | Match the script's shebang and the supported shells, platforms, and tool versions. Verify installed entrypoints both from the repo and from another working directory. |
| Side effects | Dry runs take the same decision path without writes. Actual runs preserve unrelated files and settings, and repeated runs avoid duplicate registrations. |
| Verification | Run syntax checks and fixture-backed cases for success, failed commands, and repeat or preview mode where supported. |

Use the reporting format in `rules/coding/review-report.md`.
