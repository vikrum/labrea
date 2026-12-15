# Keep secrets out of the zsh history file.
#
# Source from ~/.zshrc:
#   source /path/to/labrea/shell/zsh-history-filter.zsh
#
# A command that looks like it holds a secret stays in the current session's
# history (up-arrow still works) but is never written to $HISTFILE.
# scrub-zsh-history uses the same rules to clean entries already in the file.

# labrea_hist_secret_rule <command>
# Returns 0 and sets REPLY to the matching rule's name if <command> looks like
# it contains a secret; returns 1 otherwise.
labrea_hist_secret_rule() {
  emulate -L zsh
  # =~ writes both the matched text and its offsets in the caller's shell.
  local MATCH MBEGIN MEND
  local -a match mbegin mend
  local line=$1 upper=${(U)1}

  # NAME=value where NAME looks like a secret: `export X=…`, inline `X=… cmd`.
  local assign_re='(^|[^A-Z0-9_])[A-Z0-9_]*(SECRET|TOKEN|PASSW(OR)?D|KEY|CREDENTIALS?)[A-Z0-9_]*=[^[:space:]]'
  # Secret-carrying flags and auth headers.
  local flag_re='(--?(PASSWORD|PASSWD|TOKEN|SECRET|API-?KEY)(=|[[:space:]]+)[^[:space:]]|AUTHORIZATION:[[:space:]]*(BEARER|BASIC|TOKEN)[[:space:]]+)'
  # Well-known token formats, matched case-sensitively.
  local token_re='(sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|AKIA[0-9A-Z]{16}|xox[abprs]-[A-Za-z0-9-]{10,}|glpat-[A-Za-z0-9_-]{20,}|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.)'

  if   [[ $upper =~ $assign_re ]]; then REPLY=assignment
  elif [[ $upper =~ $flag_re   ]]; then REPLY=flag
  elif [[ $line  =~ $token_re  ]]; then REPLY=token
  else return 1
  fi
  return 0
}

# zshaddhistory hook: 2 keeps the line in memory but out of $HISTFILE.
labrea_hist_filter() {
  local REPLY
  labrea_hist_secret_rule "${1%$'\n'}" && return 2
  return 0
}

if [[ -o interactive ]]; then
  setopt HIST_IGNORE_SPACE   # a leading space always keeps a command out of history
  autoload -Uz add-zsh-hook
  add-zsh-hook zshaddhistory labrea_hist_filter
fi
