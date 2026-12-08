# distro.sh — the few things that differ between Arch and Fedora, in one place.
# Source it from bash:   . "$DOTNIX/system/distro.sh"
#
#   $DISTRO                 arch | fedora | other   (from /etc/os-release)
#   pkg_version NAME        installed version of a package, without release
#                           ("26.04"), or nothing (and status 1) if not installed
#   pkg_owner FILE          is FILE owned by a package? (status only)
#   howdy_paths             sets HOWDY_COMPARE HOWDY_CONF HOWDY_MODELS (empty
#                           when howdy isn't installed); Arch's howdy-git lives
#                           in /usr/lib/howdy, Fedora's (COPR starfish/howdy-beta) in site-packages
#   kargs_has PARAM         is PARAM on the boot command line for new boots?
#   kargs_add PARAM...      add kernel parameters to every boot entry (Arch:
#                           /etc/default/grub + grub-mkconfig, Fedora: grubby)
#   python_bin              python3 (Fedora has no /usr/bin/python by default)
#   pkg_install NAME...     install packages (pacman -S --needed / dnf install)
#   keep_running_modules    a kernel update never takes the running kernel's
#                           modules away (USB sticks, etc. still load until the
#                           reboot). Arch: kernel-modules-hook, plus putting
#                           back modules already lost from the package cache.
#                           Fedora keeps the running kernel installed already.
#
# Nothing here prints or exits; callers decide what a missing thing means.

DISTRO=other
if [[ -r /etc/os-release ]]; then
	case " $(. /etc/os-release; echo "${ID:-} ${ID_LIKE:-}") " in
		*" arch "*) DISTRO=arch ;;
		*" fedora "*) DISTRO=fedora ;;
	esac
fi

pkg_version() {
	local v
	case $DISTRO in
		arch)   v=$(pacman -Q "$1" 2>/dev/null | awk '{print $2}') || return 1
		        v=${v%-*}; v=${v#*:} ;;
		fedora) v=$(rpm -q --qf '%{VERSION}' "$1" 2>/dev/null) || return 1 ;;
		*) return 1 ;;
	esac
	[[ -n $v ]] && echo "$v"
}

pkg_owner() {
	case $DISTRO in
		arch)   pacman -Qoq "$1" >/dev/null 2>&1 ;;
		fedora) rpm -qf "$1" >/dev/null 2>&1 ;;
		*) return 1 ;;
	esac
}

howdy_paths() {
	HOWDY_COMPARE='' HOWDY_CONF='' HOWDY_MODELS=''
	local d
	# Arch's howdy-git: /usr/lib/howdy. Fedora (COPR starfish/howdy-beta, a meson
	# spec): site-packages, so whichever python3.N is current.
	for d in /usr/lib/howdy /usr/lib64/howdy /usr/lib64/security/howdy /usr/lib/security/howdy /usr/share/howdy \
		/usr/lib/python3*/site-packages/howdy /usr/lib64/python3*/site-packages/howdy; do
		[[ -r $d/compare.py ]] && { HOWDY_COMPARE=$d/compare.py; break; }
	done
	for d in /etc/howdy/config.ini /usr/lib64/security/howdy/config.ini /usr/lib/security/howdy/config.ini; do
		[[ -e $d ]] && { HOWDY_CONF=$d; break; }
	done
	[[ -z $HOWDY_CONF ]] && HOWDY_CONF=/etc/howdy/config.ini
	HOWDY_MODELS=${HOWDY_CONF%/*}/models
	[[ -n $HOWDY_COMPARE ]]
}

python_bin() { command -v python3 || command -v python; }

pkg_install() {
	case $DISTRO in
		arch)   sudo pacman -S --needed --noconfirm "$@" ;;
		fedora) sudo dnf install -y "$@" ;;
		*) return 1 ;;
	esac
}

# The command line new boots get. On Fedora every kernel has its own entry, and
# grubby keeps them (and /etc/default/grub, for kernels installed later) in step.
kargs_has() {
	case $DISTRO in
		fedora) sudo grubby --info=DEFAULT 2>/dev/null | grep -q -- "$1" ;;
		*) grep -qs -- "$1" /etc/default/grub ;;
	esac
}

kargs_add() {
	local p
	case $DISTRO in
		fedora)
			sudo grubby --update-kernel=ALL --args="$*" ;;
		arch)
			local f=/etc/default/grub cfg=/boot/grub/grub.cfg
			[[ -f $f ]] || return 1
			[[ -f $f.dotnix-bak ]] || sudo cp -p "$f" "$f.dotnix-bak"
			for p in "$@"; do
				grep -q -- "$p" "$f" && continue
				sudo sed -i -E "s|^(GRUB_CMDLINE_LINUX_DEFAULT=\")|\1$p |" "$f"
			done
			# grub-mkconfig writes grub.cfg.new and renames only on success.
			sudo grub-mkconfig -o "$cfg" >/dev/null 2>&1 \
				|| { sudo cp -p "$f.dotnix-bak" "$f"; return 1; } ;;
		*) return 1 ;;
	esac
}

keep_running_modules() {
	case $DISTRO in
		arch)
			local kver pkg
			pacman -Qq kernel-modules-hook >/dev/null 2>&1 \
				|| sudo pacman -S --needed --noconfirm kernel-modules-hook || return 1
			# Its boot-time cleanup drops the saved copies once they aren't running.
			sudo systemctl enable linux-modules-cleanup.service >/dev/null 2>&1
			kver=$(uname -r)
			# The package ships the modules, not modprobe's index (pacman's depmod
			# hook makes that): without modules.dep, nothing loads.
			if [[ -d /usr/lib/modules/$kver/kernel ]]; then
				[[ -s /usr/lib/modules/$kver/modules.dep ]] || sudo depmod "$kver"
				return
			fi
			# Already lost (updated before the hook): back from the cached package.
			# (linux, linux-lts, linux-zen…: whichever package holds this kernel)
			for pkg in /var/cache/pacman/pkg/linux*-"${kver%%-*}"*.pkg.tar.zst; do
				[[ -e $pkg ]] || continue
				bsdtar -tf "$pkg" "usr/lib/modules/$kver/kernel" >/dev/null 2>&1 || continue
				sudo bsdtar -xpf "$pkg" -C / --exclude '*/vmlinuz' --exclude '*/pkgbase' "usr/lib/modules/$kver" \
					&& sudo depmod "$kver" && return 0
			done
			return 1 ;;
		fedora) return 0 ;;
		*) return 1 ;;
	esac
}
