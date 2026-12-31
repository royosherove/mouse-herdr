# Security and privacy

Use **Security → Report a vulnerability** on GitHub when that option is available.
Otherwise, open an issue asking for a private reporting channel, without disclosing the
vulnerability. Share the affected commit, macOS version, reproduction steps and likely
impact through that private channel. Do not include private keys, API keys or unrelated
agent transcripts, or post vulnerability details in a public issue.

Security fixes are developed on `main`. There are no separate supported release branches.

## Access and local data

MouseHerdr needs Accessibility to generate shortcuts and inspect or move windows, and
Input Monitoring to communicate with the mouse. Only grant these permissions to a build
you trust. The app does not run a network listener or include telemetry.

To recognise the mouse, it reads what connected pointing devices report about themselves:
vendor and product ids, name, connection type and number of buttons. This needs neither
permission, opens no device and stays on your Mac.

Key presses are looked at only while the agent wheel is showing, and only to tell whether
one is the Escape key, which closes the wheel. Nothing typed is read, kept or logged.

Kiro Crew integration is off until you turn it on, and then uses your own full access to
Kiro Crew: whoever controls MouseHerdr could read your chats and approve commands in them.
No smaller credential can answer for you. It is handled like this:

- `kirocrew token --bearer` provides the login. It is held in memory only, lasts 15 minutes,
  and never goes into a file, a log, a command's arguments or an error message. Turning the
  feature off drops it.
- It is sent only to 127.0.0.1, after `kirocrew` itself has checked that the listener is your
  own gateway. No redirect is followed and no proxy is used. If a connection is refused or
  breaks, the login is dropped and the listener checked again before the next one is sent. A
  program that takes over the port between two requests, or while the gateway only seems slow,
  could receive a login.
- Allow takes a click on its button, with the whole command and the crew's name on show, and
  only if these had been up for 0.7 seconds: in the wheel, when the pointer went onto the
  button; on the Agents page, unchanged, when the button is clicked. It is
  offered only for a command that Kiro Crew itself shows as an ordinary one-time request. It is
  bound to that one request, answers it once and is never repeated by the app.
- Other crews are reached only through your gateway, and only while it is connected to them.

The `kirocrew` command must be trusted, as the Herdr commands must.

Agent integration invokes locally installed `hc` and `herdr-app` commands. Those commands
must be trusted: they can read agent sessions and deliver input to them. Questions and
terminal text are read into memory; typed answers are sent only when you choose to reply.
Logs may contain application and workspace names, local paths, action metadata, the ids of
Kiro Crew chats and crews, and the
names of connected mice, which for a Bluetooth mouse can include its owner's name.

The build creates a self-signed development identity under `signing/`. Its keychain uses a
fixed local-development password; it is not a production certificate store. The directory
is restricted to its owner and excluded from Git. Never put other credentials in this
keychain, share its private key, or distribute it with source archives. Use
`SIGNING=adhoc` for disposable builds that do not need persistent permissions.

## Before making the repository public

Scan the complete Git history as well as the current files for secrets, review screenshots,
and verify a clean source build. The tracked `.gitignore` excludes local signing material,
environment files and build outputs. Keep those files excluded when adding future
packaging or release automation. The release workflow signs the
universal app with a Developer ID, has it notarized by Apple and publishes the ZIP with a
SHA-256 checksum; see [release signing](docs/release-signing.md). Releases from before that
was set up are ad-hoc signed. Local source builds retain a separate development signing
identity in the user's checkout. The distribution certificate and the Apple notarization
credentials are GitHub Actions secrets and must never be committed or included in downloads.
Enable GitHub's private vulnerability reporting when the repository becomes public.
