#!/usr/bin/env bash
# howdy.sh — face unlock on Fedora: howdy from COPR starfish/howdy-beta (the
# maintained continuation of principis/howdy-beta, which only has builds for
# older Pythons), with its Python deps (dlib, pyv4l2, keyboard) from the same
# COPR; then your face models, camera and IR emitter config from Arch.
#
#   howdy.sh              = install
#   howdy.sh install      switch the COPR, dnf install howdy, restore Arch's
#                         face unlock, lock-setup, status
#   howdy.sh status       installed? imports load? models, camera, IR emitter
#
# If a new Fedora's Python outruns the COPR, dnf can't resolve howdy: check
# https://copr.fedorainfracloud.org/coprs/starfish/howdy-beta/ for new builds.
set -uo pipefail

DOTNIX=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)
. "$DOTNIX/system/distro.sh"
COPR=starfish/howdy-beta
OLD_COPRS=(principis/howdy-beta)
# what has to be there (howdy-gtk is left out: compare.py would pop its window
# up over the lock screen)
PKGS=(howdy howdy-data python3-dlib python3-pyv4l2 python3-keyboard)
M=$HOME/arch-migration/root

B=$'\033[1m' G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' N=$'\033[0m'
say()  { printf '\n%s▶ %s%s\n' "$B" "$*" "$N"; }
ok()   { printf '  %s✓%s %s\n' "$G" "$N" "$*"; }
warn() { printf '  %s!%s %s\n' "$Y" "$N" "$*"; }
bad()  { printf '  %s✗%s %s\n' "$R" "$N" "$*"; }
die()  { bad "$*"; exit 1; }

restore_arch() {
	say "your face unlock from Arch"
	howdy_paths || true
	if ! [[ -d $HOME/arch-migration ]] || ! sudo test -d "$M"; then
		warn "no ~/arch-migration/root — enroll your face: sudo howdy add (a few times, different light)"
		return 0
	fi
	if sudo test -d "$M/etc/howdy/models"; then
		sudo mkdir -p "$HOWDY_MODELS" && sudo cp -a "$M/etc/howdy/models/." "$HOWDY_MODELS/" \
			&& ok "face models → $HOWDY_MODELS ($(sudo ls "$HOWDY_MODELS" | tr '\n' ' '))"
	else warn "Arch had no face models — enroll: sudo howdy add"; fi
	local dev
	dev=$(sudo sed -nE 's/^[[:space:]]*device_path[[:space:]]*=[[:space:]]*(.*)/\1/p' "$M/etc/howdy/config.ini" 2>/dev/null | head -1)
	# /dev/videoN depends on probe order: use its stable /dev/v4l/by-path name
	if [[ $dev == /dev/video[0-9]* ]]; then
		local l
		for l in /dev/v4l/by-path/*-usb-*; do
			[[ $l != *usbv2* && $(readlink -f "$l") == "$dev" ]] && { dev=$l; break; }
		done
	fi
	if [[ -n $dev && $dev != none ]]; then
		sudo sed -i -E "s|^[[:space:]]*#?[[:space:]]*device_path[[:space:]]*=.*|device_path = $dev|" "$HOWDY_CONF"
		[[ -e $dev ]] && ok "camera: $dev" || warn "camera $dev (Arch's) isn't there — pick one: ls /dev/v4l/by-path/; sudo howdy config"
	else warn "Arch's config had no camera — set device_path: sudo howdy config"; fi
	if sudo test -d "$M/etc/linux-enable-ir-emitter"; then
		sudo cp -a "$M/etc/linux-enable-ir-emitter" /etc/ && ok "IR emitter config"
	fi
	if command -v linux-enable-ir-emitter >/dev/null; then
		sudo systemctl enable --now linux-enable-ir-emitter.service >/dev/null 2>&1 \
			&& ok "IR emitter service on" || warn "IR emitter service didn't start: journalctl -u linux-enable-ir-emitter"
	fi
}

cmd_install() {
	[[ $EUID -ne 0 ]] || die "run as yourself, not root — it uses sudo"
	sudo -v || exit 1
	say "howdy from COPR $COPR"
	local c
	for c in "${OLD_COPRS[@]}"; do
		dnf copr list 2>/dev/null | grep "$c" >/dev/null && sudo dnf copr disable -y "$c" >/dev/null 2>&1 && ok "COPR $c off (stale)"
	done
	sudo dnf copr enable -y "$COPR" >/dev/null 2>&1 && ok "COPR $COPR on" || die "couldn't enable COPR $COPR"
	sudo dnf install -y howdy || die "dnf couldn't install howdy from $COPR"
	ok "installed: $(rpm -q howdy)"
	restore_arch
	say "lock-setup (howdy's settings for the lock screen)"
	"$DOTNIX/system/lock-setup.sh" || warn "lock-setup.sh failed — re-run it: system/lock-setup.sh"
	cmd_status
}

cmd_status() {
	say "howdy on $DISTRO"
	local p n=0 v
	for p in "${PKGS[@]}"; do
		v=$(rpm -q "$p" 2>/dev/null) && ok "$v" || { bad "$p not installed — howdy.sh install"; n=$((n + 1)); }
	done
	if v=$(python3 -c 'import dlib, cv2, numpy, pyv4l2, keyboard; print(dlib.__version__, "· opencv", cv2.__version__, "· AVX" if getattr(dlib, "USE_AVX_INSTRUCTIONS", False) else "· no AVX")' 2>&1); then
		ok "Python $(python3 -c 'import sys; print(*sys.version_info[:2], sep=".")') imports: dlib $v"
	else bad "imports fail: ${v##*$'\n'}"; n=$((n + 1)); fi
	if howdy_paths; then ok "compare.py: $HOWDY_COMPARE"; else bad "compare.py not found (system/distro.sh howdy_paths)"; n=$((n + 1)); fi
	local d
	for d in /usr/share/howdy/dlib-data/{dlib_face_recognition_resnet_model_v1,mmod_human_face_detector,shape_predictor_5_face_landmarks}.dat; do
		[[ -s $d ]] || { bad "missing $d"; n=$((n + 1)); }
	done
	if [[ -s $HOWDY_MODELS/$USER.dat ]] || sudo -n test -s "$HOWDY_MODELS/$USER.dat" 2>/dev/null; then
		ok "face model for $USER"
	else warn "no face model for $USER found (enroll: sudo howdy add)"; fi
	d=$(sed -nE 's/^[[:space:]]*device_path[[:space:]]*=[[:space:]]*(.*)/\1/p' "$HOWDY_CONF" 2>/dev/null | head -1)
	[[ -n $d && -e $d ]] && ok "camera: $d" || warn "camera: '${d:-unset}' — set device_path (sudo howdy config)"
	if command -v linux-enable-ir-emitter >/dev/null; then
		systemctl is-enabled --quiet linux-enable-ir-emitter.service && ok "IR emitter service enabled" \
			|| warn "IR emitter service off: sudo systemctl enable --now linux-enable-ir-emitter"
	fi
	((n == 0)) && printf '\n  face unlock ready — lock the screen and look at the camera\n' \
		|| printf '\n  %d problem(s)\n' "$n"
	return $((n > 0))
}

case ${1:-install} in
	install) cmd_install ;;
	status)  cmd_status ;;
	-h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//' ;;
	*) echo "unknown: $1 (--help)"; exit 2 ;;
esac
