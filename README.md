# Keybase Minimal

A native macOS client for Keybase direct messages, multi-person groups, and team
channels. An IRC-style interface, plain ASCII text, and no rich-content rendering.

**Development software; not independently security-audited.** The app builds and
bundles a reduced official Keybase Go backend. Owner-operated checks have verified
existing-account provisioning, real DM/group/team histories and a private
self-message. Broader cross-client messaging and failure recovery still need
acceptance before this can be described as a proven daily replacement for Electron.

## Screenshots

Fictional conversations shown in the offline demo, without account access.

![Keybase Minimal showing the conversation sidebar, ASCII messages, emoji shortcodes, and an omitted attachment in offline demo mode](docs/screenshots/keybase-minimal-demo.jpg)

<details>
<summary>Expanded window</summary>

![Expanded Keybase Minimal window showing the same fictional offline conversation](docs/screenshots/keybase-minimal-expanded.jpg)

</details>

## What it includes

- Native AppKit conversation list sorted by latest message, paginated history, unread indicators,
  in-memory drafts, and a plain-text composer.
- Official Keybase account, device-provisioning, identity-verification,
  encryption, team-key, and chat protocol implementations from a pinned revision.
- A compile-time backend policy limiting chat to private ASCII text. Attachment
  handling, link unfurls, custom emoji harvesting, commands, payments, location,
  bots, search indexing, and rich notifications are disabled. The rebuilt backend
  does not link directly to AVFoundation, AVFAudio, CoreMedia, ImageIO, QuickLook,
  AppKit or WebKit. GIF, PNG, TIFF and CR2 Go decoder packages are absent; JPEG
  remains through official OpenPGP code.
- A separate local profile and Keychain namespace. The existing Electron app is
  not required for the bundled build, and its local credentials are not copied.
- Known emoji displayed as official `:shortcodes:`; other non-ASCII content
  visibly escaped. Outgoing Unicode is rejected except known emoji converted to
  ASCII shortcodes. HTML and URLs remain inert text.
- Signed-bundle and SHA-256 checks before launching the bundled backend.

There is no Electron, WebKit, HTML/Markdown renderer, media player, attachment
viewer, clickable-link handler, plug-in system, telemetry, or third-party Swift
package in the frontend. The backend still contains official protocol parsers
and some unused Go dependencies; see [the security model](SECURITY.md).

## Build and run

**About Keybase Minimal** shows the packaged version and source revision.
A modified checkout or missing revision is labeled in the dialog.

Targets macOS 13+, with Swift 6/Xcode 16+, Git, Python 3, and a Go installation
supporting automatic toolchain selection. `.go-version` pins the security-patched
Go 1.27.5 toolchain. Go verifies the download checksum. Builds fetch the pinned
official source and verified modules, then scan the compiled backend's module
versions against current vulnerability data. Network access is required. The
first build takes several minutes. Packaging checks every executable slice
against the declared macOS target; runtime acceptance on the oldest supported
system is still required.

```sh
bash scripts/test.sh
bash scripts/test-backend.sh
bash scripts/build-app.sh
open 'build/Keybase Minimal.app'
```

The app is produced at `build/Keybase Minimal.app`, locally ad-hoc signed with
hardened runtime. This is not a notarized distribution. See
[backend build provenance](backend/README.md) for the source lock, patch, and
manifest. Do not replace its helper or manifest with an unrelated executable.

For a downloadable release, use `scripts/release-app.sh` with a Developer ID
Application identity and an existing notarytool Keychain profile. It checks
Apple's signing chain, secure timestamps and matching signing teams, then
notarizes, staples and assesses the app before creating a versioned ZIP. A local
development ZIP is not an authenticated public release.

To build beside an app that is already running, choose a different absolute
output path:

```sh
bash scripts/build-app.sh --output "$PWD/build/staged/Keybase Minimal.app"
```

1. Open the app and choose **Start service**. It runs the bundled foreground Go
   service without launching Electron or KBFS, then waits up to 180 seconds for
   verified readiness. It connects automatically if signed in, or directs you to
   **Account...**. Use **Connect** for an existing service. **Cancel wait** stops
   checking. **Restart service** can restart only a service this app started.
2. If needed, choose **Account...** and log into your existing Keybase account. Provision
   this separate device through the official prompts, using an existing device
   or paper key as appropriate. Secret prompts use a masked field.
3. Once connected, select a conversation and send plain text. Return sends.
   Shift-Return inserts a newline. A send completion preserves any newer draft.
4. **+ Conversation** opens a DM/group from comma-separated Keybase usernames,
   or an existing channel in a team you already belong to.
5. **Earlier messages** pages backward. **Refresh** returns to the latest page.

An unconfirmed send preserves its draft and a warning for that conversation.
The warning survives navigation, refresh and a manual reconnect to the same
account. It blocks another send, including Return, until **Dismiss warning** is
chosen. Check the conversation before deciding whether to send again.
Dismissing the warning sends nothing. There are no automatic retries.

Membership and account-reset notices stay visible as the inbox refreshes.
Conversations are read-only when your membership is reset, removed, left or
unknown, or the conversation is finalized. This also stops read receipts.
Verification and decryption notices stay in their original position in history.

Only the latest conversation page visibly selected in the foreground is marked
read. The bundled service binds sends, new conversations, channel joins and read
receipts to the account verified by the UI while holding its account-switch lock.
Account monitoring continues while the window is inactive. An account change
or failed check of the active session clears messages, drafts and send warnings.
Quitting stops service and account processes started by the app and leaves
pre-existing services alone.

The bundled backend fixes previews off without changing your account's shared
preview preference. Slash-prefixed text, colon-delimited times, custom-looking
shortcodes, and URLs are sent literally; they cannot invoke its removed actions.
Text matching an existing restricted-bot routing rule is rejected before
encryption or posting, rather than changing recipients or triggering the bot.

## Deliberate limits

The app does not administer teams, manage devices, download attachments, search
all history, render or send disappearing messages, or expose every
administrative CLI command. A send into a conversation that uses disappearing
messages is refused and the draft is kept. Existing team membership and Keybase's account infrastructure remain
prerequisites. Account input is ASCII too; use device approval or an ASCII paper
key if your existing password contains unsupported characters.

A direct developer run (`swift run KeybaseMinimal`) has no bundled backend. It
can use only the official signed executable in `/Applications/Keybase.app` and
clearly labels this **read-only compatibility mode**. That mode uses the full
service and shared account state for inbox/history access. Sending, joining,
creating conversations and read receipts are disabled because the installed
service lacks this project's atomic account and fixed-preview guarantees.
It does not write shared preview preferences or provide the bundled backend's isolation.
Packaged builds never fall back when bundled files are missing or invalid.

Read [SECURITY.md](SECURITY.md), [ASCII policy](docs/ASCII-POLICY.md),
[backend minimization](docs/BACKEND-MINIMIZATION.md), and the
[validation record](docs/VALIDATION.md). Offline tests do not establish live
provisioning or server interoperability; [acceptance steps](docs/ACCEPTANCE.md)
cover those checks.

To inspect the layout with synthetic messages and no account or network access:

```sh
open 'build/Keybase Minimal.app' --args --demo
```

This project is independent of Keybase. Project code is BSD-3-Clause. Official
backend sources, dependencies, and derived emoji data retain their own licenses.
