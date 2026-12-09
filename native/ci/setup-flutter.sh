#!/usr/bin/env bash
set -euo pipefail
# Linux ARM64 has engine/Dart artifacts but no Linux ARM64 stable SDK archive.
# Bootstrap the same reviewed upstream framework commit on all hosts instead.
revision=ab2912035e160d9cad6306df307576da6128ebdb
temp=$RUNNER_TEMP
if [[ ${RUNNER_OS:-} == Windows ]]; then temp=$(cygpath -u "$temp"); fi
sdk="$temp/shifr-flutter"
git -c core.longpaths=true clone --depth=1 --branch 3.50.0 --single-branch https://github.com/flutter/flutter.git "$sdk"
test "$(git -C "$sdk" rev-parse HEAD)" = "$revision"
git -C "$sdk" switch -c stable
export PATH="$sdk/bin:$PATH"
# Bootstrap can log dependency resolution on its first invocation.
flutter --version
flutter --version --machine > "$temp/flutter-version.json"
py=python3; if [[ ${RUNNER_OS:-} == Windows ]]; then py=python; fi
"$py" - "$temp/flutter-version.json" "$revision" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8-sig') as f:
    info = json.load(f)
expected = dict(frameworkVersion='3.50.0', dartSdkVersion='3.14.0', channel='stable',
                frameworkRevision=sys.argv[2], engineRevision='371f77202a73e8dff57a8b3bff75bca55c090aee')
for k,v in expected.items():
    if info.get(k) != v:
        raise SystemExit(f'Unexpected {k}: {info.get(k)} (expected {v})')
print(json.dumps(expected))
PY
if [[ ${RUNNER_OS:-} == Windows ]]; then cygpath -w "$sdk/bin" >> "$GITHUB_PATH"; else printf '%s\n' "$sdk/bin" >> "$GITHUB_PATH"; fi
