# shellcheck shell=bash
# soapcap — shared helpers, config loading, cleanup. Sourced by bin/soapcap.

# curl checks https certificates against /etc/ssl/cert.pem by default, which
# misses Apple's certificate blocklists (the eMudhra CA compromise of Oct 2026
# went unblocked there). macOS's curl can verify through the system's own
# trust settings instead; a curl without that backend ignores this.
export CURL_SSL_BACKEND=secure-transport

# ---- defaults (override via env or ~/.config/soapcap/config.sh) --------------
SOAPCAP_MIC_LABEL="${SOAPCAP_MIC_LABEL:-Therapist}"
SOAPCAP_SYSTEM_LABEL="${SOAPCAP_SYSTEM_LABEL:-Client}"
SOAPCAP_LOCALE="${SOAPCAP_LOCALE:-}"

# `note` (local SOAP/DAP/BIRP generation). gemma4-e4b (Gemma 4 E4B, on
# soapcap's own llama-server) is the default; `bonsai` is the other tested
# choice. Any Ollama tag works too but is untested with soapcap's prompts —
# see sc_model_catalog and README "Draft a note".
SOAPCAP_MODEL="${SOAPCAP_MODEL:-gemma4-e4b}"
SOAPCAP_FORMAT="${SOAPCAP_FORMAT:-soap}"
SOAPCAP_STYLE="${SOAPCAP_STYLE:-narrative}"
SOAPCAP_OLLAMA_HOST="${SOAPCAP_OLLAMA_HOST:-http://localhost:11434}"
# How many times `note` drafts before settling for a note with a section
# missing or empty (sc_generate_note). 1 turns the re-drafting off.
SOAPCAP_NOTE_ATTEMPTS="${SOAPCAP_NOTE_ATTEMPTS:-3}"
# The note's first line, e.g. "63 minutes, telehealth" (sc_session_line).
SOAPCAP_SESSION_TYPE="${SOAPCAP_SESSION_TYPE:-telehealth}"
# Where `session` saves a de-identified transcript, when asked to. Not
# ~/Documents, which iCloud Drive often syncs, and not a dot-folder, which
# note's file picker skips.
SOAPCAP_SAVE_DIR="${SOAPCAP_SAVE_DIR:-$HOME/soapcap/transcripts}"

# `deidentify` (local PII redaction, set up opt-in by tools/deidentify/
# install.sh — see README "De-identify"). No separate on/off toggle exists —
# the helper's absence is the toggle; sc_deidentify_transcript fails closed
# with an actionable message when it's missing. Its folder and helper are
# resolved after config.sh, below.

_sc_cfg="${SOAPCAP_CONFIG:-$HOME/.config/soapcap/config.sh}"
# shellcheck source=/dev/null
[ -f "$_sc_cfg" ] && . "$_sc_cfg"
# An entry left blank in config.sh means "the default", not "nothing".
SOAPCAP_MODEL="${SOAPCAP_MODEL:-gemma4-e4b}"
SOAPCAP_FORMAT="${SOAPCAP_FORMAT:-soap}"
SOAPCAP_STYLE="${SOAPCAP_STYLE:-narrative}"
SOAPCAP_NOTE_ATTEMPTS="${SOAPCAP_NOTE_ATTEMPTS:-3}"

# The engine behind gemma4-e4b and bonsai (lib/engine.sh): llama-server from
# PrismML's llama.cpp fork and the models' weights, set up by
# tools/models/install.sh. Resolved after config.sh so a SOAPCAP_ENGINE_DIR
# set there also moves the paths derived from it.
SOAPCAP_ENGINE_DIR="${SOAPCAP_ENGINE_DIR:-$HOME/.local/share/soapcap/engine}"
SOAPCAP_LLAMA_SERVER="${SOAPCAP_LLAMA_SERVER:-$SOAPCAP_ENGINE_DIR/llama.cpp/build/bin/llama-server}"
SOAPCAP_GEMMA_GGUF="${SOAPCAP_GEMMA_GGUF:-$SOAPCAP_ENGINE_DIR/gemma-4-E4B-it-Q4_K_M.gguf}"
SOAPCAP_BONSAI_GGUF="${SOAPCAP_BONSAI_GGUF:-$SOAPCAP_ENGINE_DIR/Ternary-Bonsai-2-27B-PTQ1_0.gguf}"
SOAPCAP_ENGINE_PORT="${SOAPCAP_ENGINE_PORT:-18080}"

# The de-identify helper, likewise after config.sh: a SOAPCAP_DEIDENTIFY_DIR
# set there (as tools/deidentify/install.sh says to, for a custom location)
# moves the helper too, unless SOAPCAP_DEIDENTIFY_BIN names one outright.
SOAPCAP_DEIDENTIFY_DIR="${SOAPCAP_DEIDENTIFY_DIR:-$HOME/.local/share/soapcap/deidentify}"
SOAPCAP_DEIDENTIFY_BIN="${SOAPCAP_DEIDENTIFY_BIN:-$SOAPCAP_DEIDENTIFY_DIR/soapcap-deidentify-helper}"

# ---- logging (everything human-facing goes to stderr; stdout is data) -------
sc_err()  { printf 'soapcap: %s\n' "$*" >&2; }
sc_info() { printf '%s\n' "$*" >&2; }
sc_die()  { sc_err "$*"; exit 1; }

# ---- cleanup ---------------------------------------------------------------
# Every temp file and directory soapcap makes is registered here and removed
# on every exit path (bin/soapcap's EXIT trap runs sc_cleanup): they hold
# yap's JSON, the transcript or the note. One list rather than a slot per
# caller, so a nested caller can't unregister another's directory.
SC_TMP_PATHS=()

sc_cleanup() {
  # The note model too: a background llama-server ignores the terminal's
  # Ctrl-C and would otherwise outlive soapcap holding ~6GB.
  sc_model_stop
  [ "${#SC_TMP_PATHS[@]}" -gt 0 ] && rm -rf "${SC_TMP_PATHS[@]}"
  SC_TMP_PATHS=()
}

# sc_tmpfile VAR — creates a private temp file, stores its path in VAR, and
# registers it for sc_cleanup.
sc_tmpfile() {
  local f
  f=$(mktemp) || { sc_err "could not create a temp file"; return 1; }
  SC_TMP_PATHS+=("$f")
  printf -v "$1" '%s' "$f"
}

# sc_tmpdir VAR — the same for a private (chmod 700) temp directory.
sc_tmpdir() {
  local d
  d=$(mktemp -d "${TMPDIR:-/tmp}/soapcap.XXXXXX") || { sc_err "could not create a temp directory"; return 1; }
  chmod 700 "$d" 2>/dev/null
  SC_TMP_PATHS+=("$d")
  printf -v "$1" '%s' "$d"
}

sc_need() {
  command -v "$1" >/dev/null 2>&1 || sc_die "required tool not found on PATH: $1"
}

# ---- alternate screen (soapcap session's guided display only) --------------
# Content drawn to the terminal's alternate screen buffer (what vim/less/htop
# use) is excluded from normal scrollback -- and therefore from
# window/session-restoration snapshots some terminal apps persist to disk
# independently of anything soapcap writes itself. sc_cmd_session displays a
# transcript and a drafted note, both PHI, directly on the terminal; without
# this, "nothing here was written to disk" was only ever a claim about
# soapcap's own files, not about the terminal app hosting the session.
sc_alt_screen_start() {
  [ -t 1 ] || return 0
  command -v tput >/dev/null 2>&1 || return 0
  tput smcup 2>/dev/null && SC_ALT_SCREEN=1
  return 0
}

# Also where the "press Enter" pause lives, not at the end of
# sc_cmd_session -- this runs from the same top-level EXIT trap that fires
# on every exit path, so an early sc_die() mid-session (capture failure, no
# speech detected, etc.) still gives the user a chance to read whatever was
# on screen before it vanishes, not just a clean finish.
sc_alt_screen_stop() {
  [ "${SC_ALT_SCREEN:-0}" = "1" ] || return 0
  if [ -t 0 ]; then
    printf '\nPress Enter to return to your normal terminal screen…' >&2
    read -r _ || true
  fi
  tput rmcup 2>/dev/null
  SC_ALT_SCREEN=0
  return 0
}

# sc_show TEXT — prints TEXT to stdout, word-wrapped to the terminal's width
# when stdout is a terminal, and unchanged otherwise (a pipe, a redirect).
# Display only: callers keep TEXT itself unwrapped for --out and the
# clipboard, so a pasted note keeps one line per paragraph.
#
# On session's full-screen display there is no scrollback, so text taller
# than the window would lose its top: that goes through `less` instead, kept
# on the same screen (-X) and barred from writing a history file or running
# anything (LESSHISTFILE, LESSSECURE).
sc_show() {
  # The size comes from the terminal itself (stty on /dev/tty): tput trusts
  # a COLUMNS variable over it, and a stale one wrapped at 80 in a wider pane.
  local size="" rows=0 w=0 text
  if [ -t 1 ]; then
    size=$(stty size </dev/tty 2>/dev/null)
    rows=${size% *}; w=${size#* }
    [ "${w:-0}" -gt 0 ] 2>/dev/null || w=$(tput cols 2>/dev/null)
  fi
  if ! [ "${w:-0}" -ge 20 ] 2>/dev/null; then
    printf '%s\n' "$1"
    return
  fi
  text=$(printf '%s\n' "$1" | fold -s -w "$w")
  if [ "${SC_ALT_SCREEN:-0}" = "1" ] && [ "${rows:-0}" -gt 5 ] 2>/dev/null \
       && command -v less >/dev/null 2>&1 \
       && [ "$(printf '%s\n' "$text" | wc -l)" -gt $((rows - 3)) ]; then
    printf '%s\n' "$text" | LESS="" LESSHISTFILE=- LESSSECURE=1 \
      less -X -P'?eEnd -- press q to continue:Space or the arrow keys scroll -- q to continue'
  else
    printf '%s\n' "$text"
  fi
}

# sc_write_file PATH TEXT — writes TEXT to PATH, creating its folder.
sc_write_file() {
  mkdir -p "$(dirname "$1")" && printf '%s\n' "$2" > "$1"
}

# sc_read_transcript COMMAND FILE — sets SC_INPUT to the transcript a command
# was given: FILE, else stdin (so commands compose with `live`/`transcribe`),
# else -- with a real terminal sitting there, where reading stdin would just
# hang waiting for typed input -- a file browsed for with fzf. Exits with an
# actionable message when there is nothing to read.
sc_read_transcript() {
  SC_INPUT=""
  local cmd="$1" file="$2"
  if [ -z "$file" ] && [ -t 0 ]; then
    file=$(sc_pick_transcript_file) \
      || sc_die "$cmd: no FILE given and nothing piped in. Pass a file, pipe a transcript in, or install fzf to browse for one (brew install fzf)."
    [ -n "$file" ] || sc_die "$cmd: no file selected"
  fi
  if [ -n "$file" ]; then
    [ -f "$file" ] || sc_die "no such file: $file"
    SC_INPUT=$(cat "$file")
  else
    SC_INPUT=$(cat)
  fi
  [ -n "$SC_INPUT" ] || sc_die "$cmd: empty transcript (pass a file, or pipe one in via stdin)"
}

# sc_to_clipboard TEXT — best-effort copy to the macOS clipboard via pbcopy.
# Note this is another place PHI can linger: most clipboard managers keep
# history. See README "Retention".
sc_to_clipboard() {
  if command -v pbcopy >/dev/null 2>&1; then
    printf '%s' "$1" | pbcopy
    sc_info "(copied to clipboard)"
  else
    sc_info "(pbcopy not found — could not copy to clipboard)"
    return 1
  fi
}

# ---- optional prompt/picker helpers (gum, fzf) ------------------------------
# Both are entirely optional. Every function here degrades to a plain
# `read`-based prompt (or a clear error) when the tool isn't installed —
# soapcap never requires either. Callers are expected to already know
# stdin is a real terminal (guard with `[ -t 0 ]`) before calling these.
#
# SOAPCAP_NO_GUM=1 forces the plain-prompt path in both functions below
# even when gum is present -- install.sh sets this for its one call into
# `soapcap model` (which would otherwise use gum, freshly installed by an
# earlier install.sh prompt, for that single interaction) so the whole
# installer stays plain-text throughout rather than switching styles
# partway through.

# sc_confirm PROMPT [no] — asks a yes/no question, defaulting to yes on bare
# Enter either way; with "no", to no (anything but a yes is a no). Returns 0
# for yes, 1 for no.
sc_confirm() {
  local prompt="$1" default="${2:-yes}"
  if [ -z "${SOAPCAP_NO_GUM:-}" ] && command -v gum >/dev/null 2>&1; then
    if [ "$default" = no ]; then
      gum confirm --default=false "$prompt"
    else
      gum confirm "$prompt"
    fi
    return $?
  fi
  local ans=""
  if [ "$default" = no ]; then
    printf '%s [y/N] ' "$prompt" >&2
    read -r ans || true
    case "$ans" in
      y|Y|yes|Yes|YES) return 0 ;;
      *)               return 1 ;;
    esac
  fi
  printf '%s [Y/n] ' "$prompt" >&2
  read -r ans || true
  case "$ans" in
    n|N|no|No) return 1 ;;
    *)         return 0 ;;
  esac
}

# sc_choose HEADER OPTION... — prints the chosen option to stdout. The
# plain-prompt fallback defaults to the first option on bare Enter, and
# also accepts a bare first letter (e.g. "k" for "keep") when that letter
# is unambiguous among the options given -- shown bracketed in the prompt
# ("[k]eep") only when it actually is unambiguous, so the hint is never
# misleading.
sc_choose() {
  local header="$1"; shift
  if [ -z "${SOAPCAP_NO_GUM:-}" ] && command -v gum >/dev/null 2>&1; then
    local picked
    picked=$(gum choose --header "$header" "$@") || true
    # Esc/Ctrl-C prints nothing: fall back to the first option, as the
    # plain prompt does on bare Enter, rather than handing back "".
    printf '%s\n' "${picked:-$1}"
    return
  fi
  local opt lc seen=" " unique=1
  for opt in "$@"; do
    lc=$(printf '%s' "${opt:0:1}" | tr '[:upper:]' '[:lower:]')
    case "$seen" in *" $lc "*) unique=0 ;; esac
    seen="$seen$lc "
  done
  local disp
  if [ "$unique" -eq 1 ]; then
    disp=""
    for opt in "$@"; do
      disp="${disp:+$disp/}[${opt:0:1}]${opt:1}"
    done
  else
    disp=$(IFS=/; echo "$*")
  fi
  printf '%s %s (default: %s) ' "$header" "$disp" "$1" >&2
  local ans=""
  read -r ans || true
  [ -z "$ans" ] && { printf '%s\n' "$1"; return; }
  for opt in "$@"; do
    [ "$ans" = "$opt" ] && { printf '%s\n' "$opt"; return; }
  done
  if [ "$unique" -eq 1 ] && [ "${#ans}" -eq 1 ]; then
    lc=$(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]')
    for opt in "$@"; do
      [ "$(printf '%s' "${opt:0:1}" | tr '[:upper:]' '[:lower:]')" = "$lc" ] && { printf '%s\n' "$opt"; return; }
    done
  fi
  printf '%s\n' "$1"
}

# sc_pick_transcript_file — browses SOAPCAP_TRANSCRIPT_DIR (default $HOME)
# for *.transcript(.txt) files via fzf and prints the chosen path to
# stdout. Only useful, and only invoked, when `note` is run with no FILE
# and nothing piped in. Fails (return 1) if fzf isn't installed — the
# caller reports that as a normal "pass a file or pipe one in" error, not
# a soapcap bug.
sc_pick_transcript_file() {
  command -v fzf >/dev/null 2>&1 || return 1
  local root="${SOAPCAP_TRANSCRIPT_DIR:-$HOME}"
  find "$root" -type d -name '.*' -prune -o \
       -type f \( -name '*.transcript' -o -name '*.transcript.txt' \) -print \
    2>/dev/null \
    | fzf --prompt="transcript> " --header="Pick a transcript for soapcap note" \
          --height=40% --reverse
}

sc_usage() {
  cat >&2 <<'EOF'
soapcap — on-device capture + transcription of a telehealth session, with
          local SOAP/DAP/BIRP note drafting

USAGE
  soapcap doctor                  Check OS/hardware, tools, and permissions
  soapcap live [opts]             Capture a live session -> transcript
  soapcap transcribe FILE [opts]  Transcribe an existing recording -> transcript
  soapcap note [FILE] [opts]      Transcript (FILE or stdin) -> SOAP/DAP/BIRP note
                                  via a local model
  soapcap deidentify [FILE] [opts]   Transcript (FILE or stdin) -> best-effort
                                  local PII redaction (needs tools/deidentify/install.sh)
  soapcap model [--host URL]      Show/pick the model session & note default
                                  to (gemma4-e4b or bonsai)
  soapcap session [opts]          Guided: capture, then offer to de-identify
                                  and draft a note — what soapcap.command runs
  soapcap version | help

WHILE RECORDING (live / session, when run from a real terminal)
  q, x, Ctrl-C          Stop for good (while paused too)
  p, space              Pause — nothing is captured until you resume (p again)

OPTIONS (live / session)
  --mic-label NAME      Label for your side of the call   (default: Therapist)
  --system-label NAME   Label for the other side          (default: Client)
  --locale CODE         Force a locale, e.g. en-US (transcribe takes it too)
  --no-dedupe           Keep mic/system audio bleed instead of dropping it
                        — see README "Without headphones"
  --clipboard           Also copy the result to the clipboard (pbcopy)

OPTIONS (live / transcribe)
  --out FILE            Write the transcript to FILE (default: stdout only)
  --keep-json FILE      Also write the raw yap JSON (segments + timings)

OPTIONS (note / session)
  --model NAME          gemma4-e4b (default) or bonsai — see OTHER MODELS
  --format soap|dap|birp Note format           (default: soap)
  --style STYLE         narrative (default), structured, or combined — see STYLES
  --host URL            Ollama server URL, for other models (default:
                        http://localhost:11434; anywhere else sends the
                        transcript off this Mac, with a warning)

OPTIONS (note only)
  --out FILE            Write the note to FILE (default: stdout only)
  --clipboard           Also copy the note to the clipboard (pbcopy)
  --duration MINUTES    Start the note with "MINUTES minutes, telehealth"
                        (session adds this line itself, from recording time)

OPTIONS (session only)
  --no-note              Skip drafting a note; just capture and print
  session's questions can be answered ahead of time in config.sh
  (SOAPCAP_SESSION_*) — see config.example.sh

OPTIONS (deidentify)
  --out FILE            Write the de-identified transcript to FILE (default: stdout)
  --clipboard            Also copy the result to the clipboard (pbcopy)

MODELS
  gemma4-e4b            Default. Gemma 4 E4B: fast, under two minutes for a
                        long session; ~5GB download.
  bonsai                Slower, more careful; ~6GB download, wants a 16GB+ Mac.
  Set either up with tools/models/install.sh NAME (install.sh offers both);
  the first one also builds a llama.cpp fork (Xcode command line tools).
  llama3.1:8b, the old default, is retired: re-run install.sh to replace it.

SOAP OBJECTIVE
  A SOAP note's Objective always comes from a second model pass: a
  mental-status summary in a fixed frame ("On time via video. ... No SI/HI
  reported."), with every style — so a SOAP note takes two passes (three
  with combined).

STYLES (structured and combined are experimental)
  narrative             Default. The model writes the note as prose.
  structured            The model fills in fields citing transcript lines;
                        soapcap checks them against the transcript and
                        writes the note. Briefer Subjective, complete Plan.
  combined              A narrative note plus a review of it: unverified
                        quotes, undocumented risk, and a checklist of
                        next steps and crisis steps. One extra pass.
                        Reviews print to stderr, never the note.

OTHER MODELS (untested)
  Any Ollama model works too, but soapcap's prompts haven't been
  tested with it — proofread its notes closely. Pull it, then name it:
    ollama pull qwen2.5:14b
    soapcap note --model qwen2.5:14b transcript.txt
  To make it stick, set SOAPCAP_MODEL="qwen2.5:14b" in
  ~/.config/soapcap/config.sh.

EXAMPLES
  soapcap session                                   # double-click via soapcap.command
  soapcap live | soapcap note
  soapcap live | soapcap deidentify | soapcap note
  soapcap transcribe call.m4a | soapcap note --format dap --out note.md

RETENTION
  By default nothing touches disk: the transcript (and note) print once to
  stdout and no working file survives the run. --out / --keep-json opt in to
  files, and --clipboard to the clipboard — all of which then hold PHI and
  are your responsibility to clear. session can also save a de-identified
  transcript to ~/soapcap/transcripts (SOAPCAP_SAVE_DIR) — only if you say
  so. Keep saved files out of folders that sync to iCloud or other clouds.
EOF
}
