# ai-suggest.zsh
#
# On-device command suggestions for zsh. When a command fails, Apple's
# on-device foundation model (the `fm` CLI that ships with macOS) says what
# went wrong and proposes one command. The command appears as dimmed ghost
# text at the next prompt; Tab accepts it into the edit buffer for review.
# Nothing is ever run for you, and nothing leaves the machine.
#
# Install: source this file from ~/.zshrc, after oh-my-zsh or any other
# framework. See README.md for configuration.

[[ -n $ZSH_VERSION && -o interactive ]] || return 0

# ---------------------------------------------------------------------------
# Configuration. Set any of these before or after sourcing this file.
# ---------------------------------------------------------------------------

: ${AI_SUGGEST_ENABLED:=1}        # 1 = suggest after failed commands
: ${AI_SUGGEST_ON_SUCCESS:=0}     # 1 = also suggest a next step after successes
: ${AI_SUGGEST_TIMEOUT:=8}        # seconds before a model call is abandoned
: ${AI_SUGGEST_MAX_LINES:=20}     # lines of command output sent to the model
: ${AI_SUGGEST_STYLE:=inline}     # inline (ghost text), lines (printed above), both
: ${AI_SUGGEST_ACCEPT_KEYS:='^I ^[[C ^[OC'}  # keys that accept ghost text: Tab, right arrow
: ${AI_SUGGEST_GHOST_HIGHLIGHT:=fg=8}  # how ghost text is drawn
: ${AI_SUGGEST_KEY:=^G}           # key that inserts the last suggested command
: ${AI_SUGGEST_IGNORE_CODES:=130 146 148}   # Ctrl-C, Ctrl-Z (macOS), Ctrl-Z (Linux)
: ${AI_SUGGEST_IGNORE:=grep egrep fgrep zgrep rg ag ack diff colordiff cmp test [ [[ (( false pgrep which whence type fzf}
: ${AI_SUGGEST_FM:=/usr/bin/fm}   # Apple's Foundation Models CLI
: ${AI_SUGGEST_DEBUG_LOG:=}       # file to append one line per request to

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

zmodload zsh/datetime zsh/system 2>/dev/null

typeset -g _ai_suggest_cmd=        # command recorded by preexec (as typed)
typeset -g _ai_suggest_cmd_exp=    # same command with aliases expanded
typeset -g _ai_suggest_start=      # when it started
typeset -g _ai_suggest_fd=         # read end of the in-flight request
typeset -g _ai_suggest_pid=        # worker process of the in-flight request
typeset -g _ai_suggest_req=        # "mode status command" of that request
typeset -g _ai_suggest_req_cmd=    # command the in-flight request is about
typeset -g _ai_suggest_t0=         # when that request was launched
typeset -g _ai_suggest_last_cmd=   # suggested command the keybinding inserts
typeset -g _ai_suggest_last_why=
typeset -g _ai_suggest_last_ms=
typeset -g _ai_suggest_ghost=      # command shown as ghost text on this line
typeset -gi _ai_suggest_ghost_on=0 # 1 while POSTDISPLAY holds our ghost text
typeset -gA _ai_suggest_accept_widgets  # accept key -> widget it had before

typeset -g _ai_suggest_schema='{"type":"object","properties":{"explanation":{"type":"string","description":"One short sentence, under 15 words"},"command":{"type":"string","description":"One shell command, or none"}},"required":["explanation","command"],"x-order":["explanation","command"],"additionalProperties":false,"title":"Suggestion"}'

# Flatten the reply to "explanation<TAB>command". Control and format
# characters are removed so model output can never emit terminal escapes.
typeset -g _ai_suggest_jq='select(type == "object") | [.explanation, .command] | select(all(.[]; type == "string")) | map(gsub("[\\p{Cc}\\p{Cf}]+"; " ") | gsub("^\\s+|\\s+$"; "")) | join("\t")'

typeset -g _ai_suggest_instr_fail='You help a developer at a zsh prompt on macOS. A command just failed. Work out the most likely cause from the command, exit code and output, then reply with:
- explanation: one short sentence, under 15 words, saying what went wrong.
- command: the single command the developer most likely meant to run, or the one command that fixes or diagnoses the problem.
Rules:
- Exit code 127 or "command not found" almost always means a typo in the command name. Fix the spelling and keep the rest: "gti status" becomes "git status", "dokcer ps" becomes "docker ps".
- Misspelled subcommands, branch names and directory names are typos too: "git checkout mian" becomes "git checkout main".
- If the output itself proposes a command, use that command.
- Keep the developer'\''s own arguments, file names and branch names. Never invent paths.
- "No such file or directory": suggest ls of the directory it should be in. Never create the file.
- Exit code 126 or "permission denied: ./script": the script is not executable, suggest chmod +x on it.
- Any other "Permission denied": suggest the same command with sudo in front.
- "address already in use": suggest lsof -i :PORT.
- Never suggest a destructive command such as rm -rf, git reset --hard or a force push.
- Never repeat the failed command unchanged. If no single command would help, set command to "none".'

typeset -g _ai_suggest_instr_next='You help a developer at a zsh prompt on macOS. A command just succeeded. Predict the one command they are most likely to run next, then reply with:
- explanation: one short reason, under 12 words. Do not mention "the developer".
- command: that single command. One command only, never chained with && or ;.
Rules:
- Base the prediction on the command that just ran. Recent commands are background only.
- Usual flows: after git add, git commit. After git commit, git push. After git clone, cd into the new directory. After mkdir, cd into the new directory. After creating a branch, nothing. After an install, the project'\''s build, test or dev command.
- Keep the developer'\''s own file, directory and branch names. Never invent paths.
- If the output itself proposes a command, use that command.
- Never suggest a destructive command such as rm -rf, git reset --hard or a force push.
- Commands that only look around, such as ls, cat, pwd, git status, git log or git diff, have no obvious next step: set command to "none". Also use "none" whenever you are unsure.'

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_ai_suggest_true() { [[ ${1:l} == (1|on|yes|true) ]] }

_ai_suggest_log() {
  [[ -n $AI_SUGGEST_DEBUG_LOG ]] || return 0
  local stamp='%D{%H:%M:%S}'
  print -r -- "${(%)stamp} $*" >>| $AI_SUGGEST_DEBUG_LOG
} 2>/dev/null

# Expand PS1 to plain text in REPLY, honouring the user's prompt options.
_ai_suggest_prompt_text() {
  local -a opts
  [[ -o prompt_subst ]] && opts+=(prompt_subst)
  [[ -o prompt_bang ]] && opts+=(prompt_bang)
  [[ -o prompt_percent ]] || opts+=(no_prompt_percent)
  emulate -L zsh
  setopt extended_glob $opts
  local p=${(%%)PS1}
  p=${p//$'\e]'[^$'\a']#$'\a'/}             # OSC sequences
  p=${p//$'\e'\[[0-9;?]#[[:alpha:]]/}       # CSI sequences
  REPLY=$p
}

# Number of terminal lines the prompt occupies, in REPLY.
_ai_suggest_prompt_height() {
  _ai_suggest_prompt_text
  emulate -L zsh
  local line
  local -i n=0 w cols=${COLUMNS:-80}
  for line in "${(@f)REPLY}"; do
    w=${(m)#line}
    (( n += w > cols ? (w + cols - 1) / cols : 1 ))
  done
  REPLY=$(( n > 0 ? n : 1 ))
}

# True if a command is on the ignore list. Looks at the first command and at
# the last one in a pipeline or list, since either can set the exit status.
_ai_suggest_ignored() {
  emulate -L zsh
  setopt extended_glob
  local -a words heads ignore
  words=(${(z)1})
  ignore=(${=AI_SUGGEST_IGNORE})
  local w
  local -i expect=1
  for w in $words; do
    case $w in
      ('|'|'||'|'&&'|';'|'|&'|'&'|'&|'|'&!') expect=1 ;;
      (*)
        (( expect )) || continue
        case $w in
          (sudo|command|builtin|exec|noglob|nocorrect|time|env|nice|nohup|-*|[[:alpha:]_][[:alnum:]_]#=*) ;;
          ('(('*) heads+=('(('); expect=0 ;;
          (*) heads+=(${w:t}); expect=0 ;;
        esac ;;
    esac
  done
  (( $#heads )) || return 1
  (( ${ignore[(Ie)${heads[1]}]} || ${ignore[(Ie)${heads[-1]}]} ))
}

# Print the tail of the last command's output, read from the Rex pane this
# shell runs in. Prints nothing outside Rex. Local Rex servers only.
_ai_suggest_output() {
  emulate -L zsh
  setopt extended_glob
  local cmd=$1 max=$AI_SUGGEST_MAX_LINES
  [[ $max == <-> ]] || max=20
  (( max > 0 )) || return 0
  [[ -n $REX_BLOCK && ${REX_SERVER:-unix:} == unix:* ]] || return 0
  (( $+commands[rex] )) || return 0

  local -a lines
  lines=("${(@f)$(command rex --autostart=false --timeout 2s capture -b $REX_BLOCK --trim --unwrap 2>/dev/null </dev/null | command tail -n 400)}")
  while (( $#lines )) && [[ -z ${lines[-1]//[[:space:]]/} ]]; do lines[-1]=(); done
  (( $#lines )) || return 0

  # The new prompt may already be on screen below the output. Drop it.
  local -a plines
  local -i i
  plines=("${(@f)2}")
  for (( i = $#plines; i >= 1 && $#lines; i-- )); do
    [[ ${lines[-1]%%[[:space:]]#} == "${plines[i]%%[[:space:]]#}" ]] || break
    lines[-1]=()
  done

  # Keep what follows the line the command was typed on. If that line is not
  # in view (long output, or the command cleared the screen), keep the tail.
  local first=${${cmd%%$'\n'*}%%[[:space:]]#}
  if [[ -n $first ]]; then
    for (( i = $#lines; i >= 1; i-- )); do
      if [[ ${lines[i]%%[[:space:]]#} == *"$first" ]]; then
        if (( i < $#lines )); then lines=("${(@)lines[i+1,-1]}"); else lines=(); fi
        break
      fi
    done
  fi
  (( $#lines )) || return 0
  (( $#lines > max )) && lines=("${(@)lines[-max,-1]}")

  local out= line
  for line in "${(@)lines}"; do out+=${line[1,240]}$'\n'; done
  (( $#out > 1600 )) && out=${out[-1600,-1]}
  print -rn -- "$out"
}

# ---------------------------------------------------------------------------
# Worker. Runs in a background subshell. Writes its process ID on the first
# line so the shell can cancel it, then gathers context, asks the model, and
# writes "explanation<TAB>command" on the second line. On any failure the
# second line is simply missing.
# ---------------------------------------------------------------------------

_ai_suggest_worker() {
  _ai_suggest_prompt_text          # before emulate, so prompt options apply
  local prompt_text=$REPLY
  emulate -L zsh
  local mode=$1 st=$2 cmd=$3 secs=$4 fmpid= wdpid=
  trap 'kill $fmpid $wdpid 2>/dev/null; exit 0' TERM INT HUP
  print -r -- ${sysparams[pid]}
  local jq=${commands[jq]:-/usr/bin/jq}
  [[ -x $AI_SUGGEST_FM && -x $jq ]] || return 0

  local timeout=$AI_SUGGEST_TIMEOUT
  [[ $timeout == <->(|.<->) ]] && (( timeout > 0 )) || timeout=8

  local branch out prompt instr
  branch=$(command git symbolic-ref --quiet --short HEAD 2>/dev/null </dev/null)
  out=$(_ai_suggest_output "$cmd" "$prompt_text")

  prompt="Command: ${cmd[1,400]}"$'\n'
  if [[ $mode == fail ]]; then
    instr=$_ai_suggest_instr_fail
    prompt+="Exit code: $st"$'\n'
  else
    instr=$_ai_suggest_instr_next
  fi
  prompt+="Directory: $PWD"$'\n'
  [[ -n $branch ]] && prompt+="Git branch: $branch"$'\n'
  if [[ $mode == next ]]; then
    local recent=$(fc -ln -6 -2 2>/dev/null)
    [[ -n $recent ]] && prompt+="Recent commands, oldest first:"$'\n'"${recent[1,600]}"$'\n'
  fi
  [[ -n $out ]] && prompt+="Output:"$'\n'"$out"

  # --model system pins the on-device model, whatever ~/.fm/config.json says.
  "$AI_SUGGEST_FM" respond --model system --no-stream --greedy \
    --instructions "$instr" --schema "$_ai_suggest_schema" \
    <<< "$prompt" 2>/dev/null > >("$jq" -r "$_ai_suggest_jq" 2>/dev/null) &
  fmpid=$!

  # Watchdog: stop the model call when the timeout passes.
  {
    if zmodload zsh/zselect 2>/dev/null; then
      local -i cs=$(( timeout * 100 ))
      zselect -t $cs
    else
      command sleep $timeout
    fi
    kill $fmpid
  } >/dev/null 2>&1 &
  wdpid=$!
  wait $fmpid 2>/dev/null
  kill $wdpid 2>/dev/null
  return 0
}

# ---------------------------------------------------------------------------
# Hooks
# ---------------------------------------------------------------------------

# Drop the in-flight request, if any.
_ai_suggest_cancel() {
  if [[ -n $_ai_suggest_fd ]]; then
    zle -F $_ai_suggest_fd 2>/dev/null
    exec {_ai_suggest_fd}<&-
    [[ -n $_ai_suggest_pid ]] && kill $_ai_suggest_pid 2>/dev/null
    _ai_suggest_log "dropped (another command ran) | $_ai_suggest_req"
  fi
  _ai_suggest_fd= _ai_suggest_pid= _ai_suggest_req= _ai_suggest_req_cmd=
}

_ai_suggest_preexec() {
  _ai_suggest_cancel
  _ai_suggest_trap_off
  _ai_suggest_last_cmd= _ai_suggest_last_why= _ai_suggest_ghost=
  _ai_suggest_cmd=${1:-$3}
  _ai_suggest_cmd_exp=${2:-$_ai_suggest_cmd}
  _ai_suggest_start=$EPOCHREALTIME
}

_ai_suggest_precmd() {
  local -i st=$?
  local cmd=$_ai_suggest_cmd exp=$_ai_suggest_cmd_exp start=$_ai_suggest_start
  _ai_suggest_cmd= _ai_suggest_cmd_exp= _ai_suggest_start=
  _ai_suggest_ghost= _ai_suggest_ghost_on=0
  _ai_suggest_trap_off
  [[ -n $cmd ]] || return 0
  _ai_suggest_true $AI_SUGGEST_ENABLED || return 0

  local mode=fail
  if (( st == 0 )); then
    _ai_suggest_true $AI_SUGGEST_ON_SUCCESS || return 0
    mode=next
  else
    local -a codes
    codes=(${=AI_SUGGEST_IGNORE_CODES})
    (( ${codes[(Ie)$st]} )) && return 0
  fi
  [[ $exp == ai-suggest(| *) ]] && return 0
  _ai_suggest_ignored "$exp" && return 0
  [[ -x $AI_SUGGEST_FM ]] || return 0

  local -i secs=0
  [[ -n $start && -n $EPOCHREALTIME ]] && secs=$(( EPOCHREALTIME - start ))

  _ai_suggest_cancel
  local fd
  {
    exec {fd}< <(_ai_suggest_worker $mode $st "$cmd" $secs </dev/null 2>/dev/null)
  } 2>/dev/null || return 0
  local pid=
  IFS= read -r -t 0.2 -u $fd pid 2>/dev/null
  [[ $pid == <-> ]] && _ai_suggest_pid=$pid
  _ai_suggest_fd=$fd
  _ai_suggest_req="$mode exit=$st ${cmd%%$'\n'*}"
  _ai_suggest_req_cmd=$cmd
  _ai_suggest_t0=$EPOCHREALTIME
  zle -F -w $fd _ai_suggest_ready 2>/dev/null
  return 0
}

# Called by zle when the worker has written its line or exited.
_ai_suggest_ready() {
  emulate -L zsh
  local fd=$1 line=
  IFS= read -r -u $fd line 2>/dev/null
  zle -F $fd 2>/dev/null
  exec {fd}<&-
  [[ $fd == $_ai_suggest_fd ]] || return 0

  local req=$_ai_suggest_req failed=$_ai_suggest_req_cmd
  local -i ms=0
  [[ -n $_ai_suggest_t0 ]] && ms=$(( (EPOCHREALTIME - _ai_suggest_t0) * 1000 ))
  _ai_suggest_fd= _ai_suggest_pid= _ai_suggest_req= _ai_suggest_req_cmd=

  if [[ -z $line ]]; then
    _ai_suggest_log "no reply (timeout, model unavailable or refused) ${ms}ms | $req"
    return 0
  fi
  if [[ $line != *$'\t'* ]]; then
    _ai_suggest_log "malformed reply ${ms}ms | $req"
    return 0
  fi

  local why=${line%%$'\t'*} cmd=${line#*$'\t'}
  cmd=${cmd#\`} cmd=${cmd%\`} cmd=${cmd#\$ }
  if [[ -z $why || -z $cmd || $cmd == *$'\t'* ]] || (( $#why > 240 || $#cmd > 400 )); then
    _ai_suggest_log "malformed reply ${ms}ms | $req"
    return 0
  fi
  if [[ ${cmd:l} == (none|none.|n/a|null) || $cmd == $failed ]]; then
    _ai_suggest_log "no command suggested ${ms}ms | $req | $why"
    return 0
  fi
  if [[ -n $BUFFER || -n $PREBUFFER || $CONTEXT != start ]] || (( ${PENDING:-0} )); then
    _ai_suggest_log "dropped (already typing) ${ms}ms | $req"
    return 0
  fi

  _ai_suggest_last_cmd=$cmd
  _ai_suggest_last_why=$why
  _ai_suggest_last_ms=$ms
  _ai_suggest_log "shown ${ms}ms | $req | $why | $cmd"

  local style=${AI_SUGGEST_STYLE:l}
  [[ $style == (inline|lines|both) ]] || style=inline

  if [[ $style != inline ]]; then
    # Replace the empty prompt with the explanation (and, in lines style, the
    # command), then let zle draw the prompt again underneath.
    _ai_suggest_prompt_height
    local -i up=$REPLY width=$(( ${COLUMNS:-80} - 4 ))
    zle -I
    print -rn -- $'\e['${up}$'A\r\e[J'
    print -r -- $'\e[2m  '"${why[1,width]}"$'\e[0m'
    if [[ $style == lines ]]; then
      _ai_suggest_key_label
      local hint="  ($REPLY inserts)"
      (( $#cmd + $#hint > width )) && hint=
      print -r -- $'\e[2m  ❯ '"${cmd[1,width]}${hint}"$'\e[0m'
    fi
  fi

  if [[ $style != lines ]]; then
    _ai_suggest_ghost=$cmd
    _ai_suggest_ghost_update
    _ai_suggest_trap_on
    zle -R
  fi
}

# Ctrl-C aborts the line without running zle-line-finish, which would leave
# ghost text in the scrollback. While ghost text is shown, a TRAPINT clears
# it first and then lets the interrupt carry on as normal. Skipped if the
# shell already has an INT trap of its own, so that trap is never replaced.
typeset -gi _ai_suggest_trap_mine=0
# True if the shell already traps INT, or if that cannot be checked.
_ai_suggest_int_trapped() {
  emulate -L zsh
  (( $+functions[TRAPINT] )) && return 0
  # `trap` output is not visible to $(...), so read it back from a file.
  local f=${TMPDIR:-/tmp}/ai-suggest.$$.traps
  trap >| $f 2>/dev/null || return 0
  local traps=$(<$f)
  zmodload -F zsh/files b:zf_rm 2>/dev/null && zf_rm -f -- $f 2>/dev/null
  [[ $traps == *[[:space:]]INT(|$'\n'*) ]]
}
# No emulate -L here: its local_traps would remove the trap on return.
_ai_suggest_trap_on() {
  setopt local_options no_local_traps
  (( _ai_suggest_trap_mine )) && return 0
  _ai_suggest_int_trapped && return 0
  TRAPINT() {
    if (( _ai_suggest_ghost_on )) && zle; then
      zle _ai_suggest_clear 2>/dev/null && zle -R 2>/dev/null
    fi
    return $(( 128 + $1 ))
  }
  _ai_suggest_trap_mine=1
}
_ai_suggest_trap_off() {
  (( _ai_suggest_trap_mine )) || return 0
  unfunction TRAPINT 2>/dev/null
  _ai_suggest_trap_mine=0
}

# Widget: remove the ghost text.
_ai_suggest_clear() {
  _ai_suggest_ghost=
  _ai_suggest_ghost_update
}

# Show the ghost text after the cursor while what has been typed is a prefix
# of the suggestion. Typing anything else drops the suggestion for this line.
# Only ever clears POSTDISPLAY that this file set.
_ai_suggest_ghost_update() {
  emulate -L zsh
  local g=$_ai_suggest_ghost
  if [[ -n $g ]] && [[ -n $PREBUFFER || ${g[1,$#BUFFER]} != "$BUFFER" ]]; then
    _ai_suggest_ghost= g=
  fi
  if (( $#g > $#BUFFER )); then
    POSTDISPLAY=${g[$#BUFFER+1,-1]}
    region_highlight=("${(@)region_highlight:#*memo=ai-suggest}"
      "$#BUFFER $(( $#BUFFER + $#POSTDISPLAY )) ${AI_SUGGEST_GHOST_HIGHLIGHT:-fg=8},memo=ai-suggest")
    _ai_suggest_ghost_on=1
  elif (( _ai_suggest_ghost_on )); then
    POSTDISPLAY=
    region_highlight=("${(@)region_highlight:#*memo=ai-suggest}")
    _ai_suggest_ghost_on=0
  fi
}

# zle-line-pre-redraw hook: keep the ghost text in step with the buffer.
_ai_suggest_on_redraw() {
  [[ -n $_ai_suggest_ghost ]] || (( _ai_suggest_ghost_on )) || return 0
  _ai_suggest_ghost_update
}

# zle-line-finish hook: never leave ghost text behind in the scrollback.
_ai_suggest_on_finish() {
  _ai_suggest_ghost=
  (( _ai_suggest_ghost_on )) || return 0
  _ai_suggest_ghost_update
  zle -R
}

# Widget for the accept keys (Tab, right arrow): with the cursor at the end of
# the line, accept the ghost text into the buffer. Otherwise do whatever the
# key did before (completion, cursor movement). Never runs the command.
_ai_suggest_accept() {
  if (( _ai_suggest_ghost_on && CURSOR == $#BUFFER )) && [[ -n $_ai_suggest_ghost ]]; then
    BUFFER=$_ai_suggest_ghost
    CURSOR=$#BUFFER
    _ai_suggest_ghost=
    _ai_suggest_ghost_update
    return 0
  fi
  local orig=${_ai_suggest_accept_widgets[$KEYS]}
  [[ -n $orig ]] && zle $orig
}

# Human-readable name of the insert key, in REPLY.
_ai_suggest_key_label() {
  emulate -L zsh
  local k=$AI_SUGGEST_KEY
  case $k in
    ('^['?) REPLY="alt-${k[3]:l}" ;;
    ('^'?) REPLY="ctrl-${k[2]:l}" ;;
    (*) REPLY=$k ;;
  esac
}

# Widget: put the suggested command in the edit buffer. Never runs it.
_ai_suggest_insert() {
  local cmd=$_ai_suggest_last_cmd
  [[ -n $cmd && $BUFFER != *"$cmd"* ]] || return 0
  LBUFFER+=$cmd
}

# ---------------------------------------------------------------------------
# User command
# ---------------------------------------------------------------------------

ai-suggest() {
  emulate -L zsh
  case ${1:-toggle} in
    (on) AI_SUGGEST_ENABLED=1 ;;
    (off) AI_SUGGEST_ENABLED=0; _ai_suggest_cancel ;;
    (toggle)
      if _ai_suggest_true $AI_SUGGEST_ENABLED; then AI_SUGGEST_ENABLED=0; _ai_suggest_cancel
      else AI_SUGGEST_ENABLED=1; fi ;;
    (success)
      case ${2:-toggle} in
        (on) AI_SUGGEST_ON_SUCCESS=1 ;;
        (off) AI_SUGGEST_ON_SUCCESS=0 ;;
        (toggle)
          if _ai_suggest_true $AI_SUGGEST_ON_SUCCESS; then AI_SUGGEST_ON_SUCCESS=0
          else AI_SUGGEST_ON_SUCCESS=1; fi ;;
        (*) print -u2 "usage: ai-suggest success [on|off|toggle]"; return 2 ;;
      esac ;;
    (status)
      local model="not found at $AI_SUGGEST_FM" source="none (command and exit code only)"
      [[ -x $AI_SUGGEST_FM ]] && model="on-device, $AI_SUGGEST_FM"
      [[ -n $REX_BLOCK && ${REX_SERVER:-unix:} == unix:* ]] && (( $+commands[rex] )) && source="rex capture"
      _ai_suggest_key_label
      print -r -- "enabled:        $AI_SUGGEST_ENABLED"
      print -r -- "after success:  $AI_SUGGEST_ON_SUCCESS"
      print -r -- "style:          $AI_SUGGEST_STYLE"
      print -r -- "insert key:     $REPLY"
      print -r -- "timeout:        ${AI_SUGGEST_TIMEOUT}s"
      print -r -- "output lines:   $AI_SUGGEST_MAX_LINES"
      print -r -- "ignored:        $AI_SUGGEST_IGNORE"
      print -r -- "ignored codes:  $AI_SUGGEST_IGNORE_CODES"
      print -r -- "model:          $model"
      print -r -- "output source:  $source"
      [[ -n $_ai_suggest_last_ms ]] && print -r -- "last latency:   ${_ai_suggest_last_ms}ms"
      return 0 ;;
    (*)
      print -u2 "usage: ai-suggest [on|off|toggle|status|success [on|off|toggle]]"
      return 2 ;;
  esac
  local state=off extra=
  _ai_suggest_true $AI_SUGGEST_ENABLED && state=on
  _ai_suggest_true $AI_SUGGEST_ON_SUCCESS && extra=", also after successful commands"
  print -r -- "ai-suggest: $state for this session$extra"
}

# ---------------------------------------------------------------------------
# Setup. No external commands run here, so sourcing adds no startup latency.
# ---------------------------------------------------------------------------

autoload -Uz add-zsh-hook 2>/dev/null || return 0
add-zsh-hook preexec _ai_suggest_preexec
add-zsh-hook precmd _ai_suggest_precmd

zle -N ai-suggest-insert _ai_suggest_insert
zle -N ai-suggest-accept _ai_suggest_accept
zle -N _ai_suggest_ready
zle -N _ai_suggest_clear
if [[ -n $AI_SUGGEST_KEY ]]; then
  bindkey -M emacs "$AI_SUGGEST_KEY" ai-suggest-insert 2>/dev/null
  bindkey -M viins "$AI_SUGGEST_KEY" ai-suggest-insert 2>/dev/null
fi

if autoload -Uz add-zle-hook-widget 2>/dev/null; then
  add-zle-hook-widget line-pre-redraw _ai_suggest_on_redraw 2>/dev/null
  add-zle-hook-widget line-finish _ai_suggest_on_finish 2>/dev/null
fi

# Bind the accept keys, remembering what each did so it still works when
# there is no ghost text. Widgets are stored under the key's raw bytes, which
# is what $KEYS holds inside the widget. Sourcing twice keeps the first
# remembered widget.
() {
  local key raw
  local -a words
  for key in ${=AI_SUGGEST_ACCEPT_KEYS}; do
    words=(${(z)"$(bindkey -M main -- "$key" 2>/dev/null)"})
    (( $#words == 2 )) || continue
    print -bn -v raw -- "${(Q)words[1]}"
    if [[ -n $raw && $words[2] != (ai-suggest-accept|undefined-key) ]]; then
      _ai_suggest_accept_widgets[$raw]=$words[2]
    fi
    bindkey -M emacs "$key" ai-suggest-accept 2>/dev/null
    bindkey -M viins "$key" ai-suggest-accept 2>/dev/null
  done
}
