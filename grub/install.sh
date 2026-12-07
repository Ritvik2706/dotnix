#!/usr/bin/env bash
# dotnix/grub/install.sh — GRUB in the lumen look, with vim keys.
#
#   install.sh           all three, in order: theme, keys, config
#   install.sh theme     render the theme from the current wallpaper → /boot/grub/themes/lumen
#   install.sh keys      build GRUB (the pacman version) + vim-keys.patch, grub-install it
#   install.sh config    /etc/default/grub.d/lumen.cfg + 35_firmware, then grub-mkconfig
#
# Run as yourself; it asks for sudo where it needs root.
#
# Keys (vim-keys.patch, menu only; arrows/Enter still work):
#   j/k down/up · g/G first/last · Ctrl-d/Ctrl-u page · l start · h back out of a submenu
#   e edit · c console (stock)
#
# Why a build: GRUB's menu has no key mapping. The patch lives in normal.mod,
# which grub-install copies to /boot/grub/x86_64-efi. A pacman upgrade of grub
# does NOT touch it (Arch never re-runs grub-install), so the keys survive
# upgrades; re-run `install.sh keys` only if you grub-install by hand.
# Undo the keys: sudo grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=GRUB
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ESP=/boot/efi
ID=GRUB                                   # \EFI\GRUB\grubx64.efi (boot entry 0001)
BUILD="${XDG_CACHE_HOME:-$HOME/.cache}/lumen/grub-build"

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }

theme() {
	say "theme: rendering from the current wallpaper"
	python3 "$HERE/make-theme.py" "$HERE/theme"
	sudo rm -rf /boot/grub/themes/lumen
	sudo cp -r "$HERE/theme" /boot/grub/themes/lumen
}

keys() {
	local ver src
	ver="$(pacman -Q grub | awk '{print $2}' | sed 's/^[0-9]*://; s/-[0-9]*$//')"
	src="$BUILD/grub-$ver"
	say "keys: building GRUB $ver (x86_64-efi) + vim-keys.patch in $BUILD"
	mkdir -p "$BUILD"
	if [ ! -f "$src/.patched" ]; then
		rm -rf "$src"
		curl -fL --progress-bar -o "$BUILD/grub-$ver.tar.xz" \
			"https://gitlab.freedesktop.org/api/v4/projects/26558/packages/generic/source-assets/grub-$ver/grub-$ver.tar.xz"
		tar -C "$BUILD" -xf "$BUILD/grub-$ver.tar.xz"
		patch -d "$src" -p1 < "$HERE/vim-keys.patch"
		touch "$src/.patched"
	fi
	if [ ! -f "$src/grub-core/normal.mod" ]; then
		(cd "$src" && ./configure --with-platform=efi --target=x86_64 --prefix=/usr \
			--disable-werror --disable-nls --enable-grub-mkfont=no >"$BUILD/configure.log" 2>&1 \
			|| { tail -20 "$BUILD/configure.log"; exit 1; })
		make -C "$src" -j"$(nproc)" >"$BUILD/make.log" 2>&1 || { tail -30 "$BUILD/make.log"; exit 1; }
	fi
	grep -q "case 'j':" "$src/grub-core/normal/menu.c"

	local stamp; stamp="$(date +%Y%m%d-%H%M%S)"
	say "keys: backing up $ESP/EFI/$ID and /boot/grub/x86_64-efi (.bak-$stamp)"
	sudo cp -a "$ESP/EFI/$ID" "$ESP/EFI/$ID.bak-$stamp"
	sudo cp -a /boot/grub/x86_64-efi "/boot/grub/x86_64-efi.bak-$stamp"
	say "keys: grub-install from the patched build"
	sudo grub-install --target=x86_64-efi --efi-directory="$ESP" --bootloader-id="$ID" \
		--directory="$src/grub-core"
	sudo cmp -s "$src/grub-core/normal.mod" /boot/grub/x86_64-efi/normal.mod \
		&& echo "normal.mod with vim keys is in place"
}

config() {
	say "config: /etc/default/grub.d/lumen.cfg, /etc/grub.d/35_firmware"
	sudo install -Dm644 "$HERE/lumen.cfg" /etc/default/grub.d/lumen.cfg
	sudo install -m755 "$HERE/35_firmware" /etc/grub.d/35_firmware
	[ -x /etc/grub.d/30_uefi-firmware ] && sudo chmod -x /etc/grub.d/30_uefi-firmware
	say "config: grub-mkconfig"
	sudo cp -a /boot/grub/grub.cfg "/boot/grub/grub.cfg.bak-$(date +%Y%m%d-%H%M%S)"
	sudo grub-mkconfig -o /boot/grub/grub.cfg
}

case "${1:-all}" in
	theme) theme ;;
	keys) keys ;;
	config) config ;;
	all) theme; keys; config ;;
	*) sed -n '2,20p' "$0"; exit 2 ;;
esac
