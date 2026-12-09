#!/usr/bin/env bash
# Run from native/. The archive, not an intermediate runner, must open a window.
set -euo pipefail
case "$1:$(uname -m)" in
  linux-arm64:aarch64) arch=arm64 ;;
  linux-x64:x86_64) arch=x64 ;;
  *) echo 'Linux runner/target architecture mismatch' >&2; exit 1 ;;
esac
mkdir dist
asset="dist/shifr-linux-$arch.tar.gz"
tar -C "build/linux/$arch/release" -czf "$asset" bundle
smoke=$(mktemp -d)
tar -C "$smoke" -xzf "$asset"
ldd "$smoke/bundle/shifr_client" | tee "$smoke/dependencies.txt"
if grep -q 'not found' "$smoke/dependencies.txt"; then exit 1; fi
# Use a clean display and home; no real user profile, credentials or LAN server.
mkdir "$smoke/home"
HOME="$smoke/home" GDK_BACKEND=x11 LIBGL_ALWAYS_SOFTWARE=1 dbus-run-session -- xvfb-run -a bash -euc '
  "$1" & pid=$!
  trap '\''kill "$pid" 2>/dev/null || true'\'' EXIT
  title="Шифр-связь"
  visible() { xdotool search --all --onlyvisible --pid "$1" --name "$2"; }
  for ((i=0; i<45; i++)); do
    kill -0 "$pid"
    if matches=$(visible "$pid" "^${title}$"); then
      # Prove both conditions matter on this display, with a known-live window.
      # The shell has no GUI; the extracted client never sets this synthetic title.
      if visible "$$" "^${title}$" >/dev/null || visible "$pid" "^__not_the_shifr_window__$" >/dev/null; then
        echo "Window identity control failed" >&2; exit 1
      fi
      for win in $matches; do
        if [[ $(xdotool getwindowpid "$win") == "$pid" && $(xdotool getwindowname "$win") == "$title" ]]; then
          kill -0 "$pid"
          printf "Extracted client: PID=%s window=%s title=%s\n" "$pid" "$win" "$title"; exit 0
        fi
      done
    fi
    sleep 1
  done
  echo "No visible client window" >&2; exit 1
' _ "$smoke/bundle/shifr_client"
