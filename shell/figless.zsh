#!/usr/bin/env zsh
#
# figless zsh integration.
#
# This replaces Fig's `figterm`, which worked by `exec`-ing a pseudoterminal
# wrapper over the user's shell and scraping the rendered screen to recover the
# edit buffer. That approach put a process between the terminal and the shell
# for every session, rewrote PS1/PROMPT/RPROMPT, and exported variables that
# every child process then inherited.
#
# ZLE already knows the edit buffer exactly, so none of that is necessary.
# What follows is the whole integration:
#
#   * a line-pre-redraw hook that reports $BUFFER and $CURSOR when they change
#   * a precmd/preexec pair that reports the working directory and aliases
#   * wrappers around whatever widgets the user has bound to the arrow keys,
#     Tab and Enter, which ask the app whether the popup wants the key
#   * a wrapper around the paste widget, which tells the app that a paste is
#     starting
#   * a `zle -F` watcher so the app can push a buffer edit back
#
# Invariants, each covered by a test in tests/:
#   * nothing is exported, so no child process inherits anything from figless
#   * the prompt is never touched
#   * nothing is ever written to stdout or stderr
#   * if the app is not running, or dies, every wrapped widget falls through to
#     the original and the shell behaves exactly as it would without figless

# Interactive shells only. `zsh -c '...'`, scripts and `rsync`-style remote
# invocations must not pay for any of this.
[[ -o interactive ]] || return 0
[[ -n ${FIGLESS_DISABLE-} ]] && return 0
# Guard against double-sourcing.
[[ -n ${_figless_loaded-} ]] && return 0

zmodload zsh/net/socket 2>/dev/null || return 0
zmodload zsh/system 2>/dev/null || return 0
zmodload zsh/datetime 2>/dev/null || return 0
zmodload zsh/terminfo 2>/dev/null

typeset -g _figless_loaded=1
typeset -g _figless_version="3"
typeset -g _figless_sock="${XDG_DATA_HOME:-$HOME/.local/share}/figless/shell.sock"
typeset -gi _figless_fd=0
typeset -gi _figless_serial=0
# Bumped at every new prompt line. An edit produced for an earlier line must
# not be applied to a later one.
typeset -gi _figless_generation=0
typeset -gi _figless_key_serial=0
# Bumped every time an edit is applied to the buffer, so a widget waiting for
# the edit a consumed key produces can tell that it has landed.
typeset -gi _figless_apply_serial=0
typeset -g _figless_session=""
typeset -g _figless_last=""
typeset -g _figless_rx=""
typeset -gi _figless_visible=0
typeset -gi _figless_muted=0
typeset -gF _figless_next_connect=0
typeset -g _figless_saved_keytimeout=""
typeset -g _figless_saved_escape=""
typeset -gi _figless_escape_bound=0
typeset -gA _figless_orig_widget
typeset -gA _figless_key_names
# Wrapped widget -> the function its wrapper calls.
typeset -gA _figless_wrapped

# ---------------------------------------------------------------- json

# Escape a string for a JSON string literal. Sets $REPLY.
_figless_json_escape() {
  emulate -L zsh
  setopt no_unset extended_glob
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  # Remaining C0 controls and DEL. Rare in a command line, but they would
  # produce invalid JSON, so spell them out rather than dropping them: the
  # host relies on the buffer length matching $CURSOR.
  if [[ $s == *[$'\x01'-$'\x08'$'\x0b'$'\x0c'$'\x0e'-$'\x1f'$'\x7f']* ]]; then
    local out="" ch code
    for (( i = 1; i <= ${#s}; i++ )); do
      ch=${s[i]}
      if [[ $ch == [$'\x01'-$'\x08'$'\x0b'$'\x0c'$'\x0e'-$'\x1f'$'\x7f'] ]]; then
        code=$(( #ch ))
        out+=$(printf '\\u%04x' $code)
      else
        out+=$ch
      fi
    done
    s=$out
  fi
  REPLY=$s
}

# ---------------------------------------------------------------- transport

_figless_disconnect() {
  if (( _figless_fd > 0 )); then
    zle -F $_figless_fd 2>/dev/null
    # Redirections attached to `exec` itself are permanent — a bare
    # `exec {fd}>&- 2>/dev/null` leaves the shell's stderr pointing at
    # /dev/null forever. The brace group scopes the silencing to this one
    # command while the fd close still sticks.
    { exec {_figless_fd}>&- } 2>/dev/null
  fi
  _figless_fd=0
  _figless_visible=0
  _figless_unbind_escape
}

# Returns 0 when a usable connection exists.
_figless_connect() {
  (( _figless_fd > 0 )) && return 0
  [[ -S $_figless_sock ]] || return 1

  # Rate-limit reconnect attempts so a stopped app cannot turn every prompt
  # into a failing syscall.
  (( EPOCHREALTIME < _figless_next_connect )) && return 1
  _figless_next_connect=$(( EPOCHREALTIME + 2 ))

  zsocket $_figless_sock 2>/dev/null || return 1
  _figless_fd=$REPLY
  _figless_session="${_figless_session:-$$-${EPOCHREALTIME}}"

  local REPLY term_bundle=""
  # Identify the hosting terminal so the app can pick the right cursor
  # strategy. These variables are set by the terminal, not by figless.
  if [[ -n ${ITERM_SESSION_ID-} ]]; then
    term_bundle="com.googlecode.iterm2"
  elif [[ ${TERM_PROGRAM-} == "Apple_Terminal" ]]; then
    term_bundle="com.apple.Terminal"
  elif [[ -n ${TERM_PROGRAM-} ]]; then
    term_bundle=${TERM_PROGRAM}
  fi

  local -a parts
  _figless_json_escape "$_figless_session"; parts+=("\"session\":\"$REPLY\"")
  parts+=("\"t\":\"hello\"" "\"v\":1" "\"pid\":$$")
  _figless_json_escape "${TTY:-$(tty 2>/dev/null)}"; parts+=("\"tty\":\"$REPLY\"")
  _figless_json_escape "${SHELL:-/bin/zsh}"; parts+=("\"shell\":\"$REPLY\"")
  _figless_json_escape "$ZSH_VERSION"; parts+=("\"shellVersion\":\"$REPLY\"")
  _figless_json_escape "$term_bundle"; parts+=("\"terminal\":\"$REPLY\"")
  _figless_json_escape "${ITERM_SESSION_ID-}"; parts+=("\"termSession\":\"$REPLY\"")
  _figless_json_escape "$PWD"; parts+=("\"cwd\":\"$REPLY\"")
  _figless_json_escape "${HOST-}"; parts+=("\"hostname\":\"$REPLY\"")
  parts+=("\"integration\":\"$_figless_version\"")
  parts+=("\"env\":$(_figless_env_json)")

  if ! print -u $_figless_fd -r -- "{${(j:,:)parts}}" 2>/dev/null; then
    _figless_disconnect
    return 1
  fi
  return 0
}

# The environment the app should use when it runs a completion generator on
# this session's behalf. Deliberately a subset: a generator has no business
# seeing every variable in the shell, and sending the lot on each new session
# would be both slow and a privacy problem.
_figless_env_json() {
  emulate -L zsh
  local -a parts
  local REPLY name
  for name in PATH HOME USER SHELL LANG LC_ALL TERM TMPDIR PWD \
              HOMEBREW_PREFIX NVM_DIR NVM_BIN VIRTUAL_ENV CONDA_PREFIX \
              PYENV_ROOT RBENV_ROOT GOPATH GOROOT CARGO_HOME RUSTUP_HOME \
              JAVA_HOME ANDROID_HOME KUBECONFIG AWS_PROFILE AWS_REGION \
              DOCKER_HOST XDG_CONFIG_HOME XDG_DATA_HOME; do
    if [[ -n ${(P)name-} ]]; then
      _figless_json_escape "${(P)name}"
      parts+=("\"$name\":\"$REPLY\"")
    fi
  done
  print -r -- "{${(j:,:)parts}}"
}

_figless_send() {
  (( _figless_fd > 0 )) || return 1
  if ! print -u $_figless_fd -r -- "$1" 2>/dev/null; then
    _figless_disconnect
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------- inbound

# Read whatever is waiting on the socket into the receive buffer.
#
# sysread's exit status distinguishes the cases that matter: 0 got data, 4
# timed out with nothing available, 5 is end of file, which is how a stopped
# app shows up here. Returns non-zero once the peer has gone.
_figless_drain() {
  # `rc`, not `status`: zsh's `status` is a read-only alias for `$?`, and
  # declaring it local raises an error which silently aborts the calling widget.
  local fd=$1 timeout=${2:-0} chunk rc
  while true; do
    sysread -i $fd -t $timeout chunk 2>/dev/null
    rc=$?
    case $rc in
      0) _figless_rx+=$chunk; timeout=0 ;;   # more may be waiting
      4) return 0 ;;                         # nothing left right now
      5) return 1 ;;                         # peer closed
      *) return 1 ;;                         # read error
    esac
  done
}

_figless_take_line() {
  [[ $_figless_rx == *$'\n'* ]] || return 1
  REPLY=${_figless_rx%%$'\n'*}
  _figless_rx=${_figless_rx#*$'\n'}
  return 0
}

# Runs as a ZLE fd watcher (installed with `zle -F -w`, so it is a widget and
# can touch $BUFFER and $CURSOR). The app can push messages at any point while
# the line editor is active and they are applied without the user pressing a
# key — which is how an accepted completion lands in the buffer.
_figless_on_readable() {
  emulate -L zsh
  local fd=$1 REPLY

  if ! _figless_drain $fd 0; then
    _figless_disconnect
    return 0
  fi

  while _figless_take_line; do
    [[ -n $REPLY ]] && _figless_handle "$REPLY"
  done
}

# The app's messages are small and fixed-shape, so they are matched with globs
# rather than parsed. Anything unrecognised is ignored.
_figless_handle() {
  emulate -L zsh
  setopt extended_glob
  local msg=$1

  case $msg in
    *'"t":"apply"'*)
      local del=0 ins="" left=0 exec=0 gen=-1
      [[ $msg == (#b)*'"gen":'(-#[0-9]##)* ]] && gen=$match[1]
      # An edit computed for a line that has already been accepted would
      # otherwise be inserted into whatever the user is typing now.
      if (( gen >= 0 && gen != _figless_generation )); then
        return 0
      fi
      [[ $msg == (#b)*'"del":'([0-9]##)* ]] && del=$match[1]
      [[ $msg == (#b)*'"left":'([0-9]##)* ]] && left=$match[1]
      [[ $msg == *'"exec":true'* ]] && exec=1
      # `ins` is always the last key, so everything between `"ins":"` and the
      # final `"}` is the payload. A JSON string cannot contain a bare quote,
      # so this is exact whatever the completion text happens to be.
      if [[ $msg == *'"ins":"'* ]]; then
        ins=${msg##*'"ins":"'}
        ins=${ins%'"}'}
        ins=$(_figless_json_unescape "$ins")
      fi
      _figless_apply $del "$ins" $left $exec
      ;;
    *'"t":"visible"'*)
      if [[ $msg == *'"on":true'* ]]; then
        _figless_visible=1
        _figless_bind_escape
      else
        _figless_visible=0
        _figless_unbind_escape
      fi
      ;;
    *'"t":"mute"'*)
      [[ $msg == *'"on":true'* ]] && _figless_muted=1 || _figless_muted=0
      ;;
  esac
}

_figless_json_unescape() {
  emulate -L zsh
  local s=$1
  # Order matters: \\ must be undone last so that "\\n" stays a literal.
  s=${s//\\n/$'\n'}
  s=${s//\\r/$'\r'}
  s=${s//\\t/$'\t'}
  s=${s//\\\"/\"}
  s=${s//\\\\/\\}
  print -r -- "$s"
}

# Apply an exact edit to the line buffer. This is the whole reason for talking
# to ZLE instead of writing bytes into a pty: the edit is expressed as
# positions, so no keymap or paste mode can reinterpret it.
_figless_apply() {
  local -i del=$1 left=$3 exec=$4
  local ins=$2

  (( _figless_apply_serial++ ))
  (( del > CURSOR )) && del=$CURSOR
  if (( del > 0 )); then
    LBUFFER=${LBUFFER[1,-$((del + 1))]}
  fi
  [[ -n $ins ]] && LBUFFER+=$ins
  if (( left > 0 )); then
    (( CURSOR = CURSOR - left ))
    (( CURSOR < 0 )) && CURSOR=0
  fi

  _figless_report
  zle -R

  if (( exec )); then
    zle .accept-line
  fi
}

# ---------------------------------------------------------------- outbound

_figless_report() {
  (( _figless_muted )) && return 0
  local state="$CURSOR:$BUFFER"
  [[ $state == $_figless_last ]] && return 0
  _figless_last=$state

  _figless_connect || return 1
  local REPLY
  _figless_json_escape "$BUFFER"
  local buf=$REPLY
  _figless_json_escape "$PWD"
  (( _figless_serial++ ))
  _figless_send "{\"t\":\"edit\",\"buffer\":\"$buf\",\"cursor\":$CURSOR,\"cwd\":\"$REPLY\",\"serial\":$_figless_serial,\"gen\":$_figless_generation}"
}

_figless_line_init() {
  _figless_last=""
  (( _figless_generation++ ))
  if _figless_connect; then
    # Watch for pushed messages only while a line is being edited.
    zle -F -w $_figless_fd _figless_on_readable
  fi
  _figless_report
}

_figless_line_finish() {
  (( _figless_fd > 0 )) && zle -F $_figless_fd 2>/dev/null
  _figless_visible=0
  _figless_unbind_escape
  _figless_last=""
  # Anything still unread belongs to the line that just ended. Applying it to
  # the next one would insert into the wrong command.
  _figless_rx=""
  _figless_send '{"t":"edit","buffer":"","cursor":0,"serial":0}'
}

_figless_precmd() {
  local exit_code=$?

  # Pick up any keys the user bound after figless loaded — a plugin sourced
  # later, or an interactive `bindkey`. All builtins, no forks.
  _figless_rewire

  _figless_connect || return 0

  local REPLY
  _figless_json_escape "$PWD"
  local cwd=$REPLY

  # The `aliases` parameter rather than `$(alias)`: same information, without
  # forking a subshell at every prompt.
  local -a pairs
  local name
  for name in ${(k)aliases}; do
    pairs+="${name}=${aliases[$name]}"
  done
  _figless_json_escape "${(j:
:)pairs}"

  _figless_send "{\"t\":\"prompt\",\"cwd\":\"$cwd\",\"exit\":$exit_code,\"alias\":\"$REPLY\"}"
  return 0
}

_figless_preexec() {
  _figless_visible=0
  _figless_unbind_escape
  _figless_send '{"t":"preexec"}'
  return 0
}

# ---------------------------------------------------------------- keys

# Ask the app whether the popup wants this key. The app answers from state it
# already holds (whether the popup has suggestions up), so this is a single
# round trip on a unix socket with no rendering in the loop.
#
# Returns 0 when the popup consumed the key.
_figless_ask() {
  local action=$1
  (( _figless_fd > 0 )) || return 1
  (( _figless_muted )) && return 1

  (( _figless_key_serial++ ))
  local serial=$_figless_key_serial
  local REPLY
  _figless_json_escape "$BUFFER"
  _figless_send "{\"t\":\"key\",\"key\":\"$action\",\"serial\":$serial,\"buffer\":\"$REPLY\",\"cursor\":$CURSOR}" || return 1

  # Wait briefly for the verdict. If the app is wedged, fall through to the
  # original widget rather than freezing the line editor: a shell that stops
  # responding to Enter because a helper is stuck is far worse than a popup
  # that misses a keystroke.
  #
  # Once the verdict is in hand, keep draining the receive buffer before
  # returning. The app answers a key from state it already has and then sends
  # the resulting edit a moment later, so both can land in a single read —
  # and returning the instant the verdict is seen would strand the edit in
  # $_figless_rx, where nothing looks at it again until the socket happens to
  # become readable. That is the "press Enter, nothing inserts, type another
  # character and it suddenly appears" bug.
  #
  # A verdict carrying `expectEdit` says the consumed key's action replies
  # with an edit, so the wait is extended until that edit is applied. The
  # point is `zle .accept-line`: called from the `zle -F` watcher it only
  # takes effect at the *next* keystroke, so an edit that executes — Enter on
  # the `↪` auto-execute row — has to be applied here, inside the widget the
  # keypress invoked. The extension is bounded because the edit may
  # legitimately never come: a common-prefix insertion can end in a shake.
  local -i verdict=1 decided=0 want_edit=0
  local -i applies_before=$_figless_apply_serial
  local -F deadline=$(( EPOCHREALTIME + 0.15 ))
  while (( EPOCHREALTIME < deadline )); do
    while _figless_take_line; do
      [[ -z $REPLY ]] && continue
      if (( ! decided )) && [[ $REPLY == *'"t":"key"'*"\"serial\":$serial"* ]]; then
        decided=1
        [[ $REPLY == *'"consumed":true'* ]] && verdict=0
        if (( verdict == 0 )) && [[ $REPLY == *'"expectEdit":true'* ]]; then
          want_edit=1
          deadline=$(( EPOCHREALTIME + 0.3 ))
        fi
        continue
      fi
      _figless_handle "$REPLY"
    done
    if (( decided && (! want_edit || _figless_apply_serial != applies_before) )); then
      return $verdict
    fi
    _figless_drain $_figless_fd 0.02 || { _figless_disconnect; return 1 }
  done
  # The edit never arrived. The key was still consumed: falling through to
  # the original widget now would run it twice.
  (( decided )) && return $verdict
  return 1
}

# Apply anything already sitting in the receive buffer.
#
# Cheap — no I/O, just whatever a previous read left behind. Called at the end
# of every widget so a message can never sit unprocessed waiting for unrelated
# socket traffic to wake the watcher.
_figless_pump() {
  local REPLY
  while _figless_take_line; do
    [[ -n $REPLY ]] && _figless_handle "$REPLY"
  done
}

# Which key was actually pressed. Sets $REPLY.
#
# Several key sequences usually share one widget — in emacs mode Down and ^N
# are both `down-line-or-history` — so the key cannot be baked into the wrapper
# at setup time. $KEYS holds the sequence that invoked the current widget, so
# it is resolved here instead.
#
# Sets REPLY rather than printing: this runs on every wrapped keypress, and
# `$(...)` would fork a subshell each time, which is a millisecond of latency
# for a table lookup.
_figless_key_name() {
  REPLY=${_figless_key_names[$KEYS]-}
  [[ -n $REPLY ]]
}

_figless_dispatch() {
  local widget=$1
  shift
  local REPLY
  if _figless_key_name && _figless_ask "$REPLY"; then
    # The popup handled it. Any resulting buffer edit either arrived while we
    # were waiting, or turns up on the socket watcher a moment later.
    _figless_pump
    zle -R
    return 0
  fi
  _figless_run_original "$widget" "$@"
  _figless_pump
}

_figless_run_original() {
  local widget=$1
  shift
  local orig=$_figless_orig_widget[$widget]
  if [[ -n $orig ]]; then
    zle "$orig" -- "$@"
  else
    zle ".$widget" -- "$@"
  fi
  local ret=$?
  _figless_report
  return $ret
}

# Runs in place of the widget that the terminal's paste sequence is bound to.
#
# The app is told about a paste before it happens, because the widget may not
# return until the next key is typed. `bracketed-paste-magic`, which oh-my-zsh
# installs, inserts the text, redraws the line itself and then waits for a key
# so that the pasted text stays highlighted. zsh runs no hook during that wait,
# so the app would keep the popup up for the line as it was before the paste,
# and would judge the next key against those suggestions. The pasted line is
# reported as usual once the widget returns.
_figless_paste() {
  local widget=$1
  shift
  (( _figless_muted )) || _figless_send '{"t":"paste"}'
  _figless_run_original "$widget" "$@"
  local -i ret=$?
  # zsh highlights pasted text while the last widget is flagged as a yank, and
  # a widget that wraps another one has to pass the flag on itself.
  case $YANK_ACTIVE in
    1) zle -f yankbefore 2>/dev/null ;;
    2) zle -f yank 2>/dev/null ;;
  esac
  _figless_pump
  return $ret
}

# Replace $widget with one that calls $handler, remembering how to run whatever
# was there before. Handles both builtin widgets and widgets defined by the
# user or another plugin.
_figless_wrap() {
  emulate -L zsh
  local widget=$1 handler=${2:-_figless_dispatch}
  local impl=${widgets[$widget]-}
  [[ -z $impl ]] && return 0
  # Already ours.
  [[ $impl == user:_figless_w_* ]] && return 0

  local saved="_figless_saved_${widget}"
  case $impl in
    builtin)
      _figless_orig_widget[$widget]=""
      ;;
    user:*)
      zle -N "$saved" "${impl#user:}"
      _figless_orig_widget[$widget]=$saved
      ;;
    completion:*)
      # e.g. Tab bound straight to a completion widget.
      zle -C "$saved" "${${impl#completion:}%:*}" "${impl##*:}"
      _figless_orig_widget[$widget]=$saved
      ;;
    *)
      return 0
      ;;
  esac

  eval "_figless_w_${widget}() { $handler ${(q)widget} \"\$@\" }"
  zle -N "$widget" "_figless_w_${widget}"
}

# Which widget is bound to a key sequence in the current keymap. Sets $REPLY.
#
# This forks, so it is only used at load time and when the popup binds Escape,
# never on a keypress. Keeping the wiring current between prompts is done by
# `_figless_rewire`, which uses `$widgets` and forks nothing.
_figless_widget_for_key() {
  emulate -L zsh
  local out
  out=$(bindkey -- "$1" 2>/dev/null) || return 1
  # `bindkey -- "^[[A"` prints: "^[[A" up-line-or-history
  REPLY=${out##* }
  [[ -n $REPLY && $REPLY != "undefined-key" ]]
}

# Only bound while the popup is up, so there is no prior binding to fall back
# to: an unhandled Escape is the no-op that an unbound Escape already was.
_figless_escape_widget() {
  if (( _figless_visible )); then
    _figless_ask "esc"
    zle -R
  fi
  return 0
}

# Escape is a prefix key in emacs mode, so binding it permanently would make
# every Alt-<key> binding wait for KEYTIMEOUT. It is therefore only bound while
# the popup is actually up, and KEYTIMEOUT is lowered for exactly that window
# so the dismissal feels immediate. Both are restored when the popup hides.
_figless_bind_escape() {
  (( _figless_escape_bound )) && return 0
  [[ -n ${FIGLESS_NO_ESCAPE_BINDING-} ]] && return 0

  # Remember whatever Escape was bound to — vi mode binds it to vi-cmd-mode —
  # so unbinding later restores that rather than removing it.
  local REPLY
  if _figless_widget_for_key $'\e'; then
    _figless_saved_escape=$REPLY
  else
    _figless_saved_escape=""
  fi

  _figless_escape_bound=1
  _figless_saved_keytimeout=$KEYTIMEOUT
  KEYTIMEOUT=1
  bindkey $'\e' _figless_escape_widget
}

_figless_unbind_escape() {
  (( _figless_escape_bound )) || return 0
  _figless_escape_bound=0
  [[ -n $_figless_saved_keytimeout ]] && KEYTIMEOUT=$_figless_saved_keytimeout
  if [[ -n $_figless_saved_escape ]]; then
    bindkey $'\e' "$_figless_saved_escape" 2>/dev/null
  else
    bindkey -r $'\e' 2>/dev/null
  fi
  _figless_saved_escape=""
}

# ---------------------------------------------------------------- wiring

_figless_install_hooks() {
  emulate -L zsh

  autoload -Uz add-zsh-hook add-zle-hook-widget

  zle -N _figless_escape_widget
  zle -N _figless_line_init
  zle -N _figless_line_finish
  zle -N _figless_report
  # -w below needs this to be a widget, or $BUFFER and $CURSOR are not visible
  # to it and an inserted completion silently does nothing.
  zle -N _figless_on_readable

  add-zle-hook-widget line-init _figless_line_init
  add-zle-hook-widget line-finish _figless_line_finish
  add-zle-hook-widget line-pre-redraw _figless_report

  add-zsh-hook precmd _figless_precmd
  add-zsh-hook preexec _figless_preexec

  # Resolve the keys we care about to whatever widget the user actually has
  # bound, then wrap that. Enumerating widget names instead would miss custom
  # setups (zsh-history-substring-search, fzf-tab, vi mode, ...).
  # The shell reports which key was pressed, not what it should do: the app
  # resolves key to action so that `autocomplete.keybindings.<key>` in
  # settings.json works the same way it did in Fig, without the shell needing
  # to know anything about the popup's actions.
  #
  # Keys are the literal sequences the terminal sends, because that is what
  # $KEYS holds inside a widget. terminfo is consulted first so an unusual
  # terminal still works, with the common sequences listed as well.
  _figless_key_names=(
    $'\e[A'    up
    $'\eOA'    up
    $'\x10'    'control+p'
    $'\e[B'    down
    $'\eOB'    down
    $'\x0e'    'control+n'
    $'\t'      tab
    $'\e[Z'    'shift+tab'
    $'\r'      enter
    $'\n'      enter
  )
  [[ -n ${terminfo[kcuu1]-} ]] && _figless_key_names[${terminfo[kcuu1]}]=up
  [[ -n ${terminfo[kcud1]-} ]] && _figless_key_names[${terminfo[kcud1]}]=down
  [[ -n ${terminfo[kcbt]-} ]] && _figless_key_names[${terminfo[kcbt]}]='shift+tab'

  # Wrap whatever widget each of those keys is bound to. Resolving through
  # bindkey rather than assuming widget names is what makes this work with
  # zsh-history-substring-search, fzf-tab, vi mode and anything else the user
  # has set up.
  local seq REPLY
  for seq in ${(k)_figless_key_names}; do
    _figless_widget_for_key "$seq" || continue
    [[ -n ${_figless_wrapped[$REPLY]-} ]] && continue
    _figless_wrapped[$REPLY]=_figless_dispatch
    _figless_wrap "$REPLY"
  done

  # The sequence a terminal sends ahead of pasted text. Its widget is wrapped
  # the same way, but the app is told about a paste rather than asked.
  if _figless_widget_for_key $'\e[200~' && [[ -z ${_figless_wrapped[$REPLY]-} ]]; then
    _figless_wrapped[$REPLY]=_figless_paste
    _figless_wrap "$REPLY" _figless_paste
  fi
}

# Re-wrap any widget that something replaced after we wrapped it.
#
# A plugin sourced later, or an interactive `zle -N up-line-or-history`, would
# otherwise take our wrapper out of the chain and the popup would stop seeing
# that key. Runs at every prompt, so it touches only the `$widgets` parameter
# and forks nothing.
_figless_rewire() {
  emulate -L zsh
  local widget
  for widget in ${(k)_figless_wrapped}; do
    case ${widgets[$widget]-} in
      user:_figless_w_*) ;;                    # still ours
      "") unset "_figless_wrapped[$widget]" ;; # the widget went away
      *)
        unset "_figless_orig_widget[$widget]"
        _figless_wrap "$widget" "$_figless_wrapped[$widget]"
        ;;
    esac
  done
}

_figless_install_hooks
