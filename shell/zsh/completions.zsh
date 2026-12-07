# Completion behaviour. Tab opens fzf-tab (plugins.zsh): fuzzy-filter the
# matches, preview them, Tab/Shift+Tab to multi-select, < > to switch group.

# Case-insensitive, then partial-word: `gi/co/dot<Tab>` → github/config/dotnix,
# `f-b` → foo-bar.
zstyle ':completion:*' matcher-list 'm:{a-z}={A-Za-z}' 'r:|[._-]=* r:|=*' 'l:|=* r:|=*'
zstyle ':completion:*' list-colors "${(s.:.)LS_COLORS}"   # coloured completions
zstyle ':completion:*' group-name ''                       # group matches by type
zstyle ':completion:*' squeeze-slashes true                # collapse // → /
zstyle ':completion:*' special-dirs false                  # never offer . and ..
zstyle ':completion:*' use-cache on                        # pacman/yay, etc.
zstyle ':completion:*' cache-path "${XDG_CACHE_HOME:-$HOME/.cache}/zsh/zcompcache"
zstyle ':completion:*' menu no                             # fzf-tab replaces the menu
zstyle ':completion:*:descriptions' format '[%d]'          # fzf-tab shows these as groups
zstyle ':completion:*:warnings'     format '%F{8}no matches%f'
zstyle ':completion:*:corrections'  format '%F{green}%d (errors: %e)%f'
zstyle ':completion:*:git-checkout:*' sort false           # keep git's own order

# Kill: your processes, with the command line
zstyle ':completion:*:*:kill:*:processes' list-colors '=(#b) #([0-9]#)*=0=01;31'
zstyle ':completion:*:kill:*' command 'ps -u $USER -o pid,%cpu,tty,cputime,cmd'

# SSH/SCP: don't leak hosts from known_hosts
zstyle ':completion:*:ssh:*'  hosts off
zstyle ':completion:*:scp:*'  hosts off

# ── fzf-tab ───────────────────────────────────────────────────────────────
zstyle ':fzf-tab:*' use-fzf-default-opts yes   # glass colours from FZF_DEFAULT_OPTS
zstyle ':fzf-tab:*' fzf-flags --height=45%
zstyle ':fzf-tab:*' switch-group '<' '>'
zstyle ':fzf-tab:*' fzf-bindings 'tab:toggle+down' 'shift-tab:toggle+up' 'ctrl-space:accept'
zstyle ':fzf-tab:*' continuous-trigger '/'      # accept a dir and keep completing into it
# Previews: folders as a listing, files with bat, processes with their command
zstyle ':fzf-tab:complete:(cd|z|__zoxide_z|pushd|eza|ls|ll|lt):*' fzf-preview \
  'eza -1 --color=always --icons=always --group-directories-first $realpath 2>/dev/null'
zstyle ':fzf-tab:complete:(nvim|vim|vi|bat|cat|less|cp|mv|rm):*' fzf-preview \
  '[[ -d $realpath ]] && eza -1 --color=always --icons=always $realpath || bat --color=always --style=numbers --line-range=:200 $realpath 2>/dev/null'
zstyle ':fzf-tab:complete:(kill|ps):argument-rest' fzf-preview \
  '[[ $group == "[process ID]" ]] && ps -p $word -o cmd= -ww'
zstyle ':fzf-tab:complete:(kill|ps):argument-rest' fzf-flags --preview-window=down:3:wrap
zstyle ':fzf-tab:complete:systemctl-*:*' fzf-preview 'SYSTEMD_COLORS=1 systemctl status $word'
zstyle ':fzf-tab:complete:git-(add|diff|restore):*' fzf-preview \
  'git diff --color=always -- $realpath 2>/dev/null | head -200'
zstyle ':fzf-tab:complete:git-(checkout|switch):*' fzf-preview \
  'git log --oneline --graph --color=always -20 $word 2>/dev/null'
zstyle ':fzf-tab:complete:(-parameter-|-brace-parameter-|export|unset):*' \
  fzf-preview 'echo ${(P)word}'
