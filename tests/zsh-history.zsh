#!/bin/zsh -f
emulate -R zsh
setopt errexit nounset pipefail
unsetopt bgnice
zmodload zsh/system
root=${0:A:h:h}
scrub=$root/shell/scrub-zsh-history
source "$root/shell/zsh-history-filter.zsh"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
unset HISTFILE
export HOME=$tmp ZDOTDIR=$tmp FILTER=$root/shell/zsh-history-filter.zsh
file=$tmp/history
fail() { print -ru2 -- "FAIL: $*"; exit 1 }

MATCH=original MBEGIN=4 MEND=7 REPLY=original
match=(one two) mbegin=(1 2) mend=(3 4)
for cmd in 'sk-12345678901234567890 arg' 'export X_TOKEN=fixture' \
           'tool --token  fixture' $'tool --password\tfixture' 'tool --api-key=fixture'; do
  status_code=0
  labrea_hist_filter "$cmd" || status_code=$?
  (( status_code == 2 )) || fail "hook missed a fixture"
  [[ $MATCH == original && $MBEGIN == 4 && $MEND == 7 && $REPLY == original &&
     ${(j:,:)match} == one,two && ${(j:,:)mbegin} == 1,2 && ${(j:,:)mend} == 3,4 ]] ||
    fail "hook modified caller variables"
  print -r -- "$cmd" >> "$file"
done
labrea_hist_filter 'echo safe' || fail "hook rejected safe command"
print -r -- 'echo safe' >> "$file"
cp "$file" "$tmp/before"
preview=$("$scrub" -n "$file" 2>&1)
[[ $preview == *'would remove 5 entries'* && $preview == *token* &&
   $preview != *sk-* && $preview != *fixture* && $preview != *tool* ]] ||
  fail "unexpected dry-run output"
cmp -s "$file" "$tmp/before" || fail "dry run changed history"

zsystem flock -f fd "$file"
if "$scrub" "$file" > "$tmp/out" 2>&1; then fail "ignored fcntl lock"; fi
zsystem flock -u $fd
cmp -s "$file" "$tmp/before" || fail "changed locked file"
[[ ! -e $file.LOCK ]] || fail "left link lock behind"

# Pause after the last read, just before rename, while a real zsh appends.
cat > "$tmp/mv" <<'WRAPPER'
#!/bin/zsh -f
[[ -e $HOME/history.LOCK ]] || exit 1
touch "$HOME/ready"
for i in {1..500}; do
  [[ -e $HOME/resume ]] && exec /bin/mv "$@"
  sleep 0.01
done
exit 1
WRAPPER
chmod +x "$tmp/mv"
wait_for_file() {
  for i in {1..500}; do
    [[ -e $1 ]] && return 0
    sleep 0.01
  done
  fail "timed out waiting for ${1:t}"
}
for mode in HIST_FCNTL_LOCK NO_HIST_FCNTL_LOCK; do
  cp "$tmp/before" "$file"
  rm -f "$tmp/ready" "$tmp/resume" "$tmp/started"
  PATH="$tmp:$PATH" "$scrub" "$file" > "$tmp/out" &
  scrub_pid=$!
  wait_for_file "$tmp/ready"
  MODE=$mode /bin/zsh -dfi > "$tmp/log" 2>&1 <<'SHELL' &
source "$FILTER"
HISTSIZE=100 SAVEHIST=100
setopt "$MODE"
HISTFILE=$HOME/history; touch "$HOME/started"
: --token  fixture
echo concurrent
fc -AI
exit
SHELL
  writer_pid=$!
  wait_for_file "$tmp/started"
  sleep 0.2
  cmp -s "$file" "$tmp/before" || fail "$mode writer bypassed lock"
  touch "$tmp/resume"
  wait $scrub_pid || fail "scrub failed under $mode"
  wait $writer_pid || fail "writer failed under $mode"
  result=$(<"$file")
  [[ $result == $'echo safe\n'*$'\necho concurrent\nfc -AI' &&
     $result != *fixture* && $result != *sk-* ]] ||
    fail "unexpected final history under $mode"
done
print 'zsh history checks passed'
