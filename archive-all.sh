#!/bin/bash
# Archive and upload PréviCA+ and PréviCA for iOS to TestFlight
# (the watch app is embedded in the iOS archive)
#
# Usage:
#   ./archive-all.sh                       # both apps
#   ./archive-all.sh --schemes "PréviCA+"  # only one
#
#   --schemes    comma-separated: PréviCA+, PréviCA   (default: both)
#
# Archives and exports run one at a time (each xcodebuild already uses every
# core, and exports talk to Apple for signing); uploads run in parallel.
# The commit is tagged build-<N> only once every upload has succeeded.
#
# Requirements:
#   Configs/Secret.xcconfig and weatherlr/Secrets.plist (not in git)
#   Apple Distribution certificate in the Keychain
#   App Store Connect API key, through these environment variables:
#     ASC_KEY_ID       - API Key ID
#     ASC_ISSUER_ID    - Issuer ID
#     ASC_KEY_PATH     - Path to AuthKey_XXXX.p8 file
#
# Inside the Safehouse sandbox (T3 on the Mac Studio): signing identities come
# from the agents' keychain, the ASC_* variables from the environment, and
# altool finds the key through API_PRIVATE_KEYS_DIR (set below from ASC_KEY_PATH).

set -e

# --- What to build (options) ---

ALL_SCHEMES=("PréviCA+" "PréviCA")
SCHEMES=("${ALL_SCHEMES[@]}")

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}

# Splits a comma-separated list and checks each value against the allowed ones.
parse_schemes() {
  local item candidate ok
  SCHEMES=()
  IFS=',' read -ra SCHEMES <<< "$1"
  if [ "${#SCHEMES[@]}" -eq 0 ]; then
    echo "ERROR: --schemes needs at least one value (${ALL_SCHEMES[*]})." >&2
    exit 2
  fi
  for item in "${SCHEMES[@]}"; do
    ok=0
    for candidate in "${ALL_SCHEMES[@]}"; do
      [ "$item" = "$candidate" ] && ok=1
    done
    if [ "$ok" -eq 0 ]; then
      echo "ERROR: unknown scheme '$item' (expected: ${ALL_SCHEMES[*]})." >&2
      exit 2
    fi
  done
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --schemes)
      [ "$#" -ge 2 ] || { echo "ERROR: --schemes needs a value." >&2; exit 2; }
      parse_schemes "$2"
      shift 2 ;;
    -h|--help)
      usage
      exit 0 ;;
    *)
      echo "ERROR: unknown option '$1'." >&2
      usage >&2
      exit 2 ;;
  esac
done

echo "=== Schemes: ${SCHEMES[*]} ==="

# App Store Connect API key config
KEY_ID="${ASC_KEY_ID:?Set ASC_KEY_ID environment variable}"
ISSUER_ID="${ASC_ISSUER_ID:?Set ASC_ISSUER_ID environment variable}"
KEY_PATH="${ASC_KEY_PATH:?Set ASC_KEY_PATH environment variable}"

# altool looks the key up by name (AuthKey_<id>.p8) in ./private_keys,
# ~/private_keys, ~/.private_keys, ~/.appstoreconnect/private_keys or
# $API_PRIVATE_KEYS_DIR. Inside the sandbox only the key's own folder is readable.
export API_PRIVATE_KEYS_DIR="$(cd "$(dirname "$KEY_PATH")" && pwd)"
if [ ! -f "$API_PRIVATE_KEYS_DIR/AuthKey_$KEY_ID.p8" ]; then
  echo "ERROR: altool needs the key as $API_PRIVATE_KEYS_DIR/AuthKey_$KEY_ID.p8 (ASC_KEY_PATH=$KEY_PATH)." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

for SECRET_FILE in Configs/Secret.xcconfig weatherlr/Secrets.plist; do
  if [ ! -f "$SECRET_FILE" ]; then
    echo "ERROR: $SECRET_FILE is missing (it is not in git)." >&2
    exit 1
  fi
done

# PréviCA+ hides PWS errors: a rejected key would ship unnoticed. Only a missing
# or rejected key stops the release; an outage of the service does not.
check_pws_key() {
  local key status
  key=$(/usr/libexec/PlistBuddy -c "Print :PWS_API_KEY" weatherlr/Secrets.plist 2>/dev/null) || key=""
  if [ -z "$key" ]; then
    echo "ERROR: PWS_API_KEY is missing from weatherlr/Secrets.plist." >&2
    return 1
  fi
  # The URL goes through stdin to keep the key out of the process list.
  status=$(printf 'url = "https://api.weather.com/v2/pws/observations/current?stationId=KMAHANOV10&format=json&units=e&apiKey=%s"\n' "$key" \
    | curl -s -K - -o /dev/null -w '%{http_code}' --max-time 20) || true
  case "$status" in
    200|204) echo "=== PWS API key accepted ===" ;;
    401|403)
      echo "ERROR: Weather Underground rejected PWS_API_KEY (HTTP $status). Fix weatherlr/Secrets.plist." >&2
      return 1 ;;
    *) echo "WARNING: could not check PWS_API_KEY (HTTP ${status:-none}); continuing." >&2 ;;
  esac
}

for SCHEME in "${SCHEMES[@]}"; do
  if [ "$SCHEME" = "PréviCA+" ]; then
    check_pws_key
  fi
done

ARCHIVE_DIR=~/Library/Developer/Xcode/Archives/$(date +%Y-%m-%d)
# Under $TMPDIR: the Safehouse sandbox refuses to read or write /tmp.
TEMP_ROOT="${TMPDIR:-/tmp}"
EXPORT_DIR="${TEMP_ROOT%/}/PreviCA-export"
EXPORT_PLIST="$EXPORT_DIR/ExportOptions.plist"
PROJECT=weatherlr.xcodeproj

AUTH_FLAGS=(-allowProvisioningUpdates \
  -authenticationKeyPath "$KEY_PATH" \
  -authenticationKeyID "$KEY_ID" \
  -authenticationKeyIssuerID "$ISSUER_ID")

EXPORT_RETRY_MAX_ATTEMPTS="${EXPORT_RETRY_MAX_ATTEMPTS:-4}"
EXPORT_RETRY_BASE_DELAY_SECONDS="${EXPORT_RETRY_BASE_DELAY_SECONDS:-15}"

rm -rf "$EXPORT_DIR"
mkdir -p "$EXPORT_DIR"

# --- Keep the screen from locking ---
# The final tag push may need an SSH key that is unavailable once the screen
# locks. caffeinate exits with this script.

caffeinate -di -w $$ &

# --- Determine build number from git commit count ---

git pull --ff-only
BUILD_NUMBER=$(git rev-list HEAD --count)
echo "=== Build number (git commit count): $BUILD_NUMBER ==="

# Read DEVELOPMENT_TEAM from xcconfig
TEAM_ID=$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' Configs/Secret.xcconfig)
if [ -z "$TEAM_ID" ]; then
  echo "ERROR: DEVELOPMENT_TEAM not found in Configs/Secret.xcconfig" >&2
  exit 1
fi
sed "s/TEAM_ID_PLACEHOLDER/$TEAM_ID/" ExportOptions.plist > "$EXPORT_PLIST"

# File name used for a scheme's archive, export folder and log
slug() {
  case "$1" in
    "PréviCA+") echo "PreviCAPlus" ;;
    "PréviCA")  echo "PreviCA" ;;
  esac
}

# Stamp CFBundleVersion into every Info.plist of an archive: the app, its
# extensions and the embedded watch app must all carry the same number.
stamp_build_number() {
  local archive="$1" plist
  find "$archive/Products" -name "Info.plist" -print0 | while IFS= read -r -d '' plist; do
    if /usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$plist" &>/dev/null; then
      /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$plist"
    fi
  done
  /usr/libexec/PlistBuddy -c "Set :ApplicationProperties:CFBundleVersion $BUILD_NUMBER" "$archive/Info.plist"
}

retry_export_archive() {
  local attempt=1
  local max_attempts="$1"
  shift

  while [ "$attempt" -le "$max_attempts" ]; do
    echo "=== Export attempt $attempt/$max_attempts ==="
    if xcodebuild -exportArchive "$@"; then
      return 0
    fi

    if [ "$attempt" -eq "$max_attempts" ]; then
      echo "ERROR: Export failed after $max_attempts attempts."
      return 1
    fi

    local sleep_seconds=$((EXPORT_RETRY_BASE_DELAY_SECONDS * attempt))
    echo "Export failed (likely transient). Retrying in ${sleep_seconds}s..."
    sleep "$sleep_seconds"
    attempt=$((attempt + 1))
  done
}

# --- Archive and stamp ---

for SCHEME in "${SCHEMES[@]}"; do
  ARCHIVE="$ARCHIVE_DIR/$(slug "$SCHEME")-iOS.xcarchive"
  echo "=== Archiving $SCHEME ==="
  xcodebuild archive -project "$PROJECT" -scheme "$SCHEME" \
    -destination 'generic/platform=iOS' \
    -archivePath "$ARCHIVE" \
    "${AUTH_FLAGS[@]}"
  echo "=== Stamping build $BUILD_NUMBER in $SCHEME ==="
  stamp_build_number "$ARCHIVE"
done

# --- Export (sign for distribution) ---

for SCHEME in "${SCHEMES[@]}"; do
  echo "=== Exporting $SCHEME ==="
  retry_export_archive "$EXPORT_RETRY_MAX_ATTEMPTS" \
    -archivePath "$ARCHIVE_DIR/$(slug "$SCHEME")-iOS.xcarchive" \
    -exportOptionsPlist "$EXPORT_PLIST" \
    -exportPath "$EXPORT_DIR/$(slug "$SCHEME")" \
    "${AUTH_FLAGS[@]}"
done

# --- Upload to TestFlight (in parallel) ---

# Find every IPA first, so that a missing one stops the run before any upload.
ARTIFACTS=()
for SCHEME in "${SCHEMES[@]}"; do
  ARTIFACT=$(find "$EXPORT_DIR/$(slug "$SCHEME")" -name "*.ipa" -print -quit)
  if [ -z "$ARTIFACT" ]; then
    echo "ERROR: No IPA found for $SCHEME in $EXPORT_DIR/$(slug "$SCHEME")" >&2
    exit 1
  fi
  ARTIFACTS+=("$ARTIFACT")
done

UPLOAD_LOG_DIR="$EXPORT_DIR/upload-logs"
mkdir -p "$UPLOAD_LOG_DIR"
UPLOAD_PIDS=()

for i in "${!SCHEMES[@]}"; do
  echo "=== Uploading ${SCHEMES[$i]} to TestFlight ==="
  xcrun altool --upload-app \
    -f "${ARTIFACTS[$i]}" \
    -t ios \
    --apiKey "$KEY_ID" \
    --apiIssuer "$ISSUER_ID" \
    > "$UPLOAD_LOG_DIR/$(slug "${SCHEMES[$i]}").log" 2>&1 &
  UPLOAD_PIDS+=($!)
done

# Wait for every upload, then report: one failure must not hide the others.
UPLOAD_FAILED=0
for i in "${!UPLOAD_PIDS[@]}"; do
  if wait "${UPLOAD_PIDS[$i]}"; then
    echo "=== Uploaded ${SCHEMES[$i]} ==="
  else
    echo "ERROR: Upload failed for ${SCHEMES[$i]}:"
    UPLOAD_FAILED=1
  fi
  sed 's/^/    /' "$UPLOAD_LOG_DIR/$(slug "${SCHEMES[$i]}").log"
done

if [ "$UPLOAD_FAILED" -ne 0 ]; then
  echo "ERROR: At least one upload failed; not tagging."
  exit 1
fi

# --- Tag git commit with build number ---

TAG="build-$BUILD_NUMBER"
echo "=== Tagging commit as $TAG ==="
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  EXISTING_TAG_COMMIT=$(git rev-list -n 1 "$TAG")
  CURRENT_COMMIT=$(git rev-parse HEAD)
  if [ "$EXISTING_TAG_COMMIT" = "$CURRENT_COMMIT" ]; then
    echo "Tag $TAG already exists on current commit; skipping tag creation."
  else
    echo "ERROR: Tag $TAG already exists on a different commit ($EXISTING_TAG_COMMIT)."
    echo "Refusing to retag. Create a new commit or choose another tag."
    exit 1
  fi
else
  git tag "$TAG"
fi

if git ls-remote --exit-code --tags origin "refs/tags/$TAG" >/dev/null 2>&1; then
  echo "Tag $TAG already exists on origin; skipping push."
else
  git push origin "$TAG"
fi

echo "=== Archived and uploaded to TestFlight: ${SCHEMES[*]} ==="
