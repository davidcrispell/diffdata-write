#!/bin/bash
# DiffData Write · offline Mac installer
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "$(dirname "$0")"

stop() { printf 'Installation stopped. %s\n' "$*" >&2; exit 1; }
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --install-only ) ]]; then
    stop 'Open Install.command without arguments.'
fi
[[ "$(uname -s)" == Darwin ]] || stop 'This package requires macOS.'
version="$(sw_vers -productVersion)"
[[ "${version%%.*}" -ge 14 ]] || stop 'This package requires macOS 14 or later.'
[[ "$(uname -m)" == arm64 || "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" == 1 ]] ||
    stop 'This package requires a Mac with Apple silicon.'
[[ "$HOME" == /* && "$HOME" != / && -d "$HOME" && ! -L "$HOME/Applications" ]] ||
    stop 'A regular Applications folder in your home directory is required.'

printf 'DiffData Write %s · Build %s\n' '@VERSION@' '@BUILD@'
echo 'Checking the installer and the bundled offline transcription files…'
[[ -d Support && ! -L Support ]] || stop 'Extract the whole ZIP before installing.'
cd Support
[[ -d build && ! -L build ]] || stop 'The application package is missing.'
verify() {
    [[ -f "$1" && ! -L "$1" ]] || stop "Missing $1. Extract the whole ZIP."
    [[ "$(shasum -a 256 < "$1" | awk '{print $1}')" == "$2" ]] ||
        stop "The copy of $1 did not pass verification. Get a fresh ZIP."
}
verify start '@START_SHA@'
verify build/DiffDataWrite.zip '@PACKAGE_SHA@'
echo 'Installing in your Applications folder. The audio check uses a bundled speech sample.'
exec /bin/bash ./start "$@"
