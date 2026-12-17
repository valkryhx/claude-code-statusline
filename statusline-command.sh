#!/usr/bin/env bash
# statusline-command.sh — Claude Code status line
#
# Based on claude-hud@1.1.0 (MIT), patched to work on Windows/Git-Bash and to
# measure the context bar against the budget that actually applies.
#
# Patched vs upstream claude-hud@1.1.0:
#   1. jq bootstrap: a winget/locally installed jq is not always on the PATH
#      that Claude Code hands to Git Bash, so probe the known install dirs.
#   2. portable mtime: upstream tried `stat -f %m` (BSD) first; GNU stat accepts
#      -f as "show filesystem status" and exits 0, so the `stat -c %Y` fallback
#      never fired and the cache arithmetic blew up. Order is reversed + guarded.
#   3. context budget: upstream divides by .context_window.context_window_size,
#      which comes from Claude Code's model catalog rather than from your proxy
#      config. CLAUDE_CODE_AUTO_COMPACT_WINDOW is the window that actually fires,
#      so measure against that. See docs/why-the-context-bar-was-wrong.md.
#   4. richer context line: token counts and prompt-cache health from the
#      statusLine JSON payload (context_window.*, prompt_cache.*).

input=$(cat)

# --- 0. jq bootstrap -------------------------------------------------------
if ! command -v jq >/dev/null 2>&1; then
  for d in \
    "$HOME/AppData/Local/Microsoft/WinGet/Links" \
    "/c/Program Files/jq" \
    "/c/ProgramData/chocolatey/bin" \
    "/usr/bin" \
    "/usr/local/bin"
  do
    if [ -x "$d/jq.exe" ] || [ -x "$d/jq" ]; then
      PATH="$d:$PATH"
      break
    fi
  done
fi

reset=$'\033[0m'
# The three semantic marks -- additions, untracked, deletions -- and the cache
# hit rate's three zones share these. One definition each, so "good" is the same
# green whether it is a `+216` or a `hit 99%`, and a terminal theme that remaps
# ANSI 32 cannot turn half the row into a different palette.
#
# True colour rather than `32`/`31`/`33`: the rest of the line is 24-bit, and a
# terminal's own green is usually far more saturated than the pale ramp beside
# it, which made the git marks the loudest thing on a row they should only
# annotate.
green=$'\033[38;2;126;214;158m'
yellow=$'\033[38;2;226;184;88m'
red=$'\033[38;2;226;122;122m'
dim=$'\033[2m'
# A thin vertical rule between columns. Deliberately not dimmed: at 2m it reads
# as a smudge between two runs of spaces rather than as a boundary, which is
# worse than no rule at all. True colour for the same reason as the marks above;
# `90` is a themed grey that can land anywhere from black to white.
sep=$'\033[38;2;110;116;126m│\033[0m'

# The per-call trio (cache / in / out) gets one hue per figure so the group reads
# as a set at a glance, without the saturated primaries that glare against a dark
# background. Each hue comes in three weights, and the weight is what makes the
# number read as a number rather than as part of a word:
#
#   label  the word, at roughly a third of the value's brightness -- present but
#          clearly subordinate
#   value  bold and near the top of the hue's range, so the eye lands on digits
#   unit   the `k`, back down at label weight: it repeats identically every turn,
#          so it should not compete with the number it qualifies
#
# `out` is the only warm note on the row -- it marks the one figure that is not
# input, which is what makes the group scannable without reading the labels.
c_cache_v=$'\033[1m\033[38;2;176;226;240m'   # aqua
c_cache_l=$'\033[38;2;74;116;130m'
c_in_v=$'\033[1m\033[38;2;198;204;255m'      # periwinkle
c_in_l=$'\033[38;2;88;96;148m'
c_out_v=$'\033[1m\033[38;2;250;212;172m'     # amber
c_out_l=$'\033[38;2;140;106;72m'

# The cumulative figure on the left of the rule stays neutral: it is the number
# the bar above it already draws, so giving it a hue would put a fourth colour
# on a row whose point is that the three per-call figures are the coloured ones.
# It is still bold-and-dim pair, so it reads as a number rather than as text.
ctx_v=$'\033[1m'
ctx_u=$'\033[38;2;132;138;148m'

# Line 1's two variable values, same treatment as the token figures: bold, in a
# hue of their own, with their fixed companion words left dim. The branch is the
# louder of the two -- it is the only field that changes when you switch lines of
# work -- while the directory stays quiet enough to be read only when wanted.
# The branch hue is a cool teal, deliberately not the bar's blue: line 1 is
# identity, line 2 is budget, and sharing a hue would blur that split.
c_branch_v=$'\033[1m\033[38;2;148;226;213m'   # teal
c_clean=$'\033[38;2;110;136;132m'             # dim teal, for "clean"
c_dir=$'\033[38;2;150;156;168m'               # quiet grey for the path

# A shared dim neutral for the small fixed words that caption a value (`hit`,
# `clean`, `no git`). One definition, so every caption on the row recedes by the
# same amount instead of each picking its own grey.
c_label=$'\033[38;2;118;124;134m'

# One jq invocation for every payload field. Each separate `jq` call costs a
# full process start (~100ms on Windows) and this script re-runs every
# refreshInterval, so the fields are read in a single pass.
#
# Fields are joined with \x1f (unit separator), NOT tabs: tab is shell
# whitespace, so `read` with IFS=$'\t' collapses runs of empty fields and every
# later variable shifts left. That silently swapped model tier and output tokens
# whenever used_percentage was absent.
#
# Paths are converted inside jq rather than with `tr` afterwards, because @tsv
# escapes a backslash as `\\` and `tr` would then produce a doubled slash.
#
# `cache_read_tokens` is the per-call cache-read input. It is reported because
# `total_input_tokens` is NOT a per-call figure: CC describes it as the tokens
# currently in the context window, cumulative. The per-call input is
# `current_usage.input_tokens` (+ cache_creation), which is what pairs with the
# per-call `total_output_tokens`.
  # `-n` is required: the payload arrives through --argjson, not stdin, and
  # without it jq reads an empty stdin, runs its filter zero times, and exits 0
  # with no output -- a silent blank rather than an error.
IFS=$(printf '\037') read -r model cwd effort thinking transcript cw_size used_tokens cache_warm cache_hit used_pct tier out_tokens in_tokens cache_read_tokens <<EOF
$(jq -nr --argjson p "$input" '[
  ($p.model.display_name // ""),
  (($p.workspace.current_dir // $p.cwd // ".") | gsub("\\\\"; "/")),
  ($p.effort.level // ""),
  ($p.thinking.enabled // ""),
  (($p.transcript_path // "") | gsub("\\\\"; "/")),
  ($p.context_window.context_window_size // ""),
  ($p.context_window.total_input_tokens // ""),
  # NOT `// ""` here. The jq alternative operator treats `false` as empty, so
  # `false // ""` yields "" and a cold cache would read as "field absent" --
  # the `cold` note could never fire. Only `null` means absent for a boolean.
  (if $p.prompt_cache.warm == null then "" else ($p.prompt_cache.warm | tostring) end),
  ($p.prompt_cache.hit_ratio // ""),
  ($p.context_window.used_percentage // ""),
  ($p.model.id // ""),
  ($p.context_window.total_output_tokens // ""),
  (if $p.context_window.current_usage == null then ""
   else (($p.context_window.current_usage.input_tokens // 0)
         + ($p.context_window.current_usage.cache_creation_input_tokens // 0))
   end),
  ($p.context_window.current_usage.cache_read_input_tokens // "")
] | map(tostring) | join("\u001f")' 2>/dev/null)
EOF
[ -z "$model" ] && model="Unknown"

# `.model.display_name` is the model Claude Code *asked for*, not the one that
# answered. Behind a gateway, router or cc-switch the request name (e.g.
# claude-opus-5) is rewritten upstream, so the label can name a model you are
# not running. The transcript records both: `requestedModel` is the request,
# `message.model` is what the API returned.
#
# The display shows the configured route when there is one, since that is what
# the user set and what identifies the upstream, and the answered model when it
# differs. Nothing here is hardcoded: the configured name comes from the
# ANTHROPIC_DEFAULT_*_MODEL_NAME env vars that cc-switch writes, selected by
# which tier the request belongs to.
#
# Cost note: reading the transcript is cheap (one tail); it rides on the git
# bash start this script has already paid.
answered_model=""
if [ -n "$transcript" ] && [ -r "$transcript" ]; then
  # One awk instead of `tail | grep | tail | grep | tail | sed`: every stage of
  # that pipeline was a fork, five of them for what is one backward scan. The
  # window stays at 200 lines -- a transcript runs to tens of MB, so scanning
  # the whole file to find a model name would cost far more than it saves.
  # 200 lines is enough because tool results are stored by reference, not
  # inline, so the last assistant record is always near the end.
  answered_model=$(
    tail -n 200 "$transcript" 2>/dev/null | awk '
      /"type":"assistant"/ {
        line = $0
        while (match(line, /"model":"[^"]*"/)) {
          last = substr(line, RSTART + 9, RLENGTH - 10)
          line = substr(line, RSTART + RLENGTH)
        }
      }
      END { print last }
    '
  )
fi

# Which tier is this session running? payload .model.id is the request name,
# e.g. claude-opus-5 -> the OPUS slot that cc-switch aliases to the real model.
# Lowercased with bash expansion; the model id is ASCII so a byte-wise case
# mapping is exact, and it avoids a fork.
tier_lc=""
if [ -n "$tier" ]; then
  for (( ti = 0; ti < ${#tier}; ti++ )); do
    tc=${tier:ti:1}
    case "$tc" in
      A) tc=a ;; B) tc=b ;; C) tc=c ;; D) tc=d ;; E) tc=e ;; F) tc=f ;;
      G) tc=g ;; H) tc=h ;; I) tc=i ;; J) tc=j ;; K) tc=k ;; L) tc=l ;;
      M) tc=m ;; N) tc=n ;; O) tc=o ;; P) tc=p ;; Q) tc=q ;; R) tc=r ;;
      S) tc=s ;; T) tc=t ;; U) tc=u ;; V) tc=v ;; W) tc=w ;; X) tc=x ;;
      Y) tc=y ;; Z) tc=z ;;
    esac
    tier_lc="${tier_lc}${tc}"
  done
fi
tier=$tier_lc
configured_model=""
case "$tier" in
  *opus*)   configured_model=$ANTHROPIC_DEFAULT_OPUS_MODEL_NAME ;;
  *sonnet*) configured_model=$ANTHROPIC_DEFAULT_SONNET_MODEL_NAME ;;
  *haiku*)  configured_model=$ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME ;;
  *fable*)  configured_model=$ANTHROPIC_DEFAULT_FABLE_MODEL_NAME ;;
esac
[ -z "$configured_model" ] && configured_model="$ANTHROPIC_MODEL"

# Label: configured route when known, else the answered model, else the
# payload name. Append the answered model only when it adds information.
if [ -n "$configured_model" ]; then
  model_label="$configured_model"
  if [ -n "$answered_model" ] && [ "$answered_model" != "$configured_model" ]; then
    model_label="${model_label} → ${answered_model}"
  fi
elif [ -n "$answered_model" ]; then
  model_label="$answered_model"
else
  model_label="$model"
fi

model_str="${model_label}"
if [ -n "$effort" ]; then
  model_str="${model_str} · ${effort}"
fi
if [ "$thinking" = "true" ]; then
  model_str="${model_str} · thinking"
fi

branch=$(git -C "$cwd" rev-parse --abbrev-ref HEAD 2>/dev/null)
if [ -n "$branch" ]; then
  # The branch name is a value, not a label: it changes as you switch branches
  # and it is the one field on this row that says which line of work you are on.
  # Bold plus its own hue lifts it off the row the same way the token figures are
  # lifted on line 2 -- the row keeps one highlighting idiom instead of two.
  # `stream` stays cool and distinct from the bar's blue so the two rows do not
  # read as one continuous ramp.
  branch_str="${c_branch_v}${branch}${reset}"
  # Untracked files are counted too. `git diff --shortstat HEAD` ignores them,
  # so a project whose new files are not yet added showed +0/-0 while plainly
  # having changes -- indistinguishable from a clean tree. numstat lists
  # per-file line deltas; untracked files have no diff, so they are counted by
  # number instead of by line.
  #
  # One awk yields both totals. Splitting them into separate `printf | awk`
  # calls meant two extra forks for arithmetic on a list already in a variable;
  # the here-string keeps the shell from forking a `printf` as well.
  added=0
  deleted=0
  numstat=$(git -C "$cwd" diff --numstat HEAD 2>/dev/null)
  if [ -n "$numstat" ]; then
    read -r added deleted <<EOF2
$(awk '{ if ($1 ~ /^[0-9]+$/) a += $1; if ($2 ~ /^[0-9]+$/) d += $2 } END { print a + 0, d + 0 }' <<< "$numstat")
EOF2
  fi
  untracked=$(git -C "$cwd" ls-files --others --exclude-standard 2>/dev/null | wc -l | tr -d ' ')
  case "$untracked" in
    '' | *[!0-9]*) untracked=0 ;;
  esac
  if [ "$untracked" -gt 0 ]; then
    git_info="${branch_str} ${green}+${added}${reset}/${red}-${deleted}${reset} ${yellow}?${untracked}${reset}"
  elif [ "$added" -eq 0 ] && [ "$deleted" -eq 0 ]; then
    git_info="${branch_str} ${c_clean}clean${reset}"
  else
    git_info="${branch_str} ${green}+${added}${reset}/${red}-${deleted}${reset}"
  fi
else
  git_info="${c_clean}no git${reset}"
fi

# Project directory, shown relative to $HOME as ~/... when it lives there.
# `cwd` already has forward slashes (converted inside the jq pass), so only the
# drive-letter form is needed for the $HOME comparison: Git Bash spells the home
# dir as /c/Users/... while CC sends C:/Users/...
# Sets `posix_out`. The drive letter is lowercased with bash parameter
# expansion rather than `printf | tr`, which was two forks per call for one
# character.
to_posix() {
  case "$1" in
    [A-Za-z]:/*)
      local drive=${1%%:*}
      local rest=${1#?:}
      local lower
      case "$drive" in
        A) lower=a ;; B) lower=b ;; C) lower=c ;; D) lower=d ;; E) lower=e ;;
        F) lower=f ;; G) lower=g ;; H) lower=h ;; I) lower=i ;; J) lower=j ;;
        K) lower=k ;; L) lower=l ;; M) lower=m ;; N) lower=n ;; O) lower=o ;;
        P) lower=p ;; Q) lower=q ;; R) lower=r ;; S) lower=s ;; T) lower=t ;;
        U) lower=u ;; V) lower=v ;; W) lower=w ;; X) lower=x ;; Y) lower=y ;;
        Z) lower=z ;; *) lower=$drive ;;
      esac
      posix_out="/${lower}${rest}"
      ;;
    *) posix_out=$1 ;;
  esac
}
to_posix "$cwd";  cwd_posix=$posix_out
to_posix "$HOME"; home_posix=$posix_out
case "$cwd_posix" in
  "$home_posix")   dir_disp="~" ;;
  "$home_posix"/*) dir_disp="~${cwd_posix#"$home_posix"}" ;;
  *)               dir_disp="$cwd" ;;
esac
path_info="${c_dir}${dir_disp}${reset}"
# --- Context budget --------------------------------------------------------
# Claude Code's .context_window.context_window_size comes from its model
# catalog, not from your proxy config: the claude-opus-5 entry declares a 1M
# native window, so CC reports 1000000 even when the real usable budget is
# smaller. The window that actually fires is the auto-compact window, which
# cc-switch pins via CLAUDE_CODE_AUTO_COMPACT_WINDOW (verified present in this
# script's environment). Measure against that, or the bar reads 11% while a
# third of the budget is already gone.
# cw_size / used_tokens / hit_ratio come from the single jq pass at the top.
budget=$cw_size
acw=$CLAUDE_CODE_AUTO_COMPACT_WINDOW
case "$acw" in
  '' | *[!0-9]*) ;;   # unset, or not a plain integer: keep the catalog window
  *)
    if [ -n "$cw_size" ] && [ "$acw" -gt 0 ] && [ "$acw" -lt "$cw_size" ]; then
      budget=$acw
    fi
    ;;
esac

if [ -n "$used_tokens" ] && [ -n "$budget" ] && [ "$budget" -gt 0 ] 2>/dev/null; then
  used_int=$(( (used_tokens * 100 + budget / 2) / budget ))
else
  used_int=${used_pct%%.*}
  [ -z "$used_int" ] && used_int=0
fi

# Visible width, ignoring ANSI escapes and counting wide characters as 2 so the
# column budget below matches what the terminal actually draws.
#
# Pure bash on purpose. The obvious implementation pipes through sed + awk, which
# is two forks per call -- and this is called for every group on every render,
# each time on a string that can be a few hundred bytes. At ~16 ms per fork on
# this platform that was the single largest cost in the script, for arithmetic
# bash does for free.
#
# Sets `vis_w` rather than printing, so callers do not need a command
# substitution around it. Defined here, ahead of the bar, because the bar's cell
# count is derived from the width of the group it sits under.
declare -A _wcache=()
vis_width() {
  local s=$1 plain="" n=0 ch width i
  # Results are cached by the exact cell string. The narrow-terminal ladder
  # rebuilds the grid up to seven times per render and most cells are unchanged
  # between rounds, so without this the same few hundred bytes were rescanned on
  # every iteration. A string is immutable, so the cache cannot go stale.
  if [ -n "${_wcache[$s]+set}" ]; then
    vis_w=${_wcache[$s]}
    return
  fi
  # Strip CSI ... m sequences with a linear scan.
  #
  # A single `${s//$'\033'\[*([0-9;?])[a-zA-Z]/}` looks tidier and runs in C, but
  # extglob backtracks catastrophically on this input: the bar alone is ~40
  # escapes back to back, and matching them cost 2.7 s. A plain left-to-right
  # scan is O(n) with no backtracking, and the escape bytes are a small share of
  # the string.
  local len=${#s} i=0 ch
  i=0
  while [ "$i" -lt "$len" ]; do
    ch=${s:i:1}
    if [ "$ch" = $'\033' ] && [ "${s:i+1:1}" = "[" ]; then
      i=$((i + 2))
      while [ "$i" -lt "$len" ]; do
        ch=${s:i:1}
        i=$((i + 1))
        case "$ch" in
          [0-9] | ';' | '?') ;;
          *) break ;;
        esac
      done
      continue
    fi
    plain="${plain}${ch}"
    i=$((i + 1))
  done

  # Every ASCII character is one cell, so their count is the string length minus
  # the non-ASCII ones. Extracting the non-ASCII remainder is also a C-speed
  # parameter expansion, and leaves only a handful of characters to classify --
  # the rules, the separators, the bar glyphs -- rather than every character of
  # a few-hundred-byte line.
  local nonascii=${plain//[[:ascii:]]/}
  # Start at the non-ASCII count, not zero: each of those is one cell at
  # minimum, and the wide ones get a second cell below.
  n=${#nonascii}

  # Of those, add one more cell each for the ones a terminal renders
  # double-width: East Asian Wide and Fullwidth. Treating every non-ASCII
  # character as wide -- which is what this did -- made the 32 block glyphs of
  # the bar count as 64 cells, and every padded column inherited the error, so
  # the two rows' rules could never line up.
  #
  # Not a full UAX #11 implementation: no combining marks, no emoji ZWJ
  # sequences. Emoji are not emitted here, and a combining mark in a path is
  # rare enough that a one-cell error beats a fork per character.
  len=${#nonascii}
  i=0
  while [ "$i" -lt "$len" ]; do
    ch=${nonascii:i:1}
    # Leading-quote form asks printf for the character's code point.
    printf -v cp '%d' "'$ch"
    if { [ "$cp" -ge 4352 ] && [ "$cp" -le 4447 ]; } ||     # Hangul Jamo
       { [ "$cp" -ge 11904 ] && [ "$cp" -le 12350 ]; } ||   # CJK radicals, Kangxi
       { [ "$cp" -ge 12353 ] && [ "$cp" -le 13311 ]; } ||   # Kana, CJK compat
       { [ "$cp" -ge 13312 ] && [ "$cp" -le 19903 ]; } ||   # CJK Ext A
       { [ "$cp" -ge 19968 ] && [ "$cp" -le 40959 ]; } ||   # CJK Unified
       { [ "$cp" -ge 40960 ] && [ "$cp" -le 42191 ]; } ||   # Yi
       { [ "$cp" -ge 44032 ] && [ "$cp" -le 55203 ]; } ||   # Hangul syllables
       { [ "$cp" -ge 63744 ] && [ "$cp" -le 64255 ]; } ||   # CJK compat ideographs
       { [ "$cp" -ge 65072 ] && [ "$cp" -le 65103 ]; } ||   # CJK compat forms
       { [ "$cp" -ge 65280 ] && [ "$cp" -le 65376 ]; } ||   # Fullwidth forms
       { [ "$cp" -ge 65504 ] && [ "$cp" -le 65510 ]; }      # Fullwidth signs
    then
      n=$((n + 1))
    fi
    i=$((i + 1))
  done
  # ASCII contributes one cell each; the non-ASCII ones were counted above.
  n=$(( n + ${#plain} - ${#nonascii} ))
  vis_w=$n
  _wcache[$s]=$n
}

# --- Bar width -------------------------------------------------------------
# The bar is the first column's second row, so its length is chosen to line up
# with the model name above it: as many cells as fit, less the ` NNN%` suffix
# that follows it. A fixed 20-cell bar left a dead gap the width of the model
# name on any short name, and under-filled the column on a long route.
#
# Clamped at both ends. Below 20 the gauge stops being readable as a proportion.
# Above 44 it stops being a gauge and becomes the whole line, so a very long
# gateway route is the one case where a gap is left after the bar rather than
# stretching it -- 44 cells is already at the limit of what the eye reads as a
# single proportion.
#
# The terminal width is the harder ceiling: a bar sized to the model name alone
# overflows a narrow terminal no matter how the grid sheds columns, because the
# bar is in column 1 and column 1 is never dropped. The `- 9` leaves room for
# the rule and the leading spaces of column 2.
term_cols=${COLUMNS:-0}
case "$term_cols" in
  '' | *[!0-9]*) term_cols=0 ;;
esac

vis_width "$model_str"
bar_cells=$(( vis_w - 5 ))
[ "$bar_cells" -lt 20 ] && bar_cells=20
[ "$bar_cells" -gt 44 ] && bar_cells=44
if [ "$term_cols" -gt 0 ]; then
  fit=$(( term_cols - 9 ))
  [ "$fit" -lt 20 ] && fit=20
  [ "$bar_cells" -gt "$fit" ] && bar_cells=$fit
fi

bar_filled=$(( (used_int * bar_cells + 50) / 100 ))
bar_empty=$(( bar_cells - bar_filled ))
[ "$bar_empty" -lt 0 ] && bar_empty=0
[ "$bar_filled" -gt "$bar_cells" ] && bar_filled=$bar_cells

# Per-cell gradient, true-colour. Each filled cell interpolates between colour
# stops by its own position along the bar, so the ramp is continuous instead of
# quantised to a handful of 256-colour slots (which banded visibly at two cells
# per step).
#
# Palette is selectable with CLAUDE_BAR. Every ramp starts cool and ends warm so
# high usage reads as heat even before you parse the percentage; what changes is
# how loud the journey is.
#
#   sky      ice -> pale azure -> airy blue, light at every fill level (default)
#   rose     pale pink -> rose -> cherry -> crimson
#   plasma   cyan -> violet -> magenta -> rose
#   aurora   mint -> sky -> indigo -> orchid
#   sunset   sand -> coral -> magenta -> plum
#   neon     lime -> cyan -> electric violet -> hot pink
#   sage     muted green -> brick, the low-glare option
#   slate    grey -> near white, monochrome
bar_theme=${CLAUDE_BAR:-sky}
case "$bar_theme" in
  sky)    stops=(226 244 254  199 232 253  167 217 252  135 200 249  104 180 243) ;;   # ice->pale azure->airy blue
  rose)   stops=(255 182 213  251 113 133  244 63 94  220 38 60  153 27 27) ;;
  plasma) stops=(34 211 238  99 102 241  168 85 247  236 72 153) ;;   # cyan->violet->magenta->rose
  aurora) stops=(52 211 153  56 189 248  79 70 229  232 121 249) ;;   # mint->sky->indigo->orchid
  sunset) stops=(251 191 36  251 146 60  244 63 94  192 38 211) ;;    # amber->coral->rose->plum
  neon)   stops=(163 230 53  34 211 238  139 92 246  255 0 128) ;;    # lime->cyan->violet->hotpink
  sage)   stops=(120 160 106 156 168 96 214 176 84 198 118 74 168 74 72) ;;
  slate)  stops=(110 118 128 156 164 174 208 212 218) ;;
  *)      stops=(226 244 254  199 232 253  167 217 252  135 200 249  104 180 243) ;;
esac

# Interpolate one position along the ramp, all three channels at once.
#
# Stops are evenly spaced; the segment index is pos*(n-1)/100 and the fraction is
# what remains inside that segment, so pos=100 lands exactly on the last stop.
#
# The segment lookup and the fraction are the same for R, G and B -- they depend
# only on `pos`. Computing them once per cell instead of once per channel is
# three times less arithmetic, which matters now that a cell run is up to 44
# wide rather than a fixed 20.
#
# Writes into `rgb_r` / `rgb_g` / `rgb_b` instead of printing, and is therefore
# called directly rather than through `$(...)`. That matters more than it looks:
# a command substitution forks a subshell, and on this platform a fork costs
# ~16 ms, so wrapping each channel in one accounted for roughly a third of the
# whole script's runtime.
rgb_at() {
  local pos=$1
  local n=$(( ${#stops[@]} / 3 ))
  local seg=$(( pos * (n - 1) / 100 ))
  [ "$seg" -ge $(( n - 1 )) ] && seg=$(( n - 2 ))
  local lo=$(( seg * 100 / (n - 1) ))
  local hi=$(( (seg + 1) * 100 / (n - 1) ))
  local frac=$(( hi > lo ? (pos - lo) * 100 / (hi - lo) : 100 ))
  [ "$frac" -lt 0 ] && frac=0
  [ "$frac" -gt 100 ] && frac=100
  local a0=$(( stops[seg * 3] ))
  local b0=$(( stops[(seg + 1) * 3] ))
  local a1=$(( stops[seg * 3 + 1] ))
  local b1=$(( stops[(seg + 1) * 3 + 1] ))
  local a2=$(( stops[seg * 3 + 2] ))
  local b2=$(( stops[(seg + 1) * 3 + 2] ))
  rgb_r=$(( a0 + (b0 - a0) * frac / 100 ))
  rgb_g=$(( a1 + (b1 - a1) * frac / 100 ))
  rgb_b=$(( a2 + (b2 - a2) * frac / 100 ))
}

bar=""
i=0
while [ "$i" -lt "$bar_filled" ]; do
  # Position of this cell along the *whole* bar, so a 40% bar stops at 40% of
  # the ramp rather than always reaching the end colour.
  cell_pos=$(( (i + 1) * 100 / bar_cells ))
  rgb_at "$cell_pos"
  bar="${bar}"$'\033'"[38;2;${rgb_r};${rgb_g};${rgb_b}m█"
  i=$((i + 1))
done
if [ "$bar_empty" -gt 0 ]; then
  # The unfilled run is a translucent metallic track.
  #
  # Terminals have no alpha, so translucency is done the way a terminal can: the
  # light-shade glyph ░ fills only ~25% of the cell, letting the background read
  # through -- that IS the transparency. The earlier ░ bar looked like noise
  # because it paired the sparse glyph with a dim colour; the sparse glyph needs
  # a bright ink to read as glass rather than grit.
  #
  # Metal comes from a sheen that runs along the track: a bright pale-blue at the
  # leading edge (where the fill ends, as if catching light) deepening toward the
  # far end. The blue lean keeps it in the same family as the sky ramp; the fade
  # is shallow, so the unfilled run stays airy rather than turning into a dark bar.
  #
  # CLAUDE_BAR_TRACK overrides the bright end as "r;g;b".
  tail_cells=""
  track_hi=${CLAUDE_BAR_TRACK:-186;210;232}
  tr_hi_r=${track_hi%%;*}
  tr_rest=${track_hi#*;}
  tr_hi_g=${tr_rest%%;*}
  tr_hi_b=${tr_rest#*;}
  fade_span=$bar_empty
  [ "$fade_span" -gt 1 ] && fade_span=$(( bar_empty - 1 ))
  i=0
  while [ "$i" -lt "$bar_empty" ]; do
    # Fall to ~62% of the bright end across the track, so the sheen has a
    # direction without the far end going dark -- the run should stay light.
    fade=$(( 100 - i * 38 / fade_span ))
    tr_r=$(( tr_hi_r * fade / 100 ))
    tr_g=$(( tr_hi_g * fade / 100 ))
    tr_b=$(( tr_hi_b * fade / 100 ))
    tail_cells="${tail_cells}"$'\033'"[38;2;${tr_r};${tr_g};${tr_b}m░"
    i=$((i + 1))
  done
  bar="${bar}${tail_cells}"
fi
bar="${bar}${reset}"

# The percentage takes the ramp's own colour at its position, so the number and
# the bar never disagree about which zone you are in. Lifted toward white
# proportional to how dark the stop is, so every position ends up with roughly
# the same legibility instead of the pale end reading bright and the red end
# reading muddy.
pct_pos=$used_int
[ "$pct_pos" -gt 100 ] && pct_pos=100
rgb_at "$pct_pos"
pct_r=$rgb_r
pct_g=$rgb_g
pct_b=$rgb_b
# Lift = how much headroom the darkest channel has. A pale stop needs almost
# none; the crimson end needs a lot to stay readable on a dark background.
pct_min=$pct_r
[ "$pct_g" -lt "$pct_min" ] && pct_min=$pct_g
[ "$pct_b" -lt "$pct_min" ] && pct_min=$pct_b
pct_lift=$(( 210 - pct_min ))
[ "$pct_lift" -lt 20 ] && pct_lift=20
[ "$pct_lift" -gt 62 ] && pct_lift=62
pct_r=$(( pct_r + (255 - pct_r) * pct_lift / 100 ))
pct_g=$(( pct_g + (255 - pct_g) * pct_lift / 100 ))
pct_b=$(( pct_b + (255 - pct_b) * pct_lift / 100 ))
bar_color=$'\033'"[38;2;${pct_r};${pct_g};${pct_b}m"

# The bar carries only the visual plus its percentage; line 2 spells out the
# token counts, so repeating them here would just be noise.
#
# The percentage sits in a fixed 3-cell field. `5%` and `100%` are the same
# reading at different scales but one and three cells wide, so an unpadded field
# moved the bar's right edge as the budget moved -- the gauge itself appearing to
# breathe. Right-aligned, the digits stay put against the trailing space.
printf -v pct_field '%3d%%' "$used_int"
context_bar="${bar} ${bar_color}${pct_field}${reset}"

# Seed the width cache with the one string whose width is already known exactly.
# `context_bar` is `bar_cells` glyphs, a space, and a fixed 4-cell percentage
# field -- so measuring it would be a scan over ~780 bytes of escapes to learn a
# number this script just computed. It is also the string that made the wider bar
# cost +80 ms: the grid measures it once per ladder step, and each cold measure
# scales with the escape bytes.
_wcache[$context_bar]=$(( bar_cells + 5 ))

# Prompt-cache hit rate, from `.prompt_cache.hit_ratio`.
#
# This is a SESSION-WIDE figure, not this call's: CC keeps a ledger of every
# main-conversation request and accumulates cacheRead / cacheCreation / input
# tokens across them (m0494:1963, `summary()` at m0494:1983-1995), so the ratio
# is cache_read / (cache_read + cache_creation + uncached input) over the whole
# session. It is the field's own documented meaning ("cache_read / (cache_read
# + cache_creation + uncached input), 0-1", m0591:111909). For a single call's
# cache read, that is the `cache` figure to the left, which comes from
# `current_usage.cache_read_input_tokens` and is NOT divided by anything.
#
# The label therefore reads `hit`, not `warm`: `warm` is a different field
# in the same object (`.prompt_cache.warm`, a boolean for whether the cached
# prefix is still inside its TTL right now). Call it warm and the number
# invites exactly the wrong reading -- a temperature where a ratio belongs.
#
# Higher is better, so the colour scale runs the opposite way to the context
# bar: >=95% green, 80-95% orange, below that shading to red as the rate falls.
cache_str=""
if [ -n "$cache_hit" ] && [ "$cache_hit" != "null" ]; then
  # Round the ratio to a percentage in pure bash. It arrives as a decimal such as
  # "0.99"; awk used to do this with one fork per render, which is worth avoiding
  # for arithmetic this simple. Strip any exponent/sign oddly-typed values might
  # carry, then round half-up on the first two decimal places.
  hit_scaled=${cache_hit//[!0-9.]/}
  hit_whole=${hit_scaled%%.*}
  hit_frac=${hit_scaled#*.}
  [ "$hit_frac" = "$hit_scaled" ] && hit_frac=""
  hit_frac="${hit_frac}000"
  hit_whole=${hit_whole:-0}
  hit_int=$(( hit_whole * 100 + 10#${hit_frac:0:2} + (10#${hit_frac:2:1} >= 5 ? 1 : 0) ))
  case "$hit_int" in
    '' | *[!0-9]*) hit_int=0 ;;
  esac
  # Same three-weight idiom as the token figures: the label drops to a dim
  # neutral, the number takes the zone's colour and bold, and the `%` falls back
  # to the label weight. An all-one-colour `hit 99%` put the word and the number
  # at the same emphasis, which is the complaint this answers -- the number is
  # the thing being reported, the word only names it.
  if [ "$hit_int" -ge 95 ]; then
    cache_color=$'\033[1m\033[32m'      # green
    cache_unit=$'\033[38;2;96;150;96m'
  elif [ "$hit_int" -ge 80 ]; then
    cache_color=$'\033[1m\033[38;2;226;184;88m'   # amber, lifted for dark bg
    cache_unit=$'\033[38;2;150;122;58m'
  else
    cache_color=$'\033[1m\033[38;2;232;112;112m'  # red, lifted
    cache_unit=$'\033[38;2;152;74;74m'
  fi
  cache_str="${c_label}hit${reset} ${cache_color}${hit_int}${reset}${cache_unit}%${reset}"
  # A stale prefix is the one cache condition worth a word of its own, because
  # the next request pays full price for the whole context. Shown beside the
  # ratio rather than replacing it: the ratio says how the session has gone,
  # this says what the next turn will cost.
  if [ "$cache_warm" = "false" ]; then
    cache_str="${cache_str} ${cache_unit}cold${reset}"
  fi
fi

# --- Line 2: context detail -----------------------------------------------
# Line 1 carries identity (model, branch, directory). Line 2 carries the context
# budget: the bar, then tokens against the budget and the last response's output.

# Token counts are shown in k, the unit people are used to for context budgets.
# Whole thousands drop the decimal (400k, not 400.0k) and values under 1000 stay
# raw ("out 420" reads better than "out 0.4k").
#
# Writes to `k_out` rather than printing. These run five to eight times per
# render, and every `$(...)` around them was a fork -- the same cost that made
# the bar expensive (see rgb_at).
fmt_k() {
  k_out=""
  case "$1" in
    '' | *[!0-9]*) return ;;
  esac
  if [ "$1" -lt 1000 ]; then
    k_out=$1
  elif [ $(( $1 % 1000 )) -eq 0 ]; then
    k_out="$(( $1 / 1000 ))k"
  else
    k_out="$(( $1 / 1000 )).$(( ($1 % 1000) / 100 ))k"
  fi
}

# Same figure, but the number and its `k` come back in two weights, so the unit
# reads as a suffix rather than as another digit. Callers pass the value colour
# and the (dimmer) unit colour. Result lands in `k2_out`.
fmt_k2() {
  local plain digits
  fmt_k "$1"
  plain=$k_out
  case "$plain" in
    *k) digits=${plain%k} ;;
    *)  digits=$plain ;;
  esac
  if [ "$digits" = "$plain" ]; then
    k2_out="$2${digits}${reset}"
  else
    k2_out="$2${digits}${reset}$3k${reset}"
  fi
}

ctx_parts=""
if [ -n "$used_tokens" ] && [ "$used_tokens" != "null" ]; then
  if [ -n "$budget" ] && [ "$budget" -gt 0 ] 2>/dev/null; then
    fmt_k2 "$used_tokens" "$ctx_v" "$ctx_u"; ctx_used=$k2_out
    fmt_k2 "$budget" "$ctx_u" "$ctx_u"; ctx_budget=$k2_out
    ctx_parts="${ctx_used}${dim}/${reset}${ctx_budget}"
  else
    fmt_k2 "$used_tokens" "$ctx_v" "$ctx_u"; ctx_parts=$k2_out
  fi
fi

# Per-call token accounting, all from `current_usage` (one API response):
#   in    fresh input + cache creation -- what the request actually paid to send
#   out   output of that same response
#   cache cache reads served for that request (cheap, but it is most of the
#         prompt, so it explains why `in` looks small next to the cumulative
#         context figure on the left)
# Unlike `114.8k/400k`, none of these are cumulative.
#
# Label, value and unit carry three different weights of one hue. The gap
# between them is what separates a number from the word next to it: the label
# sits around a third of the value's brightness and the value is bold, so at a
# glance the row is three coloured numbers with small captions, not a run of
# same-weight text. The `k` goes back to label weight -- it is identical every
# turn, so it should not compete with the digits.
io_parts=""
if [ -n "$cache_read_tokens" ] && [ "$cache_read_tokens" != "null" ] && [ "$cache_read_tokens" != "0" ]; then
  fmt_k2 "$cache_read_tokens" "$c_cache_v" "$c_cache_l"
  io_parts="${c_cache_l}cache${reset} ${k2_out}"
fi
if [ -n "$in_tokens" ] && [ "$in_tokens" != "null" ]; then
  fmt_k2 "$in_tokens" "$c_in_v" "$c_in_l"
  io_parts="${io_parts:+${io_parts}  }${c_in_l}in${reset} ${k2_out}"
fi
if [ -n "$out_tokens" ] && [ "$out_tokens" != "null" ]; then
  fmt_k2 "$out_tokens" "$c_out_v" "$c_out_l"
  io_parts="${io_parts:+${io_parts}  }${c_out_l}out${reset} ${k2_out}"
fi

# --- Output ---------------------------------------------------------------
# Two rows, two jobs. Line 1 is identity -- what session you are in. Line 2 is
# the context budget, which is what moves turn to turn, so it gets the bar and
# the numbers.
#
# The rows are a two-column grid, not two independently joined lines. Each
# column is padded to the wider of its two cells, so the rule in line 1 sits
# directly above the rule in line 2. Joined separately -- which is what this was
# -- the rules landed wherever each row's own content happened to end, and the
# pair read as two unrelated lines that merely shared a separator glyph.
#
# The pairing is by scope, not by position:
#
#   column 1  model            | context bar     what you are running, and how
#                                                 much room it has left
#   column 2  branch + diff    | total tokens + hit
#                                                 both session-scoped figures
#   column 3  path             | cache / in / out
#                                                 both per-call detail
#
# `hit` sits with the cumulative token count and `cache in out` with the path
# because the two scopes are the thing most easily misread on this line: a
# session ratio next to a per-call trio invites reading one as the other. The
# grouping states the distinction the README spends two sections on.

# Build both rows from one set of column widths. Callers pass equal-length
# arrays.
#
# Column widths are shared, so a group's rule always lands in the same column on
# both rows -- that is the whole point. Each row then stops at its own last
# non-empty cell, because a row that ran out of content earlier would otherwise
# end in a dangling `│` followed by spaces: a boundary drawn around nothing, plus
# trailing whitespace on the line.
#
# An empty cell in the MIDDLE still reserves its width, so a group absent from
# one row does not pull that row's later columns left.
#
# No cell is ever right-padded into trailing whitespace: it is invisible on
# screen but decides where the terminal thinks the line ends, which matters for
# selection and for the overflow check.
build_grid() {
  local -n _r1=$1
  local -n _r2=$2
  local n=${#_r1[@]} i w w1 w2 last1=-1 last2=-1
  colw=()
  # Cell widths are measured here, once, and handed to `_emit_row` so no string
  # is measured twice: this loop already paid for the measurement, and a second
  # pass over the same strings was pure duplicated work on a path that runs
  # several times per render.
  r1w=()
  r2w=()
  for (( i = 0; i < n; i++ )); do
    vis_width "${_r1[i]}"; w1=$vis_w
    vis_width "${_r2[i]}"; w2=$vis_w
    r1w+=("$w1")
    r2w+=("$w2")
    w=$w1
    [ "$w2" -gt "$w" ] && w=$w2
    colw+=("$w")
    [ -n "${_r1[i]}" ] && last1=$i
    [ -n "${_r2[i]}" ] && last2=$i
  done
  _emit_row _r1 r1w colw "$last1"; grid_r1=$emit_out
  _emit_row _r2 r2w colw "$last2"; grid_r2=$emit_out
}

# One row, columns 0..last, separated by the rule. Cells before `last` are padded
# to their column width; the cell at `last` is not. Takes each cell's already
# measured width, so no string is measured twice.
_emit_row() {
  local -n _cells=$1
  local -n _cellw=$2
  local -n _widths=$3
  local last=$4 i out="" gap=0
  for (( i = 0; i <= last; i++ )); do
    if [ "$i" -eq "$last" ]; then
      out="${out}${_cells[i]}"
    else
      gap=$(( _widths[i] - _cellw[i] ))
      if [ "$gap" -gt 0 ]; then
        printf -v pad_sp "%${gap}s" ""
        out="${out}${_cells[i]}${pad_sp}${sep3}"
      else
        out="${out}${_cells[i]}${sep3}"
      fi
    fi
  done
  emit_out=$out
}

sep3="   ${sep}   "

# Line 1 can outgrow the terminal when the model id and the directory are both
# long, which is the common case behind a gateway. Shed the least useful part
# first: the directory tail keeps its last components (the ones that identify
# the project), and the model falls back to its final path segment.
#
# Operates on the plain text and re-applies the colour, so the escape sequence
# never reaches the `${p##*/}` split.
shorten_path() {
  local p="$1" limit="${2:-40}"
  vis_width "$p"
  if [ "$vis_w" -le "$limit" ]; then shortened="${c_dir}${p}${reset}"; return; fi
  shortened="${c_dir}…/${p##*/}${reset}"
}

# The two rows, column by column. Each entry is that column's cell in line 1
# then line 2; a column is dropped from the end as the terminal narrows, and
# dropping one drops BOTH its cells, so the grid never ends up with row 2
# extending past row 1.
#
# Column 1 is never dropped: the model and the bar are what the row is for.
# Everything after it yields from the end inward -- first the per-call detail,
# then the session figures -- and only when nothing else is left does line 1
# start shedding parts of itself.
row1=("$model_str" "$git_info" "$path_info")
row2=("$context_bar" "${ctx_parts}${cache_str:+   ${cache_str}}" "$io_parts")

# The narrow-terminal ladder, measured on the assembled grid. A column is
# removed whenever the widest row would overflow, so the two rows are always
# kept inside the terminal by the same rule. Before the grid existed, each row
# was measured on its own and could each fit while the pair did not line up.
#
# The order is: shorten the path's tail (column 3, row 1), drop the per-call
# trio (column 3), drop the session figures (column 2), shed ` · thinking`,
# shed the effort, then drop the branch. The model is the last thing standing,
# because truncating it would mangle the field the row exists to report.
if [ "$term_cols" -gt 0 ]; then
  # The loop always makes progress -- every branch either shortens a cell, drops
  # a column, or breaks -- but a bound is cheap insurance against a case where
  # a step turns out to be a no-op, which would otherwise spin forever with
  # bash computing string widths. Seven is more steps than the ladder has.
  _ladder=0
  while [ "$_ladder" -lt 12 ]; do
    _ladder=$((_ladder + 1))
    build_grid row1 row2
    vis_width "$grid_r1"; w1=$vis_w
    vis_width "$grid_r2"; w2=$vis_w
    widest=$w1
    [ "$w2" -gt "$widest" ] && widest=$w2
    [ "$widest" -le "$term_cols" ] && break

    if [ "${#row1[@]}" -eq 3 ]; then
      # `shorten_path` sets `shortened` rather than printing; comparing against
      # it directly avoids a command substitution, which would fork the shell
      # once per ladder step.
      shorten_path "$dir_disp" 24
      if [ "${row1[2]}" != "$shortened" ]; then
        row1[2]=$shortened
      else
        row1=("${row1[@]:0:2}")
        row2=("${row2[@]:0:2}")
      fi
    elif [ "${#row1[@]}" -eq 2 ]; then
      if [ "${model_str% · thinking}" != "$model_str" ]; then
        model_str=${model_str% · thinking}
        row1[0]=$model_str
      elif [ "${model_str% · high}" != "$model_str" ] ||
           [ "${model_str% · medium}" != "$model_str" ] ||
           [ "${model_str% · low}" != "$model_str" ]; then
        model_str=${model_str% · high}
        model_str=${model_str% · medium}
        model_str=${model_str% · low}
        row1[0]=$model_str
      else
        row1=("${row1[@]:0:1}")
        row2=("${row2[@]:0:1}")
      fi
    elif [ "${#row2[@]}" -ge 2 ] && [ -n "${row2[1]}" ]; then
      row2[1]=""
    else
      break
    fi
  done
fi

build_grid row1 row2
line1=$grid_r1
line2=$grid_r2

printf '%s\n' "$line1"
[ -n "$line2" ] && printf '%s\n' "$line2"
exit 0
