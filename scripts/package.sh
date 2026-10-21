#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"

usage() {
  cat <<EOF
Usage: scripts/package.sh [VERSION] [options]

Builds a Release configuration and packages it into dist/.

Arguments:
  VERSION         Version string used in output filenames.
                  Defaults to \`git describe --tags --always --dirty\`.

Options:
      --no-dmg    Emit dist/$APP_NAME-VERSION.app instead of a DMG.
      --sign-notarize
                  Sign with your Developer ID Application identity, notarize the DMG
                  and staple it, so Gatekeeper accepts it. Needs a notarytool keychain
                  profile (NOTARY_PROFILE, default projectmac-notary), created once with
                  \`xcrun notarytool store-credentials projectmac-notary --apple-id ... --team-id ...\`.
      --install   Also replace /Applications/$APP_NAME.app with the Release build
                  (quits the app first if it's running).
  -h, --help      Show this help.

Examples:
  scripts/package.sh                    # dist/$APP_NAME-<version>.dmg
  scripts/package.sh v0.2.0 --no-dmg    # dist/$APP_NAME-v0.2.0.app
  scripts/package.sh --install          # package, then install over /Applications
  scripts/package.sh v1.0.0 --sign-notarize   # notarized DMG for a GitHub release
EOF
}

VERSION=""
WANT_DMG=1
INSTALL=0
NOTARIZE=0
NOTARY_PROFILE="${NOTARY_PROFILE:-projectmac-notary}"
DEVELOPER_ID="Developer ID Application"

while [ $# -gt 0 ]; do
  case "$1" in
    --no-dmg)  WANT_DMG=0; shift ;;
    --install) INSTALL=1; shift ;;
    --sign-notarize) NOTARIZE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*)        usage >&2; die "unknown option '$1'" ;;
    *)
      [ -n "$VERSION" ] && { usage >&2; die "unexpected argument '$1'"; }
      VERSION="$1"; shift ;;
  esac
done

if [ "$NOTARIZE" -eq 1 ]; then
  [ "$WANT_DMG" -eq 1 ] || die "--sign-notarize needs a DMG; drop --no-dmg"
  security find-identity -v -p codesigning | grep -q "$DEVELOPER_ID" \
    || die "no '$DEVELOPER_ID' identity in the keychain"
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
    || die "notarytool profile '$NOTARY_PROFILE' missing or invalid; create it with: xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <apple id> --team-id <team id>"
fi

[ -n "$VERSION" ] || VERSION="$(git describe --tags --always --dirty 2>/dev/null || echo dev)"

BUILD_DIR="$(mktemp -d)"
STAGING_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR" "$STAGING_DIR"' EXIT

ensure_resources
generate_project
if [ "$NOTARIZE" -eq 1 ]; then
  # The team still comes from Config/Local.xcconfig. Notarization rejects the
  # get-task-allow entitlement Xcode otherwise injects.
  xcode_build --configuration Release --derived-data "$BUILD_DIR" -- \
    CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$DEVELOPER_ID" OTHER_CODE_SIGN_FLAGS=--timestamp \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
else
  xcode_build --configuration Release --derived-data "$BUILD_DIR"
fi

APP_PATH="$BUILD_DIR/Build/Products/Release/$APP_NAME.app"
[ -d "$APP_PATH" ] || die "expected a built app at $APP_PATH"

mkdir -p "$DIST_DIR"

if [ "$WANT_DMG" -eq 1 ]; then
  cp -R "$APP_PATH" "$STAGING_DIR/"
  ln -s /Applications "$STAGING_DIR/Applications"

  DMG_PATH="$DIST_DIR/$APP_NAME-$VERSION.dmg"
  rm -f "$DMG_PATH"
  hdiutil create -volname "$APP_NAME" -srcfolder "$STAGING_DIR" -ov -format UDZO "$DMG_PATH"
  log "Created $DMG_PATH"

  if [ "$NOTARIZE" -eq 1 ]; then
    codesign --sign "$DEVELOPER_ID" --timestamp "$DMG_PATH"
    log "Submitting $DMG_PATH for notarization (usually a few minutes)"
    result="$(xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait)"
    printf '%s\n' "$result"
    grep -q "status: Accepted" <<<"$result" \
      || die "notarization failed; see the log with: xcrun notarytool log <submission id> --keychain-profile $NOTARY_PROFILE"
    xcrun stapler staple "$DMG_PATH"
    spctl --assess --type open --context context:primary-signature --verbose "$DMG_PATH"
    log "Notarized $DMG_PATH; to replace CI's ad-hoc DMG: gh release upload $VERSION $DMG_PATH --clobber"
  fi
else
  DEST_APP="$DIST_DIR/$APP_NAME-$VERSION.app"
  rm -rf "$DEST_APP"
  cp -R "$APP_PATH" "$DEST_APP"
  log "Created $DEST_APP"
fi

if [ "$INSTALL" -eq 1 ]; then
  INSTALL_PATH="/Applications/$APP_NAME.app"
  if pgrep -qx "$APP_NAME"; then
    log "Quitting running $APP_NAME"
    osascript -e "tell application \"$APP_NAME\" to quit" >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -qx "$APP_NAME" || break; sleep 0.5; done
    pgrep -qx "$APP_NAME" && die "$APP_NAME is still running; quit it and re-run"
  fi
  rm -rf "$INSTALL_PATH"
  cp -R "$APP_PATH" "$INSTALL_PATH"
  log "Installed $INSTALL_PATH"
fi
