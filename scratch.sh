# scratch: a throwaway Rust scratchpad.  See README.md.
#
#   scratch               new scratch dir in tmpfs, vim on main.rs, and (inside
#                         tmux) a pane beside it that recompiles on every save.
#                         Quit vim (or close the window) and the dir is gone.
#   scratch keep DIR      the same, in DIR, which is kept: made if it isn't there,
#                         its main.rs written only if it has none, never deleted
#   scratch run FILE      compile FILE with rustc + clippy lints, run it on success
#   scratch watch [PATH]  `scratch run` again on every save of a .rs in PATH's dir
#                         (PATH a dir: the .rs saved last)
#   scratch check FILE|-  compile + lint only (- reads stdin), rustc's JSON
#                         diagnostics on stderr: the editor's lint as you type
#
# Except in the DIR `scratch keep` is given, nothing is written outside one
# directory under $XDG_RUNTIME_DIR (tmpfs), and every command that makes one
# removes it on exit, unless it is killed outright.

EDITION="${SCRATCH_EDITION:-2024}"
# Extra clippy flags, e.g. SCRATCH_CLIPPY="-W clippy::pedantic".
read -r -a CLIPPY_FLAGS <<<"${SCRATCH_CLIPPY:-}"
MARKER=.scratch

usage() {
  cat <<'USAGE'
scratch               new scratch dir in tmpfs, vim on main.rs and (inside tmux)
                      a pane beside it that recompiles, lints and runs on save;
                      quit vim or close the window and the dir is gone
scratch keep DIR      the same in DIR, which is kept: an existing main.rs is
                      opened as it is
scratch run FILE|DIR  compile with rustc + clippy lints, run on success
                      (DIR: the .rs saved last)
scratch watch [PATH]  `scratch run PATH` again on every save of a .rs beside it
scratch check FILE|-  compile + lint only, rustc JSON diagnostics (for editors)
USAGE
}

die() {
  echo "scratch: $*" >&2
  exit 2
}

# A fresh directory on tmpfs.  $XDG_RUNTIME_DIR is per-user tmpfs on systemd
# machines; /dev/shm is tmpfs nearly everywhere else; $TMPDIR is the last resort.
mkscratch() {
  local base
  for base in "${XDG_RUNTIME_DIR:-}" /dev/shm "${TMPDIR:-/tmp}"; do
    if [ -n "$base" ] && [ -d "$base" ] && [ -w "$base" ]; then
      mktemp -d "$base/scratch.XXXXXX"
      return
    fi
  done
  die "no writable temp directory"
}

# $1 as it stands inside a JSON string.
json_text() {
  local text=${1//\\/\\\\}
  printf '%s' "${text//\"/\\\"}"
}

# rust-analyzer with no Cargo.toml: one crate per top-level .rs file, std from
# the toolchain's rust-src.  Rewritten (only when it changes) by every
# `scratch run`, so a new file in the dir is a crate by its next save.
# https://rust-analyzer.github.io/book/non_cargo_based_projects.html
# No check-on-save runnable here: rust-analyzer gives the as-you-type analysis
# and the editor runs `scratch check -` for rustc + clippy itself
# (paulgsc/dotfiles pkgs/vim/scratch.vim).
write_project() {
  local dir=$1 sysroot first=1 f text
  sysroot=$(json_text "$(rustc --print sysroot)")
  text=$(
    printf '{\n  "sysroot": "%s",\n' "$sysroot"
    printf '  "sysroot_src": "%s/lib/rustlib/src/rust/library",\n' "$sysroot"
    printf '  "crates": ['
    for f in "$dir"/*.rs; do
      [ -e "$f" ] || continue
      [ $first = 1 ] || printf ','
      first=0
      printf '\n    {"display_name": "%s", "root_module": "%s", "edition": "%s", "deps": [], "is_workspace_member": true, "cfg": []}' \
        "$(json_text "$(basename "$f" .rs)")" "$(json_text "$f")" "$EDITION"
    done
    printf '\n  ]\n}'
  )
  if [ ! -f "$dir/rust-project.json" ] || [ "$(cat "$dir/rust-project.json")" != "$text" ]; then
    # Straight into place: a kept folder is theirs, and no half-made file is left in it.
    printf '%s\n' "$text" >"$dir/rust-project.json"
  fi
}

# The newest .rs in a directory.
latest_rs() {
  find "$1" -maxdepth 1 -name '*.rs' -printf '%T@ %p\n' | sort -rn | head -n1 | cut -d' ' -f2-
}

cmd_check() {
  local file=${1:?usage: scratch check FILE|-}
  [ "$file" = - ] || [ -f "$file" ] || die "no such file: $file"
  local out
  out=$(mkscratch)
  # shellcheck disable=SC2064 # expand $out now
  trap "rm -rf '$out'" EXIT
  # --emit=metadata: type/borrow check and lints, no codegen.  Into a temp
  # dir, never `-o /dev/null`: rustc writes a file and renames it over the
  # output path, which as root replaces /dev/null itself.
  clippy-driver --edition "$EDITION" --crate-type bin --error-format=json \
    --emit=metadata --out-dir "$out" "${CLIPPY_FLAGS[@]}" "$file"
}

# With SCRATCH_LOG set, a line there for each run as it starts, and one as it ends:
#   TIME BOOT UPTIME run SHA256 NAME
#   TIME BOOT UPTIME ran STARTED STATUS SHA256 NAME
# TIME is the clock's, UPTIME and STARTED the machine's seconds since it booted (which
# setting the clock doesn't move), STATUS the program's or 1 for a failed compile, and
# SHA256 the file's. Never what the file says. A run that is stopped has no second line.
uptime_now() { cut -d' ' -f1 /proc/uptime 2>/dev/null || true; } # macOS has none, and keeps no log
note() { # UPTIME, then the rest
  if [ -n "${SCRATCH_LOG:-}" ]; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ) $(cat /proc/sys/kernel/random/boot_id) $*" >>"$SCRATCH_LOG" || true
  fi
}

RUN_DIR=""
RUN_CUT="" # set when it is told to stop
cleanup_run() {
  local pid
  rm -rf "$RUN_DIR"
  # watchexec gives each run a group of its own: the program, what it started, and this.
  if [ -n "$RUN_CUT" ] && [ -n "${SCRATCH_WATCHER:-}" ]; then kill -KILL 0; fi
  # Asked of bash, which knows a child from the moment it is one.
  for pid in $(jobs -p); do kill -KILL "$pid" 2>/dev/null || true; done
}

cmd_run() {
  local target=${1:?usage: scratch run FILE [ARGS...]} file out color=never status began="" what=""
  shift
  if [ -d "$target" ]; then
    file=$(latest_rs "$target")
    [ -n "$file" ] || die "no .rs file in $target"
  else
    file=$target
  fi
  [ -f "$file" ] || die "no such file: $file"
  file=$(realpath "$file")
  # A file in a scratch dir may be new: tell rust-analyzer about it.
  if [ -e "$(dirname "$file")/$MARKER" ]; then write_project "$(dirname "$file")"; fi
  [ -t 2 ] && color=always
  if [ -n "${SCRATCH_LOG:-}" ]; then
    began=$(uptime_now)
    what="$(sha256sum <"$file" | cut -d' ' -f1) $(basename "$file")"
    note "$began" run "$what"
  fi

  out=$(mkscratch)
  RUN_DIR=$out
  trap cleanup_run EXIT
  trap 'RUN_CUT=1; exit 130' INT
  trap 'RUN_CUT=1; exit 143' TERM HUP

  echo "── $(basename "$file") · rustc + clippy ($(date +%T))" >&2
  # clippy-driver *is* rustc with clippy's lints registered: one pass compiles,
  # lints and links the binary.
  if ! clippy-driver --edition "$EDITION" --crate-type bin --color "$color" \
    -C debuginfo=1 -o "$out/bin" "${CLIPPY_FLAGS[@]}" "$file"; then
    echo "── compile failed" >&2
    note "$(uptime_now)" ran "$began" 1 "$what"
    return 1
  fi
  echo "── run" >&2
  set +e
  if [ -n "${SCRATCH_WATCHER:-}" ]; then
    # watchexec, told to stop, kills this shell outright, and no trap runs. So
    # something else tidies up once this or the watch goes. It is there before
    # the program is, so that none can start unseen.
    (
      trap - EXIT
      while kill -0 "$SCRATCH_WATCHER" && kill -0 $$; do sleep 0.5; done
      rm -rf "$out"
      kill -KILL 0
    ) 2>/dev/null &
  fi
  # In the background, with this stdin: bash runs no trap while it waits on a
  # foreground child.
  RUST_BACKTRACE=${RUST_BACKTRACE:-1} "$out/bin" "$@" <&0 &
  wait $!
  status=$?
  set -e
  echo "── exit $status" >&2
  note "$(uptime_now)" ran "$began" "$status" "$what"
  return "$status"
}

# The pane that opened this one, if one did, is still there. It may go before it
# could note this one to close, and a kept folder never goes to say so.
opener_there() {
  [ -z "${SCRATCH_OPENER:-}" ] || [[ $'\n'$(tmux list-panes -a -F '#{pane_id}' 2>/dev/null)$'\n' == *$'\n'"$SCRATCH_OPENER"$'\n'* ]]
}

WATCHEXEC=""
cmd_watch() {
  local target=${1:-.} dir
  if [ -d "$target" ]; then dir=$target; else dir=$(dirname "$target"); fi
  [ -d "$dir" ] || die "no such directory: $dir"
  # -r: a save kills a still-running program (an infinite loop) and starts over.
  # Runs once at start, then on every save of a .rs in $dir.
  #
  # watchexec outlives a SIGHUP (a closed tmux pane), so it runs as a child
  # this shell kills on the way out, and the shell leaves when the pane goes
  # (HUP), on ^C, or once the scratch dir itself is gone.
  # The traps come first: a pane closed as it opens must not leave it behind.
  trap 'if [ -n "$WATCHEXEC" ]; then kill "$WATCHEXEC" 2>/dev/null || true; fi' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  SCRATCH_WATCHER=$$ watchexec --restart --clear --quiet --exts rs --watch "$dir" \
    -- scratch run "$target" &
  WATCHEXEC=$!
  while [ -d "$dir" ] && opener_there && kill -0 "$WATCHEXEC" 2>/dev/null; do sleep 1; done
}

# Globals, not locals: the EXIT trap runs after open_in has returned.
GONE_AFTER="" # the directory to delete on the way out, if any
WATCH_PANE=""
cleanup() {
  if [ -n "$GONE_AFTER" ]; then rm -rf "$GONE_AFTER"; fi
  if [ -n "$WATCH_PANE" ]; then tmux kill-pane -t "$WATCH_PANE" 2>/dev/null || true; fi
}

# vim on DIR's main.rs, with the watch pane beside it.
open_in() {
  local dir=$1
  touch "$dir/$MARKER"
  # -L too: a dangling link is still theirs, and writing would follow it.
  if [ ! -e "$dir/main.rs" ] && [ ! -L "$dir/main.rs" ]; then
    printf 'fn main() {\n    \n}\n' >"$dir/main.rs"
  fi
  write_project "$dir"
  cd "$dir"

  if [ -n "${TMUX:-}" ] && command -v tmux >/dev/null; then
    # A new pane starts from the tmux server's environment, not this shell's:
    # hand it this PATH so it sees the toolchain and `scratch`. Beside this
    # pane, which may not be the one in front by now.
    WATCH_PANE=$(tmux split-window -h -d -l 45% -P -F '#{pane_id}' \
      ${TMUX_PANE:+-t "$TMUX_PANE"} -c "$dir" -e "PATH=$PATH" -e "SCRATCH_OPENER=${TMUX_PANE:-}" \
      -e "SCRATCH_LOG=${SCRATCH_LOG:-}" -- scratch watch "$dir")
  else
    echo "scratch: not in tmux; in vim, <leader>r (or :make) compiles and runs" >&2
  fi
  # vim, not $EDITOR: the run-on-save and <leader>r bindings live in vim
  # (paulgsc/dotfiles pkgs/vim/scratch.vim), and a system $EDITOR such as
  # NixOS's default nano opened a scratchpad without them. SCRATCH_EDITOR
  # overrides it on purpose.
  "${SCRATCH_EDITOR:-vim}" "$dir/main.rs" || true
}

leave_cleanly() {
  trap cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

cmd_new() {
  leave_cleanly
  GONE_AFTER=$(mkscratch)
  open_in "$GONE_AFTER"
}

cmd_keep() {
  local dir=${1:?usage: scratch keep DIR}
  if [ -e "$dir/rust-project.json" ] && [ ! -e "$dir/$MARKER" ]; then
    die "$dir has a rust-project.json of its own, which scratch would replace; use another folder"
  fi
  mkdir -p -- "$dir"
  dir=$(realpath -- "$dir")
  leave_cleanly
  open_in "$dir"
}

case "${1:-new}" in
new) cmd_new ;;
keep) shift; cmd_keep "$@" ;;
run) shift; cmd_run "$@" ;;
watch) shift; cmd_watch "$@" ;;
check) shift; cmd_check "$@" ;;
-h | --help | help) usage ;;
*) die "unknown command: $1 (try scratch --help)" ;;
esac
