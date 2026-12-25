#!/usr/bin/env bash
# Runs as ExecStopPost of noctalia.service. If the desktop shell crashed
# (not a clean stop/restart), open a recovery terminal inside the running
# Niri session so the user can read logs and rebuild without rebooting.
set -u

result="${SERVICE_RESULT:-success}"
case "$result" in
  success) exit 0 ;;
esac

# Only when the Niri session (and its Wayland socket) is still alive.
[ -n "${WAYLAND_DISPLAY:-}" ] || exit 0
[ -n "${NIRI_SOCKET:-}" ] || exit 0

# One recovery terminal at a time: xfce4-terminal keeps win98-recovery in its argv.
if pgrep -f 'win98-recovery' >/dev/null 2>&1; then
  exit 0
fi

export WIN98_RECOVERY=1
# Do not block ExecStopPost: systemd must be able to restart Noctalia right
# away. KillMode=process in noctalia.service keeps this terminal alive.
nohup xfce4-terminal --disable-server --role=win98-recovery --title="Win98 recovery" \
  >/dev/null 2>&1 </dev/null &
exit 0
