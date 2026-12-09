#!/usr/bin/env bash
# AGP's ordinary debug build signs only with this hosted runner's disposable key.
set -euo pipefail
export LC_ALL=C
case "$1" in
  android-arm64-test-apk) mode=debug; name=shifr-android-arm64-test-debug.apk ;;
  android-unsigned) mode=release; name=shifr-android-arm64-release-unsigned.apk ;;
  *) exit 2 ;;
esac
flutter config --jdk-dir="$JAVA_HOME"
flutter build apk "--$mode" --split-per-abi --target-platform=android-arm64 --no-pub -P force-version-code-ignoring-abi=true
mkdir dist
apk="dist/$name"
cp "build/app/outputs/flutter-apk/app-arm64-v8a-$mode.apk" "$apk"
tools="$ANDROID_HOME/build-tools/36.0.0"
"$tools/zipalign" -c -P 16 4 "$apk"
badging=$("$tools/aapt2" dump badging "$apk")
version=$(python3 -c 'from ci.verify_asset import version;print(*version("pubspec.yaml"))')
read -r name code <<< "$version"
grep -F "package: name='ru.shifrsvyaz.shifr_client' versionCode='$code' versionName='$name'" <<< "$badging"
grep -E "^native-code: 'arm64-v8a' *$" <<< "$badging"
if [[ $mode == debug ]]; then
  grep -F 'application-debuggable' <<< "$badging"
  "$tools/apksigner" verify --verbose --print-certs "$apk" > "$RUNNER_TEMP/signer.txt"
  grep -E '^Signer #1 certificate DN: .*CN=Android Debug(,|$)' "$RUNNER_TEMP/signer.txt"
  grep -F 'Signer #1 certificate SHA-256 digest:' "$RUNNER_TEMP/signer.txt"
  grep -F 'Number of signers: 1' "$RUNNER_TEMP/signer.txt"
else
  if grep -Fq 'application-debuggable' <<< "$badging"; then echo 'Debuggable release APK'; exit 1; fi
  if "$tools/apksigner" verify --verbose "$apk" > "$RUNNER_TEMP/unsigned.txt" 2>&1; then echo 'Release APK already signed'; exit 1; fi
  # Do not mistake a missing tool, broken Java or unrelated parser error for unsigned.
  grep -Ei 'Missing META-INF/MANIFEST.MF|No (JAR )?signatures|No signers|not signed' "$RUNNER_TEMP/unsigned.txt"
fi
