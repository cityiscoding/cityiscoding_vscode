export LANG=C.UTF-8
export TERM="${TERM:-xterm-256color}"
export EDITOR=vi
alias ll='ls -la'
# \033]7 reports the cwd to the terminal (OSC 7)
PS1='\[\033]7;file://localhost${PWD}\007\]\[\033[1;32m\]3012\[\033[0m\]:\[\033[1;34m\]\w\[\033[0m\]\$ '
