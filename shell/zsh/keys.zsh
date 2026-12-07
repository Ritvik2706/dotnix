# Line-editing keys on top of vi mode. zsh-vi-mode resets every binding when it
# loads (turbo, just after the first prompt), so _dotnix_keys runs twice: now,
# for the first prompt, and again from zvm_after_init (plugins.zsh).

autoload -Uz edit-command-line && zle -N edit-command-line

# Ctrl+Z on an empty line brings the last suspended job back (nvim ⇄ shell
# with one key); with text on the line it parks the line instead, like ^Q.
_dotnix_fg() {
  if [[ -z $BUFFER ]]; then
    BUFFER=' fg' && zle accept-line   # leading space keeps it out of history
  else
    zle push-input
  fi
}
zle -N _dotnix_fg

# Insert the last word of the previous command; repeat to walk further back
# (Alt+. like bash/emacs).
autoload -Uz smart-insert-last-word && zle -N insert-last-word smart-insert-last-word

_dotnix_keys() {
  local m
  for m in viins vicmd; do
    # Home/End/Delete/Ctrl+arrows as ghostty sends them AND as tmux re-sends
    # them (tmux-256color uses \e[1~ / \e[4~ for Home/End; unbound, the Esc
    # dropped into normal mode and the ~ flipped a letter's case).
    bindkey -M $m '^[[H'    beginning-of-line
    bindkey -M $m '^[[1~'   beginning-of-line
    bindkey -M $m '^[OH'    beginning-of-line
    bindkey -M $m '^[[F'    end-of-line
    bindkey -M $m '^[[4~'   end-of-line
    bindkey -M $m '^[OF'    end-of-line
    bindkey -M $m '^[[3~'   delete-char
    bindkey -M $m '^[[1;5C' forward-word
    bindkey -M $m '^[[1;5D' backward-word
    bindkey -M $m '^[[3;5~' kill-word            # Ctrl+Delete
  done

  # Backspace/Ctrl+W delete freely in insert mode. The vi defaults stop at the
  # point insert mode began, so you couldn't backspace over a paste. Ctrl+W
  # (and Ctrl+Backspace, which ghostty sends as ^W) stops at / . - _ so it
  # eats one path component at a time (see WORDCHARS in options.zsh).
  bindkey -M viins '^?' backward-delete-char
  bindkey -M viins '^H' backward-delete-char
  bindkey -M viins '^W' backward-kill-word
  bindkey -M viins '^[^?' backward-kill-word     # Alt+Backspace

  # Emacs habits that are free in insert mode (Ctrl+A is the tmux prefix)
  bindkey -M viins '^E'  end-of-line
  bindkey -M viins '^U'  backward-kill-line
  bindkey -M viins '^K'  kill-line
  bindkey -M viins '^[.' insert-last-word
  bindkey -M viins '^Z'  _dotnix_fg
  bindkey -M vicmd '^Z'  _dotnix_fg
  bindkey -M viins '^X^E' edit-command-line      # normal mode: vv

  # Autosuggestions: Right/End/^E take the whole grey suggestion (plugin
  # defaults); Ctrl+Space too, and Ctrl+→ / Alt+L take one word of it.
  bindkey -M viins '^@'  autosuggest-accept  # Ctrl+Space
  bindkey -M viins '^[l' forward-word

  # Up/Down (and k/j in normal mode) search history for what's typed so far.
  # Only once the plugin defines them: binding a not-yet-existing widget makes
  # fast-syntax-highlighting warn "unhandled ZLE widget" when it loads.
  (( $+widgets[history-substring-search-up] )) || return 0
  bindkey -M viins '^[[A' history-substring-search-up
  bindkey -M viins '^[[B' history-substring-search-down
  bindkey -M viins '^[OA' history-substring-search-up
  bindkey -M viins '^[OB' history-substring-search-down
  bindkey -M vicmd 'k'    history-substring-search-up
  bindkey -M vicmd 'j'    history-substring-search-down
} 2>/dev/null   # the plugin widgets don't exist yet on the first run

_dotnix_keys
