# shellcheck shell=bash
# soapcap deidentify — local PII redaction via the de-identify helper.

# sc_deidentify_state BIN
#
# Whether the de-identify helper at BIN works: the one test doctor, install.sh
# and tools/deidentify/install.sh share. It gets the made-up sentence below
# (offline, as every run is) and must exit 0 with the name gone and the rest
# of the sentence back; --version alone answers even when the model or
# packages are missing. Sets SC_DEIDENTIFY_STATE to ok, absent (nothing
# executable at BIN), incomplete (exit 2: model or packages missing) or broken
# (anything else), and SC_DEIDENTIFY_EXIT to the helper's exit code. Always
# returns 0, so it is safe under set -e. Needs nothing else from lib/.
# shellcheck disable=SC2034  # read by doctor, install.sh, tools/deidentify/install.sh
sc_deidentify_state() {
  local out rc
  SC_DEIDENTIFY_STATE=absent; SC_DEIDENTIFY_EXIT=""
  [ -x "$1" ] || return 0
  out=$(printf 'My name is Jordan Fitzgerald.' | "$1" 2>/dev/null) && rc=0 || rc=$?
  SC_DEIDENTIFY_EXIT=$rc
  case "$rc:$out" in
    *Jordan*|*Fitzgerald*) SC_DEIDENTIFY_STATE=broken ;;
    "0:My name is "*)      SC_DEIDENTIFY_STATE=ok ;;
    2:*)                   SC_DEIDENTIFY_STATE=incomplete ;;
    *)                     SC_DEIDENTIFY_STATE=broken ;;
  esac
  return 0
}

# sc_deidentify_repair_offer [no] — once a run has found the helper's install
# unfinished (SC_DEIDENTIFY_UNFINISHED), offers to finish it now with
# tools/deidentify/install.sh. Asked only when a person is at the terminal
# (stdin and stderr both one) and the helper soapcap runs is the one that
# installer puts in place; bare Enter is a yes, or with "no" a no (as
# sc_confirm). The installer's output goes to the terminal, never down a
# pipe soapcap writes to. Returns 0 once the setup has finished; 1 when it
# wasn't offered, was declined, or failed (the installer has said why).
sc_deidentify_repair_offer() {
  [ "${SC_DEIDENTIFY_UNFINISHED:-}" = 1 ] && [ -t 0 ] && [ -t 2 ] || return 1
  [ "$SOAPCAP_DEIDENTIFY_BIN" = "$SOAPCAP_DEIDENTIFY_DIR/soapcap-deidentify-helper" ] || return 1
  # The question stays short: gum shows it on one line, cut at the window's
  # width.
  sc_info ""
  sc_info "De-identification's setup isn't finished; ${SC_ROOT:-.}/tools/deidentify/install.sh finishes it."
  sc_confirm "Run it now (a few minutes)?" "${1:-yes}" || return 1
  SOAPCAP_DEIDENTIFY_DIR="$SOAPCAP_DEIDENTIFY_DIR" "${SC_ROOT:-.}/tools/deidentify/install.sh" >&2 || return 1
  SC_DEIDENTIFY_UNFINISHED=""
  return 0
}

# sc_deidentify_transcript TEXT [note]
#
# Runs TRANSCRIPT through the de-identify helper (tools/deidentify: OpenMed's
# on-device PII model) and replaces detected PII with consistent,
# category-numbered bracket tokens ([FIRST_NAME_1], [PHONE_1], ...) --
# the helper does the actual detection and substitution; this function
# only strips/reattaches speaker labels around it. Deliberately does NOT
# follow this file's other text-transform helpers' "always succeeds, pure
# awk" shape: failing closed is the entire point here. A missing/crashed
# helper must produce NO output, not a pass-through of unredacted PHI --
# a silent no-op would be a worse failure than an error. On success sets
# SC_DEIDENTIFY_TRANSCRIPT and SC_DEIDENTIFY_SUMMARY (a one-line count,
# e.g. "redacted 4 span(s): FIRST_NAME x3, PHONE x1", straight from the
# helper's own stderr) and returns 0. On failure both are cleared, an
# actionable message goes to sc_err, and it returns 1 without exiting --
# same contract as sc_generate_note. A helper that exits 2 (its install
# didn't finish) also sets SC_DEIDENTIFY_UNFINISHED=1, which stays set for
# the rest of the run (see sc_deidentify_repair_offer). With "note" as the
# second argument TEXT is a drafted note, which has no speaker labels: every
# line goes to the helper whole (otherwise whatever came before a line's
# first ": " would be taken for a label and skipped).
sc_deidentify_transcript() {
  SC_DEIDENTIFY_TRANSCRIPT=""
  SC_DEIDENTIFY_SUMMARY=""
  local transcript="$1" kind="${2:-transcript}" bin="$SOAPCAP_DEIDENTIFY_BIN"

  if [ ! -x "$bin" ]; then
    sc_err "de-identify helper not found or not executable: $bin"
    sc_err "set it up with: ${SC_ROOT:-.}/tools/deidentify/install.sh"
    return 1
  fi

  # Split into (label, body) at the FIRST ": " per line -- the label is
  # NEVER sent to the helper and NEVER substituted, even if a configured
  # label happens to be a real name. A line with no colon is label=""
  # body=<whole line>, still processed. Labels held in a parallel array,
  # bodies concatenated with \n into $body_blob (order preserved).
  local -a labels=()
  local body_blob="" line label body first=1
  while IFS= read -r line; do
    label=""; body="$line"
    if [ "$kind" != note ]; then
      case "$line" in
        *': '*) label="${line%%: *}"; body="${line#*: }" ;;
      esac
    fi
    labels+=("$label")
    if [ "$first" -eq 1 ]; then body_blob="$body"; first=0
    else body_blob="$body_blob"$'\n'"$body"; fi
  done <<TRANSCRIPT
$transcript
TRANSCRIPT

  local errfile; sc_tmpfile errfile || return 1
  local redacted_body rc
  redacted_body=$(printf '%s' "$body_blob" | "$bin" 2>"$errfile")
  rc=$?
  local helper_stderr; helper_stderr=$(cat "$errfile"); rm -f "$errfile"

  # Exit 2: the install didn't finish. The helper's own message (OpenMed's,
  # which can read like an attack) isn't shown; running the helper by hand
  # prints it.
  if [ "$rc" -eq 2 ]; then
    SC_DEIDENTIFY_UNFINISHED=1
    sc_err "the de-identify helper's model or packages are not complete"
    sc_err "run ${SC_ROOT:-.}/tools/deidentify/install.sh again to finish setting it up"
    return 1
  elif [ "$rc" -ne 0 ]; then
    sc_err "de-identify helper failed: $helper_stderr"
    return 1
  fi
  SC_DEIDENTIFY_SUMMARY="$helper_stderr"

  # Re-zip: redacted_body has exactly as many lines as $labels has
  # entries (the helper never changes line count), so pair them back up
  # in order.
  local i=0 out="" redacted_line
  while IFS= read -r redacted_line; do
    label="${labels[$i]}"
    if [ -n "$label" ]; then redacted_line="$label: $redacted_line"; fi
    if [ "$i" -eq 0 ]; then out="$redacted_line"
    else out="$out"$'\n'"$redacted_line"; fi
    i=$((i + 1))
  done <<REDACTED
$redacted_body
REDACTED

  SC_DEIDENTIFY_TRANSCRIPT="$out"
  return 0
}

# soapcap deidentify [FILE] [--out FILE] [--clipboard]
#
# Reads a transcript (FILE, or stdin so it composes with `live`/`note`,
# e.g. `soapcap live | soapcap deidentify | soapcap note`) and runs it
# through sc_deidentify_transcript(). Takes its input the way `note` does
# (sc_read_transcript); there's one fixed detection model, so no
# --model/--format/--host.
sc_cmd_deidentify() {
  local file="" out="" clipboard=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --out)       out="${2:?--out needs a path}"; shift 2 ;;
      --clipboard) clipboard=1; shift ;;
      -h|--help)   sc_usage; return 0 ;;
      -*) sc_die "deidentify: unknown option: $1" ;;
      *)  file="$1"; shift ;;
    esac
  done

  sc_read_transcript deidentify "$file"
  local transcript="$SC_INPUT"

  # No pipefail is set (bin/soapcap: set -u only), but none is needed:
  # sc_die below exits before anything reaches this command's stdout, so
  # a downstream `| soapcap note` sees zero bytes and hits its own
  # existing "empty transcript" guard rather than a partial/bad note. An
  # unfinished helper install can be finished on the spot, and then the
  # transcript is de-identified as asked.
  if ! sc_deidentify_transcript "$transcript" \
       && ! { sc_deidentify_repair_offer && sc_deidentify_transcript "$transcript"; }; then
    sc_die "de-identification failed — see above. Nothing was printed, to avoid passing unredacted PHI downstream."
  fi
  local redacted="$SC_DEIDENTIFY_TRANSCRIPT"
  sc_info "$SC_DEIDENTIFY_SUMMARY"

  if [ -n "$out" ]; then
    sc_write_file "$out" "$redacted" || sc_die "couldn't write $out"
    sc_info "de-identified transcript written to: $out — best-effort only, review before treating as safe to share (see README \"De-identify\")"
  else
    printf '%s\n' "$redacted"
  fi
  [ "$clipboard" -eq 1 ] && sc_to_clipboard "$redacted"
  return 0
}
