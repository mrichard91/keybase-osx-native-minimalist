# Validation record

## December 30, 2026 release 0.1.0

The first Developer ID run of `scripts/release-app.sh` stopped at staged app
verification. The release-only trust check passed its requirement to
`codesign -R` without the leading `=`, so codesign looked for a requirement
file and rejected every signature. The requirement is now inline text, with a
fixture that compiles it and evaluates it against an Apple-signed tool.

The script then completed from `main` at
`f30a6ada392ac1e582cdccc25738b11ac9c47ace`: 148 Swift tests, 62
build/release-policy fixtures, the backend policy and offline crypto suites,
the surface and vulnerability gates, the release package check and the packaged
self-check passed. Both executables carry a Developer ID Application signature
for team `KBRQXAWK93` with the hardened runtime and a secure timestamp. Apple
accepted the notarization submission, the ticket was stapled, and Gatekeeper
assessed the app as "Notarized Developer ID".

The archive `Keybase-Minimal-macOS-arm64-f30a6ada392a.zip` (SHA-256
`1fc70ab312fa3762b09bc204018e50ee25785af297e4ab63c2e0680722b1d281`) and its
checksum file were published as release `v0.1.0`, tagged at that commit. The
published assets were downloaded again and the checksum verified. A copy
extracted from a quarantined archive kept the quarantine attribute, passed
stapler validation and Gatekeeper assessment, has world-readable manifest and
notices, and passed the packaged self-check when run directly.

Not covered: the app was not opened through Finder, so launch from a
translocated path is untested, and it was not run on a second Mac, on macOS 13
or 14, or on Intel. No live account was used. The open findings listed under
November 30 are unchanged.

## December 30, 2026 merge of the review branch with main

The November hardening and review fixes below were merged with the December 14
changes. Where both sides fixed the same defect, the December 14 version is
kept: thread order of unverifiable messages, and the sidebar selection restored
after reconnecting. The service launch keeps its cancellation check and gains
`--pinentry none` through the shared argument list. The toolchain is Go 1.27.5.

The merged backend patch was applied to a fresh pinned checkout and matches its
staged tree byte for byte. The policy and offline crypto suites passed, and the
helper records Go 1.27.5, `golang.org/x/net` v0.64.0 and the
`production,minimalist,safe` tags. The surface and vulnerability gates, the
isolated logged-out smoke test, the app build and the packaged self-check
passed, with 148 Swift tests and 59 build/release-policy fixtures.

Two build-script findings from the November 30 review were closed with the
merge. The release source check rejects ignored files outside the top-level
build directories, and backend builds no longer inherit `GOOS`, `GOARCH`,
`GOEXPERIMENT`, `CGO_ENABLED` or a compiler override. Both have fixtures, for
61 build/release-policy fixtures in total.

Not covered: no live account was used, and Developer ID signing and notarization
were not run for this merge. The other open findings listed under November 30
are unchanged.

## December 14, 2026 daily-use fixes

The Apple silicon development build passed 147 Swift tests and 57 Python
build and release tests. Eight cases that failed on `dd2164f` now pass.

- A faster same-account poll no longer abandons an explicit send. A timeout
  warning survives refresh and same-account reconnection. The user must
  dismiss it before a separate send attempt.
- The sidebar selection returns with the draft. A later edit survives an
  earlier send confirmation even if the two messages have identical text.
- Message verification failures retain their position. Rolling history keeps
  the visible message anchored. An empty successful page clears a previous
  loading error. A fresh unread transition permits a new foreground receipt.

Additional fixtures cover account changes, membership restrictions, service
readiness, cancellation, restarting an owned service, and the build revision
shown in About. See [security maintenance](SECURITY-MAINTENANCE.md).

The patched official backend passed the policy and offline cryptography tests.
The module-level check reported no advisory matches for the compiled backend
with Go 1.27.5 and `golang.org/x/net` v0.64.0. The isolated logged-out smoke
test found no TCP listeners and the service exited cleanly. The packaged app
passed its self-check, signature, provenance, architecture and deployment
target checks.

These checks used synthetic accounts and a temporary logged-out profile.
[Live two-device acceptance](ACCEPTANCE.md), testing on the oldest supported
macOS version, Developer ID signing and notarization remain separate.

## November 30, 2026 review fixes

A read-through of the frontend and the build/release scripts led to four small
fixes. Unverifiable messages now stay in thread order instead of moving to the
top of a page. A conversation restored after reconnecting is highlighted in the
sidebar. The bundled manifest and notices are installed world-readable rather
than with the 0600 mode of their temporary build files, so a second account on
the same Mac can verify the backend. The release checksum file records a bare
file name, so it verifies beside a download.

Local checks passed 97 Swift tests and 50 build/release-policy fixtures. The app
was rebuilt with the pinned backend; the surface and vulnerability gates, the
package check and the packaged self-check passed, and the installed manifest and
notices have mode 0644.

Three backend policy gaps found by a read-only review of the patch were then
closed. Text is no longer sent as a disappearing message, or permanently into a
disappearing conversation, when retention or a timer stored by another device
would apply; the lookup failing also refuses the send. The backend's log
directory moved from the shared `~/Library/Logs` into its own namespace. The
guarded new-conversation method refuses team channels. Each has a policy test;
the log-directory and new-conversation tests were confirmed to fail with their
fix disabled, and the smoke test now rejects any log file outside the namespaced
directory. The patch was regenerated and applied to a fresh pinned checkout; the
policy and offline crypto suites, surface and vulnerability gates, smoke test,
package check and packaged self-check passed.

Not covered: none of the three was exercised against a live account, so a send
into a real disappearing conversation, and ordinary sends after the new lookup,
remain acceptance checks. Other findings from that review are not addressed:
read receipts are bound to the account only when queued, joining a never-joined
channel by ID may fail, and mention- or command-triggered bots are not detected.
The Developer ID/notarization path was not run because no distribution identity
is installed on the build machine, and no published release exists yet. The app
was not launched from a downloaded, quarantined copy on a second Mac. No live
account was used.

## November 12, 2026 hardening checks

Three changes followed a source review: the Go pin moved to 1.27.4, the backend
build and tests gained go-codec's `safe` tag with a matching surface-check gate,
and every helper invocation now passes `--pinentry none`. Local checks passed 96
Swift tests and 49 build/release-policy fixtures (one skipped).

The fresh pinned/patched backend compiled with `production,minimalist,safe` and
passed its policy and offline crypto suites under the same decoder. Its embedded
build metadata records Go 1.27.4 and those three tags, and its symbol table has
no go-codec `unsafe` helper symbols. The surface check passed with 74 retained
modules, and govulncheck v1.9.0 in binary module-level mode reported no
advisories. The isolated logged-out service smoke test passed with no TCP
listeners and a clean shutdown.

Not covered: the app bundle was not reassembled, and login with
`--pinentry none` was not exercised against a real account; the flag's effect is
established from the pinned source and the fixed-argv fixtures. No live account
was used.

## November 9, 2026 security-maintenance checks

The guarded-account, privacy, process-isolation and build-policy changes are
described in [SECURITY-MAINTENANCE.md](SECURITY-MAINTENANCE.md). Local checks passed
96 Swift tests and 48 build/release-policy fixtures, including final assembly,
architecture/provenance, inherited-environment and source-integrity regressions.
The fresh pinned/patched backend passed its policy and
offline crypto suites. Go 1.27.3 plus the updated dependency versions reported
no advisories with govulncheck v1.9.0 in binary module-level mode.

The isolated logged-out service smoke test passed with no TCP listeners and a
clean shutdown. The development candidate's packaged self-check passed. Actual
Mach-O metadata for both executables reports macOS 13.0, matching the app's
declaration. Developer ID signing/notarization requires the owner's distribution
identity and Keychain profile; a successful authenticated release is not claimed
by these development checks. No live account was used for these regressions.

## Historical September validation

Checked locally on 2026-09-24 with Apple Swift 6.4, Go 1.27.1 and macOS 27 arm64.
The backend source is official Keybase revision
`f60f2ff97e35f2287375d95eafa7cad77d872072` plus the checked-in minimalist patch.

- 75 Swift tests passed: ASCII/emoji policy, API request shapes, identity/private
  conversation checks, bounded child processes, cancellation and cleanup,
  synthetic account terminals, signed-backend validation, AppKit editing, draft
  isolation, account changes, and setup/compatibility presentation.
- Pagination fixtures use the official serialized response, where `last` is
  omitted when false. The next-page cursor is retained in that case; numeric,
  string and other malformed `last` values are rejected.
- Account submission uses terminal Return (CR), matching the official raw
  terminal reader. A live username prompt exposed the earlier LF bug; it is
  covered by a mixed canonical/raw/secret-prompt fixture and an inert run of
  Keybase's actual terminal reader.
- 17 backend policy tests passed from freshly prepared pinned/patched source.
  They cover private ASCII posts, typed extras, internal conversation control
  messages, queued sends, optional-action bypasses, exact RPC surface, fixed
  preview policy, separate storage/Keychain names, inert constructor services,
  text-only mobile provisioning without a temporary QR image, and rejection by
  the removed image-processing functions before input is read or rendered.
  Constructor checks also verify that the optional follower-list worker is
  absent and its login startup and request paths remain disabled.
- The synthetic service-wiring test exercises the actual blocking thread loader
  against a supplied conversation source. It verifies a message and page token
  survive, both read-marking settings are preserved, source errors propagate,
  offline/reconnect state is retained, and rich/shortcut loading is rejected.
  This catches the previous dummy loader's silent empty-thread result without
  reading real messages or testing server interoperability.
- 18 existing offline Keybase crypto tests passed with the minimalist tag:
  signed/encrypted legacy message vectors, versions, remarshal, pairwise MACs,
  associated data, invalid signatures, truncation and swapped packets.
- A clean source fetch, patch application, module checksum verification and
  production backend build passed through the repository scripts.
- The rebuilt production backend started in a fresh temporary profile with
  filesystem-only test secret storage, push disabled, and its API pointed at
  closed loopback port 1. The CLI reached its service, remained logged out, and
  rejected attachment API calls. No TCP listeners appeared, shutdown exited 0,
  and the fixture was removed. No real Keybase account was used.
- An updated release app was built separately at
  `build/staged/Keybase Minimal.app`; its hardened-runtime signature verified and
  packaged self-check passed for emoji resources, AppKit text input, the rebuilt
  backend signature/hash, and a configuration-free version subprocess. The
  existing app used for owner provisioning was not replaced during that session.
  After provisioning completed, the verified app was installed at
  `build/Keybase Minimal.app` with the old bundle retained separately.
- 24 build-inspection fixture tests passed, including malformed policy metadata,
  forbidden direct frameworks and image-package symbols, process limits and
  notice provenance boundaries.
- Real macOS signing tests accepted a valid synthetic app/helper bundle and
  rejected a modified manifest, modified helper, and removal of both assets.
- The binary inspection records direct Mach-O dependencies and embedded Go module
  provenance in `build/backend/surface-report.json`. It rejects direct links to
  the listed media/browser frameworks. The rebuilt helper records 74 dependency
  modules; its notices contain 90 collected files and two missing/incomplete
  entries (`github.com/keybase/stellarnet` and `github.com/segmentio/go-loggly`).
  Collected notices are not a complete license review.
- Production dependency-graph and binary-symbol inspection confirm GIF, PNG,
  TIFF and CR2 decoder packages/initializers are absent, along with the
  camlistore/EXIF image-decoding chain. JPEG remains through the unchanged
  official OpenPGP packet package's photo-encoding helper. The build checker now
  enforces these named symbol exclusions with bounded `/usr/bin/nm` output and
  reports JPEG explicitly. The rebuilt helper passed inspection of 62,446
  symbols; the earlier helper containing the removed parsers was rejected.
  This does not prove all transitive system or other pure-Go parsers have been
  removed.
- The offline native layout was visually inspected using synthetic conversations.
  The source tripwire checks for listed frontend browser/media/shell/network
  entry points; it is a regression check, not a security audit.

[GitHub Actions passed for backend commit `1fdaef6`](https://github.com/mrichard91/keybase-osx-native-minimalist/actions/runs/36068174170).
That run includes the parser exclusions, blocking thread-reader fix and omitted
follower-list worker. The pagination fix also passed the local tests above.

Automated regression tests use no real account credentials or live chats. In a
separate, explicitly authorized owner session, an existing account was
provisioned and the native app loaded its inbox. The older installed helper still
had the dummy thread reader and displayed empty histories; installing the fixed
helper restored real text in an existing DM, multi-person group and team channel.
The displayed group and team transcripts contained only ASCII. Exactly one
approved ASCII message was sent to the owner's verified private self-chat,
read back with its confirmed message ID, and observed in the native transcript.
No test message was sent to another person or a group.

After the update, service reconnection initially timed out and recovered after
several minutes. The cause remains unproven; startup responsiveness needs further
validation. Live older-page navigation, cross-client group sends, incoming
mixed-content tests, interrupted sends and account switching remain acceptance
tasks in [ACCEPTANCE.md](ACCEPTANCE.md). The offline crypto fixtures do not
establish those server and device interactions.

The scripts use the native SwiftPM build system because this machine's default
build backend failed to initialize. Full Xcode is selected for XCTest. Synthetic
PTY tests, local socket smoke tests, and macOS signature validation require normal
macOS process access outside the development agent's restricted sandbox.
