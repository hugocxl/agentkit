#!/bin/bash
# shellcheck disable=SC2034  # DEV_SIGN_* are read by the scripts that source this file.
# Source from local build scripts: picks a stable code signing identity for dev builds.
#
# macOS ties privacy grants (Screen Recording, Accessibility, Camera, Microphone, …)
# to an app's signature. An ad-hoc build gets a new identity on every rebuild, so
# System Settings keeps showing the toggle on while the rebuilt app is denied.
# Signing every dev build with the same team identity keeps grants across rebuilds.
#
# Sets DEV_SIGN_IDENTITY to the SHA-1 of a usable identity of team DEV_TEAM_ID,
# preferring Apple Development over Developer ID Application, and DEV_SIGN_SETTINGS
# to the matching xcodebuild settings. Both stay empty on CI, with DEV_SIGN_ADHOC=1,
# or when no identity can sign here (ad-hoc fallback, with a warning).
DEV_TEAM_ID="${DEVELOPMENT_TEAM:-JFMWLVS6WR}"
DEV_SIGN_IDENTITY=""
DEV_SIGN_SETTINGS=()
if [ -z "${CI:-}" ] && [ "${DEV_SIGN_ADHOC:-0}" != 1 ]; then
    _dev_probe="$(mktemp -t dev-signing)"
    for _dev_kind in "Apple Development" "Developer ID Application"; do
        for _dev_sha in $(security find-identity -v -p codesigning 2>/dev/null \
            | awk -v kind="\"$_dev_kind:" 'index($0, kind) { print $2 }'); do
            # Proves the key is usable from this session and belongs to the team.
            # Retries: a concurrent codesign can briefly lock the keychain, and
            # falling back to another identity would reset the grants anyway.
            for _dev_try in 1 2 3; do
                cp /usr/bin/true "$_dev_probe"
                if codesign --force --sign "$_dev_sha" "$_dev_probe" 2>/dev/null \
                    && codesign -dv "$_dev_probe" 2>&1 | grep -qx "TeamIdentifier=$DEV_TEAM_ID"; then
                    DEV_SIGN_IDENTITY="$_dev_sha"
                    break 3
                fi
                sleep 1
            done
        done
    done
    rm -f "$_dev_probe"
    unset _dev_probe _dev_kind _dev_sha _dev_try
    if [ -n "$DEV_SIGN_IDENTITY" ]; then
        DEV_SIGN_SETTINGS=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$DEV_SIGN_IDENTITY" DEVELOPMENT_TEAM="$DEV_TEAM_ID")
    else
        echo "Warning: no usable signing identity of team $DEV_TEAM_ID; building ad-hoc," \
            "so privacy permissions reset on every rebuild. Install your Apple Development" \
            "certificate (Xcode > Settings > Accounts > Manage Certificates)." >&2
    fi
fi
