# Source launcher portability

Export CHECK-SOURCE-LAUNCHERS (directory &key strict third-party) from CL-REPOSITORY-PACKAGER/LAYER-BUILDER. Return a sorted list of relative names for extensionless executable files missing a matching Windows launcher in the same directory. Accept .cmd, .bat, .ps1, .exe or .ros case-insensitively. Use the source package's file selection, with POSIX execute permissions and no traversal of directory symlinks, repository metadata or imports. Skip the check on Windows and for third-party sources. Do not change the packaged files.

By default signal mufflable warnings that name the offending paths. With strict true signal an error identifying the missing twins. No new restarts. Clean or skipped trees return NIL without warnings.

Run the check for first-party source publication before any push and expose an offline cl-repo lint in the current project. Both accept --strict and report a failing exit status on strict errors. Exempt native overlays, imports and upstream forks. Recognize explicit third-party provenance, including a Git upstream remote or GitHub fork metadata when available, and provide a documented opt-out for ambiguous third-party checkouts. No network discovery. Preserve existing publish options and bootstrap compatibility. Document detection limits.
