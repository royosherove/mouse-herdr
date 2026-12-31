# Repository instructions

## Commit attribution

Credit human contributors only. Never add Claude or another AI assistant as a
commit co-author. Do not add `Co-Authored-By` trailers naming Claude or using
`noreply@anthropic.com`.

Check the commit message before committing. Preserve the human author's identity
and any genuine human co-author credits.

## Branch names

Use purpose-based names such as `feature/<topic>`, `bug/<topic>`, `docs/<topic>`,
or `chore/<topic>`. Never use `codex/` or another agent-name prefix.

## Build and test

From the checkout or worktree you are working in:

```bash
swift test
python3 scripts/test_release.py
python3 scripts/test_sign_release.py
SIGNING=adhoc ./build.sh
MOUSEHERDR_TEST_BINARY=dist/MouseHerdr.app/Contents/MacOS/MouseHerdr python3 scripts/test_setup.py
```

`SIGNING=adhoc` builds `dist/MouseHerdr.app` without creating a keychain or changing the
keychain search list. Use it for every build that is only tested. `./build.sh` never
installs. `./build.sh install` replaces the copy in `/Applications` and restarts it, so
run it only when the owner asks.

A copy of MouseHerdr is usually running on the owner's Mac with the mouse's buttons
captured. A second copy would fight it for the mouse, so:

- Run a built binary only with a developer flag that does one job and exits: `--snapshot`,
  `--snapshot-ring`, `--snapshot-mice`, `--detect-mice`, `--identify`, `--list-mice` or
  `--herdr-status`. Never start a built copy with no flag while another copy is running.
- Give such a run an empty home folder, so that it reads default settings and leaves the
  real settings and log alone:
  `CFFIXED_USER_HOME=/tmp/mouseherdr-home dist/MouseHerdr.app/Contents/MacOS/MouseHerdr --snapshot /tmp/window.png`

## Sign a build with the owner's identity

macOS ties Accessibility and Input Monitoring to the app's identifier and signing
certificate. An ad-hoc build has neither permission, so it cannot remap anything. A build
that is to run for real has to be signed the way the installed copy is.

The installed copy is signed with the owner's Developer ID, which is in the login keychain.
Sign with the same identity and identifier, in any checkout or worktree. Never write the
certificate's fingerprint, a home folder path or anyone's name into a tracked file, a commit
message or anything else that leaves the Mac.

```bash
ID="$(plutil -extract CFBundleIdentifier raw /Applications/MouseHerdr.app/Contents/Info.plist)"
SIGN_IDENTITY="Developer ID Application" BUNDLE_ID="$ID" ./build.sh

# These two lines must be identical, or macOS will not apply the permissions to the build.
codesign -d -r- dist/MouseHerdr.app 2>&1 | grep designated
codesign -d -r- /Applications/MouseHerdr.app 2>&1 | grep designated
```

In the main checkout `local.env` overrides both values, so set them there instead.

Without `SIGN_IDENTITY`, `./build.sh` makes a self-signed identity in the ignored `signing/`
folder. That is for people who have no Developer ID; a build signed with it does not get the
installed copy's permissions.

Never leave the signing keychain in the owner's keychain search list. It is locked after the
next login, and macOS then asks for its password whenever a program goes through the list.
`scripts/with_signing_keychain.sh` lists it only while the signing command runs.

## Zip the app

The release workflow makes the download. If you change that step, or zip the app yourself:

- Use `ditto -c -k --norsrc --noextattr --keepParent MouseHerdr.app MouseHerdr.zip`. Without
  the two `--no` flags the zip carries extended attributes as `._` files. Some unzip tools
  leave those inside `Sparkle.framework`, which breaks the signature, and macOS then refuses
  to open an app that is signed and notarized.
- Check the zip with `unzip`, not only with `ditto -x -k`, which hides the problem:

```bash
rm -rf /tmp/mouseherdr-unzipped
unzip -q MouseHerdr.zip -d /tmp/mouseherdr-unzipped
codesign --verify --deep --strict /tmp/mouseherdr-unzipped/MouseHerdr.app
spctl --assess --type execute /tmp/mouseherdr-unzipped/MouseHerdr.app   # notarized builds only
```

Keep the same check in `release.yml`. Never publish a release that fails it.

## Run a build on the owner's Mac

Only when the owner asks to see a build running. The build takes the mouse over from the
installed copy, which stays in `/Applications` as the way back.

```bash
pkill -x MouseHerdr                      # quits the installed copy, as build.sh does
while pgrep -x MouseHerdr >/dev/null; do sleep 0.2; done
open dist/MouseHerdr.app --args --show
tail -n 40 ~/Library/Logs/MouseHerdr.log
```

Read the log before saying that it works. A healthy start has a `mice:` and a
`following:` line and, for an MX Master 4 over Bluetooth, `found … open: 0x00000000`, a
`slots:` line and a `divert … ok` line for each captured control.

Then tell the owner:

- that the installed copy was quit and the build is running in its place;
- that the build points the login item at itself, and that opening the copy in
  `/Applications` again points it back;
- how to go back: quit MouseHerdr from its menu bar icon, then open it from Applications.
