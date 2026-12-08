#!/usr/bin/env bash
# USB sticks just work (asks for sudo once):
#   a kernel update never takes the running kernel's USB drivers away
#                                     distro.sh keep_running_modules (Arch)
#   sticks mount as they're plugged in, with a notification in the island's
#   list                              udiskie, systemd/udiskie.service
#   and the island's pill widens into the drive
#                                     udiskie/config.yml event_hook → udiskie/pill.sh
#
#   system/usb-setup.sh               install, or update after editing those
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
. ./distro.sh

if keep_running_modules; then
	echo "✓ running kernel's modules kept across updates"
else
	echo "✗ couldn't keep the running kernel's modules: reboot to read USB drives" >&2
fi
if sudo modprobe usb_storage; then
	echo "✓ USB storage driver loaded"
else
	echo "✗ USB storage driver won't load: reboot" >&2
fi

command -v udiskie >/dev/null || pkg_install udiskie
# udiskie's config is dotnix/udiskie (install.sh links it; here too, to be sure).
[[ -e ~/.config/udiskie ]] || ln -sfn "$(cd .. && pwd)/udiskie" ~/.config/udiskie

# The earlier hand-made watcher, replaced by udiskie.
if [[ -e ~/.config/systemd/user/usb-watch.service ]]; then
	systemctl --user disable --now usb-watch.service 2>/dev/null || true
	rm -f ~/.config/systemd/user/usb-watch.service
fi

mkdir -p ~/.config/systemd/user
ln -sfn "$PWD/systemd/udiskie.service" ~/.config/systemd/user/udiskie.service
systemctl --user daemon-reload
systemctl --user enable udiskie.service
# (No session yet, as during fedora/setup.sh: it starts with the next login.)
if systemctl --user restart udiskie.service 2>/dev/null; then echo "✓ udiskie running (unplug and replug a stick that's in)"
else echo "✓ udiskie starts at the next login"; fi
