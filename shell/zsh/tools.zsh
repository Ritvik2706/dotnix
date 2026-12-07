# Cached shell tool init — avoids subprocess forks on every startup.
# Each cache is rebuilt only when the tool binary is newer than the cached file.

_zsh_cache_dir="$HOME/.cache/zsh"
[[ -d "$_zsh_cache_dir" ]] || mkdir -p "$_zsh_cache_dir"

# fzf key bindings and completion
if command -v fzf &>/dev/null; then
  _fzf_cache="$_zsh_cache_dir/fzf-init.zsh"
  if [[ ! -f "$_fzf_cache" || "$commands[fzf]" -nt "$_fzf_cache" ]]; then
    fzf --zsh >| "$_fzf_cache"
  fi
  source "$_fzf_cache"
  unset _fzf_cache
fi

# zoxide (smart cd replacement)
if command -v zoxide &>/dev/null; then
  _zoxide_cache="$_zsh_cache_dir/zoxide-init.zsh"
  if [[ ! -f "$_zoxide_cache" || "$commands[zoxide]" -nt "$_zoxide_cache" ]]; then
    zoxide init zsh >| "$_zoxide_cache"
  fi
  source "$_zoxide_cache"
  unset _zoxide_cache
fi

unset _zsh_cache_dir

# ── fzf look + sources ────────────────────────────────────────────────────
# Glass, like the prompt: no background of its own (the frosted terminal shows
# through), the current row as the quiet chip, the accent on matches/pointer.
# Rebuilt by _dotnix_prompt_theme (plugins.zsh) whenever the wallpaper changes.
# Only colours and glyphs live here, so tmux popups that call fzf with their
# own size/border options aren't changed.
_dotnix_fzf_theme() {
  export FZF_DEFAULT_OPTS="--layout=reverse --info=inline-right --no-separator \
--pointer='❯' --marker='•' --gutter=' ' --prompt='❯ ' --scrollbar='│' --ellipsis='…' \
--color=bg:-1,bg+:${_p_quiet},gutter:-1,fg:7,fg+:15,hl:${_p_accent},hl+:${_p_accent} \
--color=pointer:${_p_accent},marker:${_p_accent},prompt:${_p_accent},query:15 \
--color=info:8,border:#3a4152,label:8,preview-border:#3a4152,spinner:${_p_accent},header:8 \
--bind=ctrl-d:half-page-down,ctrl-u:half-page-up,ctrl-/:toggle-preview"
}
_dotnix_fzf_theme

if command -v fd &>/dev/null; then
  export FZF_DEFAULT_COMMAND='fd --type f --hidden --follow --exclude .git'
  # Ctrl+T: files and folders under here; Alt+C: cd into a folder
  export FZF_CTRL_T_COMMAND='fd --hidden --follow --exclude .git'
  export FZF_ALT_C_COMMAND='fd --type d --hidden --follow --exclude .git'
fi
export FZF_CTRL_T_OPTS="--height=60% --border=rounded \
--preview='[[ -d {} ]] && eza -1 --color=always --icons=always {} || bat --color=always --style=numbers --line-range=:300 {}'"
export FZF_ALT_C_OPTS="--height=60% --border=rounded \
--preview='eza --tree --level=2 --color=always --icons=always {} | head -100'"
# Ctrl+R: ? shows the whole (wrapped) command, Ctrl+Y copies it
export FZF_CTRL_R_OPTS="--height=50% --border=rounded \
--preview='echo {2..}' --preview-window=down:3:hidden:wrap --bind='?:toggle-preview' \
--bind='ctrl-y:execute-silent(echo -n {2..} | wl-copy)+abort' --header='? full command · ^Y copy'"
