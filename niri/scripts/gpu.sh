#!/usr/bin/env bash
# gpu.sh — which GPU niri renders with.
#
# The laptop panel is on the Intel iGPU; the HDMI port (and the USB-C/DP ones)
# are on the NVIDIA dGPU. niri renders on the iGPU by default, so everything
# shown on a TV or projector is drawn on Intel and copied across to NVIDIA
# every frame, which can stutter on a big screen (niri's FAQ). Rendering on
# NVIDIA instead costs battery (the dGPU never sleeps), so: NVIDIA while a
# screen is plugged in, Intel otherwise.
#
# Trust is earned: niri only picks NVIDIA by itself once it has run on it
# fine before (OK, set by niri-launch.sh after 20 s up on NVIDIA). Until then
# NVIDIA is a deliberate choice on the Displays page. `rescue` (the blind
# Mod+Ctrl+Shift+O, for a black screen) goes back to Intel and takes the
# trust away again.
#
# niri reads its render GPU only when it starts (debug render-drm-device, in
# ../gpu.kdl, which this writes), so a change means restarting niri. The
# island's Displays page does that through `restart` (your windows come back,
# as after a compositor switch; no lock screen).
#
#   gpu.sh pick              niri-launch.sh, before niri starts: write gpu.kdl
#                            (a choice left by `restart` wins once; otherwise
#                            NVIDIA if a screen is connected to it)
#   gpu.sh set intel|nvidia  write gpu.kdl for the next start
#   gpu.sh now               what the running niri renders on: intel | nvidia
#   gpu.sh restart [GPU]     restart niri now, on GPU (default: pick again)
#   gpu.sh ok                niri-launch.sh: the running niri is fine on NVIDIA
#   gpu.sh rescue            back to Intel now, and no more NVIDIA by itself
#
# Safety: niri-launch.sh puts Intel back and tries again if niri dies while
# starting on NVIDIA, and before it falls back to stock niri.
set -uo pipefail

HERE=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
KDL=$HERE/../gpu.kdl
RUN=${XDG_RUNTIME_DIR:-/run/user/$UID}
NOW=$RUN/niri-gpu            # what the running niri was started with
WANT=$RUN/niri-gpu-want      # a one-off choice for the next start (restart)
OK=${XDG_STATE_HOME:-$HOME/.local/state}/niri-gpu/nvidia-ok
NV_PCI=0000:01:00.0
NV_RENDER=/dev/dri/by-path/pci-$NV_PCI-render   # stable, unlike renderD128/129

log() { systemd-cat -t niri-gpu -p info echo "$*" 2>/dev/null || true; }

# A screen on one of the dGPU's own ports (not its eDP: that is the MUX path to the panel).
screen_on_nvidia() {
	local s
	for s in /sys/bus/pci/devices/$NV_PCI/drm/card*/card*-{HDMI,DP}-*/status; do
		[[ -r $s && $(<"$s") == connected ]] && return 0
	done
	return 1
}

write() { # write intel|nvidia
	local tmp=$KDL.tmp
	{
		echo "// Written by niri/scripts/gpu.sh (at niri start, and by the island's Displays"
		echo "// page). Don't edit: which GPU niri renders with. Read only when niri starts."
		if [[ $1 == nvidia && -e $NV_RENDER ]]; then
			echo "debug {"
			echo "    render-drm-device \"$NV_RENDER\""
			echo "}"
			# lumen keeps off NVIDIA on a hybrid laptop (so the dGPU can sleep), but
			# when niri renders there, an island drawn on Intel is imported across
			# GPUs every frame and shows black/gray on the panel (a screenshot,
			# rendered differently, still looks right). Draw it where niri draws.
			echo "environment {"
			echo "    LUMEN_GPU \"high\""
			echo "}"
		else
			echo "// intel: niri's default (the iGPU that drives the laptop panel)"
		fi
	} >"$tmp" && mv "$tmp" "$KDL"
	# Don't touch a file that says the same: niri would reload its config for nothing.
}

current_kdl() { grep -q render-drm-device "$KDL" 2>/dev/null && echo nvidia || echo intel; }

set_gpu() {
	[[ $(current_kdl) == "$1" && -e $KDL ]] || write "$1"
}

case ${1:-} in
	pick)
		if [[ -n ${NIRI_GPU_FORCE:-} ]]; then gpu=$NIRI_GPU_FORCE
		elif [[ -f $WANT ]] && (($(date +%s) - $(stat -c %Y "$WANT") < 120)); then gpu=$(<"$WANT")
		elif [[ -f $OK ]] && screen_on_nvidia; then gpu=nvidia
		else gpu=intel
		fi
		rm -f "$WANT"
		[[ $gpu == nvidia && ! -e $NV_RENDER ]] && gpu=intel
		set_gpu "$gpu"
		echo "$gpu" >"$NOW"
		log "niri renders on $gpu"
		echo "$gpu"
		;;
	set)
		[[ ${2:-} == intel || ${2:-} == nvidia ]] || { echo "set intel|nvidia" >&2; exit 2; }
		set_gpu "$2"
		;;
	ok)
		[[ $(cat "$NOW" 2>/dev/null) == nvidia ]] && mkdir -p "${OK%/*}" && touch "$OK" && log "NVIDIA proven: picked by itself from now on"
		;;
	rescue)
		rm -f "$OK"
		log "rescue: back to Intel, NVIDIA only by choice again"
		exec "${BASH_SOURCE[0]}" restart intel
		;;
	now)
		cat "$NOW" 2>/dev/null || echo intel
		;;
	restart)
		to=${2:-}
		[[ -z $to || $to == intel || $to == nvidia ]] || { echo "restart [intel|nvidia]" >&2; exit 2; }
		pidof -q hyprlock && { echo "the screen is locked" >&2; exit 1; }
		pgrep -u "$UID" -f 'dotnix/system/lumen-session' >/dev/null || { echo "not running under lumen-session: nothing would start niri again" >&2; exit 2; }
		[[ -n $to ]] && echo "$to" >"$WANT"
		log "restarting niri to change GPU${to:+ to $to}"
		# What compositor switches do (lumen/shells/island/scripts/switch-wm.sh): save
		# the windows, ask lumen-session to start niri again, quit.
		"$HOME/.config/lumen/shells/island/scripts/restore-apps.sh" save
		printf 'niri\n' >"$RUN/lumen-switch"
		niri msg action quit --skip-confirmation
		;;
	*)
		sed -n '2,/^set -uo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//' >&2
		exit 2
		;;
esac
