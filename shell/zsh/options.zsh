# Shell behaviour

setopt AUTO_CD              # type a directory name to cd into it (.., ~/x, …)
setopt AUTO_PUSHD           # every cd pushes the old dir: `cd -<Tab>` lists them
setopt PUSHD_IGNORE_DUPS
setopt PUSHD_SILENT
setopt INTERACTIVE_COMMENTS # allow `# notes` on the command line
setopt NO_BEEP
setopt NO_FLOW_CONTROL      # Ctrl+S / Ctrl+Q no longer freeze the terminal
setopt COMPLETE_IN_WORD     # complete from the cursor, not just the end
setopt ALWAYS_TO_END

# Word motions and Ctrl+W stop at / . - _ = so they take one path component
# or one flag segment at a time (default WORDCHARS treats a whole path as one).
WORDCHARS='*?[]~&;!#$%^(){}<>'
