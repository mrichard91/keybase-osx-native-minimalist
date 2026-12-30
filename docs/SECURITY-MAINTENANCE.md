# Security maintenance — December 2026

The minimal backend remains pinned to the official Keybase revision in
`backend/upstream.json`. Reviewed security backports and required dependency
updates are recorded there and in `backend/patches/minimalist.patch`. This keeps
the minimized service policy while applying the official PGP size-limit fix;
it does not claim that every newer upstream feature has been incorporated.

## Account and message boundaries

- Sending, creating conversations, joining channels and read receipts require an
  expected account through distinct guarded JSON/RPC methods. The service holds
  the official account-switch lock across active-account/device validation and
  the existing handler. A canceled lock waiter is rechecked before any mutation.
- Old unguarded mutation RPCs are absent from the minimal service. A newer
  frontend paired with an old helper fails closed instead of falling back.
- History uses peek mode. Implicit read marking is denied by the thread wrapper;
  read receipts use the guarded operation.
- Signature processing limits decompressed PGP messages to 256 KiB using the
  reviewed official fix and supporting Keybase crypto dependency update.
- Team-bot trigger selection or an explicit bot recipient is rejected before
  encryption/posting. The client does not silently change recipient cryptography.
- The installed full-service compatibility path is read-only; it cannot provide
  the minimal backend's atomic account and fixed-preview guarantees.

## Native frontend and child processes

Account monitoring continues while inactive. A current failed account probe
clears sensitive state. A superseded probe cannot clear a newer verified session.
An older successful same-account probe may finish only while its session and
operation remain current. Verification ordering never moves backward. The guarded
service operation still binds every mutation to the expected account.

Draft revisions prevent a completed send from clearing newer text. An unconfirmed
send keeps a per-conversation warning through polling, navigation and manual
same-account reconnects. Sending, including Return, stays blocked until the user
chooses **Dismiss warning**, which neither sends nor retries. Account changes or
failed verification still clear messages, drafts and warnings. Canceled load
handles are cleared immediately, and task identities prevent an older completion
from clearing a newer load.

Membership/reset notices remain visible across inbox refreshes. Explicit reset,
removed, left, finalized or unknown states disable sending and read receipts. Sends also
recheck fresh metadata. Preview membership retains the official join behavior,
and a channel join reloads its membership state. Unknown membership is labeled
unavailable. ID-less decryption errors retain their place in the thread instead
of being sorted into older history.

Service startup waits up to 180 seconds for verified readiness, then connects a
signed-in account or directs the user to **Account...**. **Cancel wait** stops
checking. Restart is limited to the app's owned child. Existing services are
accessed through **Connect**.

Account children retain their controlling terminal and process identity but use
native close-on-exec handling for unrelated descriptors, independently of a
lowered file-descriptor limit. The regression opens a high descriptor, lowers
both allocation limits and verifies the handle is absent after exec.

Every helper invocation, including the service and the account PTY, passes
`--pinentry none`. Without it the official CLI looks for an installed pinentry
program (a MacGPG2 path, then `PATH`) and executes it to collect secrets, which
would hand the passphrase to a program outside this app's validated bundle.
Secret prompts now always use the PTY and the masked response field. The
separate GPG command path used for PGP-only account provisioning is unchanged.

## Build and release gates

`.go-version` pins Go 1.27.5. The backend patch updates `golang.org/x/net` to
v0.64.0. Go's checksum mechanism verifies downloaded toolchains. Each backend
build uses pinned govulncheck v1.9.0 in binary,
module-level mode against current advisory data. Any match stops publication of
the build output. Weekly CI repeats the checks even when no code is pushed.

The backend is built with the `production`, `minimalist` and `safe` tags, and
the surface check rejects a helper whose recorded tags differ. `safe` selects
the reflection-only helpers in the pinned `keybase/go-codec` msgpack decoder in
place of its default `unsafe` pointer fast path, which otherwise handles every
message body, server push and RPC frame. The backend policy and vector tests
run with the same tag. This removes one class of memory-unsafe code from the
network-facing decoder; it is slower, and it does not bound decoded sizes or
nesting depth. Other retained packages still use `unsafe`.

`.macos-version` sets the intended deployment target for CGO compilation and
external linking. Packaging checks the declared target against each frontend
and helper Mach-O slice, rather than relying on the app plist alone. Actual
runtime acceptance on the oldest supported system remains separate from this
metadata check.

Local development builds are ad-hoc signed and are not authenticated public
releases. `scripts/release-app.sh` requires a Developer ID Application identity
and an existing notarytool Keychain profile. Credential values are not command
arguments. The release path validates Apple's certificate chain, secure
timestamps and matching signer teams, runs the packaged self-check, notarizes,
staples and assesses the app before writing the final versioned archive. Source
identity and cleanliness are rechecked so a branch change cannot mislabel the
tested artifact. That check also rejects ignored files outside the two
top-level build directories, because Git's status does not list them while
SwiftPM would still compile a stray source there. Backend builds clear a
target, compiler or Go experiment inherited from the invoking shell. The
archive and its `.sha256` file are written to `build/release/`; the checksum
names the bare archive so `shasum -a 256 -c` works beside a download. Publish only that notarized pair as release assets.

## Verification scope

Regression fixtures use synthetic accounts, messages, compressed packets and
native child processes. No live account mutation or send is authorized by the
automated suite. A zero-advisory scan, passing tests and code review are not a
guarantee against all vulnerabilities in the retained official backend.

Before distributing a release, validate the actual Developer ID/notarization
path with the owner's credentials. Live cross-client acceptance remains in
[ACCEPTANCE.md](ACCEPTANCE.md); signing setup does not replace those checks.
