#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
mkdir dist
scratch=$(mktemp -d)
pid=''
cleanup() {
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
  rm -rf "$scratch"
}
trap cleanup EXIT

# Traverse physical files once; don't dereference framework directory aliases.
# Save the list first so a failed find cannot masquerade as an empty bundle.
visit_images() {
  local member kind
  find -P "$1" -type f -print0 > "$scratch/members"
  while IFS= read -r -d '' member; do
    kind=$(file -b "$member")
    case "$kind" in Mach-O*) "$2" "$member" ;; esac
  done < "$scratch/members"
}

strip_embedded_adhoc() {
  if codesign -d --verbose=4 "$1" 2>"$scratch/signing.txt"; then
    grep -Fxq 'Signature=adhoc' "$scratch/signing.txt" || { echo "Unexpected signing identity: $1" >&2; exit 1; }
    codesign --remove-signature "$1"
  else
    grep -Fq 'not signed at all' "$scratch/signing.txt" || { echo "Cannot inspect signing: $1" >&2; exit 1; }
  fi
}

verify_sim_image() {
  local arch
  for arch in arm64 x86_64; do
    if codesign -d --architecture "$arch" --verbose=4 "$1" 2>"$scratch/signing.txt"; then
      grep -Fxq 'Signature=adhoc' "$scratch/signing.txt"
      if grep -Eq '^CodeDirectory .*flags=[^ ]*\([^)]*linker-signed[),]' "$scratch/signing.txt"; then
        # A linker signature covers code pages, not bundle resources.
        codesign --verify --architecture "$arch" --strict --ignore-resources "$1"
      else
        codesign --verify --architecture "$arch" --strict "$1"
      fi
    else
      # Intel simulator linker output may legitimately have no signature.
      if [[ "$arch" != x86_64 ]] || ! grep -Fq 'not signed at all' "$scratch/signing.txt"; then
        echo "Cannot verify $arch signature: $1" >&2; exit 1
      fi
    fi
  done
}

case "$1" in
  ios-device-unsigned)
    flutter build ios --release --no-codesign --no-pub
    app=build/ios/iphoneos/Runner.app
    mkdir "$scratch/Payload"
    staged="$scratch/Payload/Runner.app"
    ditto "$app" "$staged"
    # Flutter's embed phase can ad-hoc sign dependencies even when the runner
    # is unsigned. Remove only those seals, only from this disposable copy.
    # find -P visits physical members, not framework aliases. The archive gate
    # still rejects any remaining signature, profile or wrong-platform slice.
    visit_images "$staged/Frameworks" strip_embedded_adhoc
    find -P "$staged/Frameworks" -type d -name _CodeSignature -prune -exec rm -r '{}' +
    ditto -c -k --norsrc --keepParent "$scratch/Payload" dist/shifr-ios-device-arm64-unsigned.ipa
    ;;
  ios-simulator)
    flutter build ios --simulator --debug --no-pub
    app=build/ios/iphonesimulator/Runner.app
    ditto -c -k --norsrc --keepParent "$app" dist/shifr-ios-simulator-universal-debug.zip
    ;;
  macos)
    flutter config --no-enable-macos-arm64-only
    flutter build macos --release --no-pub
    app=build/macos/Build/Products/Release/shifr_client.app
    ditto -c -k --norsrc --keepParent "$app" dist/shifr-macos-universal.zip
    ;;
  *) exit 2 ;;
esac

# All three lanes inspect the same packaged bytes as the portable staging gate,
# before any extract/launch. The workflow records provenance only after this step.
python3 -B ci/verify_asset.py --check-only "$1"
if [[ "$1" == ios-simulator ]]; then
  ditto -x -k dist/shifr-ios-simulator-universal-debug.zip "$scratch"
  visit_images "$scratch/Runner.app" verify_sim_image
elif [[ "$1" == macos ]]; then
  ditto -x -k dist/shifr-macos-universal.zip "$scratch"
  app="$scratch/shifr_client.app"
  codesign --verify --all-architectures --deep --strict "$app"
  "$app/Contents/MacOS/shifr_client" & pid=$!
  sleep 6; kill -0 "$pid"
fi
