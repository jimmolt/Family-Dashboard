#!/usr/bin/env bash
# Turn a fresh Raspberry Pi OS Lite install (or Orange Pi / Armbian Debian
# "server" image) into a full-screen dashboard.
# On the Pi:
#   curl -sLO https://jimmolt.github.io/Family-Dashboard/setup-kiosk.sh
#   bash setup-kiosk.sh 'YOUR-PASSPHRASE'
set -euo pipefail
URL_BASE="https://jimmolt.github.io/Family-Dashboard/"
PASS="${1:-}"
ME="$(whoami)"
[ "$ME" = "root" ] && { echo "Run as your normal user (not sudo)."; exit 1; }

# Passphrase rides after '#', which browsers never send to the server.
URL="$URL_BASE"
if [ -n "$PASS" ]; then
  URL="$URL_BASE#k=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$PASS")"
fi

# systemd treats '%' specially, so escape it in the unit file.
SD_URL="${URL//%/%%}"

echo "== Installing browser (15-30 min on a Zero) =="
sudo apt-get update
sudo apt-get install -y cage fonts-noto-color-emoji fonts-dejavu-core curl
if grep -qi ubuntu /etc/os-release; then
  echo "This looks like Ubuntu, whose Chromium is a snap package that won't run in"
  echo "this kiosk. Please flash the Debian (Bookworm) server image instead."
  exit 1
fi
if apt-cache show chromium >/dev/null 2>&1; then
  sudo apt-get install -y chromium; CHROME=/usr/bin/chromium
else
  sudo apt-get install -y chromium-browser; CHROME=/usr/bin/chromium-browser
fi

echo "== Kiosk service =="
sudo tee /etc/systemd/system/kiosk.service >/dev/null <<EOF
[Unit]
Description=Family dashboard kiosk
After=network-online.target systemd-user-sessions.service
Wants=network-online.target
Conflicts=getty@tty1.service
# Never give up retrying (e.g. internet slow to come back after a power cut)
StartLimitIntervalSec=0

[Service]
TimeoutStartSec=0
User=$ME
PAMName=login
TTYPath=/dev/tty1
StandardInput=tty
StandardOutput=journal
UtmpIdentifier=tty1
UtmpMode=user
Environment=XDG_SESSION_TYPE=wayland
# Wait for internet so Chromium doesn't open on an error page.
ExecStartPre=/bin/sh -c 'until curl -sfI ${URL_BASE} >/dev/null; do sleep 5; done'
ExecStart=/usr/bin/cage -d -s -- $CHROME --kiosk --ozone-platform=wayland \\
  --noerrdialogs --disable-infobars --no-first-run --password-store=basic \\
  --check-for-update-interval=31536000 --disable-features=Translate,MediaRouter \\
  --renderer-process-limit=1 '$SD_URL'
Restart=always
RestartSec=10

[Install]
WantedBy=graphical.target
EOF
sudo chmod 600 /etc/systemd/system/kiosk.service   # passphrase lives here

echo "== Keep screen on, add swap =="
# Raspberry Pi keeps kernel options in cmdline.txt; Orange Pi / Armbian in
# orangepiEnv.txt / armbianEnv.txt. Whichever exists gets consoleblank=0.
for f in /boot/firmware/cmdline.txt /boot/cmdline.txt; do
  if [ -f "$f" ]; then
    grep -q consoleblank=0 "$f" || sudo sed -i '1 s/$/ consoleblank=0/' "$f"
  fi
done
for f in /boot/orangepiEnv.txt /boot/armbianEnv.txt; do
  if [ -f "$f" ] && ! grep -q consoleblank=0 "$f"; then
    if grep -q '^extraargs=' "$f"; then
      sudo sed -i 's/^extraargs=\(.*\)/extraargs=\1 consoleblank=0/' "$f"
    else
      echo 'extraargs=consoleblank=0' | sudo tee -a "$f" >/dev/null
    fi
  fi
done
if [ -f /etc/dphys-swapfile ]; then
  sudo sed -i 's/^#\?CONF_SWAPSIZE=.*/CONF_SWAPSIZE=512/' /etc/dphys-swapfile
  sudo systemctl restart dphys-swapfile || true
fi

sudo systemctl disable getty@tty1.service >/dev/null 2>&1 || true
sudo systemctl set-default graphical.target
sudo systemctl daemon-reload
sudo systemctl enable kiosk.service

echo "== Nightly browser restart + memory watchdog =="
# Restart the browser at 3:30 AM every night (frees all memory).
sudo tee /etc/systemd/system/kiosk-restart.service >/dev/null <<'EOF2'
[Unit]
Description=Restart the dashboard browser

[Service]
Type=oneshot
ExecStart=/bin/systemctl restart kiosk.service
EOF2
sudo tee /etc/systemd/system/kiosk-restart.timer >/dev/null <<'EOF2'
[Unit]
Description=Restart the dashboard browser every night

[Timer]
OnCalendar=*-*-* 03:30:00
Persistent=false

[Install]
WantedBy=timers.target
EOF2
# Every 5 minutes: if memory is nearly gone, restart the browser before it freezes.
sudo tee /usr/local/bin/kiosk-watchdog >/dev/null <<'EOF2'
#!/bin/sh
# Threshold = 10% of this board's memory (~95 MB on a 1 GB Pi 4, ~45 MB on a Zero 2 W)
avail_kb=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
limit_kb=$(awk '/MemTotal/ {print int($2/10)}' /proc/meminfo)
if [ "$avail_kb" -lt "$limit_kb" ]; then
  logger -t kiosk-watchdog "Low memory (${avail_kb} kB free) - restarting browser"
  systemctl restart kiosk.service
fi
EOF2
sudo chmod 755 /usr/local/bin/kiosk-watchdog
sudo tee /etc/systemd/system/kiosk-watchdog.service >/dev/null <<'EOF2'
[Unit]
Description=Restart the dashboard browser if memory runs low

[Service]
Type=oneshot
ExecStart=/usr/local/bin/kiosk-watchdog
EOF2
sudo tee /etc/systemd/system/kiosk-watchdog.timer >/dev/null <<'EOF2'
[Unit]
Description=Check the dashboard browser's memory every 5 minutes

[Timer]
OnBootSec=10min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF2
sudo systemctl daemon-reload
sudo systemctl enable --now kiosk-restart.timer kiosk-watchdog.timer
echo
echo "Done. Reboot with:  sudo reboot"
