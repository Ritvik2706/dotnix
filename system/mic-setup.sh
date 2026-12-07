#!/usr/bin/env bash
# The laptop's built-in mic (asks for sudo once):
#   the SOF driver runs in IPC4 mode    modprobe/sof-ipc4.conf → /etc/modprobe.d
#   the old-driver override is removed  /etc/modprobe.d/alsa-hda.conf (dsp_driver=1)
#   a login check warns if that breaks  mic-check.sh via systemd/mic-check.service
#
#   system/mic-setup.sh             install, or update after editing any of those
# Reboot afterwards if the driver isn't in IPC4 mode yet (mic-check.sh -v says).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

sudo install -Dm644 modprobe/sof-ipc4.conf /etc/modprobe.d/sof-ipc4.conf
if grep -qs 'dsp_driver=1' /etc/modprobe.d/alsa-hda.conf; then
	sudo rm -f /etc/modprobe.d/alsa-hda.conf
fi

chmod +x mic-check.sh
mkdir -p ~/.config/systemd/user
ln -sfn "$PWD/systemd/mic-check.service" ~/.config/systemd/user/mic-check.service
systemctl --user daemon-reload
systemctl --user enable mic-check.service
echo "installed"
./mic-check.sh -v || echo "→ reboot, then check again with system/mic-check.sh -v"
