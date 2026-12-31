#!/bin/bash
# Runs a signing command with a keychain in the user's keychain search list, then takes it out.
#
# codesign only finds an identity in a keychain that is in the search list, even with --keychain.
# Left there, the keychain is locked after the next login, and any program that goes through the
# list makes macOS ask for its password. So it is listed only while the command runs.
set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "Usage: scripts/with_signing_keychain.sh <keychain> <command> [argument...]" >&2
  exit 2
fi
[ -f "$1" ] || { echo "No keychain at $1." >&2; exit 1; }
# macOS lists the resolved path.
KC="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
shift

# Reads the list each time, so that a change made by another program meanwhile is kept.
# Each path is kept whole, including one with spaces.
read_other_keychains() {
  local list line keychain
  OTHERS=()
  list="$(security list-keychains -d user)"
  while IFS= read -r line; do
    keychain="${line#*\"}"
    keychain="${keychain%\"*}"
    if [ -n "$keychain" ] && [ "$keychain" != "$KC" ]; then OTHERS+=("$keychain"); fi
  done <<< "$list"
}

# Also takes out an entry left by a build from before this script.
unlist() {
  read_other_keychains
  security list-keychains -d user -s ${OTHERS[@]+"${OTHERS[@]}"}
}

trap unlist EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

read_other_keychains
security list-keychains -d user -s ${OTHERS[@]+"${OTHERS[@]}"} "$KC"
security unlock-keychain -p mouseherdr "$KC" || {
  code=$?
  echo "Cannot unlock $KC: its password is not the one build.sh gives a new keychain." >&2
  echo "Set SIGN_IDENTITY in local.env to sign with an identity you have, or move signing/ away" >&2
  echo "and build again for a new one. macOS then asks for the app's permissions again." >&2
  exit "$code"
}
"$@"
