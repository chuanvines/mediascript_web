#!/usr/bin/env bash
set -euo pipefail

# mediascript.sh — Lightweight SVG-backed image compositor + ImageMagick effects in Bash
#
# Usage:
#   mediascript.sh "create bg 1024 1024 255 255 255 255\ncreate red 512 512 255 0 0\noverlay bg red x=(bgw/2)-(redw/2) y=(bgh/2)-(redh/2)\nrender bg image/png"
#   mediascript.sh "load https://example.com/image.png avatar\ncropcircle avatar\nrender avatar image/png"
#   mediascript.sh path/to/file.txt
#   text caption "hey\ntext" FONT=impact SIZE=72 COLOR=white STROKE=black
#   asciitext art "hello\nworld"
#   hueshiftccs video HUE=180 SATURATION=1.2 GAMMA=1.1 GAIN=1.05 OFFSET=0
#   lightrays image SENSITIVITY=1 STRENGTH=0.5
#   phosimp image 2 9 8 GRID_X=none GRID_Y=none
#   magik image ITERATIONS=1 RESCALE=true SCALE=2
#   magikanimated image ITERATIONS=1 SCALE=2 BOOMERANG=false
#   hueshifthsvffmpeg image 180 1 0
#   audioputmix clip music LONGEST=FALSE NOLOOP=FALSE
#   audioputconcat clip music LONGEST=false LOOP=true
#   concat clip1 clip2
#   concatmultiple clip1 clip2 clip3 ...
#   haah image PERCENTAGE=50   # aliases: mirrorleft, waaw, woow, hooh
#   repeat clip 3
#   repeatduration clip 30
#   audioputreplace clip song true false   # LONGEST NOLOOP (default false false)
#   reverse clip AUDIO=true
#   seesaw clip
#   wiggle clip DIRECTION=right AMOUNT=10 WAVELENGTHS=0.5 SPEED=1 LOOP=false
#   audiopitch clip 2**(7/12)        # ratio 0.12..2, needs sox; length unchanged
#   audiodestroy clip                # stacks acontrast=100 x10 on audio
#   multipitch clip 0,7,12 NORMALIZE=false ENGINE=bungee FORMANTS=false
#                                    # -48..48 semitones or chords ("major 12@0.5"), up to 12 pitches
#   swaprgba image bgr               # CHANNELS= (or bare) output R,G,B[,A] from r g b a 0 1 (also: bgra, gg0)
#   convert clip audio/flac
#   reexport video 20 0.4 "swaprgba video bgr\nmultipitch video 3"   # 20 passes of 0.4s, joined
#   setframecount pfp max(10,pfpfc)
#   foreachframe pfp 0 pfpfc CODE    # frame is pfpx; idx and time are set
#   dobetween clip 1 2 CODE          # seconds; the slice is clipx
#   if imgw > 500 CODE
#   function NAME CODE  /  call NAME ARGS...   ($1, $2... in CODE)
#                                    # multi-line CODE goes in {jsonify:...}
#   tvsimulator clip 0.75 1 false    # LINE_SYNC 0..1, DETAIL_ZOOM 1..8, VERTICAL
#   loadveg URL VEG_KEY              # a Vegas Pro project (.veg), up to 32 MB, 4 per script
#   vegrender clip p true            # MEDIA_KEY [MORE_KEYS...] VEG_KEY [CUTOFF]
#   render clip mp3                  # audio: mp3 | aac | wav | ogg | flac
#
# Optional env vars:
#   MEDIASCRIPT_IMAGES_PATH   Directory for <key>.overlay.<random>.svg (default: .)
#   MEDIASCRIPT_OUTPUT_PATH   Directory for <key>.overlay.<random>.png (default: ./output)
#   MEDIASCRIPT_BACKEND       auto | rsvg | inkscape | magick | convert | svg-only
#   MEDIASCRIPT_MULTIPITCH    multipitch binary (default: next to this script, then PATH)
#   MEDIASCRIPT_TVSIM         displacement video for tvsimulator (default: tvsim.mov/.mp4 next to this script)
#   MEDIASCRIPT_ELASTIQUE     elastiquething binary, for ENGINE=elastique and a17 (same lookup)
#   MEDIASCRIPT_JOBS          Concurrent frame workers (default: up to 4; range 1..32)
#   MEDIASCRIPT_X264_PRESET   FFmpeg H.264 speed preset (default: veryfast)
#   MEDIASCRIPT_VP9_CPU_USED  FFmpeg VP9 speed setting (default: 5)

IMAGES_DIR="${MEDIASCRIPT_IMAGES_PATH:-.}"
OUTPUT_DIR="${MEDIASCRIPT_OUTPUT_PATH:-./output}"
BACKEND="${MEDIASCRIPT_BACKEND:-auto}"

mkdir -p "$IMAGES_DIR" "$OUTPUT_DIR"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mediascript.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

# Node helper for fused, deferred video filter pipelines (scripts/vegaswave.mjs).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VEGASWAVE_HELPER="${MEDIASCRIPT_VEGASWAVE_PATH:-$SCRIPT_DIR/vegaswave.mjs}"
NODE_BIN="${MEDIASCRIPT_NODE_BIN:-node}"
DEFER_AVAILABLE=0
if [[ -f "$VEGASWAVE_HELPER" ]] && command -v "$NODE_BIN" >/dev/null 2>&1; then
  DEFER_AVAILABLE=1
fi

# Per-frame effects run concurrently. Keep the default conservative because
# each ImageMagick worker can use substantial memory; override with JOBS=1..32.
if [[ -n "${MEDIASCRIPT_JOBS:-}" ]]; then
  FRAME_JOBS="$MEDIASCRIPT_JOBS"
else
  FRAME_JOBS="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)"
  (( FRAME_JOBS > 4 )) && FRAME_JOBS=4
fi
[[ "$FRAME_JOBS" =~ ^[1-9][0-9]*$ ]] && (( FRAME_JOBS <= 32 )) || {
  echo "Error: MEDIASCRIPT_JOBS must be a whole number from 1 to 32." >&2
  exit 2
}

declare -A MEDIA_W
declare -A MEDIA_H
declare -A MEDIA_SVG
declare -A MEDIA_TAG
declare -A MEDIA_LAYER
declare -A MEDIA_KIND
declare -A MEDIA_FRAMES_DIR
declare -A MEDIA_FRAME_COUNT
declare -A MEDIA_FPS
declare -A MEDIA_SOURCE
declare -A MEDIA_DURATION
declare -A MEDIA_REPEAT_COUNT
declare -A MEDIA_REPEAT_DURATION
declare -A MEDIA_AUDIO
declare -A MEDIA_REPLACE   # "<longest 0|1> <noloop 0|1>"
declare -A MEDIA_DEFERRED     # queued deferred pixel op specs per video/gif MEDIA_KEY
declare -A MEDIA_DEFERRED_W   # on-disk frame width before the deferred queue began
declare -A MEDIA_DEFERRED_H   # on-disk frame height before the deferred queue began
declare -A LOAD_TRIM_SECONDS  # load hint: first following command trims video to this duration
declare -A LOAD_TRIM_FRAMES   # load hint: first following command only needs this many frames
declare -A LOAD_STREAM_VIDEO  # load hint: load -> streamable effects -> render (mp4/webm) skips PNG extraction
declare -A MEDIA_STREAM_VIDEO # key has no extracted PNG frames; render streams source -> JS -> encoder
DEFER_OP_SEQ=0

VEGRENDER_HELPER="${MEDIASCRIPT_VEGRENDER_PATH:-$SCRIPT_DIR/vegrender.mjs}"
declare -A VEG_PATH=()      # VEG_KEY -> downloaded project
declare -A VEG_SOURCE=()    # VEG_KEY -> the link it was loaded from
declare -A VEG_PENDING=()   # MEDIA_KEY -> vegrender result not yet unpacked into frames

# ---------- Helpers ----------

# Wait for a batch of background frame workers without losing failures.
wait_frame_jobs() {
  local status=0 pid
  for pid in "$@"; do
    wait "$pid" || status=1
  done
  return "$status"
}

# Reflink when the filesystem supports it; otherwise use a normal copy.
# This makes reexport's accumulated frame/audio snapshots cheap on CoW filesystems.
fast_copy() {
  cp --reflink=auto -- "$1" "$2" 2>/dev/null || cp -- "$1" "$2"
}

strip_param_prefix() {
  local val="$1"
  if [[ "$val" == *=* ]]; then
    echo "${val#*=}"
  else
    echo "$val"
  fi
}

eval_expr() {
  local expr="$1" key
  expr="${expr#x=}"; expr="${expr#y=}"
  expr="${expr//[[:space:]]/}"
  expr="${expr//\*\*/^}"

  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    expr="${expr//${key}w/${MEDIA_W[$key]}}"
    expr="${expr//${key}h/${MEDIA_H[$key]}}"
  done < <(printf '%s\n' "${!MEDIA_W[@]}" | awk '{ print length($0), $0 }' | sort -rn | cut -d' ' -f2-)

  [[ "$expr" =~ ^[0-9+*/().^-]+$ ]] || {
    echo "Error: invalid arithmetic expression '$1'" >&2
    return 1
  }
  awk "BEGIN { v = ($expr); if (v != v || v > 2147483647 || v < -2147483648) exit 1; printf \"%.0f\\n\", (v < 0 ? int(v - 0.5) : int(v + 0.5)) }"
}

has_audio() {
  ffprobe -v error -select_streams a:0 -show_entries stream=index -of csv=p=0 "$1" 2>/dev/null | grep -q .
}

# True when there is audio and no real video (embedded cover art does not count).
is_audio_only() {
  command -v ffprobe >/dev/null 2>&1 || return 1
  has_audio "$1" || return 1
  ! ffprobe -v error -select_streams v -show_entries stream_disposition=attached_pic -of csv=p=0 "$1" 2>/dev/null | grep -q '^0'
}

cmd_audiopitch() {
  local key="${1:?audiopitch requires MEDIA_KEY}"
  shift
  local raw="$*"
  [[ -n "$raw" ]] || { echo "Error: audiopitch requires PITCH (0.12 to 2)" >&2; exit 1; }
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  command -v sox >/dev/null 2>&1 || { echo "Error: sox is required for audiopitch." >&2; exit 1; }

  local expr="${raw#[Pp][Ii][Tt][Cc][Hh]=}"
  expr="${expr//[[:space:]]/}"
  expr="${expr//\*\*/^}"
  local ratio cents
  [[ "$expr" =~ ^[0-9+*/().^-]+$ ]] && ratio="$(LC_ALL=C awk "BEGIN { printf \"%.10f\", ($expr) }" 2>/dev/null)" || {
    echo "Error: invalid PITCH expression '$raw'" >&2; exit 1;
  }
  LC_ALL=C awk -v r="$ratio" 'BEGIN { exit !(r >= 0.12 && r <= 2) }' || {
    echo "Error: PITCH must be between 0.12 and 2 (got $ratio)" >&2; exit 1;
  }
  cents="$(LC_ALL=C awk -v r="$ratio" 'BEGIN { printf "%.4f", 1200 * log(r) / log(2) }')"

  # Start from the already pitched audio so repeated calls stack.
  local input="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}"
  [[ -n "$input" ]] && has_audio "$input" || { echo "Error: '$key' has no audio to pitch." >&2; exit 1; }

  local pcm="$TMP_DIR/${key}_pcm_${RANDOM}.wav" out="$TMP_DIR/${key}_pitch_${RANDOM}${RANDOM}.wav"
  ffmpeg -nostdin -hide_banner -loglevel error -y -i "$input" -map 0:a:0 -af aresample=async=1:first_pts=0 -c:a pcm_s16le "$pcm"
  sox -G "$pcm" "$out" pitch "$cents"
  rm -f "$pcm"
  MEDIA_AUDIO["$key"]="$out"
}

# audiodestroy MEDIA_KEY: destroy audio by chaining ffmpeg acontrast=100 ten times.
# The rendered audio is stored on MEDIA_AUDIO so it applies to audio-only, video and GIF outputs.
cmd_audiodestroy() {
  local key="${1:?audiodestroy requires MEDIA_KEY}"
  shift
  (( $# == 0 )) || { echo "Error: audiodestroy takes only MEDIA_KEY." >&2; exit 1; }
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  command -v ffmpeg >/dev/null 2>&1 || { echo "Error: ffmpeg is required for audiodestroy." >&2; exit 1; }

  local input="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}"
  [[ -n "$input" ]] && has_audio "$input" || { echo "Error: '$key' has no audio to destroy." >&2; exit 1; }

  local out="$TMP_DIR/${key}_audiodestroy_${RANDOM}${RANDOM}.wav"
  ffmpeg -nostdin -hide_banner -loglevel error -y -i "$input" -map 0:a:0 \
    -af "aresample=async=1:first_pts=0,acontrast=100,acontrast=100,acontrast=100,acontrast=100,acontrast=100,acontrast=100,acontrast=100,acontrast=100,acontrast=100,acontrast=100" \
    -c:a pcm_s16le "$out"
  MEDIA_AUDIO["$key"]="$out"
}

# Path of a pitch shifter: $1 is the override, the other names are searched next to this script and in PATH.
find_tool() {
  local override="$1" name dir found
  shift
  if [[ -n "$override" ]]; then
    found="$(command -v "$override")" || return 1
    echo "$found"; return 0
  fi
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  for name in "$@"; do
    [[ -f "$dir/$name" && -x "$dir/$name" ]] && { echo "$dir/$name"; return 0; }
  done
  for name in "$@"; do
    found="$(command -v "$name")" && { echo "$found"; return 0; }
  done
  return 1
}

# multipitch MEDIA_KEY [SEMITONES=0,7,12] [NORMALIZE=false] [ENGINE=bungee] [FORMANTS=false]
cmd_multipitch() {
  local key="${1:?multipitch requires MEDIA_KEY}"
  shift
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }

  local semitones=0,7,12 normalize=false engine=bungee formants=false
  local -a names=(semitones normalize engine formants)
  local arg name value position=0
  for arg in "$@"; do
    if [[ "$arg" == *=* ]]; then name="${arg%%=*}"; name="${name,,}"; value="${arg#*=}"
    else name="${names[$position]:-}"; value="$arg"; fi
    position=$((position + 1))
    case "$name" in
      semitones) semitones="${value,,}" ;;
      normalize) normalize="${value,,}" ;;
      engine)    engine="${value,,}" ;;
      formants)  formants="${value,,}" ;;
      *) echo "Error: unknown multipitch option '$arg'" >&2; exit 1 ;;
    esac
  done
  [[ "$normalize" == true || "$normalize" == false ]] || { echo "Error: NORMALIZE must be true or false." >&2; exit 1; }
  [[ "$formants" == true || "$formants" == false ]] || { echo "Error: FORMANTS must be true or false." >&2; exit 1; }
  case "$engine" in
    bungee|rubberband|signalsmith|a17|elastique) ;;
    *) echo "Error: ENGINE must be bungee, rubberband, signalsmith, a17 or elastique." >&2; exit 1 ;;
  esac
  [[ "$formants" == false || "$engine" == elastique || "$engine" == rubberband ]] || {
    echo "Error: FORMANTS only works with ENGINE=elastique or ENGINE=rubberband." >&2; exit 1;
  }

  # Expand chord names and @VOLUME into unique pitches; a later duplicate sets the volume.
  local -a tokens=() pitches=() notes=()
  local -A volume=()
  local token base vol note pitch
  read -r -a tokens <<< "${semitones//,/ }"
  for token in "${tokens[@]}"; do
    base="${token%%@*}"; vol=1
    [[ "$token" != *@* ]] || vol="${token#*@}"
    [[ "$vol" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] && LC_ALL=C awk -v v="$vol" 'BEGIN { exit !(v <= 4) }' || {
      echo "Error: volume must be between 0 and 4 (got '$token')" >&2; exit 1;
    }
    case "$base" in
      major|maj)      notes=(0 4 7) ;;
      minor|min)      notes=(0 3 7) ;;
      power)          notes=(0 7) ;;
      octave|octaves) notes=(0 12) ;;
      sus2)           notes=(0 2 7) ;;
      sus4)           notes=(0 5 7) ;;
      dim)            notes=(0 3 6) ;;
      aug)            notes=(0 4 8) ;;
      maj7)           notes=(0 4 7 11) ;;
      min7)           notes=(0 3 7 10) ;;
      dom7)           notes=(0 4 7 10) ;;
      *)
        [[ "$base" =~ ^[+-]?([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] && LC_ALL=C awk -v v="$base" 'BEGIN { exit !(v >= -48 && v <= 48) }' || {
          echo "Error: SEMITONES must be numbers from -48 to 48 or chord names (got '$token')" >&2; exit 1;
        }
        notes=("$base") ;;
    esac
    for note in "${notes[@]}"; do
      pitch="$(LC_ALL=C awk -v v="$note" 'BEGIN { s = sprintf("%.6f", v + 0); sub(/0+$/, "", s); sub(/[.]$/, "", s); print (s == "-0" ? "0" : s) }')"
      [[ -n "${volume[$pitch]+x}" ]] || pitches+=("$pitch")
      volume["$pitch"]="$vol"
    done
  done
  (( ${#pitches[@]} >= 1 && ${#pitches[@]} <= 12 )) || { echo "Error: multipitch takes 1 to 12 pitches (got ${#pitches[@]})." >&2; exit 1; }

  # Start from the already processed audio so repeated calls stack.
  local input="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}"
  [[ -n "$input" ]] && has_audio "$input" || { echo "Error: '$key' has no audio to pitch." >&2; exit 1; }

  local tool="" shifted=0
  for pitch in "${pitches[@]}"; do [[ "$pitch" == 0 ]] || shifted=1; done
  if (( shifted )); then
    case "$engine" in
      a17|elastique)
        tool="$(find_tool "${MEDIASCRIPT_ELASTIQUE:-}" elastiquething elastique)" || {
          echo "Error: elastiquething not found or not executable (set MEDIASCRIPT_ELASTIQUE)." >&2; exit 1; } ;;
      *)
        tool="$(find_tool "${MEDIASCRIPT_MULTIPITCH:-}" multipitch multipitch_1)" || {
          echo "Error: multipitch not found or not executable (set MEDIASCRIPT_MULTIPITCH)." >&2; exit 1; } ;;
    esac
  fi

  local work; work="$(mktemp -d "$TMP_DIR/${key}_multipitch.XXXXXX")"
  local pcm="$work/input.wav"
  # Audio produced by MediaScript itself is already PCM WAV; avoid re-decoding it.
  if [[ "$input" != *.wav ]]; then
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "$input" -map 0:a:0 -af aresample=async=1:first_pts=0 -c:a pcm_s16le "$pcm"
  else
    pcm="$input"
  fi
  local samples
  samples="$(ffprobe -v error -select_streams a:0 -show_entries stream=duration_ts -of csv=p=0 "$pcm")"

  # One copy per pitch, all made at the same time. Pitch 0 is the original.
  local -a voices=() pids=() cmd=()
  local i=0 voice
  for pitch in "${pitches[@]}"; do
    if [[ "$pitch" == 0 ]]; then voices+=("$pcm"); continue; fi
    voice="$work/voice_$i.wav"; i=$((i + 1))
    case "$engine" in
      a17)       cmd=("$tool" --a17 "$pitch" -i "$pcm" -o "$voice") ;;
      elastique) cmd=("$tool" "$pitch" -i "$pcm" -o "$voice")
                 [[ "$formants" == false ]] || cmd+=(--formants) ;;
      *)         cmd=("$tool" "$pcm" "$voice" "$pitch" --backend "$engine" --no-normalize)
                 [[ "$formants" == false ]] || cmd+=(--preserve-formants) ;;
    esac
    "${cmd[@]}" >"$voice.log" 2>&1 &
    pids+=($!); voices+=("$voice")
  done
  local pid failed=0
  for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
  if (( failed )); then
    cat "$work"/*.log >&2
    echo "Error: the $engine pitch shift failed." >&2; exit 1
  fi

  # Mix in float so nothing clips before NORMALIZE has had its say.
  local -a inputs=()
  local graph="" labels="" n=${#voices[@]}
  for (( i = 0; i < n; i++ )); do
    inputs+=(-i "${voices[$i]}")
    graph+="[$i:a]aformat=sample_fmts=flt,volume=${volume[${pitches[$i]}]}:precision=float[v$i];"
    labels+="[v$i]"
  done
  graph+="${labels}amix=inputs=$n:normalize=0:duration=longest,apad,atrim=end_sample=${samples}[o]"
  local mix="$work/mix.wav" out="$TMP_DIR/${key}_multipitch_${RANDOM}${RANDOM}.wav"
  if [[ "$normalize" == true ]]; then
    ffmpeg -nostdin -hide_banner -loglevel error -y "${inputs[@]}" -filter_complex "$graph" -map "[o]" -c:a pcm_f32le "$mix"
    # NORMALIZE only ever turns the mix down, to just under full scale.
    local peak gain
    peak="$(ffmpeg -nostdin -hide_banner -i "$mix" -af astats=measure_perchannel=none -f null - 2>&1 | awk '/Peak level dB:/ { print $NF }')"
    gain="$(LC_ALL=C awk -v p="$peak" 'BEGIN { g = (p == "-inf") ? 1 : 0.999 / (10 ^ (p / 20)); printf "%.8f", (g < 1 ? g : 1) }')"
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "$mix" -af "volume=${gain}:precision=float" -c:a pcm_s16le "$out"
  else
    ffmpeg -nostdin -hide_banner -loglevel error -y "${inputs[@]}" -filter_complex "$graph" -map "[o]" -c:a pcm_s16le "$out"
  fi
  rm -rf "$work"
  MEDIA_AUDIO["$key"]="$out"
}

# Length in seconds of the picture, including repeat / repeatduration.
video_length() {
  local key="$1"
  if [[ -n "${MEDIA_REPEAT_DURATION[$key]+x}" ]]; then echo "${MEDIA_REPEAT_DURATION[$key]}"; return; fi
  LC_ALL=C awk -v d="${MEDIA_DURATION[$key]:-0}" -v n="${MEDIA_FRAME_COUNT[$key]}" -v f="${MEDIA_FPS[$key]}" \
    -v r="${MEDIA_REPEAT_COUNT[$key]:-1}" 'BEGIN { if (d <= 0) d = n / (f > 0 ? f : 25); printf "%.6f", d * r }'
}

# Output length after audioputreplace: the video's, or the longer of the two with LONGEST.
replaced_length() {
  local key="$1" longest noloop v a
  read -r longest noloop <<< "${MEDIA_REPLACE[$key]}"
  v="$(video_length "$key")"
  a="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "${MEDIA_AUDIO[$key]}")"
  LC_ALL=C awk -v v="$v" -v a="$a" -v l="$longest" 'BEGIN { printf "%.6f", (l && a > v) ? a : v }'
}

cmd_audioputreplace() {
  local key="${1:?audioputreplace requires MEDIA_KEY}"
  local other="${2:?audioputreplace requires MEDIA_KEY2}"
  shift 2
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  [[ -n "${MEDIA_SVG[$other]+x}" ]] || { echo "Error: unknown MEDIA_KEY2 '$other'" >&2; exit 1; }
  [[ "${MEDIA_KIND[$key]}" == video || "${MEDIA_KIND[$key]}" == gif ]] || {
    echo "Error: MEDIA_KEY '$key' must be a video or GIF." >&2; exit 1;
  }

  # audioputreplace KEY KEY2 [LONGEST true|false] [NOLOOP true|false]; both default to false.
  (( $# <= 2 )) || { echo "Error: audioputreplace takes at most LONGEST and NOLOOP (true or false)." >&2; exit 1; }
  local longest=0 noloop=0 opt value position=0
  for opt in "$@"; do
    position=$((position + 1))
    value="${opt,,}"
    local name=""
    case "$value" in
      longest=*) name=longest ;;
      noloop=*)  name=noloop ;;
      *) if (( position == 1 )); then name=longest; else name=noloop; fi ;;
    esac
    case "${value#*=}" in
      true)  value=1 ;;
      false) value=0 ;;
      *) echo "Error: ${name^^} must be true or false (got '$opt')" >&2; exit 1 ;;
    esac
    printf -v "$name" '%s' "$value"
  done

  local input="${MEDIA_AUDIO[$other]:-${MEDIA_SOURCE[$other]:-}}"
  [[ -n "$input" ]] && has_audio "$input" || { echo "Error: MEDIA_KEY2 '$other' has no audio." >&2; exit 1; }
  local out="$TMP_DIR/${key}_replace_${RANDOM}${RANDOM}.wav"
  ffmpeg -nostdin -hide_banner -loglevel error -y -i "$input" -map 0:a:0 -af aresample=async=1:first_pts=0 -c:a pcm_s16le "$out"
  MEDIA_AUDIO["$key"]="$out"
  MEDIA_REPLACE["$key"]="$longest $noloop"
}

cmd_audioputmix() {
  local key="${1:?audioputmix requires MEDIA_KEY}"
  local other="${2:?audioputmix requires MEDIA_KEY2}"
  shift 2
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  [[ -n "${MEDIA_SVG[$other]+x}" ]] || { echo "Error: unknown MEDIA_KEY2 '$other'" >&2; exit 1; }
  [[ "${MEDIA_KIND[$key]}" == video || "${MEDIA_KIND[$key]}" == gif ]] || {
    echo "Error: MEDIA_KEY '$key' must be a video or GIF." >&2; exit 1;
  }
  command -v ffmpeg >/dev/null 2>&1 || { echo "Error: ffmpeg is required for audioputmix." >&2; exit 1; }

  # audioputmix KEY KEY2 [LONGEST=true|false] [NOLOOP=true|false].
  (( $# <= 2 )) || { echo "Error: audioputmix takes at most LONGEST and NOLOOP." >&2; exit 1; }
  local longest=0 noloop=0 opt value position=0 name
  for opt in "$@"; do
    position=$((position + 1))
    value="${opt,,}"
    case "$value" in
      longest=*) name=longest ;;
      noloop=*)  name=noloop ;;
      *) if (( position == 1 )); then name=longest; else name=noloop; fi ;;
    esac
    case "${value#*=}" in
      true)  value=1 ;;
      false) value=0 ;;
      *) echo "Error: ${name^^} must be true or false (got '$opt')." >&2; exit 1 ;;
    esac
    printf -v "$name" '%s' "$value"
  done

  # Use the target's current audio (including any previous replacement) and
  # mix it with the second media's current audio using FFmpeg amix.
  local base_input="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}"
  local other_input="${MEDIA_AUDIO[$other]:-${MEDIA_SOURCE[$other]:-}}"
  [[ -n "$base_input" ]] && has_audio "$base_input" || {
    echo "Error: MEDIA_KEY '$key' has no existing audio track to mix." >&2; exit 1;
  }
  [[ -n "$other_input" ]] && has_audio "$other_input" || {
    echo "Error: MEDIA_KEY2 '$other' has no audio track." >&2; exit 1;
  }

  local out="$TMP_DIR/${key}_mix_${RANDOM}${RANDOM}.wav"
  ffmpeg -nostdin -hide_banner -loglevel error -y     -i "$base_input" -i "$other_input"     -filter_complex '[0:a:0][1:a:0]amix=inputs=2:duration=longest,aresample=async=1:first_pts=0[mixed]'     -map '[mixed]' -c:a pcm_s16le "$out"
  MEDIA_AUDIO["$key"]="$out"
  MEDIA_REPLACE["$key"]="$longest $noloop"
}

probe_audio_sr() {
  local sr
  sr="$(ffprobe -v error -select_streams a:0 -show_entries stream=sample_rate -of csv=p=0 "$1" 2>/dev/null | head -n1)"
  [[ "$sr" =~ ^[1-9][0-9]*$ ]] && echo "$sr" || echo 44100
}

probe_audio_channels() {
  local ch
  ch="$(ffprobe -v error -select_streams a:0 -show_entries stream=channels -of csv=p=0 "$1" 2>/dev/null | head -n1)"
  [[ "$ch" =~ ^[1-9][0-9]*$ ]] && echo "$ch" || echo 2
}

channel_layout_for() {
  case "${1:-2}" in
    1) echo mono ;;
    2) echo stereo ;;
    3) echo 2.1 ;;
    4) echo quad ;;
    6) echo 5.1 ;;
    8) echo 7.1 ;;
    *) echo stereo ;;
  esac
}

# audioputconcat MEDIA_KEY MEDIA_KEY_2 [LONGEST=false] [LOOP=true]
cmd_audioputconcat() {
  local key="${1:?audioputconcat requires MEDIA_KEY}"
  local other="${2:?audioputconcat requires MEDIA_KEY_2}"
  shift 2
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  [[ -n "${MEDIA_SVG[$other]+x}" ]] || { echo "Error: unknown MEDIA_KEY_2 '$other'" >&2; exit 1; }
  case "${MEDIA_KIND[$key]:-image}" in
    video|gif|audio) ;;
    *) echo "Error: MEDIA_KEY '$key' must be a video, GIF, or audio." >&2; exit 1 ;;
  esac
  command -v ffmpeg >/dev/null 2>&1 || { echo "Error: ffmpeg is required for audioputconcat." >&2; exit 1; }
  command -v ffprobe >/dev/null 2>&1 || { echo "Error: ffprobe is required for audioputconcat." >&2; exit 1; }

  (( $# <= 2 )) || { echo "Error: audioputconcat takes at most LONGEST and LOOP (true or false)." >&2; exit 1; }
  local longest=0 loop=1 opt value position=0 name
  for opt in "$@"; do
    position=$((position + 1))
    value="${opt,,}"
    case "$value" in
      longest=*) name=longest ;;
      loop=*)    name=loop ;;
      *) if (( position == 1 )); then name=longest; else name=loop; fi ;;
    esac
    case "${value#*=}" in
      true)  value=1 ;;
      false) value=0 ;;
      *) echo "Error: ${name^^} must be true or false (got '$opt')." >&2; exit 1 ;;
    esac
    printf -v "$name" '%s' "$value"
  done

  local base_input="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}"
  local other_input="${MEDIA_AUDIO[$other]:-${MEDIA_SOURCE[$other]:-}}"
  [[ -n "$base_input" ]] && has_audio "$base_input" || {
    echo "Error: MEDIA_KEY '$key' has no existing audio track to concat." >&2; exit 1;
  }
  [[ -n "$other_input" ]] && has_audio "$other_input" || {
    echo "Error: MEDIA_KEY_2 '$other' has no audio track." >&2; exit 1;
  }

  local sr ch layout out
  sr="$(probe_audio_sr "$base_input")"
  ch="$(probe_audio_channels "$base_input")"
  layout="$(channel_layout_for "$ch")"
  out="$TMP_DIR/${key}_aconcat_${RANDOM}${RANDOM}.wav"

  ffmpeg -nostdin -hide_banner -loglevel error -y \
    -i "$base_input" -i "$other_input" \
    -filter_complex "[0:a:0]aresample=async=1:first_pts=0,aformat=sample_fmts=s16:sample_rates=${sr}:channel_layouts=${layout}[a0];[1:a:0]aresample=async=1:first_pts=0,aformat=sample_fmts=s16:sample_rates=${sr}:channel_layouts=${layout}[a1];[a0][a1]concat=n=2:v=0:a=1[out]" \
    -map '[out]' -c:a pcm_s16le "$out"

  MEDIA_AUDIO["$key"]="$out"
  if [[ "${MEDIA_KIND[$key]}" == video || "${MEDIA_KIND[$key]}" == gif ]]; then
    local noloop=$(( 1 - loop ))
    MEDIA_REPLACE["$key"]="$longest $noloop"
  fi
}

# concatmultiple MEDIA_KEY MEDIA_KEY_2 [MEDIA_KEY_3 ...]
# Plays several media one after another in a single pass. Mutates the first MEDIA_KEY.
cmd_concatmultiple() {
  (( $# >= 2 )) || { echo "Error: concatmultiple requires at least 2 MEDIA_KEYs." >&2; exit 1; }
  local -a keys=("$@")
  local dst="${keys[0]}" k
  for k in "${keys[@]}"; do
    [[ -n "${MEDIA_SVG[$k]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$k'" >&2; exit 1; }
  done
  command -v ffmpeg >/dev/null 2>&1 || { echo "Error: ffmpeg is required for concatmultiple." >&2; exit 1; }
  command -v ffprobe >/dev/null 2>&1 || { echo "Error: ffprobe is required for concatmultiple." >&2; exit 1; }

  # Classify audio vs visual and forbid mixing them.
  local has_audio_kind=0 has_visual_kind=0 all_gif_or_img=1
  for k in "${keys[@]}"; do
    case "${MEDIA_KIND[$k]:-image}" in
      audio) has_audio_kind=1 ;;
      gif|image) has_visual_kind=1 ;;
      video) has_visual_kind=1; all_gif_or_img=0 ;;
      *) has_visual_kind=1; all_gif_or_img=0 ;;
    esac
  done
  if (( has_audio_kind && has_visual_kind )); then
    echo "Error: cannot concatenate audio-only media with video, GIF, or image media." >&2
    exit 1
  fi

  # Bake each unique key once so repeated references like "concat a a" stay consistent.
  local -A baked=()
  for k in "${keys[@]}"; do
    [[ -n "${baked[$k]+x}" ]] && continue
    baked["$k"]=1
    if [[ "${MEDIA_KIND[$k]:-image}" != image ]]; then
      bake_timeline "$k"
    fi
  done

  if (( has_audio_kind )); then
    local -a inputs=()
    local graph="" labels="" i n=${#keys[@]} src sr="" ch="" layout=""
    for (( i = 0; i < n; i++ )); do
      k="${keys[$i]}"
      src="${MEDIA_AUDIO[$k]:-${MEDIA_SOURCE[$k]:-}}"
      [[ -n "$src" ]] && has_audio "$src" || { echo "Error: '$k' has no audio to concatenate." >&2; exit 1; }
      if [[ -z "$sr" ]]; then
        sr="$(probe_audio_sr "$src")"
        ch="$(probe_audio_channels "$src")"
        layout="$(channel_layout_for "$ch")"
      fi
      inputs+=(-i "$src")
      graph+="[$i:a:0]aresample=async=1:first_pts=0,aformat=sample_fmts=s16:sample_rates=${sr}:channel_layouts=${layout}[a$i];"
      labels+="[a$i]"
    done
    graph+="${labels}concat=n=${n}:v=0:a=1[out]"
    local out_wav="$TMP_DIR/${dst}_concat_${RANDOM}${RANDOM}.wav"
    ffmpeg -nostdin -hide_banner -loglevel error -y "${inputs[@]}" \
      -filter_complex "$graph" -map '[out]' -c:a pcm_s16le "$out_wav"
    unset 'MEDIA_AUDIO[$dst]' 'MEDIA_REPLACE[$dst]' 'MEDIA_REPEAT_COUNT[$dst]' 'MEDIA_REPEAT_DURATION[$dst]' 'MEDIA_STREAM_VIDEO[$dst]'
    MEDIA_KIND["$dst"]="audio"
    MEDIA_SOURCE["$dst"]="$out_wav"
    MEDIA_SVG["$dst"]=""
    MEDIA_W["$dst"]=0
    MEDIA_H["$dst"]=0
    return 0
  fi

  # Snapshot each key's visual metadata and audio source before overwriting $dst.
  local target_w="${MEDIA_W[$dst]}" target_h="${MEDIA_H[$dst]}" target_fps=""
  local -a clip_kind=() clip_w=() clip_h=() clip_fps=() clip_dir=() clip_count=() clip_layer=() clip_audio=()
  local any_audio=0 sr="" ch="" layout="" a_src=""
  local i n=${#keys[@]}
  for (( i = 0; i < n; i++ )); do
    k="${keys[$i]}"
    clip_kind+=("${MEDIA_KIND[$k]:-image}")
    clip_w+=("${MEDIA_W[$k]}")
    clip_h+=("${MEDIA_H[$k]}")
    clip_fps+=("${MEDIA_FPS[$k]:-25}")
    clip_dir+=("${MEDIA_FRAMES_DIR[$k]:-}")
    clip_count+=("${MEDIA_FRAME_COUNT[$k]:-1}")
    clip_layer+=("${MEDIA_LAYER[$k]:-}")
    if [[ -z "$target_fps" && ( "${MEDIA_KIND[$k]:-image}" == video || "${MEDIA_KIND[$k]:-image}" == gif ) ]]; then
      target_fps="${MEDIA_FPS[$k]:-25}"
    fi
    a_src="${MEDIA_AUDIO[$k]:-${MEDIA_SOURCE[$k]:-}}"
    if [[ -n "$a_src" ]] && has_audio "$a_src"; then
      clip_audio+=("$a_src")
      any_audio=1
      if [[ -z "$sr" ]]; then
        sr="$(probe_audio_sr "$a_src")"
        ch="$(probe_audio_channels "$a_src")"
        layout="$(channel_layout_for "$ch")"
      fi
    else
      clip_audio+=("")
    fi
  done
  [[ -n "$target_fps" ]] || target_fps=25

  local out_frames total=0
  out_frames="$(mktemp -d "$TMP_DIR/${dst}_concat_frames.XXXXXX")"
  local -a clip_durations=()
  local j src_dir src_count norm_dir norm_count same_dims same_fps f
  for (( i = 0; i < n; i++ )); do
    if [[ "${clip_kind[$i]}" == image ]]; then
      [[ -n "${clip_layer[$i]}" && -s "${clip_layer[$i]}" ]] || {
        echo "Error: unknown or empty image layer for '${keys[$i]}'." >&2; exit 1;
      }
      total=$(( total + 1 ))
      if (( clip_w[i] == target_w && clip_h[i] == target_h )); then
        fast_copy "${clip_layer[$i]}" "$(printf '%s/frame_%06d.png' "$out_frames" "$total")"
      else
        ffmpeg -nostdin -hide_banner -loglevel error -y -i "${clip_layer[$i]}" \
          -vf "format=rgba,scale=${target_w}:${target_h}:force_original_aspect_ratio=decrease,pad=${target_w}:${target_h}:(ow-iw)/2:(oh-ih)/2:color=black@0" \
          -frames:v 1 "$(printf '%s/frame_%06d.png' "$out_frames" "$total")"
      fi
      clip_durations+=("$(LC_ALL=C awk -v f="$target_fps" 'BEGIN { printf "%.9f", 1 / f }')")
      continue
    fi

    src_dir="${clip_dir[$i]}"
    src_count="${clip_count[$i]}"
    same_dims=0; same_fps=0
    (( clip_w[i] == target_w && clip_h[i] == target_h )) && same_dims=1
    LC_ALL=C awk -v a="${clip_fps[$i]}" -v b="$target_fps" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d <= 0.05) }' && same_fps=1

    if (( same_dims && same_fps )); then
      for (( j = 1; j <= src_count; j++ )); do
        total=$(( total + 1 ))
        fast_copy "$(printf '%s/frame_%06d.png' "$src_dir" "$j")" "$(printf '%s/frame_%06d.png' "$out_frames" "$total")"
      done
      norm_count="$src_count"
    else
      norm_dir="$(mktemp -d "$TMP_DIR/${dst}_norm_${i}.XXXXXX")"
      ffmpeg -nostdin -hide_banner -loglevel error -y \
        -framerate "${clip_fps[$i]}" -start_number 1 -i "$src_dir/frame_%06d.png" \
        -vf "fps=${target_fps},format=rgba,scale=${target_w}:${target_h}:force_original_aspect_ratio=decrease,pad=${target_w}:${target_h}:(ow-iw)/2:(oh-ih)/2:color=black@0" \
        -fps_mode cfr -start_number 1 -compression_level 1 -pred paeth "$norm_dir/frame_%06d.png"
      norm_count="$(find "$norm_dir" -maxdepth 1 -type f -name 'frame_*.png' | wc -l | tr -d ' ')"
      (( norm_count > 0 )) || { rm -rf -- "$norm_dir"; echo "Error: failed to normalize frames for '${keys[$i]}'." >&2; exit 1; }
      for (( j = 1; j <= norm_count; j++ )); do
        total=$(( total + 1 ))
        mv -f -- "$(printf '%s/frame_%06d.png' "$norm_dir" "$j")" "$(printf '%s/frame_%06d.png' "$out_frames" "$total")"
      done
      rm -rf -- "$norm_dir"
    fi
    clip_durations+=("$(LC_ALL=C awk -v c="$norm_count" -v f="$target_fps" 'BEGIN { printf "%.9f", c / f }')")
  done

  local out_audio=""
  if (( any_audio )); then
    local -a a_inputs=()
    local a_graph="" a_labels="" in_idx=0 samples
    for (( i = 0; i < n; i++ )); do
      samples="$(LC_ALL=C awk -v d="${clip_durations[$i]}" -v r="$sr" 'BEGIN { n = int(d * r + 0.5); print (n < 1 ? 1 : n) }')"
      if [[ -n "${clip_audio[$i]}" ]]; then
        a_inputs+=(-i "${clip_audio[$i]}")
        a_graph+="[${in_idx}:a:0]aresample=async=1:first_pts=0,aformat=sample_fmts=s16:sample_rates=${sr}:channel_layouts=${layout},apad,atrim=end_sample=${samples}[a$i];"
        in_idx=$(( in_idx + 1 ))
      else
        a_graph+="anullsrc=r=${sr}:cl=${layout},atrim=end_sample=${samples}[a$i];"
      fi
      a_labels+="[a$i]"
    done
    a_graph+="${a_labels}concat=n=${n}:v=0:a=1[out]"
    out_audio="$TMP_DIR/${dst}_concat_audio_${RANDOM}${RANDOM}.wav"
    ffmpeg -nostdin -hide_banner -loglevel error -y "${a_inputs[@]}" \
      -filter_complex "$a_graph" -map '[out]' -c:a pcm_s16le "$out_audio"
  fi

  local out_kind="video"
  if [[ "${clip_kind[0]}" == gif ]] && (( all_gif_or_img )); then out_kind="gif"; fi

  unset 'MEDIA_REPLACE[$dst]' 'MEDIA_REPEAT_COUNT[$dst]' 'MEDIA_REPEAT_DURATION[$dst]' 'MEDIA_STREAM_VIDEO[$dst]' 'MEDIA_SOURCE[$dst]'
  if [[ -n "$out_audio" ]]; then
    MEDIA_AUDIO["$dst"]="$out_audio"
  else
    unset 'MEDIA_AUDIO[$dst]'
  fi
  MEDIA_KIND["$dst"]="$out_kind"
  MEDIA_W["$dst"]="$target_w"
  MEDIA_H["$dst"]="$target_h"
  MEDIA_FPS["$dst"]="$target_fps"
  MEDIA_DURATION["$dst"]="$(LC_ALL=C awk -v c="$total" -v f="$target_fps" 'BEGIN { printf "%.6f", c / f }')"
  set_frames "$dst" "$out_frames" "$total"
}

# concat MEDIA_KEY MEDIA_KEY_2
# Plays MEDIA_KEY_2 after MEDIA_KEY. Mutates MEDIA_KEY.
cmd_concat() {
  (( $# == 2 )) || { echo "Error: concat requires MEDIA_KEY and MEDIA_KEY_2." >&2; exit 1; }
  cmd_concatmultiple "$1" "$2"
}

# Apply pending repeat / repeatduration / audio replacement or mixing to the real frames and audio,
# so that reverse, seesaw and wiggle act on exactly what would have been rendered.
bake_timeline() {
  local key="$1"
  materialize_deferred "$key"
  local kind="${MEDIA_KIND[$key]}" length="" longest=0 noloop=0 replaced=0
  if [[ -n "${MEDIA_REPLACE[$key]+x}" ]]; then
    replaced=1; read -r longest noloop <<< "${MEDIA_REPLACE[$key]}"
  fi
  local input="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}"

  if [[ "$kind" == audio ]]; then
    if [[ -n "${MEDIA_REPEAT_DURATION[$key]+x}" ]]; then
      length="${MEDIA_REPEAT_DURATION[$key]}"
    else
      length="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$input")"
      length="$(LC_ALL=C awk -v d="$length" -v r="${MEDIA_REPEAT_COUNT[$key]:-1}" 'BEGIN { printf "%.6f", d * r }')"
    fi
  else
    if (( replaced )); then length="$(replaced_length "$key")"; else length="$(video_length "$key")"; fi
    local count="${MEDIA_FRAME_COUNT[$key]}" old="${MEDIA_FRAMES_DIR[$key]}" total played i j new
    total="$(LC_ALL=C awk -v l="$length" -v f="${MEDIA_FPS[$key]}" 'BEGIN { n = int(l * f + 0.5); print (n < 1 ? 1 : n) }')"
    if (( total != count )); then
      new="$(mktemp -d "$TMP_DIR/${key}_frames.XXXXXX")"
      # With NOLOOP the last frame is held once the requested repeats are over.
      played=$(( count * ${MEDIA_REPEAT_COUNT[$key]:-1} ))
      for (( i = 0; i < total; i++ )); do
        if (( replaced && noloop && i >= played )); then j=$(( count - 1 )); else j=$(( i % count )); fi
        fast_copy "$(printf '%s/frame_%06d.png' "$old" $((j + 1)))" "$(printf '%s/frame_%06d.png' "$new" $((i + 1)))"
      done
      set_frames "$key" "$new" "$total"
    fi
    length="$(LC_ALL=C awk -v n="$total" -v f="${MEDIA_FPS[$key]}" 'BEGIN { printf "%.6f", n / f }')"
    MEDIA_DURATION["$key"]="$length"
  fi

  if [[ -n "$input" ]] && has_audio "$input"; then
    local out="$TMP_DIR/${key}_baked_${RANDOM}${RANDOM}.wav"
    local -a loop=()
    (( replaced && noloop )) || loop=(-stream_loop -1)
    ffmpeg -nostdin -hide_banner -loglevel error -y "${loop[@]}" -i "$input" -map 0:a:0 \
      -af "aresample=async=1:first_pts=0,apad" -t "$length" -c:a pcm_s16le "$out"
    MEDIA_AUDIO["$key"]="$out"
  fi
  unset 'MEDIA_REPLACE[$key]' 'MEDIA_REPEAT_COUNT[$key]' 'MEDIA_REPEAT_DURATION[$key]'
}

set_frames() {
  local key="$1" dir="$2" count="$3"
  MEDIA_FRAMES_DIR["$key"]="$dir"; MEDIA_FRAME_COUNT["$key"]="$count"
  MEDIA_LAYER["$key"]="$dir/frame_000001.png"
  sync_svg_from_layer "$key"
}

# True when a video key was kept unextracted for direct decode -> JS -> encode streaming.
stream_ready() {
  local key="$1"
  (( DEFER_AVAILABLE )) || return 1
  [[ "${MEDIA_STREAM_VIDEO[$key]:-0}" == 1 ]] || return 1
  [[ "${MEDIA_KIND[$key]:-image}" == video ]] || return 1
  [[ -n "${MEDIA_SOURCE[$key]:-}" && -s "${MEDIA_SOURCE[$key]}" ]] || return 1
  return 0
}

# Probe decoded display dimensions for a video file, accounting for ±90° rotation metadata.
probe_video_dimensions() {
  local file="$1"
  ffprobe -v error -select_streams v:0 \
    -show_entries stream=width,height:stream_tags=rotate:stream_side_data=rotation \
    -of default=noprint_wrappers=1 "$file" 2>/dev/null |
    LC_ALL=C awk -F= '
      $1 == "width" && w == "" { w = $2 }
      $1 == "height" && h == "" { h = $2 }
      ($1 == "rotation" || $1 == "rotate") {
        r = int($2)
        if (r < 0) r = -r
        if (r % 180 == 90) swap = 1
      }
      END {
        if (w ~ /^[0-9]+$/ && h ~ /^[0-9]+$/) {
          if (swap) print h, w
          else print w, h
        }
      }
    '
}

# Stream a direct-mode video (source -> queued ops -> mp4/webm) without touching PNGs on disk.
render_stream_video() {
  local key="$1" format="$2" anim_path="$3"
  local source="${MEDIA_SOURCE[$key]}" fps="${MEDIA_FPS[$key]:-25}"
  local audio_input="${MEDIA_AUDIO[$key]:-$source}" audio_file=""
  if has_audio "$audio_input"; then audio_file="$audio_input"; fi

  local spec="$TMP_DIR/${key}_stream_${RANDOM}${RANDOM}.spec"
  {
    printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n' \
      "$source" "$anim_path" "$fps" "$format" \
      "${MEDIA_DEFERRED_W[$key]:-${MEDIA_W[$key]}}" \
      "${MEDIA_DEFERRED_H[$key]:-${MEDIA_H[$key]}}" \
      "$audio_file"
    printf '%s\n' "${MEDIA_DEFERRED[$key]}"
  } > "$spec"

  if ! "$NODE_BIN" "$VEGASWAVE_HELPER" --stream-video "$spec"; then
    rm -f -- "$spec" "$anim_path"
    echo "Error: direct video streaming pipeline failed for '$key'." >&2
    exit 1
  fi
  rm -f -- "$spec"
  [[ -s "$anim_path" ]] || {
    echo "Error: direct video streaming pipeline produced no output for '$key'." >&2
    exit 1
  }
}

# True when a video/gif key can queue pixel effects into a single fused pipeline.
defer_ready() {
  local key="$1"
  (( DEFER_AVAILABLE )) || return 1
  # Streamed videos have no PNG frames; ops queue straight onto the source.
  stream_ready "$key" && return 0
  local kind="${MEDIA_KIND[$key]:-image}"
  [[ "$kind" == video || "$kind" == gif ]] || return 1
  [[ -n "${MEDIA_LAYER[$key]+x}" && -s "${MEDIA_LAYER[$key]}" ]] || return 1
  [[ -n "${MEDIA_FRAMES_DIR[$key]:-}" && -d "${MEDIA_FRAMES_DIR[$key]}" ]] || return 1
  return 0
}

queue_ff() {
  local key="$1" filter="$2" new_w="$3" new_h="$4"
  local line=$'ff\t'"${new_w}"$'\t'"${new_h}"$'\t'"${filter}"
  if [[ -z "${MEDIA_DEFERRED[$key]:-}" ]]; then
    MEDIA_DEFERRED_W["$key"]="${MEDIA_W[$key]}"
    MEDIA_DEFERRED_H["$key"]="${MEDIA_H[$key]}"
    MEDIA_DEFERRED["$key"]="$line"
  else
    MEDIA_DEFERRED["$key"]+=$'\n'"$line"
  fi
  MEDIA_W["$key"]="$new_w"
  MEDIA_H["$key"]="$new_h"
}

queue_vw() {
  local key="$1"; shift
  local line=$'vw' p
  for p in "$@"; do line+=$'\t'"$p"; done
  if [[ -z "${MEDIA_DEFERRED[$key]:-}" ]]; then
    MEDIA_DEFERRED_W["$key"]="${MEDIA_W[$key]}"
    MEDIA_DEFERRED_H["$key"]="${MEDIA_H[$key]}"
    MEDIA_DEFERRED["$key"]="$line"
  else
    MEDIA_DEFERRED["$key"]+=$'\n'"$line"
  fi
}

# Queue an implode/explode (ImageMagick -implode AMOUNT) into the JS frame pipeline.
queue_im() {
  local key="$1" amount="$2"
  local line=$'im\t'"${amount}"
  if [[ -z "${MEDIA_DEFERRED[$key]:-}" ]]; then
    MEDIA_DEFERRED_W["$key"]="${MEDIA_W[$key]}"
    MEDIA_DEFERRED_H["$key"]="${MEDIA_H[$key]}"
    MEDIA_DEFERRED["$key"]="$line"
  else
    MEDIA_DEFERRED["$key"]+=$'\n'"$line"
  fi
}

# Queue a pinchpunch frame warp into the JS frame pipeline.
queue_pp() {
  local key="$1" intensity="$2" x="$3" y="$4" xs="$5" ys="$6"
  local line=$'pp\t'"${intensity}"$'\t'"${x}"$'\t'"${y}"$'\t'"${xs}"$'\t'"${ys}"
  if [[ -z "${MEDIA_DEFERRED[$key]:-}" ]]; then
    MEDIA_DEFERRED_W["$key"]="${MEDIA_W[$key]}"
    MEDIA_DEFERRED_H["$key"]="${MEDIA_H[$key]}"
    MEDIA_DEFERRED["$key"]="$line"
  else
    MEDIA_DEFERRED["$key"]+=$'\n'"$line"
  fi
}

queue_inv() {
  local key="$1"
  local line=$'inv'
  if [[ -z "${MEDIA_DEFERRED[$key]:-}" ]]; then
    MEDIA_DEFERRED_W["$key"]="${MEDIA_W[$key]}"
    MEDIA_DEFERRED_H["$key"]="${MEDIA_H[$key]}"
    MEDIA_DEFERRED["$key"]="$line"
  else
    MEDIA_DEFERRED["$key"]+=$'\n'"$line"
  fi
}

queue_hsv() {
  local key="$1" hue="$2" sat="$3" val="$4"
  local line=$'hsv\t'"${hue}"$'\t'"${sat}"$'\t'"${val}"
  if [[ -z "${MEDIA_DEFERRED[$key]:-}" ]]; then
    MEDIA_DEFERRED_W["$key"]="${MEDIA_W[$key]}"
    MEDIA_DEFERRED_H["$key"]="${MEDIA_H[$key]}"
    MEDIA_DEFERRED["$key"]="$line"
  else
    MEDIA_DEFERRED["$key"]+=$'\n'"$line"
  fi
}

queue_lr() {
  local key="$1" sensitivity="$2" strength="$3"
  local line=$'lr\t'"${sensitivity}"$'\t'"${strength}"
  if [[ -z "${MEDIA_DEFERRED[$key]:-}" ]]; then
    MEDIA_DEFERRED_W["$key"]="${MEDIA_W[$key]}"
    MEDIA_DEFERRED_H["$key"]="${MEDIA_H[$key]}"
    MEDIA_DEFERRED["$key"]="$line"
  else
    MEDIA_DEFERRED["$key"]+=$'\n'"$line"
  fi
}

# Apply queued deferred ops for $1 to real PNG frames in one streamed pipeline.
materialize_deferred() {
  local key="$1"
  [[ -n "${MEDIA_DEFERRED[$key]:-}" ]] || {
    unset 'MEDIA_DEFERRED[$key]' 'MEDIA_DEFERRED_W[$key]' 'MEDIA_DEFERRED_H[$key]'
    return 0
  }
  local in_dir="${MEDIA_FRAMES_DIR[$key]}" count="${MEDIA_FRAME_COUNT[$key]}" fps="${MEDIA_FPS[$key]:-25}"
  local out_dir spec produced other in_use
  out_dir="$(mktemp -d "$TMP_DIR/${key}_defer.XXXXXX")"
  spec="$TMP_DIR/${key}_defer_${RANDOM}${RANDOM}.spec"
  {
    printf '%s\n%s\n%s\n%s\n%s\n%s\n' \
      "$in_dir" "$out_dir" "$fps" "$count" \
      "${MEDIA_DEFERRED_W[$key]:-${MEDIA_W[$key]}}" "${MEDIA_DEFERRED_H[$key]:-${MEDIA_H[$key]}}"
    printf '%s\n' "${MEDIA_DEFERRED[$key]}"
  } > "$spec"

  # Let the helper delete source frames as it streams them when no other media shares them.
  local consume=1
  for other in "${!MEDIA_FRAMES_DIR[@]}"; do
    [[ "$other" != "$key" && "${MEDIA_FRAMES_DIR[$other]}" == "$in_dir" ]] && { consume=0; break; }
  done
  if ! VEGASWAVE_CONSUME_INPUT="$consume" "$NODE_BIN" "$VEGASWAVE_HELPER" "$spec"; then
    rm -rf -- "$out_dir" "$spec"
    echo "Error: deferred video pipeline failed for '$key'." >&2
    exit 1
  fi
  produced="$(find "$out_dir" -maxdepth 1 -type f -name 'frame_*.png' | wc -l | tr -d ' ')"
  if (( produced != count )); then
    echo "Error: deferred video pipeline produced $produced frames, expected $count for '$key'." >&2
    exit 1
  fi

  unset 'MEDIA_DEFERRED[$key]' 'MEDIA_DEFERRED_W[$key]' 'MEDIA_DEFERRED_H[$key]'
  rm -f -- "$spec"
  set_frames "$key" "$out_dir" "$count"

  if [[ -n "$in_dir" && "$in_dir" != "$out_dir" ]]; then
    in_use=0
    for other in "${!MEDIA_FRAMES_DIR[@]}"; do
      [[ "${MEDIA_FRAMES_DIR[$other]}" == "$in_dir" ]] && { in_use=1; break; }
    done
    (( in_use )) || rm -rf -- "$in_dir"
  fi
}

flush_all_deferred() {
  local k
  for k in "${!MEDIA_DEFERRED[@]}"; do
    materialize_deferred "$k"
  done
}

is_deferrable_cmd() {
  case "$1" in
    haah|mirrorleft|waaw|mirrorright|woow|mirrortop|hooh|mirrorbottom|swaprgba|hueshiftccs|hueshifthsv|flop|flip|invert|vegaswave|explode|implode|pinchpunch|lightrays)
      return 0 ;;
    *) return 1 ;;
  esac
}

# Materialize pending deferred work on any media referenced by a non-deferrable command,
# so downstream commands always observe pixels as if every prior effect already ran.
flush_deferred_for_command() {
  local cmd="$1"; shift
  if is_deferrable_cmd "$cmd"; then return 0; fi
  case "$cmd" in
    audioputreplace|audioputmix|audiopitch|audiodestroy|multipitch|repeat|repeatduration|get|function|convert)
      return 0 ;;
  esac
  local skip_key="" k arg val
  case "$cmd" in
    load)     skip_key="${2:-}" ;;
    create)   skip_key="${1:-}" ;;
    copy|clone) skip_key="${2:-}" ;;
  esac
  for k in "${!MEDIA_DEFERRED[@]}"; do
    [[ -n "${MEDIA_DEFERRED[$k]:-}" ]] || continue
    [[ -z "$skip_key" || "$k" != "$skip_key" ]] || continue
    if [[ "$cmd" == render && "${MEDIA_STREAM_VIDEO[$k]:-0}" == 1 ]]; then continue; fi
    for arg in "$@"; do
      val="$arg"
      [[ "$arg" == *=* ]] && val="${arg#*=}"
      if [[ "$arg" == "$k" || "$val" == "$k" ]]; then
        materialize_deferred "$k"
        break
      fi
    done
  done
}

# Write the frames of $1 in reverse order into directory $2, numbered after $3.
reversed_frames() {
  local key="$1" dir="$2" offset="$3" count="${MEDIA_FRAME_COUNT[$1]}" i
  for (( i = 1; i <= count; i++ )); do
    fast_copy "$(printf '%s/frame_%06d.png' "${MEDIA_FRAMES_DIR[$key]}" $((count - i + 1)))" \
      "$(printf '%s/frame_%06d.png' "$dir" $((offset + i)))"
  done
}

require_timeline() {
  [[ -n "${MEDIA_SVG[$2]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$2'" >&2; exit 1; }
  case "${MEDIA_KIND[$2]:-image}" in
    video|gif|audio) ;;
    *) echo "Error: $1 needs audio, a GIF or a video." >&2; exit 1 ;;
  esac
}

cmd_reverse() {
  local key="${1:?reverse requires MEDIA_KEY}" value="${2:-true}"
  require_timeline reverse "$key"
  value="${value,,}"; value="${value#audio=}"
  [[ "$value" == true || "$value" == false ]] || { echo "Error: AUDIO must be true or false." >&2; exit 1; }
  bake_timeline "$key"

  if [[ "${MEDIA_KIND[$key]}" != audio ]]; then
    local dir; dir="$(mktemp -d "$TMP_DIR/${key}_frames.XXXXXX")"
    reversed_frames "$key" "$dir" 0
    set_frames "$key" "$dir" "${MEDIA_FRAME_COUNT[$key]}"
  else
    value=true   # audio-only media is always reversed
  fi

  local input="${MEDIA_AUDIO[$key]:-}"
  if [[ "$value" == true && -n "$input" ]]; then
    local out="$TMP_DIR/${key}_reverse_${RANDOM}${RANDOM}.wav"
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "$input" -af areverse -c:a pcm_s16le "$out"
    MEDIA_AUDIO["$key"]="$out"
  fi
}

cmd_seesaw() {
  local key="${1:?seesaw requires MEDIA_KEY}"
  require_timeline seesaw "$key"
  bake_timeline "$key"

  if [[ "${MEDIA_KIND[$key]}" != audio ]]; then
    local dir count="${MEDIA_FRAME_COUNT[$key]}"
    dir="$(mktemp -d "$TMP_DIR/${key}_frames.XXXXXX")"
    local source_frame
    for source_frame in "${MEDIA_FRAMES_DIR[$key]}"/frame_*.png; do fast_copy "$source_frame" "$dir/"; done
    reversed_frames "$key" "$dir" "$count"
    set_frames "$key" "$dir" $((count * 2))
    MEDIA_DURATION["$key"]="$(LC_ALL=C awk -v n="$((count * 2))" -v f="${MEDIA_FPS[$key]}" 'BEGIN { printf "%.6f", n / f }')"
  fi

  local input="${MEDIA_AUDIO[$key]:-}"
  if [[ -n "$input" ]]; then
    local out="$TMP_DIR/${key}_seesaw_${RANDOM}${RANDOM}.wav"
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "$input" \
      -filter_complex "[0:a]asplit[f][r];[r]areverse[b];[f][b]concat=n=2:v=0:a=1[o]" -map "[o]" -c:a pcm_s16le "$out"
    MEDIA_AUDIO["$key"]="$out"
  fi
}

cmd_wiggle() {
  local key="${1:?wiggle requires MEDIA_KEY}"; shift
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  local direction=right amount=10 wavelengths=0.5 speed=1 loop=false
  local -a names=(direction amount wavelengths speed loop)
  local arg name value position=0
  for arg in "$@"; do
    if [[ "$arg" == *=* ]]; then name="${arg%%=*}"; name="${name,,}"; value="${arg#*=}"
    else name="${names[$position]:-}"; value="$arg"; fi
    position=$((position + 1))
    case "$name" in
      direction) direction="${value,,}" ;;
      amount) amount="$value" ;;
      wavelengths) wavelengths="$value" ;;
      speed) speed="$value" ;;
      loop) loop="${value,,}" ;;
      *) echo "Error: unknown wiggle option '$arg'" >&2; exit 1 ;;
    esac
  done

  in_range() {
    [[ "$2" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] && LC_ALL=C awk -v v="$2" -v a="$3" -v b="$4" 'BEGIN { exit !(v >= a && v <= b) }' ||
      { echo "Error: $1 must be between $3 and $4 (got '$2')" >&2; exit 1; }
  }
  in_range AMOUNT "$amount" 1 100
  in_range WAVELENGTHS "$wavelengths" 0 100
  in_range SPEED "$speed" 0.25 10
  [[ "$loop" == true || "$loop" == false ]] || { echo "Error: LOOP must be true or false." >&2; exit 1; }
  local axis sign
  case "$direction" in
    right) axis=x; sign=-1 ;; left) axis=x; sign=1 ;;
    down)  axis=y; sign=-1 ;; up)   axis=y; sign=1 ;;
    *) echo "Error: DIRECTION must be down, left, right or up." >&2; exit 1 ;;
  esac
  local bin; bin="$(magick_bin)"
  [[ -n "$bin" ]] || { echo "Error: ImageMagick is required for wiggle." >&2; exit 1; }
  [[ "${MEDIA_KIND[$key]:-image}" != audio ]] || { echo "Error: wiggle does not work on audio." >&2; exit 1; }

  # A still image becomes a one-second animation.
  if [[ "${MEDIA_KIND[$key]:-image}" == image ]]; then
    local still; still="$(mktemp -d "$TMP_DIR/${key}_frames.XXXXXX")"
    local n
    for (( n = 1; n <= 25; n++ )); do cp "${MEDIA_LAYER[$key]}" "$(printf '%s/frame_%06d.png' "$still" "$n")"; done
    MEDIA_KIND["$key"]=gif; MEDIA_FPS["$key"]=25; MEDIA_DURATION["$key"]=1
    set_frames "$key" "$still" 25
  else
    bake_timeline "$key"
  fi

  local count="${MEDIA_FRAME_COUNT[$key]}" fps="${MEDIA_FPS[$key]}" w="${MEDIA_W[$key]}" h="${MEDIA_H[$key]}"
  # SPEED = waves per second. LOOP=true rounds to a whole number of waves so the end meets the start.
  local cycles
  cycles="$(LC_ALL=C awk -v s="$speed" -v n="$count" -v f="$fps" -v l="$loop" 'BEGIN {
    c = s * n / f; if (l == "true") { c = int(c + 0.5); if (c < 1) c = 1 } printf "%.8f", c }')"

  local end args
  if [[ "$axis" == x ]]; then end="$((w - 1)),0"; args="${amount},0"; else end="0,$((h - 1))"; args="0,${amount}"; fi

  local dir i phase src dst
  local -a pids=()
  dir="$(mktemp -d "$TMP_DIR/${key}_frames.XXXXXX")"
  for (( i = 0; i < count; i++ )); do
    phase="$(LC_ALL=C awk -v g="$sign" -v c="$cycles" -v k="$i" -v n="$count" 'BEGIN { printf "%.6f", (g * 360 * c * k / n) % 360 }')"
    printf -v src '%s/frame_%06d.png' "${MEDIA_FRAMES_DIR[$key]}" "$((i + 1))"
    printf -v dst '%s/frame_%06d.png' "$dir" "$((i + 1))"
    (
      MAGICK_THREAD_LIMIT=1 "$bin" "$src" +repage \
        \( -size "${w}x${h}" xc:black -sparse-color barycentric "0,0 black $end white" \
           -function Sinusoid "${wavelengths},${phase},0.5,0.5" \) \
        -virtual-pixel edge -define compose:args="$args" -compose displace -composite "PNG32:$dst"
    ) &
    pids+=("$!")
    if (( ${#pids[@]} >= FRAME_JOBS )); then
      wait_frame_jobs "${pids[@]}" || { echo "Error: wiggle frame processing failed for '$key'." >&2; exit 1; }
      pids=()
    fi
  done
  if (( ${#pids[@]} )); then
    wait_frame_jobs "${pids[@]}" || { echo "Error: wiggle frame processing failed for '$key'." >&2; exit 1; }
  fi
  set_frames "$key" "$dir" "$count"
}

render_audio() {
  local key="$1" ext="$2"
  local input="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}"
  [[ -n "$input" ]] && has_audio "$input" || { echo "Error: '$key' has no audio to render." >&2; exit 1; }

  local -a codec=() loop=() limit=()
  case "$ext" in
    mp3) codec=(-c:a libmp3lame -b:a 192k) ;;
    aac) codec=(-c:a aac -b:a 192k) ;;
    wav) codec=(-c:a pcm_s16le) ;;
    ogg) codec=(-c:a libvorbis -q:a 5) ;;
    flac) codec=(-c:a flac) ;;
  esac
  if [[ -n "${MEDIA_REPEAT_DURATION[$key]+x}" ]]; then
    loop=(-stream_loop -1); limit=(-t "${MEDIA_REPEAT_DURATION[$key]}")
  elif (( ${MEDIA_REPEAT_COUNT[$key]:-1} > 1 )); then
    loop=(-stream_loop "$((MEDIA_REPEAT_COUNT[$key] - 1))")
  fi

  if [[ -n "${MEDIA_REPLACE[$key]+x}" ]]; then
    local longest noloop
    read -r longest noloop <<< "${MEDIA_REPLACE[$key]}"
    limit=(-t "$(replaced_length "$key")" -af apad)
    if (( noloop )); then loop=(); else loop=(-stream_loop -1); fi
  fi

  local tag="${MEDIA_TAG[$key]:-}"
  if [[ -z "$tag" ]]; then tag="$RANDOM"; MEDIA_TAG["$key"]="$tag"; fi
  local out="${OUTPUT_DIR%/}/${key}.overlay.${tag}.${ext}"
  ffmpeg -nostdin -hide_banner -loglevel error -y "${loop[@]}" -i "$input" -map 0:a:0 "${limit[@]}" "${codec[@]}" "$out"
  echo "$out"
}

round_int() {
  LC_ALL=C awk "BEGIN { printf \"%d\", ($1) + ($1 >= 0 ? 0.5 : -0.5) }"
}

# ---------- Backend Detection ----------

pick_backend() {
  if [[ "$BACKEND" != "auto" ]]; then
    echo "$BACKEND"
    return
  fi
  if command -v magick >/dev/null 2>&1; then
    echo "magick"
  elif command -v convert >/dev/null 2>&1; then
    echo "convert"
  elif command -v rsvg-convert >/dev/null 2>&1; then
    echo "rsvg"
  elif command -v inkscape >/dev/null 2>&1; then
    echo "inkscape"
  else
    echo "svg-only"
  fi
}

ACTIVE_BACKEND="$(pick_backend)"

magick_bin() {
  if command -v magick >/dev/null 2>&1; then
    echo "magick"
  elif command -v convert >/dev/null 2>&1; then
    echo "convert"
  else
    echo ""
  fi
}

# ---------- Fetch & Probe Loaded Images ----------

fetch_image_source() {
  local src="$1"
  local dest="$2"

  if [[ "$src" =~ ^https?:// ]]; then
    # The server downloads every load URL in parallel before the script starts.
    if [[ -n "${MEDIASCRIPT_PREFETCH_DIR:-}" ]] && command -v sha1sum >/dev/null 2>&1; then
      local prefetched; prefetched="$MEDIASCRIPT_PREFETCH_DIR/$(printf '%s' "$src" | sha1sum | cut -c1-40)"
      if [[ -s "$prefetched" ]]; then cp "$prefetched" "$dest"; return 0; fi
    fi
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL --max-time 30 -A "mediascript/1.0" "$src" -o "$dest"
    elif command -v wget >/dev/null 2>&1; then
      wget -q -T 30 -U "mediascript/1.0" "$src" -O "$dest"
    else
      echo "Error: curl or wget is required to load URL '$src'" >&2
      exit 1
    fi
  else
    [[ -f "$src" ]] || { echo "Error: image file not found '$src'" >&2; exit 1; }
    cp "$src" "$dest"
  fi
}

probe_dimensions() {
  local img_path="$1"
  local bin
  bin="$(magick_bin)"

  if [[ -n "$bin" ]]; then
    if [[ "$bin" == "magick" ]]; then
      magick identify -format "%w %h" "${img_path}[0]" 2>/dev/null && return 0
    else
      identify -format "%w %h" "${img_path}[0]" 2>/dev/null && return 0
    fi
  elif command -v identify >/dev/null 2>&1; then
    identify -format "%w %h" "${img_path}[0]" 2>/dev/null && return 0
  fi

  echo "Error: ImageMagick (magick or identify) is required to read image dimensions." >&2
  exit 1
}

# ---------- Native ImageMagick Layer Ops ----------

write_solid_layer() {
  local key="$1" w="$2" h="$3" r="$4" g="$5" b="$6" a="$7"
  local layer_path="$TMP_DIR/${key}_${RANDOM}.png"
  local bin
  bin="$(magick_bin)"

  [[ -n "$bin" ]] || return 0

  local alpha_dec
  alpha_dec=$(LC_ALL=C awk "BEGIN { printf \"%.4f\", ${a}/255 }")

  if [[ "$a" -eq 0 ]]; then
    "$bin" -size "${w}x${h}" xc:none PNG32:"$layer_path"
  else
    "$bin" -size "${w}x${h}" "xc:rgba(${r},${g},${b},${alpha_dec})" PNG32:"$layer_path"
  fi
  MEDIA_LAYER["$key"]="$layer_path"
}

composite_layer() {
  local dst_key="$1" src_key="$2" x="$3" y="$4"
  local bin
  bin="$(magick_bin)"

  [[ -n "$bin" ]] || return 0
  [[ -n "${MEDIA_LAYER[$dst_key]+x}" && -n "${MEDIA_LAYER[$src_key]+x}" ]] || return 0

  local xi yi sign_x sign_y geom out_layer
  xi=$(round_int "$x")
  yi=$(round_int "$y")
  sign_x="+"; [[ "$xi" -lt 0 ]] && sign_x=""
  sign_y="+"; [[ "$yi" -lt 0 ]] && sign_y=""
  geom="${sign_x}${xi}${sign_y}${yi}"

  if [[ "${MEDIA_KIND[$dst_key]:-image}" == video || "${MEDIA_KIND[$dst_key]:-image}" == gif ]]; then
    local frames="${MEDIA_FRAMES_DIR[$dst_key]}" count i dst_frame src_frame out_frame src_count src_frames src_i
    local -a pids=()
    count="${MEDIA_FRAME_COUNT[$dst_key]}"
    for ((i=1; i<=count; i++)); do
      printf -v dst_frame '%s/frame_%06d.png' "$frames" "$i"
      if [[ "${MEDIA_KIND[$src_key]:-image}" == video || "${MEDIA_KIND[$src_key]:-image}" == gif ]]; then
        src_count="${MEDIA_FRAME_COUNT[$src_key]}"; src_frames="${MEDIA_FRAMES_DIR[$src_key]}"
        src_i=$(( (i - 1) % src_count + 1 ))
        printf -v src_frame '%s/frame_%06d.png' "$src_frames" "$src_i"
      else
        src_frame="${MEDIA_LAYER[$src_key]}"
      fi
      [[ -s "$dst_frame" && -s "$src_frame" ]] || continue
      out_frame="$TMP_DIR/${dst_key}_comp_${i}_${RANDOM}.png"
      (
        MAGICK_THREAD_LIMIT=1 "$bin" "$dst_frame" "$src_frame" -gravity NorthWest -geometry "$geom" -compose Over -composite "PNG32:$out_frame" &&
          mv -f -- "$out_frame" "$dst_frame"
      ) &
      pids+=("$!")
      if (( ${#pids[@]} >= FRAME_JOBS )); then
        wait_frame_jobs "${pids[@]}" || { echo "Error: overlay compositing failed for '$dst_key'." >&2; exit 1; }
        pids=()
      fi
    done
    if (( ${#pids[@]} )); then
      wait_frame_jobs "${pids[@]}" || { echo "Error: overlay compositing failed for '$dst_key'." >&2; exit 1; }
    fi
    printf -v out_layer '%s/frame_%06d.png' "$frames" 1
    MEDIA_LAYER["$dst_key"]="$out_layer"
  else
    out_layer="$TMP_DIR/${dst_key}_comp_${RANDOM}.png"
    "$bin" "${MEDIA_LAYER[$dst_key]}" "${MEDIA_LAYER[$src_key]}" \
      -gravity NorthWest -geometry "$geom" -compose Over -composite PNG32:"$out_layer"
    MEDIA_LAYER["$dst_key"]="$out_layer"
  fi
}

sync_svg_from_layer() {
  local key="$1"
  local layer="${MEDIA_LAYER[$key]:-}"
  local w="${MEDIA_W[$key]}"
  local h="${MEDIA_H[$key]}"
  [[ -n "$layer" && -s "$layer" ]] || return 0

  local tag="${MEDIA_TAG[$key]:-}"
  local svg_path
  if [[ -n "$tag" ]]; then
    svg_path="${IMAGES_DIR%/}/${key}.overlay.${tag}.svg"
  else
    tag="$RANDOM"
    svg_path="${IMAGES_DIR%/}/${key}.overlay.${tag}.svg"
    MEDIA_TAG["$key"]="$tag"
  fi

  local abs_layer
  abs_layer="$(cd "$(dirname "$layer")" && pwd)/$(basename "$layer")"

  cat > "$svg_path" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="${w}" height="${h}" viewBox="0 0 ${w} ${h}">
  <image x="0" y="0" width="${w}" height="${h}" href="file://${abs_layer}" xlink:href="file://${abs_layer}" />
</svg>
EOF
  MEDIA_SVG["$key"]="$svg_path"
}

apply_im_effect() {
  local key="$1"
  shift
  local bin
  bin="$(magick_bin)"

  [[ -n "$bin" ]] || { echo "Error: ImageMagick (magick or convert) is required for effects." >&2; exit 1; }
  [[ -n "${MEDIA_LAYER[$key]+x}" && -s "${MEDIA_LAYER[$key]}" ]] || {
    echo "Error: unknown or empty MEDIA_KEY '$key'" >&2
    exit 1
  }

  if [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif ]]; then
    local frames="${MEDIA_FRAMES_DIR[$key]}" count i frame out_layer
    local -a pids=()
    count="${MEDIA_FRAME_COUNT[$key]}"
    for ((i=1; i<=count; i++)); do
      printf -v frame '%s/frame_%06d.png' "$frames" "$i"
      [[ -s "$frame" ]] || continue
      out_layer="$TMP_DIR/${key}_fx_${i}_${RANDOM}.png"
      (
        MAGICK_THREAD_LIMIT=1 "$bin" "$frame" "$@" "PNG32:$out_layer" &&
          mv -f -- "$out_layer" "$frame"
      ) &
      pids+=("$!")
      if (( ${#pids[@]} >= FRAME_JOBS )); then
        wait_frame_jobs "${pids[@]}" || { echo "Error: an ImageMagick frame effect failed for '$key'." >&2; exit 1; }
        pids=()
      fi
    done
    if (( ${#pids[@]} )); then
      wait_frame_jobs "${pids[@]}" || { echo "Error: an ImageMagick frame effect failed for '$key'." >&2; exit 1; }
    fi
    printf -v out_layer '%s/frame_%06d.png' "$frames" 1
    MEDIA_LAYER["$key"]="$out_layer"
  else
    out_layer="$TMP_DIR/${key}_fx_${RANDOM}.png"
    "$bin" "${MEDIA_LAYER[$key]}" "$@" PNG32:"$out_layer"
    MEDIA_LAYER["$key"]="$out_layer"
  fi
  sync_svg_from_layer "$key"
}

# ---------- SVG Builders ----------

write_solid_svg() {
  local key="$1" w="$2" h="$3" r="$4" g="$5" b="$6" a="$7"
  local svg_path="$TMP_DIR/${key}.svg"
  local alpha_dec
  alpha_dec=$(LC_ALL=C awk "BEGIN { printf \"%.4f\", ${a}/255 }")

  cat > "$svg_path" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}" viewBox="0 0 ${w} ${h}">
  <rect x="0" y="0" width="${w}" height="${h}" fill="rgb(${r},${g},${b})" fill-opacity="${alpha_dec}" />
</svg>
EOF
  MEDIA_SVG["$key"]="$svg_path"
}

write_overlay_svg() {
  local dst_key="$1" src_key="$2" x="$3" y="$4"
  local w="${MEDIA_W[$dst_key]}"
  local h="${MEDIA_H[$dst_key]}"
  local sw="${MEDIA_W[$src_key]}"
  local sh="${MEDIA_H[$src_key]}"
  local dst_svg="${MEDIA_SVG[$dst_key]}"
  local src_svg="${MEDIA_SVG[$src_key]}"

  local tag="${RANDOM}"
  local out_svg="${IMAGES_DIR%/}/${dst_key}.overlay.${tag}.svg"

  local dst_inner src_inner
  dst_inner=$(sed -n '/<svg[^>]*>/,/<\/svg>/{ /<svg[^>]*>/d; /<\/svg>/d; p; }' "$dst_svg")
  src_inner=$(sed -n '/<svg[^>]*>/,/<\/svg>/{ /<svg[^>]*>/d; /<\/svg>/d; p; }' "$src_svg")

  cat > "$out_svg" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="${w}" height="${h}" viewBox="0 0 ${w} ${h}">
  ${dst_inner}
  <g transform="translate(${x},${y})">
    <svg width="${sw}" height="${sh}" viewBox="0 0 ${sw} ${sh}">
      ${src_inner}
    </svg>
  </g>
</svg>
EOF
  MEDIA_SVG["$dst_key"]="$out_svg"
  MEDIA_TAG["$dst_key"]="$tag"
  echo "$out_svg"
}

# ---------- SVG to Raster Converter ----------

convert_svg_to_output() {
  local key="$1" svg_path="$2" out_path="$3" mime="$4" w="$5" h="$6" ext="$7"

  case "$ACTIVE_BACKEND" in
    rsvg)
      if [[ "$ext" == "jpg" ]]; then
        local tmp_png="$TMP_DIR/${key}.tmp.png"
        rsvg-convert -w "$w" -h "$h" -o "$tmp_png" "$svg_path"
        if command -v magick >/dev/null 2>&1; then
          magick "$tmp_png" -background white -alpha remove -alpha off "$out_path"
        else
          cp "$tmp_png" "${out_path%.*}.png"
        fi
      else
        rsvg-convert -w "$w" -h "$h" -o "$out_path" "$svg_path"
      fi
      return 0
      ;;
    inkscape)
      inkscape "$svg_path" --export-type="$ext" --export-filename="$out_path" >/dev/null 2>&1
      return 0
      ;;
    magick|convert)
      local bin
      bin="$(magick_bin)"
      if "$bin" -background none "SVG:${svg_path}" -resize "${w}x${h}!" "$out_path" 2>/dev/null && [[ -s "$out_path" ]]; then
        return 0
      fi
      local layer="${MEDIA_LAYER[$key]:-}"
      if [[ -n "$layer" && -s "$layer" ]]; then
        if [[ "$ext" == "jpg" ]]; then
          "$bin" "$layer" -background white -alpha remove -alpha off "$out_path"
        else
          cp "$layer" "$out_path"
        fi
        return 0
      fi
      echo "Error: $bin could not convert '$svg_path' to '$out_path' and no fallback layer exists." >&2
      exit 1
      ;;
    svg-only)
      cp "$svg_path" "${out_path%.*}.svg"
      return 0
      ;;
    *)
      echo "Error: unsupported MEDIASCRIPT_BACKEND '$ACTIVE_BACKEND'. Use auto, rsvg, inkscape, magick, convert, or svg-only." >&2
      exit 1
      ;;
  esac
}

# ---------- Text Image Builders (Bash + ImageMagick) ----------

xml_escape_text() {
  local value="$1"
  value="${value//&/\&amp;}"
  value="${value//</\&lt;}"
  value="${value//>/\&gt;}"
  printf '%s' "$value"
}

resolve_text_font() {
  local requested="${1:-sans}" family
  case "${requested,,}" in
    sans) requested="DejaVu Sans" ;;
    serif) requested="DejaVu Serif" ;;
    monospace|mono|dejavumono|freemono) requested="DejaVu Sans Mono" ;;
    impact) requested="Impact" ;;
    arial) requested="Arial" ;;
    calibri) requested="Calibri" ;;
    tahoma) requested="Tahoma" ;;
    opensans) requested="Open Sans" ;;
    montserratbold) requested="Montserrat:style=Bold" ;;
    montserratsemibold) requested="Montserrat:style=SemiBold" ;;
    titilliumblack) requested="Titillium Web:style=Black" ;;
    sfprothin) requested="SF Pro Display:style=Thin" ;;
    sfprotext) requested="SF Pro Text" ;;
    sfpro) requested="SF Pro Display" ;;
    mplus1c) requested="M PLUS 1c" ;;
    mplus2p) requested="M PLUS 2p" ;;
    msgothic) requested="MS Gothic" ;;
    daysone) requested="Days One" ;;
    mrdafoe) requested="Mr Dafoe" ;;
    pricedown) requested="Pricedown" ;;
    saira) requested="Saira" ;;
    titillium) requested="Titillium Web" ;;
    *) ;;
  esac
  if command -v fc-match >/dev/null 2>&1; then
    family="$(fc-match -f '%{file}' "$requested" 2>/dev/null | head -n 1)"
    if [[ -n "$family" && -f "$family" ]]; then printf '%s' "$family"; return 0; fi
  fi
  printf '%s' "$requested"
}

wrap_text_for_width() {
  local value="$1" max_chars="$2"
  awk -v limit="$max_chars" '
    {
      if (limit < 1) { print; next }
      n = split($0, words, /[[:space:]]+/)
      line = ""
      for (i = 1; i <= n; i++) {
        word = words[i]
        if (word == "") continue
        if (line == "") line = word
        else if (length(line) + 1 + length(word) <= limit) line = line " " word
        else { print line; line = word }
      }
      print line
    }
  ' <<< "$value"
}

make_color_layer() {
  local bin="$1" color="$2" mask="$3" out="$4" w="$5" h="$6"
  "$bin" -size "${w}x${h}" "xc:${color}" "$mask" -compose CopyOpacity -composite PNG32:"$out"
}

cmd_text() {
  local key="${1:?text requires MEDIA_KEY}"
  shift
  local -A opt=()
  local -a text_parts=()
  local token name
  for token in "$@"; do
    if [[ "$token" == *=* ]]; then
      name="${token%%=*}"; name="${name^^}"
      case "$name" in
        FONT|SIZE|COLOR|WIDTH|ALIGN|LINE_SPACING|LETTER_SPACING|MARKUP|STROKE|STROKE_WIDTH|SHADOW|SHADOW_X|SHADOW_Y|SHADOW_BLUR|BACKGROUND|BG|PADDING|RADIUS|FILL)
          [[ "$name" == BG ]] && name=BACKGROUND
          opt["$name"]="${token#*=}"
          continue
          ;;
      esac
    fi
    text_parts+=("$token")
  done

  local text="${text_parts[*]}"
  text="${text//\\n/$'\n'}"
  [[ -n "$text" ]] || { echo "Error: text requires text content" >&2; exit 1; }

  local bin
  bin="$(magick_bin)"
  [[ -n "$bin" ]] || { echo "Error: ImageMagick is required for the text command (install magick or convert)." >&2; exit 1; }

  local font="${opt[FONT]:-sans}" size="${opt[SIZE]:-48}" color="${opt[COLOR]:-black}"
  local width="${opt[WIDTH]:-0}" align="${opt[ALIGN]:-center}"
  local line_spacing="${opt[LINE_SPACING]:-1}" letter_spacing="${opt[LETTER_SPACING]:-0}"
  local markup="${opt[MARKUP]:-false}" stroke="${opt[STROKE]:-none}"
  local stroke_width="${opt[STROKE_WIDTH]:-}" shadow="${opt[SHADOW]:-none}"
  local shadow_x="${opt[SHADOW_X]:-}" shadow_y="${opt[SHADOW_Y]:-}"
  local shadow_blur="${opt[SHADOW_BLUR]:-}" background="${opt[BACKGROUND]:-none}"
  local padding="${opt[PADDING]:-}" radius="${opt[RADIUS]:-0}" fill="${opt[FILL]:-none}"

  [[ "$size" =~ ^[0-9]+$ ]] && (( size >= 1 && size <= 500 )) || { echo "Error: SIZE must be an integer from 1 to 500" >&2; exit 1; }
  [[ "$align" =~ ^(left|center|right|justify)$ ]] || { echo "Error: ALIGN must be left, center, right, or justify" >&2; exit 1; }
  [[ "$line_spacing" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "Error: LINE_SPACING must be a number" >&2; exit 1; }
  [[ "$letter_spacing" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || { echo "Error: LETTER_SPACING must be a number" >&2; exit 1; }

  [[ -n "$stroke_width" ]] || stroke_width="$(awk -v n="$size" 'BEGIN{printf "%.3f",n/16}')"
  [[ -n "$shadow_x" ]] || shadow_x="$(awk -v n="$size" 'BEGIN{printf "%.3f",n/16}')"
  [[ -n "$shadow_y" ]] || shadow_y="$(awk -v n="$size" 'BEGIN{printf "%.3f",n/16}')"
  [[ -n "$shadow_blur" ]] || shadow_blur="$(awk -v n="$size" 'BEGIN{printf "%.3f",n/12}')"
  [[ -n "$padding" ]] || { if [[ "$background" == none ]]; then padding=0; else padding="$(awk -v n="$size" 'BEGIN{printf "%.3f",n/4}')"; fi; }
  padding="$(awk -v p="$padding" 'BEGIN{if(p<0)p=0; printf "%d",int(p+0.5)}')"

  width="$(eval_expr "$width")"
  if (( width > 0 )) && [[ "$markup" != true && "$markup" != TRUE && "$markup" != 1 ]]; then
    local wrap_chars
    wrap_chars="$(awk -v w="$width" -v s="$size" 'BEGIN { n=int(w/(s*0.56)); if(n<1)n=1; print n }')"
    text="$(wrap_text_for_width "$text" "$wrap_chars")"
  fi

  local font_file render_text
  font_file="$(resolve_text_font "$font")"
  render_text="$text"
  if [[ "$markup" != true && "$markup" != TRUE && "$markup" != 1 ]]; then
    render_text="$(xml_escape_text "$text")"
  fi

  local work="$TMP_DIR/${key}_text_${RANDOM}"
  local raw="$work.raw.png" mask="$work.mask.png" base="$work.base.png"
  local stroke_mask="$work.stroke-mask.png" stroke_layer="$work.stroke.png"
  local shadow_mask="$work.shadow-mask.png" shadow_layer="$work.shadow.png"
  local final="$work.final.png" bg_layer="$work.background.png" fill_layer="$work.fill.png"
  local line_extra
  line_extra="$(awk -v n="$size" -v l="$line_spacing" 'BEGIN{printf "%.3f",n*(l-1)}')"
  local -a magick_args=(-background none -font "$font_file" -pointsize "$size" -interline-spacing "$line_extra" -kerning "$letter_spacing")

  # Plain text uses label: (honors -font and -fill, needs no Pango); markup needs pango:.
  local text_src="pango:${render_text}" gravity=Center
  if [[ "$markup" != true && "$markup" != TRUE && "$markup" != 1 ]]; then
    local label="${text//\\/\\\\}"
    label="${label//%/%%}"
    [[ "$label" == @* ]] && label="\\$label"
    text_src="label:${label}"
    case "$align" in left) gravity=West ;; right) gravity=East ;; esac
    magick_args+=(-gravity "$gravity")
  fi

  "$bin" "${magick_args[@]}" -fill white "$text_src" -trim +repage PNG32:"$raw"
  "$bin" "$raw" -alpha extract -depth 8 PNG:"$mask"
  local dims base_w base_h
  if [[ "$bin" == magick ]]; then dims="$(magick identify -format '%w %h' "$mask")"; else dims="$(identify -format '%w %h' "$mask")"; fi
  base_w="${dims%% *}"; base_h="${dims##* }"
  [[ "$base_w" =~ ^[0-9]+$ && "$base_h" =~ ^[0-9]+$ ]] && (( base_w > 0 && base_h > 0 )) || { echo "Error: text could not be measured; check the font and markup." >&2; exit 1; }

  local has_text_fill=1
  if [[ "$color" == none && "$fill" == none ]]; then has_text_fill=0; fi
  if (( has_text_fill )); then
    "$bin" "${magick_args[@]}" -fill "$color" "$text_src" -trim +repage PNG32:"$base"
  fi

  local stroke_border=0 shadow_pad=0
  if [[ "$stroke" != none ]]; then stroke_border="$(awk -v n="$stroke_width" 'BEGIN{v=int(n+0.999); if(v<1)v=1; print v+2}')"; fi
  if [[ "$shadow" != none ]]; then shadow_pad="$(awk -v n="$shadow_blur" 'BEGIN{v=int(n*2+0.999); if(v<1)v=1; print v}')"; fi

  local sx sy pad_l pad_r pad_t pad_b canvas_w canvas_h base_x base_y
  sx="$(round_int "$shadow_x")"; sy="$(round_int "$shadow_y")"
  pad_l="$(awk -v p="$padding" -v b="$stroke_border" -v q="$shadow_pad" -v x="$sx" 'BEGIN{v=p+b+q-x; if(v<p+b)v=p+b; print int(v+2)}')"
  pad_r="$(awk -v p="$padding" -v b="$stroke_border" -v q="$shadow_pad" -v x="$sx" 'BEGIN{v=p+b+q+x; if(v<p+b)v=p+b; print int(v+2)}')"
  pad_t="$(awk -v p="$padding" -v b="$stroke_border" -v q="$shadow_pad" -v y="$sy" 'BEGIN{v=p+b+q-y; if(v<p+b)v=p+b; print int(v+2)}')"
  pad_b="$(awk -v p="$padding" -v b="$stroke_border" -v q="$shadow_pad" -v y="$sy" 'BEGIN{v=p+b+q+y; if(v<p+b)v=p+b; print int(v+2)}')"
  canvas_w=$((base_w + pad_l + pad_r)); canvas_h=$((base_h + pad_t + pad_b))
  base_x="$pad_l"; base_y="$pad_t"
  "$bin" -size "${canvas_w}x${canvas_h}" xc:none PNG32:"$final"

  if [[ "$shadow" != none ]]; then
    "$bin" "$mask" -blur "0x${shadow_blur}" PNG:"$shadow_mask"
    make_color_layer "$bin" "$shadow" "$shadow_mask" "$shadow_layer" "$base_w" "$base_h"
    local shx=$((base_x + sx)) shy=$((base_y + sy)) shx_geom shy_geom
    shx_geom="+$shx"; shy_geom="+$shy"
    (( shx < 0 )) && shx_geom="$shx"
    (( shy < 0 )) && shy_geom="$shy"
    "$bin" "$final" "$shadow_layer" -geometry "${shx_geom}${shy_geom}" -compose Over -composite PNG32:"$final"
  fi

  if [[ "$background" != none ]]; then
    local bg_x=$((base_x - padding)) bg_y=$((base_y - padding))
    local bg_x2=$((base_x + base_w - 1 + padding)) bg_y2=$((base_y + base_h - 1 + padding))
    if [[ "$radius" =~ ^[0-9]+([.][0-9]+)?$ ]] && awk -v r="$radius" 'BEGIN{exit !(r>0)}'; then
      "$bin" -size "${canvas_w}x${canvas_h}" xc:none -fill "$background" -draw "roundrectangle ${bg_x},${bg_y} ${bg_x2},${bg_y2} ${radius},${radius}" PNG32:"$bg_layer"
    else
      "$bin" -size "${canvas_w}x${canvas_h}" xc:none -fill "$background" -draw "rectangle ${bg_x},${bg_y} ${bg_x2},${bg_y2}" PNG32:"$bg_layer"
    fi
    "$bin" "$final" "$bg_layer" -compose Over -composite PNG32:"$final"
  fi

  if [[ "$stroke" != none ]]; then
    "$bin" "$mask" -bordercolor black -border "$stroke_border" -morphology EdgeOut "Disk:${stroke_width}" PNG:"$stroke_mask"
    local sdims sw sh
    if [[ "$bin" == magick ]]; then sdims="$(magick identify -format '%w %h' "$stroke_mask")"; else sdims="$(identify -format '%w %h' "$stroke_mask")"; fi
    sw="${sdims%% *}"; sh="${sdims##* }"
    make_color_layer "$bin" "$stroke" "$stroke_mask" "$stroke_layer" "$sw" "$sh"
    local stroke_geom_x=$((base_x - stroke_border)) stroke_geom_y=$((base_y - stroke_border))
    "$bin" "$final" "$stroke_layer" -geometry "+${stroke_geom_x}+${stroke_geom_y}" -compose Over -composite PNG32:"$final"
  fi

  if [[ "$fill" != none ]]; then
    [[ -n "${MEDIA_W[$fill]+x}" && -n "${MEDIA_LAYER[$fill]+x}" && -s "${MEDIA_LAYER[$fill]}" ]] || { echo "Error: FILL requires a loaded raster MEDIA_KEY '$fill'" >&2; exit 1; }
    "$bin" "${MEDIA_LAYER[$fill]}" -resize "${base_w}x${base_h}!" PNG32:"$fill_layer"
    local fill_text="$work.fill-text.png"
    "$bin" "$fill_layer" "$mask" -compose CopyOpacity -composite PNG32:"$fill_text"
    "$bin" "$final" "$fill_text" -geometry "+${base_x}+${base_y}" -compose Over -composite PNG32:"$final"
  elif (( has_text_fill )); then
    "$bin" "$final" "$base" -geometry "+${base_x}+${base_y}" -compose Over -composite PNG32:"$final"
  fi

  local svg_path="${IMAGES_DIR%/}/${key}.overlay.${RANDOM}.svg"
  {
    printf '<svg xmlns="http://www.w3.org/2000/svg" width="%s" height="%s" viewBox="0 0 %s %s">\n' "$canvas_w" "$canvas_h" "$canvas_w" "$canvas_h"
    printf '<image x="0" y="0" width="%s" height="%s" href="data:image/png;base64,' "$canvas_w" "$canvas_h"
    base64 < "$final" | tr -d '\n'
    printf '"/>\n</svg>\n'
  } > "$svg_path"
  MEDIA_W["$key"]="$canvas_w"; MEDIA_H["$key"]="$canvas_h"
  MEDIA_SVG["$key"]="$svg_path"; MEDIA_LAYER["$key"]="$final"
  MEDIA_TAG["$key"]="${svg_path##*.overlay.}"
  MEDIA_TAG["$key"]="${MEDIA_TAG[$key]%.svg}"
}

ascii_glyph() {
  case "$1" in
    A) printf ' ### \n#   #\n#   #\n#####\n#   #\n#   #\n#   #\n' ;;
    B) printf '#### \n#   #\n#   #\n#### \n#   #\n#   #\n#### \n' ;;
    C) printf ' ### \n#   #\n#    \n#    \n#    \n#   #\n ### \n' ;;
    D) printf '#### \n#   #\n#   #\n#   #\n#   #\n#   #\n#### \n' ;;
    E) printf '#####\n#    \n#    \n#### \n#    \n#    \n#####\n' ;;
    F) printf '#####\n#    \n#    \n#### \n#    \n#    \n#    \n' ;;
    G) printf ' ### \n#   #\n#    \n# ###\n#   #\n#   #\n ### \n' ;;
    H) printf '#   #\n#   #\n#   #\n#####\n#   #\n#   #\n#   #\n' ;;
    I) printf '#####\n  #  \n  #  \n  #  \n  #  \n  #  \n#####\n' ;;
    J) printf '#####\n   # \n   # \n   # \n#  # \n#  # \n ##  \n' ;;
    K) printf '#   #\n#  # \n# #  \n##   \n# #  \n#  # \n#   #\n' ;;
    L) printf '#    \n#    \n#    \n#    \n#    \n#    \n#####\n' ;;
    M) printf '#   #\n## ##\n# # #\n#   #\n#   #\n#   #\n#   #\n' ;;
    N) printf '#   #\n##  #\n##  #\n# # #\n#  ##\n#  ##\n#   #\n' ;;
    O) printf ' ### \n#   #\n#   #\n#   #\n#   #\n#   #\n ### \n' ;;
    P) printf '#### \n#   #\n#   #\n#### \n#    \n#    \n#    \n' ;;
    Q) printf ' ### \n#   #\n#   #\n#   #\n# # #\n#  # \n ## #\n' ;;
    R) printf '#### \n#   #\n#   #\n#### \n# #  \n#  # \n#   #\n' ;;
    S) printf ' ####\n#    \n#    \n ### \n    #\n    #\n#### \n' ;;
    T) printf '#####\n  #  \n  #  \n  #  \n  #  \n  #  \n  #  \n' ;;
    U) printf '#   #\n#   #\n#   #\n#   #\n#   #\n#   #\n ### \n' ;;
    V) printf '#   #\n#   #\n#   #\n#   #\n#   #\n # # \n  #  \n' ;;
    W) printf '#   #\n#   #\n#   #\n# # #\n# # #\n## ##\n#   #\n' ;;
    X) printf '#   #\n#   #\n # # \n  #  \n # # \n#   #\n#   #\n' ;;
    Y) printf '#   #\n#   #\n # # \n  #  \n  #  \n  #  \n  #  \n' ;;
    Z) printf '#####\n    #\n   # \n  #  \n #   \n#    \n#####\n' ;;
    0) printf ' ### \n#   #\n#  ##\n# # #\n##  #\n#   #\n ### \n' ;;
    1) printf '  #  \n ##  \n# #  \n  #  \n  #  \n  #  \n#####\n' ;;
    2) printf ' ### \n#   #\n    #\n   # \n  #  \n #   \n#####\n' ;;
    3) printf '#### \n    #\n    #\n ### \n    #\n    #\n#### \n' ;;
    4) printf '   # \n  ## \n # # \n#  # \n#####\n   # \n   # \n' ;;
    5) printf '#####\n#    \n#    \n#### \n    #\n    #\n#### \n' ;;
    6) printf ' ### \n#    \n#    \n#### \n#   #\n#   #\n ### \n' ;;
    7) printf '#####\n    #\n   # \n  #  \n #   \n #   \n #   \n' ;;
    8) printf ' ### \n#   #\n#   #\n ### \n#   #\n#   #\n ### \n' ;;
    9) printf ' ### \n#   #\n#   #\n ####\n    #\n    #\n ### \n' ;;
    ' ') printf '     \n     \n     \n     \n     \n     \n     \n' ;;
    '.') printf '     \n     \n     \n     \n     \n ##  \n ##  \n' ;;
    '!') printf '  #  \n  #  \n  #  \n  #  \n  #  \n     \n  #  \n' ;;
    '?') printf ' ### \n#   #\n    #\n   # \n  #  \n     \n  #  \n' ;;
    '-') printf '     \n     \n     \n#####\n     \n     \n     \n' ;;
    '_') printf '     \n     \n     \n     \n     \n     \n#####\n' ;;
    *) printf '#####\n    #\n   # \n  #  \n     \n  #  \n  #  \n' ;;
  esac
}

cmd_asciitext() {
  local key="${1:?asciitext requires MEDIA_KEY}"
  shift
  local -a parts=() glyph_rows=() rows=()
  local token text="" art="" source_line ch i j
  for token in "$@"; do
    case "${token^^}" in
      FONT=*|SIZE=*|COLOR=*|WIDTH=*|ALIGN=*|LINE_SPACING=*|LETTER_SPACING=*|MARKUP=*|STROKE=*|STROKE_WIDTH=*|SHADOW=*|SHADOW_X=*|SHADOW_Y=*|SHADOW_BLUR=*|BACKGROUND=*|BG=*|PADDING=*|RADIUS=*|FILL=*) ;;
      *) parts+=("$token") ;;
    esac
  done
  text="${parts[*]}"
  text="${text//\\n/$'\n'}"
  [[ -n "$text" ]] || { echo "Error: asciitext requires text content" >&2; exit 1; }
  while IFS= read -r source_line || [[ -n "$source_line" ]]; do
    rows=("" "" "" "" "" "" "")
    for ((i=0; i<${#source_line}; i++)); do
      ch="${source_line:i:1}"
      mapfile -t glyph_rows < <(ascii_glyph "${ch^^}")
      for ((j=0; j<7; j++)); do rows[j]+="${glyph_rows[j]}  "; done
    done
    for ((j=0; j<7; j++)); do art+="${rows[j]%  }"$'\n'; done
    art+=$'\n'
  done < <(printf '%s' "$text")
  cmd_text "$key" "$art" FONT=monospace SIZE=16 COLOR=black ALIGN=left
}

# ---------- Command Handlers ----------

cmd_load() {
  local url_or_path="${1:?load requires URL_IMAGE_OR_VIDEO}"
  local key="${2:?load requires MEDIA_KEY}"
  local raw_path; raw_path="$(mktemp "$TMP_DIR/${key}_source.XXXXXX")"
  fetch_image_source "$url_or_path" "$raw_path"
  unset 'VEG_PENDING[$key]'
  unset 'MEDIA_REPLACE[$key]' 'MEDIA_AUDIO[$key]' 'MEDIA_SOURCE[$key]' 'MEDIA_LAYER[$key]' 'MEDIA_TAG[$key]' 'MEDIA_REPEAT_COUNT[$key]' 'MEDIA_REPEAT_DURATION[$key]' \
    'MEDIA_DEFERRED[$key]' 'MEDIA_DEFERRED_W[$key]' 'MEDIA_DEFERRED_H[$key]' 'MEDIA_STREAM_VIDEO[$key]'
  if is_audio_only "$raw_path"; then
    MEDIA_KIND["$key"]="audio"; MEDIA_SOURCE["$key"]="$raw_path"
    MEDIA_SVG["$key"]=""; MEDIA_W["$key"]=0; MEDIA_H["$key"]=0
    return 0
  fi

  local source_name="${url_or_path%%\?*}"
  source_name="${source_name%%#*}"
  local ext="${source_name##*.}"
  ext="${ext,,}"
  local is_animated=false is_gif=false
  case "$ext" in gif) is_animated=true; is_gif=true ;; mp4|m4v|mov|mkv|webm|avi|mpeg|mpg|m2ts|ts) is_animated=true ;; esac
  # Detect media by stream metadata too, so URLs without a file extension work.
  if command -v ffprobe >/dev/null 2>&1; then
    if ffprobe -v error -select_streams v:0 -show_entries stream=codec_type -of csv=p=0 "$raw_path" 2>/dev/null | grep -q '^video$'; then
      local format_name
      format_name="$(ffprobe -v error -show_entries format=format_name -of default=noprint_wrappers=1:nokey=1 "$raw_path" 2>/dev/null || true)"
      [[ "$format_name" == *gif* ]] && { is_animated=true; is_gif=true; }
      [[ "$format_name" == *mp4* || "$format_name" == *mov* || "$format_name" == *matroska* || "$format_name" == *webm* || "$format_name" == *avi* || "$format_name" == *mpeg* || "$format_name" == *mpegts* ]] && is_animated=true
    fi
  fi

  if [[ "$is_animated" == true ]]; then
    command -v ffmpeg >/dev/null 2>&1 || { echo "Error: ffmpeg is required to load videos and GIFs." >&2; exit 1; }
    command -v ffprobe >/dev/null 2>&1 || { echo "Error: ffprobe is required to load videos and GIFs." >&2; exit 1; }
    local fps duration
    fps="$(ffprobe -v error -select_streams v:0 -show_entries stream=avg_frame_rate -of default=noprint_wrappers=1:nokey=1 "$raw_path" 2>/dev/null | head -n1)"
    [[ -n "$fps" && "$fps" != 0/0 ]] || fps=25
    if [[ "$fps" == */* ]]; then
      fps="$(awk -v f="$fps" 'BEGIN{n=split(f,a,"/"); if(n!=2 || a[2]==0)print 25; else {v=a[1]/a[2];if(v<1)v=1;if(v>60)v=60;printf "%.6f",v}}')"
    fi
    if [[ "$is_gif" == true ]]; then
      # The average rate drops short frames of an uneven GIF. Step by the largest interval
      # that divides every frame delay instead (at most 50 fps), so each delay is kept.
      local step_fps
      step_fps="$(ffprobe -v error -select_streams v:0 -show_entries packet=duration_time -of csv=p=0 "$raw_path" 2>/dev/null |
        LC_ALL=C awk -F, '$1 + 0 > 0 { d = int($1 * 100 + 0.5); while (d) { t = g % d; g = d; d = t } } END { if (g) { f = 100 / g; printf "%.6f", (f > 50 ? 50 : f) } }')"
      [[ -z "$step_fps" ]] || fps="$step_fps"
    fi
    duration="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$raw_path" 2>/dev/null | head -n1)"
    [[ "$duration" =~ ^[0-9]+([.][0-9]+)?$ ]] || duration=0
    if [[ "$is_gif" == false && "${LOAD_STREAM_VIDEO["$key"]:-0}" == 1 && "$DEFER_AVAILABLE" == 1 ]]; then
      local stream_dims stream_w stream_h
      stream_dims="$(probe_video_dimensions "$raw_path")"
      stream_w="${stream_dims%% *}"; stream_h="${stream_dims##* }"
      if [[ "$stream_w" =~ ^[1-9][0-9]*$ && "$stream_h" =~ ^[1-9][0-9]*$ ]]; then
        MEDIA_W["$key"]="$stream_w"; MEDIA_H["$key"]="$stream_h"
        MEDIA_LAYER["$key"]="$raw_path"
        MEDIA_FPS["$key"]="$fps"
        MEDIA_SOURCE["$key"]="$raw_path"
        MEDIA_DURATION["$key"]="$duration"
        MEDIA_KIND["$key"]="video"
        MEDIA_STREAM_VIDEO["$key"]=1
        unset 'LOAD_STREAM_VIDEO[$key]' 'LOAD_TRIM_SECONDS[$key]' 'LOAD_TRIM_FRAMES[$key]'
      fi
    fi
    if [[ "${MEDIA_STREAM_VIDEO["$key"]:-0}" != 1 ]]; then
      local frames; frames="$(mktemp -d "$TMP_DIR/${key}_frames.XXXXXX")"
      # Convert VFR inputs to a predictable CFR frame sequence so frame effects,
      # overlays, and final audio/video duration stay in sync.
      # FFmpeg 7+ removed -vsync; -fps_mode replaces it (available since 5.1).
      local -a frame_limit=()
      if [[ -n "${LOAD_TRIM_SECONDS["$key"]:-}" ]]; then
        local keep_frames
        keep_frames="$(LC_ALL=C awk -v d="${LOAD_TRIM_SECONDS["$key"]}" -v f="$fps" 'BEGIN { n = int(d * f + 0.5); print (n < 1 ? 1 : n) }')"
        frame_limit=(-frames:v "$keep_frames")
      elif [[ -n "${LOAD_TRIM_FRAMES["$key"]:-}" ]]; then
        frame_limit=(-frames:v "${LOAD_TRIM_FRAMES["$key"]}")
      fi
      unset 'LOAD_TRIM_SECONDS[$key]' 'LOAD_TRIM_FRAMES[$key]' 'LOAD_STREAM_VIDEO[$key]'
      ffmpeg -nostdin -hide_banner -loglevel error -y -i "$raw_path" -map 0:v:0 -vf "fps=${fps}" -fps_mode cfr -start_number 1 "${frame_limit[@]}" -compression_level 1 -pred paeth "$frames/frame_%06d.png"
      local count
      count="$(find "$frames" -maxdepth 1 -type f -name 'frame_*.png' | wc -l | tr -d ' ')"
      (( count > 0 )) || { echo "Error: no frames could be extracted from '$url_or_path'." >&2; exit 1; }
      local layer_path="$frames/frame_000001.png" dims w h
      dims="$(probe_dimensions "$layer_path")"; w="${dims%% *}"; h="${dims##* }"
      MEDIA_W["$key"]="$w"; MEDIA_H["$key"]="$h"
      MEDIA_LAYER["$key"]="$layer_path"
      MEDIA_FRAMES_DIR["$key"]="$frames"
      MEDIA_FRAME_COUNT["$key"]="$count"
      MEDIA_FPS["$key"]="$fps"
      MEDIA_SOURCE["$key"]="$raw_path"
      MEDIA_DURATION["$key"]="$duration"
      if [[ "$is_gif" == true ]]; then MEDIA_KIND["$key"]="gif"; else MEDIA_KIND["$key"]="video"; fi
    fi
  else
    local dims w h
    dims="$(probe_dimensions "$raw_path")"; w="${dims%% *}"; h="${dims##* }"
    local layer_path="$TMP_DIR/${key}_loaded_${RANDOM}.png"
    local bin; bin="$(magick_bin)"
    if [[ -n "$bin" ]]; then "$bin" "${raw_path}[0]" PNG32:"$layer_path"; else cp "$raw_path" "$layer_path"; fi
    MEDIA_W["$key"]="$w"; MEDIA_H["$key"]="$h"; MEDIA_LAYER["$key"]="$layer_path"
    MEDIA_KIND["$key"]="image"
  fi

  local w="${MEDIA_W[$key]}" h="${MEDIA_H[$key]}" layer="${MEDIA_LAYER[$key]}"
  local abs_layer; abs_layer="$(cd "$(dirname "$layer")" && pwd)/$(basename "$layer")"
  local svg_path="$TMP_DIR/${key}.svg"
  cat > "$svg_path" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="${w}" height="${h}" viewBox="0 0 ${w} ${h}">
  <image x="0" y="0" width="${w}" height="${h}" href="file://${abs_layer}" xlink:href="file://${abs_layer}" />
</svg>
EOF
  MEDIA_SVG["$key"]="$svg_path"
}
cmd_loadveg() {
  local src="${1:?loadveg requires URL}" key="${2:?loadveg requires VEG_KEY}"
  [[ "$key" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "Error: invalid VEG_KEY '$key'" >&2; exit 1; }
  [[ "${VEG_SOURCE[$key]:-}" != "$src" ]] || return 0
  [[ -n "${VEG_PATH[$key]+x}" ]] || (( ${#VEG_PATH[@]} < 4 )) || { echo "Error: at most 4 Vegas projects per script." >&2; exit 1; }
  local path; path="$(mktemp "$TMP_DIR/veg.XXXXXX")"
  fetch_image_source "$src" "$path"
  (( $(wc -c < "$path") <= 32 * 1024 * 1024 )) || { echo "Error: the .veg file is larger than 32 MB." >&2; exit 1; }
  [[ "$(head -c 4 "$path")" == riff ]] || { echo "Error: '$src' is not a Vegas project (.veg)." >&2; exit 1; }
  VEG_PATH["$key"]="$path"; VEG_SOURCE["$key"]="$src"
}

# vegrender MEDIA_KEY [MORE_KEYS...] VEG_KEY [CUTOFF]: the result replaces the first MEDIA_KEY.
cmd_vegrender() {
  local -a args=("$@")
  local cutoff=1 last
  if (( ${#args[@]} > 2 )); then
    last="${args[-1],,}"; last="${last#cutoff=}"
    case "$last" in
      true)  unset 'args[-1]' ;;
      false) cutoff=0; unset 'args[-1]' ;;
    esac
  fi
  (( ${#args[@]} >= 2 )) || { echo "Error: use vegrender MEDIA_KEY [MORE_KEYS...] VEG_KEY [CUTOFF]" >&2; exit 1; }
  local veg="${args[-1]}"; unset 'args[-1]'
  [[ -n "${VEG_PATH[$veg]+x}" ]] || { echo "Error: unknown VEG_KEY '$veg' (use loadveg first)" >&2; exit 1; }
  command -v "$NODE_BIN" >/dev/null 2>&1 && [[ -f "$VEGRENDER_HELPER" ]] || { echo "Error: vegrender needs Node.js and vegrender.mjs." >&2; exit 1; }

  local -a inputs=()
  local key video fps audio
  for key in "${args[@]}"; do
    [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
    video=-; fps=0; audio=-
    case "${MEDIA_KIND[$key]:-image}" in
      audio) audio="${MEDIA_SOURCE[$key]}" ;;
      video|gif)
        bake_timeline "$key"
        video="${MEDIA_FRAMES_DIR[$key]}/frame_%06d.png"; fps="${MEDIA_FPS[$key]}"
        audio="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}" ;;
      *) video="${MEDIA_LAYER[$key]}" ;;
    esac
    [[ "$audio" == - ]] || { [[ -n "$audio" ]] && has_audio "$audio"; } || audio=-
    inputs+=("$video" "$fps" "$audio")
  done

  local out; out="$(mktemp "$TMP_DIR/vegrender.XXXXXX.mp4")"
  "$NODE_BIN" "$VEGRENDER_HELPER" "${VEG_PATH[$veg]}" "$out" "$cutoff" "${inputs[@]}"

  key="${args[0]}"
  unset 'MEDIA_REPLACE[$key]' 'MEDIA_AUDIO[$key]' 'MEDIA_LAYER[$key]' 'MEDIA_FRAMES_DIR[$key]' \
    'MEDIA_REPEAT_COUNT[$key]' 'MEDIA_REPEAT_DURATION[$key]' 'MEDIA_STREAM_VIDEO[$key]'
  # Kept as one mp4 until a command needs its frames, so a plain render is just a copy.
  local dims; dims="$(probe_video_dimensions "$out")"
  MEDIA_KIND["$key"]=video; MEDIA_SOURCE["$key"]="$out"; MEDIA_SVG["$key"]=pending
  MEDIA_W["$key"]="${dims%% *}"; MEDIA_H["$key"]="${dims##* }"
  VEG_PENDING["$key"]="$out"
}

# Unpack any pending vegrender result named by a command, except where render can copy it.
unpack_vegrender() {
  local cmd="$1"; shift
  (( ${#VEG_PENDING[@]} )) || return 0
  if [[ "$cmd" == render ]]; then
    case "${2:-video}" in video/mp4|mp4|video) return 0 ;; esac
  fi
  [[ "$cmd" != load ]] || return 0
  local arg path
  for arg in "$@"; do
    [[ "$arg" =~ ^[A-Za-z0-9_-]+$ && -n "${VEG_PENDING[$arg]+x}" ]] || continue
    path="${VEG_PENDING[$arg]}"; unset 'VEG_PENDING[$arg]'
    cmd_load "$path" "$arg"
  done
}

cmd_create() {
  local key="${1:?create requires MEDIA_KEY}"
  local w="${2:?create requires WIDTH}"
  local h="${3:?create requires HEIGHT}"
  local r="${4:-}" g="${5:-}" b="${6:-}" a="${7:-}"

  w=$(eval_expr "$w")
  h=$(eval_expr "$h")

  if [[ -z "$r" && -z "$g" && -z "$b" ]]; then
    r=0; g=0; b=0; a=0
  else
    r="${r:-0}"; g="${g:-0}"; b="${b:-0}"; a="${a:-255}"
  fi

  MEDIA_W["$key"]="$w"
  MEDIA_H["$key"]="$h"
  MEDIA_KIND["$key"]="image"
  unset 'VEG_PENDING[$key]'
  unset 'MEDIA_REPLACE[$key]' 'MEDIA_AUDIO[$key]' 'MEDIA_SOURCE[$key]' \
    'MEDIA_DEFERRED[$key]' 'MEDIA_DEFERRED_W[$key]' 'MEDIA_DEFERRED_H[$key]' 'MEDIA_STREAM_VIDEO[$key]'
  write_solid_svg "$key" "$w" "$h" "$r" "$g" "$b" "$a"
  write_solid_layer "$key" "$w" "$h" "$r" "$g" "$b" "$a"
}

cmd_overlay() {
  local dst_key="${1:?overlay requires MEDIA_KEY}"
  local src_key="${2:?overlay requires ANOTHER_MEDIA_KEY}"
  shift 2

  [[ -n "${MEDIA_SVG[$dst_key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$dst_key'" >&2; exit 1; }
  [[ -n "${MEDIA_SVG[$src_key]+x}" ]] || { echo "Error: unknown ANOTHER_MEDIA_KEY '$src_key'" >&2; exit 1; }

  local x_expr="0" y_expr="0"
  local tokens=("$@")
  local merged=()
  local i=0

  while [[ $i -lt ${#tokens[@]} ]]; do
    local tok="${tokens[$i]}"
    if [[ ( "$tok" == "x=" || "$tok" == "y=" ) && $((i + 1)) -lt ${#tokens[@]} ]]; then
      merged+=("${tok}${tokens[$((i + 1))]}")
      i=$((i + 2))
    elif [[ ( "$tok" == "x" || "$tok" == "y" ) && $((i + 2)) -lt ${#tokens[@]} && "${tokens[$((i + 1))]}" == "=" ]]; then
      merged+=("${tok}=${tokens[$((i + 2))]}")
      i=$((i + 3))
    else
      merged+=("$tok")
      i=$((i + 1))
    fi
  done

  local pos_seen=0
  for tok in "${merged[@]}"; do
    case "$tok" in
      x=*) x_expr="${tok#x=}" ;;
      y=*) y_expr="${tok#y=}" ;;
      *)
        if [[ $pos_seen -eq 0 ]]; then
          x_expr="$tok"
          pos_seen=1
        elif [[ $pos_seen -eq 1 ]]; then
          y_expr="$tok"
          pos_seen=2
        fi
        ;;
    esac
  done

  [[ -n "$x_expr" ]] || x_expr="0"
  [[ -n "$y_expr" ]] || y_expr="0"

  local x y
  x=$(eval_expr "$x_expr")
  y=$(eval_expr "$y_expr")

  write_overlay_svg "$dst_key" "$src_key" "$x" "$y"
  composite_layer "$dst_key" "$src_key" "$x" "$y"
}

cmd_copy() {
  local src_key="${1:?copy requires MEDIA_KEY}"
  local dst_key="${2:?copy requires NEW_MEDIA_KEY}"

  [[ -n "${MEDIA_SVG[$src_key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$src_key'" >&2; exit 1; }
  materialize_deferred "$src_key"

  MEDIA_W["$dst_key"]="${MEDIA_W[$src_key]}"
  MEDIA_H["$dst_key"]="${MEDIA_H[$src_key]}"
  MEDIA_KIND["$dst_key"]="${MEDIA_KIND[$src_key]:-image}"
  unset 'MEDIA_REPLACE[$dst_key]' 'MEDIA_AUDIO[$dst_key]' 'MEDIA_SOURCE[$dst_key]' 'MEDIA_REPEAT_COUNT[$dst_key]' 'MEDIA_REPEAT_DURATION[$dst_key]' \
    'MEDIA_DEFERRED[$dst_key]' 'MEDIA_DEFERRED_W[$dst_key]' 'MEDIA_DEFERRED_H[$dst_key]'
  [[ -z "${MEDIA_REPLACE[$src_key]+x}" ]] || MEDIA_REPLACE["$dst_key"]="${MEDIA_REPLACE[$src_key]}"
  [[ -z "${MEDIA_AUDIO[$src_key]+x}" ]] || MEDIA_AUDIO["$dst_key"]="${MEDIA_AUDIO[$src_key]}"
  if [[ "${MEDIA_KIND[$src_key]:-image}" == audio ]]; then
    MEDIA_SOURCE["$dst_key"]="${MEDIA_SOURCE[$src_key]}"; MEDIA_SVG["$dst_key"]=""
    return 0
  fi
  if [[ "${MEDIA_KIND[$src_key]:-image}" == video || "${MEDIA_KIND[$src_key]:-image}" == gif ]]; then
    local copied_frames; copied_frames="$(mktemp -d "$TMP_DIR/${dst_key}_frames.XXXXXX")"
    local source_frame
    for source_frame in "${MEDIA_FRAMES_DIR[$src_key]}"/frame_*.png; do fast_copy "$source_frame" "$copied_frames/"; done
    MEDIA_FRAMES_DIR["$dst_key"]="$copied_frames"
    MEDIA_FRAME_COUNT["$dst_key"]="${MEDIA_FRAME_COUNT[$src_key]}"
    MEDIA_FPS["$dst_key"]="${MEDIA_FPS[$src_key]}"
    MEDIA_SOURCE["$dst_key"]="${MEDIA_SOURCE[$src_key]:-}"
    MEDIA_DURATION["$dst_key"]="${MEDIA_DURATION[$src_key]:-0}"
    MEDIA_LAYER["$dst_key"]="$copied_frames/frame_000001.png"
  fi

  local copy_svg="$TMP_DIR/${dst_key}.svg"
  cp "${MEDIA_SVG[$src_key]}" "$copy_svg"
  MEDIA_SVG["$dst_key"]="$copy_svg"

  if [[ -n "${MEDIA_LAYER[$src_key]+x}" ]]; then
    local copy_layer="$TMP_DIR/${dst_key}_${RANDOM}.png"
    cp "${MEDIA_LAYER[$src_key]}" "$copy_layer"
    MEDIA_LAYER["$dst_key"]="$copy_layer"
  fi
}

cmd_get() {
  local key="${1:?get requires MEDIA_KEY}"
  shift
  [[ -n "${MEDIA_W[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }

  local prop
  for prop in "$@"; do
    case "$prop" in
      width|w)  echo "${MEDIA_W[$key]}" ;;
      height|h) echo "${MEDIA_H[$key]}" ;;
      *) echo "Error: unknown property '$prop' for '$key'" >&2; exit 1 ;;
    esac
  done
}

cmd_explode() {
  local key="${1:?explode requires MEDIA_KEY}"
  local strength
  strength="$(strip_param_prefix "${2:-10}")"
  if [[ "$strength" =~ ^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] && defer_ready "$key"; then
    queue_im "$key" "-${strength}"
    return 0
  fi
  materialize_deferred "$key"
  apply_im_effect "$key" -implode "-${strength}"
}

cmd_implode() {
  local key="${1:?implode requires MEDIA_KEY}"
  local strength
  strength="$(strip_param_prefix "${2:-0.5}")"
  if [[ "$strength" =~ ^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] && defer_ready "$key"; then
    queue_im "$key" "$strength"
    return 0
  fi
  materialize_deferred "$key"
  apply_im_effect "$key" -implode "$strength"
}

# Verify that the ImageMagick build has the optional liblqr Liquid Rescale support.
# Some minimal builds expose -liquid-rescale but fail only when the operation is run.
magik_require_lqr() {
  local bin="$1" probe="$TMP_DIR/magik_lqr_probe_${RANDOM}.png"
  if ! MAGICK_THREAD_LIMIT=1 "$bin" -size 8x8 xc:gray \
      -liquid-rescale '4x8!' "PNG:$probe" >/dev/null 2>&1; then
    rm -f -- "$probe"
    echo "Error: ImageMagick is missing Liquid Rescale support (liblqr). Install or build ImageMagick with liblqr enabled, then retry magik." >&2
    return 1
  fi
  rm -f -- "$probe"
}

# Apply repeated horizontal liquid-rescale passes to one image.
# When RESCALE=true, stretch each pass back to the original canvas dimensions.
# When false, keep the reduced width and use it as the next pass's input width.
magik_process_image() {
  local bin="$1" src="$2" dst="$3" base_w="$4" base_h="$5"
  local passes="$6" scale="$7" rescale="$8"
  local current="$src" current_w="$base_w" target_w pass tmp
  for ((pass=1; pass<=passes; pass++)); do
    target_w="$(LC_ALL=C awk -v w="$current_w" -v s="$scale" 'BEGIN { n=int(w/s+0.5); if(n<1)n=1; print n }')"
    tmp="${dst}.magik_${BASHPID}_${pass}.png"
    if (( target_w >= current_w )); then
      fast_copy "$current" "$tmp"
    elif [[ "$rescale" == true ]]; then
      MAGICK_THREAD_LIMIT=1 "$bin" "$current" -liquid-rescale "${target_w}x${base_h}!" \
        -resize "${base_w}x${base_h}!" "PNG32:$tmp"
      current_w="$base_w"
    else
      MAGICK_THREAD_LIMIT=1 "$bin" "$current" -liquid-rescale "${target_w}x${base_h}!" "PNG32:$tmp"
      current_w="$target_w"
    fi
    [[ "$current" == "$src" ]] || rm -f -- "$current"
    current="$tmp"
  done
  mv -f -- "$current" "$dst"
}

# magik MEDIA_KEY [ITERATIONS=1] [RESCALE=true] [SCALE=2]
cmd_magik() {
  local key="${1:?magik requires MEDIA_KEY}"; shift
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'." >&2; exit 1; }
  [[ "${MEDIA_KIND[$key]:-image}" != audio ]] || { echo "Error: magik does not work on audio." >&2; exit 1; }

  local iterations=1 rescale=true scale=2 arg name value position=0
  local -a positional=(iterations rescale scale)
  for arg in "$@"; do
    if [[ "$arg" == *=* ]]; then name="${arg%%=*}"; value="${arg#*=}"; name="${name,,}"
    else name="${positional[$position]:-}"; value="$arg"; ((position+=1)); fi
    case "$name" in
      iterations) iterations="${value#*=}" ;;
      rescale)    rescale="${value,,}" ;;
      scale)      scale="${value#*=}" ;;
      *) echo "Error: unknown magik option '$arg'. Use ITERATIONS, RESCALE or SCALE." >&2; exit 1 ;;
    esac
  done
  [[ "$iterations" =~ ^[0-9]+$ ]] && (( iterations >= 1 && iterations <= 10 )) || {
    echo "Error: ITERATIONS must be a whole number from 1 to 10." >&2; exit 1; }
  [[ "$scale" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] &&
    LC_ALL=C awk -v v="$scale" 'BEGIN { exit !(v >= 1 && v <= 10) }' || {
    echo "Error: SCALE must be a number from 1 to 10." >&2; exit 1; }
  [[ "$rescale" == true || "$rescale" == false ]] || {
    echo "Error: RESCALE must be true or false." >&2; exit 1; }

  local bin; bin="$(magick_bin)"
  [[ -n "$bin" ]] || { echo "Error: ImageMagick is required for magik." >&2; exit 1; }
  if LC_ALL=C awk -v v="$scale" 'BEGIN { exit !(v > 1) }'; then magik_require_lqr "$bin" || exit 1; fi

  local width="${MEDIA_W[$key]}" height="${MEDIA_H[$key]}" new_layer dims
  if [[ "${MEDIA_KIND[$key]}" == video || "${MEDIA_KIND[$key]}" == gif ]]; then
    local frames="${MEDIA_FRAMES_DIR[$key]}" count="${MEDIA_FRAME_COUNT[$key]}" i frame out
    local -a pids=()
    for ((i=1; i<=count; i++)); do
      printf -v frame '%s/frame_%06d.png' "$frames" "$i"
      [[ -s "$frame" ]] || continue
      out="$TMP_DIR/${key}_magik_${i}_${RANDOM}.png"
      (
        if LC_ALL=C awk -v v="$scale" 'BEGIN { exit !(v <= 1) }'; then fast_copy "$frame" "$out"
        else magik_process_image "$bin" "$frame" "$out" "$width" "$height" "$iterations" "$scale" "$rescale"; fi
        mv -f -- "$out" "$frame"
      ) &
      pids+=("$!")
      if (( ${#pids[@]} >= FRAME_JOBS )); then
        wait_frame_jobs "${pids[@]}" || { echo "Error: magik failed on a frame of '$key'." >&2; exit 1; }
        pids=()
      fi
    done
    if (( ${#pids[@]} )); then
      wait_frame_jobs "${pids[@]}" || { echo "Error: magik failed on a frame of '$key'." >&2; exit 1; }
    fi
    printf -v new_layer '%s/frame_%06d.png' "$frames" 1
    dims="$(probe_dimensions "$new_layer")"
    MEDIA_W["$key"]="${dims%% *}"; MEDIA_H["$key"]="${dims##* }"
    set_frames "$key" "$frames" "$count"
  else
    new_layer="$TMP_DIR/${key}_magik_${RANDOM}.png"
    if LC_ALL=C awk -v v="$scale" 'BEGIN { exit !(v <= 1) }'; then fast_copy "${MEDIA_LAYER[$key]}" "$new_layer"
    else magik_process_image "$bin" "${MEDIA_LAYER[$key]}" "$new_layer" "$width" "$height" "$iterations" "$scale" "$rescale"; fi
    dims="$(probe_dimensions "$new_layer")"
    MEDIA_W["$key"]="${dims%% *}"; MEDIA_H["$key"]="${dims##* }"
    MEDIA_LAYER["$key"]="$new_layer"
    sync_svg_from_layer "$key"
  fi
}

# magikanimated MEDIA_KEY [ITERATIONS=1] [SCALE=2] [BOOMERANG=false]
# Every frame starts from its corresponding source frame. The warp grows smoothly
# from no squeeze on the first frame to SCALE per pass on the final frame.
# Still images become a one-second, 25 FPS GIF. The animation keeps its canvas size.
cmd_magikanimated() {
  local key="${1:?magikanimated requires MEDIA_KEY}"; shift
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'." >&2; exit 1; }
  [[ "${MEDIA_KIND[$key]:-image}" != audio ]] || { echo "Error: magikanimated does not work on audio." >&2; exit 1; }

  local iterations=1 scale=2 boomerang=false arg name value position=0
  local -a positional=(iterations scale boomerang)
  for arg in "$@"; do
    if [[ "$arg" == *=* ]]; then name="${arg%%=*}"; value="${arg#*=}"; name="${name,,}"
    else name="${positional[$position]:-}"; value="$arg"; ((position+=1)); fi
    case "$name" in
      iterations) iterations="${value#*=}" ;;
      scale)      scale="${value#*=}" ;;
      boomerang)  boomerang="${value,,}" ;;
      *) echo "Error: unknown magikanimated option '$arg'. Use ITERATIONS, SCALE or BOOMERANG." >&2; exit 1 ;;
    esac
  done
  [[ "$iterations" =~ ^[0-9]+$ ]] && (( iterations >= 1 && iterations <= 10 )) || {
    echo "Error: ITERATIONS must be a whole number from 1 to 10." >&2; exit 1; }
  [[ "$scale" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] &&
    LC_ALL=C awk -v v="$scale" 'BEGIN { exit !(v >= 1 && v <= 10) }' || {
    echo "Error: SCALE must be a number from 1 to 10." >&2; exit 1; }
  [[ "$boomerang" == true || "$boomerang" == false ]] || {
    echo "Error: BOOMERANG must be true or false." >&2; exit 1; }

  local bin; bin="$(magick_bin)"
  [[ -n "$bin" ]] || { echo "Error: ImageMagick is required for magikanimated." >&2; exit 1; }
  if LC_ALL=C awk -v v="$scale" 'BEGIN { exit !(v > 1) }'; then magik_require_lqr "$bin" || exit 1; fi

  if [[ "${MEDIA_KIND[$key]}" == image ]]; then
    local still="${MEDIA_LAYER[$key]}" initial_frames n
    initial_frames="$(mktemp -d "$TMP_DIR/${key}_magikanimated_source.XXXXXX")"
    for ((n=1; n<=25; n++)); do
      printf -v frame '%s/frame_%06d.png' "$initial_frames" "$n"
      fast_copy "$still" "$frame"
    done
    MEDIA_KIND["$key"]=gif
    MEDIA_FPS["$key"]=25
    MEDIA_DURATION["$key"]=1
    set_frames "$key" "$initial_frames" 25
  else
    bake_timeline "$key"
  fi

  local width="${MEDIA_W[$key]}" height="${MEDIA_H[$key]}"
  local frames="${MEDIA_FRAMES_DIR[$key]}" count="${MEDIA_FRAME_COUNT[$key]}" i frame out factor
  local -a pids=()
  for ((i=1; i<=count; i++)); do
    printf -v frame '%s/frame_%06d.png' "$frames" "$i"
    [[ -s "$frame" ]] || continue
    if (( count > 1 )); then
      factor="$(LC_ALL=C awk -v s="$scale" -v n="$((i-1))" -v d="$((count-1))" 'BEGIN { printf "%.8f", s ^ (n/d) }')"
    else
      factor="$scale"
    fi
    out="$TMP_DIR/${key}_magikanimated_${i}_${RANDOM}.png"
    (
      if LC_ALL=C awk -v s="$factor" 'BEGIN { exit !(s > 1.000001) }'; then
        magik_process_image "$bin" "$frame" "$out" "$width" "$height" "$iterations" "$factor" true
      else
        fast_copy "$frame" "$out"
      fi
      mv -f -- "$out" "$frame"
    ) &
    pids+=("$!")
    if (( ${#pids[@]} >= FRAME_JOBS )); then
      wait_frame_jobs "${pids[@]}" || { echo "Error: magikanimated failed on a frame of '$key'." >&2; exit 1; }
      pids=()
    fi
  done
  if (( ${#pids[@]} )); then
    wait_frame_jobs "${pids[@]}" || { echo "Error: magikanimated failed on a frame of '$key'." >&2; exit 1; }
  fi

  if [[ "$boomerang" == true && "$count" -gt 1 ]]; then
    local bounced bounced_count=0 src_frame
    bounced="$(mktemp -d "$TMP_DIR/${key}_magikanimated_boomerang.XXXXXX")"
    for ((i=1; i<=count; i++)); do
      ((bounced_count+=1))
      fast_copy "$(printf '%s/frame_%06d.png' "$frames" "$i")" \
        "$(printf '%s/frame_%06d.png' "$bounced" "$bounced_count")"
    done
    for ((i=count; i>=1; i--)); do
      ((bounced_count+=1))
      fast_copy "$(printf '%s/frame_%06d.png' "$frames" "$i")" \
        "$(printf '%s/frame_%06d.png' "$bounced" "$bounced_count")"
    done
    set_frames "$key" "$bounced" "$bounced_count"
    MEDIA_DURATION["$key"]="$(LC_ALL=C awk -v n="$bounced_count" -v f="${MEDIA_FPS[$key]}" 'BEGIN { printf "%.6f", n/f }')"

    local audio_input="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}"
    if [[ -n "$audio_input" ]] && has_audio "$audio_input"; then
      local audio_out="$TMP_DIR/${key}_magikanimated_boomerang_${RANDOM}.wav"
      ffmpeg -nostdin -hide_banner -loglevel error -y -i "$audio_input" \
        -filter_complex '[0:a:0]asplit[f][r];[r]areverse[b];[f][b]concat=n=2:v=0:a=1[o]' \
        -map '[o]' -c:a pcm_s16le "$audio_out"
      MEDIA_AUDIO["$key"]="$audio_out"
    fi
  else
    set_frames "$key" "$frames" "$count"
  fi
}

cmd_swirl() {
  local key="${1:?swirl requires MEDIA_KEY}"
  local strength
  strength="$(strip_param_prefix "${2:-50}")"
  apply_im_effect "$key" -swirl "$strength"
}

# rain MEDIA_KEY: ImageMagick colorspace transform "-colorspace srgb -set colorspace hsv -colorspace rgb".
cmd_rain() {
  local key="${1:?rain requires MEDIA_KEY}"
  apply_im_effect "$key" -colorspace srgb -set colorspace hsv -colorspace rgb
}

# derain MEDIA_KEY: ImageMagick colorspace transform "-colorspace srgb -set colorspace rgb -colorspace hsv -set colorspace rgb".
cmd_derain() {
  local key="${1:?derain requires MEDIA_KEY}"
  apply_im_effect "$key" -colorspace srgb -set colorspace rgb -colorspace hsv -set colorspace rgb
}

# Process one Light Rays frame (Sony VEGAS-style: highlight-gated bright pass,
# 3-pass smooth radial zoom blur at half res, Screen composite).
lightrays_process_frame() {
  local bin="$1" frame="$2" dest="$3" width="$4" height="$5"
  local extract_fx="$6" ray_gain="$7"
  local prefix="$TMP_DIR/lightrays_${BASHPID}_${RANDOM}"
  local pass0="${prefix}_p0.png" pass1="${prefix}_p1.png" pass2="${prefix}_p2.png" rays="${prefix}_rays.png"
  local grid_w="$width" grid_h="$height"
  if (( width >= 32 && height >= 32 )); then
    grid_w=$(( (width + 1) / 2 ))
    grid_h=$(( (height + 1) / 2 ))
  fi

  local fx1="u.p{i,j}*0.38 + u.p{i+(i-w/2)*-0.010,j+(j-h/2)*-0.010}*0.28 + u.p{i+(i-w/2)*-0.020,j+(j-h/2)*-0.020}*0.20 + u.p{i+(i-w/2)*-0.030,j+(j-h/2)*-0.030}*0.14"
  local fx2="u.p{i,j}*0.39 + u.p{i+(i-w/2)*-0.028,j+(j-h/2)*-0.028}*0.28 + u.p{i+(i-w/2)*-0.056,j+(j-h/2)*-0.056}*0.20 + u.p{i+(i-w/2)*-0.084,j+(j-h/2)*-0.084}*0.13"
  local fx3="u.p{i,j}*0.50 + u.p{i+(i-w/2)*-0.060,j+(j-h/2)*-0.060}*0.31 + u.p{i+(i-w/2)*-0.120,j+(j-h/2)*-0.120}*0.19"

  MAGICK_THREAD_LIMIT=1 "$bin" "$frame" -alpha off -filter Box -resize "${grid_w}x${grid_h}!" \
    -fx "$extract_fx" "PNG24:$pass0"
  MAGICK_THREAD_LIMIT=1 "$bin" "$pass0" -virtual-pixel edge -interpolate bilinear \
    -fx "$fx1" "PNG24:$pass1"
  MAGICK_THREAD_LIMIT=1 "$bin" "$pass1" -virtual-pixel edge -interpolate bilinear \
    -fx "$fx2" "PNG24:$pass2"
  MAGICK_THREAD_LIMIT=1 "$bin" "$pass2" -virtual-pixel edge -interpolate bilinear \
    -fx "$fx3" -filter Triangle -resize "${width}x${height}!" \
    -evaluate Multiply "$ray_gain" "PNG24:$rays"
  MAGICK_THREAD_LIMIT=1 "$bin" "$frame" "$rays" -compose Screen -composite "PNG32:$dest"
}

# Sony VEGAS-style radial Light Rays.
# SENSITIVITY controls the highlight threshold and curve; STRENGTH controls ray gain.
cmd_lightrays() {
  local key="${1:?lightrays requires MEDIA_KEY}"
  shift

  local sensitivity=1 strength=0.5 arg name value
  for arg in "$@"; do
    [[ "$arg" == *=* ]] || {
      echo "Error: lightrays options must use NAME=VALUE (SENSITIVITY=1 or STRENGTH=0.5)." >&2
      exit 1
    }
    name="${arg%%=*}"
    value="${arg#*=}"
    case "${name^^}" in
      SENSITIVITY) sensitivity="$value" ;;
      STRENGTH)    strength="$value" ;;
      *) echo "Error: unknown lightrays option '$name'. Use SENSITIVITY or STRENGTH." >&2; exit 1 ;;
    esac
  done

  local numeric='^([0-9]+([.][0-9]*)?|[.][0-9]+)$'
  [[ "$sensitivity" =~ $numeric ]] || {
    echo "Error: SENSITIVITY must be a number from 0 to 1 (got '$sensitivity')." >&2
    exit 1
  }
  [[ "$strength" =~ $numeric ]] || {
    echo "Error: STRENGTH must be a number from 0 to 1 (got '$strength')." >&2
    exit 1
  }
  awk -v v="$sensitivity" 'BEGIN { exit !(v > 0 && v <= 1) }' || {
    echo "Error: SENSITIVITY must be greater than 0 and no more than 1." >&2
    exit 1
  }
  awk -v v="$strength" 'BEGIN { exit !(v >= 0 && v <= 1) }' || {
    echo "Error: STRENGTH must be between 0 and 1." >&2
    exit 1
  }

  [[ -n "${MEDIA_LAYER[$key]+x}" && -s "${MEDIA_LAYER[$key]}" ]] || {
    echo "Error: unknown or empty MEDIA_KEY '$key'" >&2
    exit 1
  }
  if stream_ready "$key" || defer_ready "$key"; then
    queue_lr "$key" "$sensitivity" "$strength"
    return 0
  fi
  materialize_deferred "$key"

  local bin out_layer extract_fx
  local sensitivity_gamma highlight_threshold ray_gain inv_threshold
  highlight_threshold="$(LC_ALL=C awk -v s="$sensitivity" 'BEGIN { printf "%.8f", 0.84 - 0.30*s }')"
  inv_threshold="$(LC_ALL=C awk -v t="$highlight_threshold" 'BEGIN { d = 1 - t; printf "%.8f", (d > 0.0001 ? d : 0.0001) }')"
  sensitivity_gamma="$(LC_ALL=C awk -v s="$sensitivity" 'BEGIN { printf "%.8f", 1.65 - 0.35*s }')"
  ray_gain="$(LC_ALL=C awk -v s="$strength" 'BEGIN { printf "%.8f", 2.6*s }')"

  bin="$(magick_bin)"
  [[ -n "$bin" ]] || { echo "Error: ImageMagick is required for lightrays." >&2; exit 1; }

  # Soft bright-pass extraction matching vegaswave.mjs makeLightraysKernel.
  extract_fx="lum=0.2126*u.p{i,j}.r + 0.7152*u.p{i,j}.g + 0.0722*u.p{i,j}.b;
mask=lum<=${highlight_threshold}?0:pow(min(1,(lum-${highlight_threshold})/${inv_threshold}),${sensitivity_gamma});
wl=0.25*mask;
(u*(1-wl)+wl)*mask"

  if [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif ]]; then
    local frames="${MEDIA_FRAMES_DIR[$key]}" count i frame final_layer
    local -a pids=()
    count="${MEDIA_FRAME_COUNT[$key]}"
    for ((i=1; i<=count; i++)); do
      printf -v frame '%s/frame_%06d.png' "$frames" "$i"
      [[ -s "$frame" ]] || continue
      final_layer="$TMP_DIR/${key}_lightrays_final_${i}_${RANDOM}.png"
      (
        lightrays_process_frame "$bin" "$frame" "$final_layer" \
          "${MEDIA_W[$key]}" "${MEDIA_H[$key]}" "$extract_fx" "$ray_gain" &&
          mv -f -- "$final_layer" "$frame"
      ) &
      pids+=("$!")
      if (( ${#pids[@]} >= FRAME_JOBS )); then
        wait_frame_jobs "${pids[@]}" || { echo "Error: Light Rays processing failed for '$key'." >&2; exit 1; }
        pids=()
      fi
    done
    if (( ${#pids[@]} )); then
      wait_frame_jobs "${pids[@]}" || { echo "Error: Light Rays processing failed for '$key'." >&2; exit 1; }
    fi
    printf -v out_layer '%s/frame_%06d.png' "$frames" 1
    MEDIA_LAYER["$key"]="$out_layer"
  else
    local frame="${MEDIA_LAYER[$key]}"
    out_layer="$TMP_DIR/${key}_lightrays_final_${RANDOM}.png"
    lightrays_process_frame "$bin" "$frame" "$out_layer" \
      "${MEDIA_W[$key]}" "${MEDIA_H[$key]}" "$extract_fx" "$ray_gain"
    MEDIA_LAYER["$key"]="$out_layer"
  fi
  sync_svg_from_layer "$key"
}

cmd_hueshifthsv() {
  local key="${1:?hueshifthsv requires MEDIA_KEY}"
  local hue_deg sat_pct val_pct
  hue_deg="$(strip_param_prefix "${2:-0}")"
  sat_pct="$(strip_param_prefix "${3:-0}")"
  val_pct="$(strip_param_prefix "${4:-0}")"

  if defer_ready "$key"; then
    queue_hsv "$key" "$hue_deg" "$sat_pct" "$val_pct"
    return 0
  fi
  materialize_deferred "$key"
  local mod_b mod_s mod_h
  mod_b=$(LC_ALL=C awk "BEGIN { printf \"%.4f\", 100 + ${val_pct} }")
  mod_s=$(LC_ALL=C awk "BEGIN { printf \"%.4f\", 100 + ${sat_pct} }")
  mod_h=$(LC_ALL=C awk "BEGIN { printf \"%.4f\", 100 + (${hue_deg} / 1.8) }")

  apply_im_effect "$key" -modulate "${mod_b},${mod_s},${mod_h}"
}

cmd_hueshifthsvffmpeg() {
  local key="${1:?hueshifthsvffmpeg requires MEDIA_KEY}"
  local hue="$(strip_param_prefix "${2:-0}")"
  local saturation="$(strip_param_prefix "${3:-1}")"
  local brightness="$(strip_param_prefix "${4:-0}")"
  local numeric='^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$'
  local name value
  for name in hue saturation brightness; do
    value="${!name}"
    [[ "$value" =~ $numeric ]] || {
      echo "Error: hueshifthsvffmpeg $name must be numeric (got '$value')." >&2
      exit 1
    }
  done
  awk -v s="$saturation" 'BEGIN { exit !(s >= 0) }' || {
    echo "Error: SATURATION must be zero or greater (1 is unchanged)." >&2; exit 1;
  }
  command -v ffmpeg >/dev/null 2>&1 || { echo "Error: ffmpeg is required for hueshifthsvffmpeg." >&2; exit 1; }
  [[ -n "${MEDIA_LAYER[$key]+x}" && -s "${MEDIA_LAYER[$key]}" ]] || {
    echo "Error: unknown or empty MEDIA_KEY '$key'." >&2; exit 1;
  }

  # FFmpeg hue filter: HUE_ROTATE is degrees, SATURATION=1 is neutral,
  # and BRIGHTNESS=0 is neutral. Explicit RGBA formatting preserves alpha.
  local filter="format=rgba,hue=h=${hue}:s=${saturation}:b=${brightness},format=rgba"
  local frames="${MEDIA_FRAMES_DIR[$key]:-}" count="${MEDIA_FRAME_COUNT[$key]:-1}"
  local out
  if [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif ]]; then
    # One FFmpeg process for the complete image sequence avoids per-frame startup overhead.
    local out_dir="$TMP_DIR/${key}_hsvffmpeg_frames_${RANDOM}"
    mkdir -p "$out_dir"
    ffmpeg -nostdin -hide_banner -loglevel error -y \
      -framerate "${MEDIA_FPS[$key]:-25}" -start_number 1 -i "$frames/frame_%06d.png" \
      -vf "$filter" -frames:v "$count" -c:v png -compression_level 1 -start_number 1 \
      "$out_dir/frame_%06d.png"
    set_frames "$key" "$out_dir" "$count"
    return 0
  else
    out="$TMP_DIR/${key}_hsvffmpeg_${RANDOM}.png"
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "${MEDIA_LAYER[$key]}" \
      -vf "$filter" -frames:v 1 -c:v png -compression_level 1 "$out"
    MEDIA_LAYER["$key"]="$out"
  fi
  sync_svg_from_layer "$key"
}

run_mirror_frame() {
  local bin="$1" source="$2" dest="$3" direction="$4" percentage="$5"
  case "$direction" in
    left)
      "$bin" "$source" -crop "${percentage}%x100%+0+0" +repage \
        '(' +clone -flop ')' +append "PNG32:$dest" ;;
    right)
      "$bin" "$source" -flop -crop "${percentage}%x100%+0+0" +repage \
        '(' +clone -flop ')' +append "PNG32:$dest" ;;
    top)
      "$bin" "$source" -crop "100%x${percentage}%+0+0" +repage \
        '(' +clone -flip ')' -append "PNG32:$dest" ;;
    bottom)
      "$bin" "$source" -flip -crop "100%x${percentage}%+0+0" +repage \
        '(' +clone -flip ')' -append "PNG32:$dest" ;;
    *) echo "Error: unknown mirror direction '$direction'." >&2; exit 1 ;;
  esac
}

cmd_mirror() {
  local direction="${1:?mirror command requires a direction}" key="${2:?mirror command requires MEDIA_KEY}"
  local percentage="$(strip_param_prefix "${3:-50}")"
  [[ "$percentage" =~ ^[0-9]+$ ]] && (( percentage >= 1 && percentage <= 99 )) || {
    echo "Error: PERCENTAGE must be an integer from 1 to 99 (got '$percentage')." >&2; exit 1;
  }
  local bin; bin="$(magick_bin)"
  [[ -n "$bin" ]] || { echo "Error: ImageMagick is required for mirror effects." >&2; exit 1; }
  [[ -n "${MEDIA_LAYER[$key]+x}" && -s "${MEDIA_LAYER[$key]}" ]] || {
    echo "Error: unknown or empty MEDIA_KEY '$key'." >&2; exit 1;
  }

  local frames="${MEDIA_FRAMES_DIR[$key]:-}" count="${MEDIA_FRAME_COUNT[$key]:-1}"
  local i frame out dims
  if [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif ]]; then
    if defer_ready "$key"; then
      local w="${MEDIA_W[$key]}" h="${MEDIA_H[$key]}" wc hc mw mh graph
      DEFER_OP_SEQ=$((DEFER_OP_SEQ + 1))
      local idx="$DEFER_OP_SEQ"
      case "$direction" in
        left)
          wc=$(( (w * percentage + 50) / 100 )); (( wc >= 1 )) || wc=1
          mw=$((2 * wc)); mh="$h"
          graph="crop=${wc}:${h}:0:0,split[m${idx}a][m${idx}b];[m${idx}b]hflip[m${idx}bf];[m${idx}a][m${idx}bf]hstack=inputs=2"
          ;;
        right)
          wc=$(( (w * percentage + 50) / 100 )); (( wc >= 1 )) || wc=1
          mw=$((2 * wc)); mh="$h"
          graph="crop=${wc}:${h}:$((w - wc)):0,split[m${idx}a][m${idx}b];[m${idx}a]hflip[m${idx}af];[m${idx}af][m${idx}b]hstack=inputs=2"
          ;;
        top)
          hc=$(( (h * percentage + 50) / 100 )); (( hc >= 1 )) || hc=1
          mw="$w"; mh=$((2 * hc))
          graph="crop=${w}:${hc}:0:0,split[m${idx}a][m${idx}b];[m${idx}b]vflip[m${idx}bf];[m${idx}a][m${idx}bf]vstack=inputs=2"
          ;;
        bottom)
          hc=$(( (h * percentage + 50) / 100 )); (( hc >= 1 )) || hc=1
          mw="$w"; mh=$((2 * hc))
          graph="crop=${w}:${hc}:0:$((h - hc)),split[m${idx}a][m${idx}b];[m${idx}a]vflip[m${idx}af];[m${idx}af][m${idx}b]vstack=inputs=2"
          ;;
      esac
      queue_ff "$key" "$graph" "$mw" "$mh"
      return 0
    fi
    materialize_deferred "$key"
    local -a pids=()
    for ((i=1; i<=count; i++)); do
      printf -v frame '%s/frame_%06d.png' "$frames" "$i"
      [[ -s "$frame" ]] || continue
      out="$TMP_DIR/${key}_mirror_${direction}_${i}_${RANDOM}.png"
      (
        MAGICK_THREAD_LIMIT=1 run_mirror_frame "$bin" "$frame" "$out" "$direction" "$percentage" &&
          mv -f -- "$out" "$frame"
      ) &
      pids+=("$!")
      if (( ${#pids[@]} >= FRAME_JOBS )); then
        wait_frame_jobs "${pids[@]}" || { echo "Error: mirror effect failed for '$key'." >&2; exit 1; }
        pids=()
      fi
    done
    if (( ${#pids[@]} )); then
      wait_frame_jobs "${pids[@]}" || { echo "Error: mirror effect failed for '$key'." >&2; exit 1; }
    fi
    printf -v out '%s/frame_%06d.png' "$frames" 1
    MEDIA_LAYER["$key"]="$out"
  else
    out="$TMP_DIR/${key}_mirror_${direction}_${RANDOM}.png"
    run_mirror_frame "$bin" "${MEDIA_LAYER[$key]}" "$out" "$direction" "$percentage"
    MEDIA_LAYER["$key"]="$out"
  fi

  dims="$(probe_dimensions "${MEDIA_LAYER[$key]}")"
  MEDIA_W["$key"]="${dims%% *}"
  MEDIA_H["$key"]="${dims##* }"
  sync_svg_from_layer "$key"
}

# Apply one of the PhoSimp operations whose behavior is documented by
# NotSoBot/PHOSIMP. Keep the canvas dimensions stable for video frame safety.
phosimp_apply_full() {
  local bin="$1" src="$2" dst="$3" filter="$4" width="$5" height="$6"
  local half_w half_h tile_a tile_b
  case "$filter" in
    0)
      cp "$src" "$dst"
      ;;
    1)
      # Negative / invert RGB while retaining alpha.
      "$bin" "$src" -channel RGB -negate +channel "PNG32:$dst"
      ;;
    2)
      # RGB multiply by two (clipped at the channel maximum).
      "$bin" "$src" -channel RGB -evaluate Multiply 2 +channel "PNG32:$dst"
      ;;
    3)
      # RGB divide by two.
      "$bin" "$src" -channel RGB -evaluate Multiply 0.5 +channel "PNG32:$dst"
      ;;
    7)
      # Rotate the whole canvas; dimensions swap for non-square media.
      "$bin" "$src" -background none -rotate -90 "PNG32:$dst"
      ;;
    8)
      "$bin" "$src" -background none -rotate 90 "PNG32:$dst"
      ;;
    9)
      # Mirror blend: average the source with a horizontal reflection.
      "$bin" "$src" \( +clone -flop \) -evaluate-sequence Mean "PNG32:$dst"
      ;;
    10)
      # Four-square duplication: scale to one quadrant, then tile 2x2.
      half_w=$(( (width + 1) / 2 ))
      half_h=$(( (height + 1) / 2 ))
      (( half_w > 0 )) || half_w=1
      (( half_h > 0 )) || half_h=1
      tile_a="$TMP_DIR/phosimp_tile_a_${RANDOM}${RANDOM}.png"
      tile_b="$TMP_DIR/phosimp_tile_b_${RANDOM}${RANDOM}.png"
      "$bin" "$src" -resize "${half_w}x${half_h}!" "PNG32:$tile_a"
      "$bin" "$tile_a" "$tile_a" +append "PNG32:$tile_b"
      "$bin" "$tile_b" "$tile_b" -append -resize "${width}x${height}!" "PNG32:$dst"
      ;;
    *)
      echo "Error: PhoSimp filter $filter is within 0..1256 but is not implemented in this standalone MediaScript build. Verified filters: 0, 1, 2, 3, 7, 8, 9, 10." >&2
      return 1
      ;;
  esac
}

# Apply one PhoSimp filter either to the full frame or to the selected
# quarter-size region. An unset grid coordinate is centered on that axis.
phosimp_apply_filter() {
  local bin="$1" src="$2" dst="$3" filter="$4" width="$5" height="$6" grid_x="$7" grid_y="$8"
  if [[ -z "$grid_x" && -z "$grid_y" ]]; then
    phosimp_apply_full "$bin" "$src" "$dst" "$filter" "$width" "$height"
    return
  fi

  local box_w box_h x y patch_in patch_out patch_fit
  box_w=$(( (width + 2) / 4 ))
  box_h=$(( (height + 2) / 4 ))
  (( box_w > 0 )) || box_w=1
  (( box_h > 0 )) || box_h=1

  # The 16 grid positions evenly distribute the quarter-size box from
  # the top/left edge to the bottom/right edge without cropping it off-canvas.
  if [[ -n "$grid_x" ]]; then
    x="$(awk -v g="$grid_x" -v w="$width" -v b="$box_w" 'BEGIN { printf "%d", ((g-1)*(w-b)/15)+0.5 }')"
  else
    x=$(( (width - box_w) / 2 ))
  fi
  if [[ -n "$grid_y" ]]; then
    y="$(awk -v g="$grid_y" -v h="$height" -v b="$box_h" 'BEGIN { printf "%d", ((g-1)*(h-b)/15)+0.5 }')"
  else
    y=$(( (height - box_h) / 2 ))
  fi

  patch_in="$TMP_DIR/phosimp_patch_in_${RANDOM}${RANDOM}.png"
  patch_out="$TMP_DIR/phosimp_patch_out_${RANDOM}${RANDOM}.png"
  patch_fit="$TMP_DIR/phosimp_patch_fit_${RANDOM}${RANDOM}.png"
  "$bin" "$src" -crop "${box_w}x${box_h}+${x}+${y}" +repage "PNG32:$patch_in"
  phosimp_apply_full "$bin" "$patch_in" "$patch_out" "$filter" "$box_w" "$box_h"
  # Rotations and other geometry operations are fitted back to the same box.
  "$bin" "$patch_out" -resize "${box_w}x${box_h}!" "PNG32:$patch_fit"
  "$bin" "$src" "$patch_fit" -geometry "+${x}+${y}" -compose Over -composite "PNG32:$dst"
}

# Apply a complete PhoSimp filter chain to one frame. Called in a subshell per frame.
phosimp_process_frame() {
  local bin="$1" frame="$2" frame_width="$3" frame_height="$4"
  local grid_x="$5" grid_y="$6" filter current next idx swap
  shift 6
  # Forked Bash workers inherit RANDOM state; reseed each worker to keep the
  # temporary patch/tile filenames unique across frames.
  RANDOM=$((BASHPID % 32767))
  current="$frame"
  for idx in "$@"; do
    filter="$idx"
    next="$TMP_DIR/phosimp_${BASHPID}_${RANDOM}.png"
    phosimp_apply_filter "$bin" "$current" "$next" "$filter" \
      "$frame_width" "$frame_height" "$grid_x" "$grid_y"
    current="$next"
    if [[ -z "$grid_x" && -z "$grid_y" && ( "$filter" == 7 || "$filter" == 8 ) ]]; then
      swap="$frame_width"; frame_width="$frame_height"; frame_height="$swap"
    fi
  done
  [[ "$current" == "$frame" ]] || mv -f -- "$current" "$frame"
}

cmd_phosimp() {
  local key="${1:?phosimp requires MEDIA_KEY}"
  shift
  [[ -n "${MEDIA_SVG[$key]+x}" && -n "${MEDIA_LAYER[$key]+x}" && -s "${MEDIA_LAYER[$key]}" ]] || {
    echo "Error: unknown or empty MEDIA_KEY '$key'" >&2; exit 1;
  }
  [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif || "${MEDIA_KIND[$key]:-image}" == image ]] || {
    echo "Error: phosimp works on images, GIFs and videos, not audio." >&2; exit 1;
  }

  local -a filters=()
  local grid_x="" grid_y="" arg name value filter
  for arg in "$@"; do
    if [[ "$arg" == *=* ]]; then
      name="${arg%%=*}"; value="${arg#*=}"
      case "${name^^}" in
        GRID_X) grid_x="${value,,}" ;;
        GRID_Y) grid_y="${value,,}" ;;
        *) echo "Error: unknown phosimp option '$name'. Use GRID_X or GRID_Y." >&2; exit 1 ;;
      esac
    else
      filters+=("$arg")
    fi
  done

  (( ${#filters[@]} >= 1 )) || { echo "Error: phosimp requires at least one filter number (0..1256)." >&2; exit 1; }
  (( ${#filters[@]} <= 300 )) || { echo "Error: phosimp accepts at most 300 filters per command." >&2; exit 1; }

  for name in grid_x grid_y; do
    value="${!name}"
    [[ "$value" == none ]] && printf -v "$name" '%s' ''
    value="${!name}"
    if [[ -n "$value" ]]; then
      [[ "$value" =~ ^[0-9]+$ ]] || {
        echo "Error: ${name^^} must be none or an integer from 1 to 16 (got '$value')." >&2; exit 1;
      }
      local grid_number=$((10#$value))
      (( grid_number >= 1 && grid_number <= 16 )) || {
        echo "Error: ${name^^} must be none or an integer from 1 to 16 (got '$value')." >&2; exit 1;
      }
      printf -v "$name" '%s' "$grid_number"
    fi
  done

  # Validate the full chain before mutating any frame. Normalize decimal
  # IDs so three-digit codes such as 008 are not interpreted as octal.
  local filter_number idx
  for idx in "${!filters[@]}"; do
    filter="${filters[$idx]}"
    [[ "$filter" =~ ^[0-9]+$ ]] || {
      echo "Error: PhoSimp filters must be integer IDs from 0 to 1256 (got '$filter')." >&2; exit 1;
    }
    filter_number=$((10#$filter))
    (( filter_number >= 0 && filter_number <= 1256 )) || {
      echo "Error: PhoSimp filters must be integer IDs from 0 to 1256 (got '$filter')." >&2; exit 1;
    }
    case "$filter_number" in
      0|1|2|3|7|8|9|10) ;;
      *) echo "Error: PhoSimp filter $filter_number is valid in the original catalog but is not implemented here yet. Verified filters: 0, 1, 2, 3, 7, 8, 9, 10." >&2; exit 1 ;;
    esac
    filters[$idx]="$filter_number"
  done

  local bin width="${MEDIA_W[$key]}" height="${MEDIA_H[$key]}"
  bin="$(magick_bin)"
  [[ -n "$bin" ]] || { echo "Error: ImageMagick is required for phosimp." >&2; exit 1; }

  local grid_active=false
  [[ -n "$grid_x" || -n "$grid_y" ]] && grid_active=true

  if [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif ]]; then
    local frames="${MEDIA_FRAMES_DIR[$key]}" count="${MEDIA_FRAME_COUNT[$key]}" i frame
    local final_width="$width" final_height="$height" swap
    local -a pids=()
    # All frames share dimensions, so compute the resulting canvas once.
    if [[ "$grid_active" == false ]]; then
      for filter in "${filters[@]}"; do
        if [[ "$filter" == 7 || "$filter" == 8 ]]; then
          swap="$final_width"; final_width="$final_height"; final_height="$swap"
        fi
      done
    fi
    for ((i=1; i<=count; i++)); do
      printf -v frame '%s/frame_%06d.png' "$frames" "$i"
      [[ -s "$frame" ]] || continue
      (
        phosimp_process_frame "$bin" "$frame" "$width" "$height" \
          "$grid_x" "$grid_y" "${filters[@]}"
      ) &
      pids+=("$!")
      if (( ${#pids[@]} >= FRAME_JOBS )); then
        wait_frame_jobs "${pids[@]}" || { echo "Error: PhoSimp processing failed for '$key'." >&2; exit 1; }
        pids=()
      fi
    done
    if (( ${#pids[@]} )); then
      wait_frame_jobs "${pids[@]}" || { echo "Error: PhoSimp processing failed for '$key'." >&2; exit 1; }
    fi
    MEDIA_W["$key"]="$final_width"; MEDIA_H["$key"]="$final_height"
    printf -v frame '%s/frame_%06d.png' "$frames" 1
    MEDIA_LAYER["$key"]="$frame"
  else
    local current="${MEDIA_LAYER[$key]}" next idx
    local frame_width="$width" frame_height="$height"
    for idx in "${!filters[@]}"; do
      filter="${filters[$idx]}"
      next="$TMP_DIR/${key}_phosimp_${idx}_${RANDOM}.png"
      phosimp_apply_filter "$bin" "$current" "$next" "$filter" "$frame_width" "$frame_height" "$grid_x" "$grid_y"
      current="$next"
      if [[ "$grid_active" == false && ( "$filter" == 7 || "$filter" == 8 ) ]]; then
        local swap="$frame_width"; frame_width="$frame_height"; frame_height="$swap"
      fi
    done
    MEDIA_W["$key"]="$frame_width"; MEDIA_H["$key"]="$frame_height"
    MEDIA_LAYER["$key"]="$current"
  fi
  sync_svg_from_layer "$key"
}

cmd_hueshiftccs() {
  local key="${1:?hueshiftccs requires MEDIA_KEY}"
  shift
  # Vegas' Color Corrector (Secondary): HUE=0 SATURATION=1 GAMMA=1 GAIN=1 OFFSET=0.
  # SATURATION, GAMMA and GAIN are multipliers (1 = unchanged); OFFSET is in 0..255 levels.
  local hue=0 saturation=1 gamma=1 gain=1 offset=0
  local -a order=(hue saturation gamma gain offset)
  local pos=0 arg name value var
  for arg in "$@"; do
    if [[ "$arg" == *=* ]]; then
      name="${arg%%=*}"; value="${arg#*=}"
      case "${name^^}" in
        HUE) var=hue ;; SATURATION) var=saturation ;; GAMMA) var=gamma ;;
        GAIN) var=gain ;; OFFSET) var=offset ;;
        *) echo "Error: unknown hueshiftccs parameter '$name'. Use HUE, SATURATION, GAMMA, GAIN or OFFSET." >&2; exit 1 ;;
      esac
    else
      (( pos < ${#order[@]} )) || { echo "Error: too many hueshiftccs parameters." >&2; exit 1; }
      var="${order[$pos]}"; value="$arg"; pos=$((pos + 1))
    fi
    printf -v "$var" '%s' "$value"
  done

  local numeric='^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$'
  for name in hue saturation gamma gain offset; do
    value="${!name}"
    [[ "$value" =~ $numeric ]] || {
      echo "Error: hueshiftccs $name must be numeric (got '$value')." >&2
      exit 1
    }
  done
  LC_ALL=C awk -v v="$hue" 'BEGIN{exit !(v>=-360 && v<=360)}' || {
    echo "Error: HUE must be from -360 to 360 degrees (got '$hue')." >&2; exit 1;
  }
  LC_ALL=C awk -v v="$saturation" 'BEGIN{exit !(v>=0 && v<=10)}' || {
    echo "Error: SATURATION must be from 0 to 10, with 1 unchanged (got '$saturation')." >&2; exit 1;
  }
  LC_ALL=C awk -v v="$gamma" 'BEGIN{exit !(v>=0.1 && v<=10)}' || {
    echo "Error: GAMMA must be from 0.1 to 10, with 1 unchanged (got '$gamma')." >&2; exit 1;
  }
  LC_ALL=C awk -v v="$gain" 'BEGIN{exit !(v>=0 && v<=10)}' || {
    echo "Error: GAIN must be from 0 to 10, with 1 unchanged (got '$gain')." >&2; exit 1;
  }
  LC_ALL=C awk -v v="$offset" 'BEGIN{exit !(v>=-255 && v<=255)}' || {
    echo "Error: OFFSET must be from -255 to 255 levels (got '$offset')." >&2; exit 1;
  }

  if defer_ready "$key"; then
    local chain="" expr
    if LC_ALL=C awk -v h="$hue" -v s="$saturation" 'BEGIN { exit !(h % 360 != 0 || s != 1) }'; then
      chain="format=yuva444p,hue=h=${hue}:s=${saturation},format=rgba"
    fi
    if LC_ALL=C awk -v g="$gamma" -v n="$gain" -v o="$offset" 'BEGIN { exit !(g != 1 || n != 1 || o != 0) }'; then
      expr="$(LC_ALL=C awk -v g="$gamma" -v n="$gain" -v o="$offset" 'BEGIN {
        inv = (g == 1) ? "val*257" : sprintf("floor(pow(val*257/65535,%.17g)*65535+0.5)", 1/g)
        opct = sprintf("%.6f", o * 100 / 255) + 0
        oq16 = opct * 655.35
        # Match IM Q16 per-operation clamping/rounding followed by 8-bit quantization.
        printf "floor(floor(clip(clip((%s)*%s,0,65535)+(%.6f),0,65535)+0.5)/257+0.5)", inv, n, oq16
      }')"
      local lut="lutrgb=r='${expr}':g='${expr}':b='${expr}'"
      [[ -z "$chain" ]] || chain+=","
      chain+="$lut"
    fi
    if [[ -n "$chain" ]]; then
      queue_ff "$key" "$chain" "${MEDIA_W[$key]}" "${MEDIA_H[$key]}"
      return 0
    fi
    # Identity hueshiftccs still validates the target like the original path.
    [[ -n "${MEDIA_LAYER[$key]+x}" && -s "${MEDIA_LAYER[$key]}" ]] || {
      echo "Error: unknown or empty MEDIA_KEY '$key'." >&2; exit 1
    }
    return 0
  fi

  # Hue and saturation share one YUV chroma pass so colors are not converted twice.
  if LC_ALL=C awk -v h="$hue" -v s="$saturation" 'BEGIN { exit !(h % 360 != 0 || s != 1) }'; then
    hue_rotate "$key" "$hue" "$saturation"
  fi
  if LC_ALL=C awk -v g="$gamma" -v n="$gain" -v o="$offset" 'BEGIN { exit !(g != 1 || n != 1 || o != 0) }'; then
    local offset_pct
    offset_pct="$(LC_ALL=C awk -v o="$offset" 'BEGIN { printf "%.6f", o * 100 / 255 }')"
    apply_im_effect "$key" \
      -channel RGB \
      -gamma "$gamma" \
      -evaluate Multiply "$gain" \
      -evaluate Add "${offset_pct}%" \
      +channel
  fi
}

# Rotate the hue of every frame (or the still) by $2 degrees and scale saturation by $3 (default 1), keeping alpha.
hue_rotate() {
  local key="$1" degrees="$2" sat="${3:-1}"
  [[ -n "${MEDIA_LAYER[$key]+x}" && -s "${MEDIA_LAYER[$key]}" ]] || { echo "Error: unknown or empty MEDIA_KEY '$key'" >&2; exit 1; }
  local filter="format=yuva444p,hue=h=${degrees}:s=${sat},format=rgba"
  if [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif ]]; then
    local dir; dir="$(mktemp -d "$TMP_DIR/${key}_frames.XXXXXX")"
    ffmpeg -nostdin -hide_banner -loglevel error -y -start_number 1 -i "${MEDIA_FRAMES_DIR[$key]}/frame_%06d.png" \
      -vf "$filter" -start_number 1 "$dir/frame_%06d.png"
    set_frames "$key" "$dir" "${MEDIA_FRAME_COUNT[$key]}"
  else
    local out="$TMP_DIR/${key}_hue_${RANDOM}${RANDOM}.png"
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "${MEDIA_LAYER[$key]}" -vf "$filter" -frames:v 1 "$out"
    MEDIA_LAYER["$key"]="$out"
    sync_svg_from_layer "$key"
  fi
}

cmd_hueshiftyiq() {
  local key="${1:?hueshiftyiq requires MEDIA_KEY}"
  local hue="$(strip_param_prefix "${2:-0}")"
  [[ "$hue" =~ ^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] || { echo "Error: HUE_ROTATE must be numeric." >&2; exit 1; }
  local mod_h
  mod_h=$(LC_ALL=C awk -v h="$hue" 'BEGIN { printf "%.6f", 100 + h/1.8 }')
  apply_im_effect "$key" -modulate "100,100,${mod_h}"
}

# Per-frame effects receive a frame number and its timestamp (seconds).
# vegaswave one frame: same displacement as the ImageMagick -fx formula (mirrored edges, bilinear),
# but ffmpeg's geq is several times faster. Args: IN OUT XS XF XI XP YS YF YI YP TIME
vegaswave_frame() {
  local in="$1" out="$2" xs="$3" xf="$4" xi="$5" xp="$6" ys="$7" yf="$8" yi="$9" yp="${10}" t="${11}"
  local x="X+($xi)*W*sin(PI*($xf)*Y/H+($xp)+($xs)*$t)"
  local y="Y+($yi)*H*sin(PI*($yf)*X/W+($yp)+($ys)*$t)"
  local mx="min(max($x,0),W-1)"
  local my="min(max($y,0),H-1)"
  local at="${mx//,/\\,},${my//,/\\,}"
  ffmpeg -nostdin -hide_banner -loglevel error -y -i "$in" \
    -vf "format=gbrap,geq=r='r($at)':g='g($at)':b='b($at)':a='alpha($at)':interpolation=bilinear,format=rgba" \
    -frames:v 1 "$out"
}

# Process an entire numbered frame sequence in one FFmpeg process. Use geq's
# zero-based frame counter and round N/FPS to 9 decimals, matching the former
# per-frame awk timestamp calculation even at fractional frame rates.
vegaswave_sequence() {
  local input_dir="$1" output_dir="$2" count="$3" fps="$4"
  local xs="$5" xf="$6" xi="$7" xp="$8" ys="$9" yf="${10}" yi="${11}" yp="${12}"
  local t="floor((N/$fps)*1000000000+0.5)/1000000000"
  local x="X+($xi)*W*sin(PI*($xf)*Y/H+($xp)+($xs)*($t))"
  local y="Y+($yi)*H*sin(PI*($yf)*X/W+($yp)+($ys)*($t))"
  local mx="min(max($x,0),W-1)"
  local my="min(max($y,0),H-1)"
  local at="${mx//,/\\,},${my//,/\\,}"
  mkdir -p "$output_dir"
  ffmpeg -nostdin -hide_banner -loglevel error -y \
    -framerate "$fps" -start_number 1 -i "$input_dir/frame_%06d.png" \
    -vf "format=gbrap,geq=r='r($at)':g='g($at)':b='b($at)':a='alpha($at)':interpolation=bilinear,format=rgba" \
    -frames:v "$count" -fps_mode passthrough -start_number 1 \
    "$output_dir/frame_%06d.png"
}

apply_timed_fx() {
  local key="$1" mode="$2"; shift 2
  local bin=""
  if [[ "$mode" != vegaswave ]]; then
    bin="$(magick_bin)"
    [[ -n "$bin" ]] || { echo "Error: ImageMagick is required for this effect." >&2; exit 1; }
  fi
  [[ -n "${MEDIA_LAYER[$key]+x}" && -s "${MEDIA_LAYER[$key]}" ]] || { echo "Error: unknown or empty MEDIA_KEY '$key'" >&2; exit 1; }
  local fps="${MEDIA_FPS[$key]:-1}" frames="${MEDIA_FRAMES_DIR[$key]:-}" count="${MEDIA_FRAME_COUNT[$key]:-1}"
  local i frame out time
  if [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif ]]; then
    if [[ "$mode" == vegaswave ]]; then
      local dir
      dir="$(mktemp -d "$TMP_DIR/${key}_vegaswave.XXXXXX")"
      vegaswave_sequence "$frames" "$dir" "$count" "$fps" "$@"
      set_frames "$key" "$dir" "$count"
      sync_svg_from_layer "$key"
      return 0
    fi
    local -a pids=()
    for ((i=1; i<=count; i++)); do
      printf -v frame '%s/frame_%06d.png' "$frames" "$i"
      [[ -s "$frame" ]] || continue
      time=$(awk -v n="$i" -v f="$fps" 'BEGIN{if(f<=0)f=1; printf "%.9f",(n-1)/f}')
      out="$TMP_DIR/${key}_${mode}_${i}_${RANDOM}.png"
      (
        if [[ "$mode" == vegaswave ]]; then
          vegaswave_frame "$frame" "$out" "$@" "$time"
        elif [[ "$mode" == waves ]]; then
          local amp="$1" wavelength="$2" speed="$3" shiftx
          shiftx=$(awk -v t="$time" -v s="$speed" -v wl="$wavelength" 'BEGIN{printf "%d",(s*t*wl)}')
          local rollx="+$shiftx" inverse_rollx="-$shiftx"
          if (( shiftx < 0 )); then rollx="$shiftx"; inverse_rollx="+$((-shiftx))"; fi
          MAGICK_THREAD_LIMIT=1 "$bin" "$frame" -roll "${rollx}+0" -wave "${amp}x${wavelength}" -roll "${inverse_rollx}+0" "PNG32:$out"
        fi
        mv -f -- "$out" "$frame"
      ) &
      pids+=("$!")
      if (( ${#pids[@]} >= FRAME_JOBS )); then
        wait_frame_jobs "${pids[@]}" || { echo "Error: timed frame effect '$mode' failed for '$key'." >&2; exit 1; }
        pids=()
      fi
    done
    if (( ${#pids[@]} )); then
      wait_frame_jobs "${pids[@]}" || { echo "Error: timed frame effect '$mode' failed for '$key'." >&2; exit 1; }
    fi
    printf -v out '%s/frame_%06d.png' "$frames" 1
    MEDIA_LAYER["$key"]="$out"
  else
    out="$TMP_DIR/${key}_${mode}_${RANDOM}.png"
    if [[ "$mode" == vegaswave ]]; then
      vegaswave_frame "${MEDIA_LAYER[$key]}" "$out" "$@" 0
    else
      MAGICK_THREAD_LIMIT=1 "$bin" "${MEDIA_LAYER[$key]}" -wave "${1}x${2}" "PNG32:$out"
    fi
    MEDIA_LAYER["$key"]="$out"
  fi
  sync_svg_from_layer "$key"
}

cmd_vegaswave() {
  local key="${1:?vegaswave requires MEDIA_KEY}"
  shift
  local xs=0 xf=4 xi=0.05 xp=0 ys=0 yf=4 yi=0.05 yp=0
  # Named params (X_INTENSITY=0.1) may come in any order; bare values keep the positional order below.
  local -a order=(xs xf xi xp ys yf yi yp)
  local pos=0 arg name value var
  for arg in "$@"; do
    if [[ "$arg" == *=* ]]; then
      name="${arg%%=*}"; value="${arg#*=}"
      case "${name^^}" in
        X_SPEED) var=xs ;; X_FREQUENCY) var=xf ;; X_INTENSITY) var=xi ;; X_PHASE) var=xp ;;
        Y_SPEED) var=ys ;; Y_FREQUENCY) var=yf ;; Y_INTENSITY) var=yi ;; Y_PHASE) var=yp ;;
        *) echo "Error: unknown vegaswave parameter '$name'." >&2; exit 1 ;;
      esac
    else
      (( pos < ${#order[@]} )) || { echo "Error: too many vegaswave parameters." >&2; exit 1; }
      var="${order[$pos]}"; value="$arg"; pos=$((pos + 1))
    fi
    [[ "$value" =~ ^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] || { echo "Error: vegaswave $name must be numeric (got '$value')." >&2; exit 1; }
    printf -v "$var" '%s' "$value"
  done
  # The X wave displaces horizontally as a function of row; the Y wave displaces vertically as a function of column.
  if defer_ready "$key"; then
    queue_vw "$key" "$xs" "$xf" "$xi" "$xp" "$ys" "$yf" "$yi" "$yp"
    return 0
  fi
  apply_timed_fx "$key" vegaswave "$xs" "$xf" "$xi" "$xp" "$ys" "$yf" "$yi" "$yp"
}

cmd_wave() {
  local key="${1:?wave requires MEDIA_KEY}"
  local amp="$(strip_param_prefix "${2:-10}")" wl="$(strip_param_prefix "${3:-64}")"
  [[ "$amp" =~ ^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$ && "$wl" =~ ^[0-9]+([.][0-9]*)?$ ]] || { echo "Error: wave requires numeric AMPLITUDE and positive WAVE_LENGTH." >&2; exit 1; }
  awk -v w="$wl" 'BEGIN{exit !(w>0)}' || { echo "Error: WAVE_LENGTH must be greater than zero." >&2; exit 1; }
  apply_im_effect "$key" -wave "${amp}x${wl}"
}

cmd_waves() {
  local key="${1:?waves requires MEDIA_KEY}"
  local amp="$(strip_param_prefix "${2:-10}")" wl="$(strip_param_prefix "${3:-64}")" speed="$(strip_param_prefix "${4:-1}")"
  [[ "$amp" =~ ^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$ && "$wl" =~ ^[0-9]+([.][0-9]*)?$ && "$speed" =~ ^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] || { echo "Error: waves parameters must be numeric; WAVE_LENGTH must be positive." >&2; exit 1; }
  awk -v w="$wl" 'BEGIN{exit !(w>0)}' || { echo "Error: WAVE_LENGTH must be greater than zero." >&2; exit 1; }
  apply_timed_fx "$key" waves "$amp" "$wl" "$speed"
}

cmd_gradientmap() {
  local key="${1:?gradientmap requires MEDIA_KEY}"; shift
  (( $# >= 2 )) || { echo "Error: gradientmap requires at least two color stops." >&2; exit 1; }
  (( $# <= 32 )) || { echo "Error: gradientmap supports at most 32 stops." >&2; exit 1; }
  local -a colors=() positions=()
  local stop color pos i n prev
  for stop in "$@"; do
    if [[ "$stop" =~ ^(.*),([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]]; then color="${BASH_REMATCH[1]}"; pos="${BASH_REMATCH[2]}"; awk -v p="$pos" 'BEGIN{exit !(p>=0 && p<=1)}' || { echo "Error: gradient positions must be from 0 to 1." >&2; exit 1; }
    else color="$stop"; pos=""; fi
    [[ -n "$color" ]] || { echo "Error: empty gradient color." >&2; exit 1; }
    # Normalize each ImageMagick color to a literal RGBA hex value for the FX expression.
    local rgba
    rgba="$("$(magick_bin)" "xc:${color}" -format '%[fx:round(255*r)],%[fx:round(255*g)],%[fx:round(255*b)],%[fx:round(255*a)]' info: 2>/dev/null)" || { echo "Error: unknown gradient color '$color'." >&2; exit 1; }
    IFS=, read -r r g b a <<< "$rgba"
    colors+=("rgba(${r},${g},${b},${a}/255)")
    positions+=("$pos")
  done
  n=${#colors[@]}
  [[ -n "${positions[0]}" ]] || positions[0]=0
  [[ -n "${positions[n-1]}" ]] || positions[n-1]=1
  # Spread unpositioned runs evenly between their neighboring explicit stops.
  i=0
  while (( i < n )); do
    if [[ -z "${positions[i]}" ]]; then
      local start=$((i-1)) end=$i j
      while (( end < n )) && [[ -z "${positions[end]}" ]]; do ((end+=1)); done
      local left="${positions[start]}" right="${positions[end]}" gaps=$((end-start))
      for ((j=i; j<end; j++)); do positions[j]="$(awk -v l="$left" -v r="$right" -v k="$((j-start))" -v g="$gaps" 'BEGIN{printf "%.9f",l+(r-l)*k/g}')"; done
      i=$end
    else ((i+=1)); fi
  done
  prev=-1
  for pos in "${positions[@]}"; do awk -v p="$pos" -v q="$prev" 'BEGIN{exit !(p>=q)}' || { echo "Error: gradient stops must be in nondecreasing position order." >&2; exit 1; }; prev="$pos"; done
  local t="intensity" fx="" a0 b0 p0 p1 segment
  for ((i=0; i<n-1; i++)); do
    p0="${positions[i]}"; p1="${positions[i+1]}"
    awk -v a="$p0" -v b="$p1" 'BEGIN{exit !(b>a)}' || { echo "Error: gradient stop positions must increase." >&2; exit 1; }
    segment="(($t-$p0)/($p1-$p0))"
    if (( i == 0 )); then fx="($t<$p1 ? (1-$segment)*${colors[i]}+$segment*${colors[i+1]}";
    else fx+=" : $t<$p1 ? (1-$segment)*${colors[i]}+$segment*${colors[i+1]}"; fi
  done
  fx+=" : ${colors[n-1]})"
  # Clamp brightness below the first stop to its first color.
  fx="($t<${positions[0]} ? ${colors[0]} : $fx)"
  apply_im_effect "$key" -colorspace Gray -channel RGB -fx "$fx" +channel -colorspace sRGB
}

cmd_pinchpunch() {
  local key="${1:?pinchpunch requires MEDIA_KEY}"
  local intensity="$(strip_param_prefix "${2:-0.5}")" x="$(strip_param_prefix "${3:-0.5}")" y="$(strip_param_prefix "${4:-0.5}")" xs="$(strip_param_prefix "${5:-1}")" ys="$(strip_param_prefix "${6:-1}")"
  local v
  for v in "$intensity" "$x" "$y" "$xs" "$ys"; do [[ "$v" =~ ^-?([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] || { echo "Error: pinchpunch parameters must be numeric." >&2; exit 1; }; done
  awk -v x="$x" -v y="$y" -v a="$xs" -v b="$ys" 'BEGIN{exit !(x>=0&&x<=1&&y>=0&&y<=1&&a>0&&b>0)}' || { echo "Error: X and Y must be 0..1; XSCALE and YSCALE must be positive." >&2; exit 1; }
  if defer_ready "$key"; then
    queue_pp "$key" "$intensity" "$x" "$y" "$xs" "$ys"
    return 0
  fi
  materialize_deferred "$key"
  local fx
  fx="cx=w*${x}; cy=h*${y}; rx=w*${xs}/2; ry=h*${ys}/2; dx=(i-cx)/rx; dy=(j-cy)/ry; dist=hypot(dx,dy); amt=(${intensity}-(${intensity}/10)); rad=1.0; norm=dist/rad; sc=(dist<rad)?(1-amt*pow(1-norm,1.5)):1; p{cx+dx*sc*rx,cy+dy*sc*ry}"
  apply_im_effect "$key" -virtual-pixel black -interpolate bilinear -fx "$fx"
}

# swaprgba MEDIA_KEY CHANNELS
# Each letter picks what feeds the output R, G, B and (optionally) A: r g b a, 0 (empty) or 1 (full).
cmd_swaprgba() {
  local key="${1:?swaprgba requires MEDIA_KEY}"
  shift
  local channels="" arg pname
  for arg in "$@"; do
    if [[ "$arg" == *=* ]]; then
      pname="${arg%%=*}"
      case "${pname^^}" in
        CHANNELS|CHANNELS_STRING) channels="${arg#*=}" ;;
        *) echo "Error: unknown swaprgba parameter '$pname'. Use CHANNELS." >&2; exit 1 ;;
      esac
    else
      [[ -z "$channels" ]] || { echo "Error: swaprgba takes MEDIA_KEY and CHANNELS." >&2; exit 1; }
      channels="$arg"
    fi
  done
  [[ -n "$channels" ]] || { echo "Error: swaprgba requires CHANNELS, such as bgr, bgra or gg0." >&2; exit 1; }
  channels="${channels,,}"
  [[ "$channels" =~ ^[rgba01]{3,4}$ ]] || {
    echo "Error: CHANNELS must be 3 or 4 of r, g, b, a, 0, 1 (got '$channels')." >&2; exit 1;
  }
  (( ${#channels} == 4 )) || channels+=a   # keep alpha as it is
  local i

  # Extract each requested channel from the original (clone 0) and recombine as RGBA.
  # Explicit separation avoids -color-matrix channel-order differences between
  # ImageMagick 6 and 7 (and RGBA vs CMYKA matrix indexing on production IM7).
  local -a args=(-alpha set)
  for (( i = 0; i < 4; i++ )); do
    case "${channels:i:1}" in
      r) args+=('(' -clone 0 -alpha off -channel R -separate +channel ')') ;;
      g) args+=('(' -clone 0 -alpha off -channel G -separate +channel ')') ;;
      b) args+=('(' -clone 0 -alpha off -channel B -separate +channel ')') ;;
      a) args+=('(' -clone 0 -alpha extract ')') ;;
      0) args+=('(' -clone 0 -alpha off -channel R -separate +channel -evaluate Set '0%' ')') ;;
      1) args+=('(' -clone 0 -alpha off -channel R -separate +channel -evaluate Set '100%' ')') ;;
    esac
  done
  args+=(-delete 0 -channel RGBA -combine)
  if defer_ready "$key"; then
    local coeffs="" ch names=(r g b a) k_idx=0
    # Explicit coefficient order matching colorchannelmixer's rr..aa options.
    local -a keys=(rr rg rb ra gr gg gb ga br bg bb ba ar ag ab aa)
    for (( i = 0; i < 4; i++ )); do
      ch="${channels:i:1}"
      for (( k_idx = 0; k_idx < 4; k_idx++ )); do
        [[ -z "$coeffs" ]] || coeffs+=":"
        if [[ "$ch" == "${names[$k_idx]}" ]]; then
          coeffs+="${keys[i*4 + k_idx]}=1"
        else
          coeffs+="${keys[i*4 + k_idx]}=0"
        fi
      done
    done
    local graph="format=rgba,colorchannelmixer=${coeffs}"
    local lr="val" lg="val" lb="val" need_lutrgb=0
    [[ "${channels:0:1}" != 1 ]] || { lr=255; need_lutrgb=1; }
    [[ "${channels:1:1}" != 1 ]] || { lg=255; need_lutrgb=1; }
    [[ "${channels:2:1}" != 1 ]] || { lb=255; need_lutrgb=1; }
    (( need_lutrgb )) && graph+=",lutrgb=r='${lr}':g='${lg}':b='${lb}'"
    [[ "${channels:3:1}" != 1 ]] || graph+=",lut=a='255'"
    queue_ff "$key" "$graph" "${MEDIA_W[$key]}" "${MEDIA_H[$key]}"
    return 0
  fi
  apply_im_effect "$key" "${args[@]}"
}

# convert MEDIA_KEY MIME: change what the media is, without writing an output file.
cmd_convert() {
  local key="${1:?convert requires MEDIA_KEY}"
  local mime="${2:?convert requires MIME, such as audio/flac}"
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  local ext
  case "${mime,,}" in
    audio/flac|flac) ext=flac ;;
    audio/wav|audio/x-wav|audio/wave|wav) ext=wav ;;
    audio/mpeg|audio/mp3|mp3) ext=mp3 ;;
    audio/aac|aac) ext=aac ;;
    audio/ogg|ogg) ext=ogg ;;
    video/mp4|mp4|image/gif|gif)
      [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif ]] || {
        echo "Error: only a video or GIF can be converted to '$mime'." >&2; exit 1; }
      if [[ "${mime,,}" == *gif ]]; then MEDIA_KIND["$key"]=gif; else MEDIA_KIND["$key"]=video; fi
      return 0 ;;
    *) echo "Error: convert supports audio/flac, wav, mp3, aac, ogg, video/mp4 and image/gif (got '$mime')." >&2; exit 1 ;;
  esac
  local dir out
  dir="$(mktemp -d "$TMP_DIR/convert.XXXXXX")"
  out="$(OUTPUT_DIR="$dir"; MEDIA_TAG["$key"]=c; render_audio "$key" "$ext")"
  unset 'MEDIA_AUDIO[$key]' 'MEDIA_REPLACE[$key]' 'MEDIA_REPEAT_COUNT[$key]' 'MEDIA_REPEAT_DURATION[$key]' 'MEDIA_LAYER[$key]' 'MEDIA_FRAMES_DIR[$key]'
  unset 'MEDIA_DEFERRED[$key]' 'MEDIA_DEFERRED_W[$key]' 'MEDIA_DEFERRED_H[$key]'
  MEDIA_KIND["$key"]=audio; MEDIA_SOURCE["$key"]="$out"
  MEDIA_SVG["$key"]=""; MEDIA_W["$key"]=0; MEDIA_H["$key"]=0
}

# Cut the media down to at most $2 seconds (whole frames for video), with audio of exactly that length.
trim_end() {
  local key="$1" seconds="$2"
  bake_timeline "$key"
  local input="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}" i
  if [[ "${MEDIA_KIND[$key]}" != audio ]]; then
    local count="${MEDIA_FRAME_COUNT[$key]}" fps="${MEDIA_FPS[$key]}" keep
    keep="$(LC_ALL=C awk -v d="$seconds" -v f="$fps" -v c="$count" 'BEGIN { n = int(d * f + 0.5); if (n < 1) n = 1; print (n < c ? n : c) }')"
    for (( i = keep + 1; i <= count; i++ )); do rm -f "$(printf '%s/frame_%06d.png' "${MEDIA_FRAMES_DIR[$key]}" "$i")"; done
    set_frames "$key" "${MEDIA_FRAMES_DIR[$key]}" "$keep"
    seconds="$(LC_ALL=C awk -v n="$keep" -v f="$fps" 'BEGIN { printf "%.9f", n / f }')"
    MEDIA_DURATION["$key"]="$seconds"
  fi
  if [[ -n "$input" ]] && has_audio "$input"; then
    local out="$TMP_DIR/${key}_trim_${RANDOM}${RANDOM}.wav" rate have samples
    rate="$(ffprobe -v error -select_streams a:0 -show_entries stream=sample_rate -of csv=p=0 "$input")"
    have="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$input")"
    # Audio-only media is only ever shortened; video audio must match the picture.
    [[ "${MEDIA_KIND[$key]}" != audio ]] || seconds="$(LC_ALL=C awk -v a="$seconds" -v b="$have" 'BEGIN { printf "%.9f", a < b ? a : b }')"
    samples="$(LC_ALL=C awk -v s="$seconds" -v r="$rate" 'BEGIN { printf "%d", s * r + 0.5 }')"
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "$input" -map 0:a:0 \
      -af "apad,atrim=end_sample=$samples" -c:a pcm_s16le "$out"
    MEDIA_AUDIO["$key"]="$out"
  fi
}

# reexport MEDIA_KEY POWERS DURATION "SCRIPT"
# Run SCRIPT on the media POWERS times, each pass on the previous pass's result, trimmed to
# DURATION seconds. MEDIA_KEY ends up as all the passes joined in order.
cmd_reexport() {
  split_head "$1" 4
  (( ${#HEAD[@]} == 4 )) && [[ -n "$TAIL" ]] || { echo "Error: use reexport MEDIA_KEY POWERS DURATION CODE" >&2; exit 1; }
  local key="${HEAD[1]}" powers duration code
  require_timeline reexport "$key"
  [[ -z "${BLOCKED[$key]+x}" ]] || { echo "Error: '$key' cannot be used inside its own loop; use '${key}x'." >&2; exit 1; }
  require_number POWERS "${HEAD[2]}"; powers="$EXPR_VALUE"
  require_number DURATION "${HEAD[3]}"; duration="$EXPR_VALUE"
  decode_code "$TAIL"; code="$CODE"
  local -a before=("${!MEDIA_SVG[@]}")

  # Code written for KEYx gets a working copy and may not touch KEY. Code that names KEY
  # itself (the earlier reexport form) still runs directly on it.
  local parent=""
  if [[ "$code" =~ (^|[^A-Za-z0-9_])"${key}x"($|[^A-Za-z0-9_]) ]]; then
    parent="$key"; cmd_copy "$key" "${key}x"; key="${key}x"; BLOCKED["$parent"]=1
  fi
  [[ "$powers" =~ ^[1-9][0-9]{0,2}$ ]] || { echo "Error: POWERS must be a whole number from 1 to 999." >&2; exit 1; }
  [[ "$duration" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] && LC_ALL=C awk -v d="$duration" 'BEGIN { exit !(d > 0) }' || {
    echo "Error: DURATION must be a positive number of seconds." >&2; exit 1; }

  local work all_frames total=0 list power i
  work="$(mktemp -d "$TMP_DIR/reexport.XXXXXX")"
  all_frames="$work/frames"; list="$work/audio.txt"
  mkdir -p "$all_frames"; : > "$list"
  # Only the first DURATION seconds take part in the first pass; trim before
  # running CODE so the source clip is not processed in full just to be cut.
  trim_end "$key" "$duration"

  # Fast path: when CODE only queues per-frame JS ops (explode/implode/vegaswave/
  # pinchpunch) plus audio multipitch, all video passes can run on one streamed
  # frame decoding instead of round-tripping PNGs between every pass. Each pass
  # still transforms the previous pass's frame and gets its own snapshot in the
  # joined output; audio passes run concurrently with the frame pipeline.
  local fused=0 audio_code="" frame_code=""
  if (( DEFER_AVAILABLE )) && [[ "${MEDIA_KIND[$key]}" == video || "${MEDIA_KIND[$key]}" == gif ]]; then
    local fast=1 has_frame=0 line_code line_cmd audio_tmp="" rebuilt arg ai q
    while IFS= read -r line_code || [[ -n "$line_code" ]]; do
      line_code="${line_code%$'\r'}"
      line_code="${line_code#"${line_code%%[![:space:]]*}"}"
      line_code="${line_code%"${line_code##*[![:space:]]}"}"
      [[ -z "$line_code" || "$line_code" == \#* ]] && continue
      tokenize_command_line "$line_code" || { fast=0; break; }
      line_cmd="${PARSED_ARGS[0],,}"
      case "$line_cmd" in
        explode|implode|vegaswave|pinchpunch|invert|hueshifthsv|lightrays)
          [[ "${PARSED_ARGS[1]:-}" == "$key" ]] || { fast=0; break; }
          frame_code+="$line_code"$'\n'
          has_frame=1 ;;
        multipitch)
          if [[ "${PARSED_ARGS[1]:-}" == "$key" ]]; then
            audio_code+="$line_code"$'\n'
          elif [[ -n "$audio_tmp" && "${PARSED_ARGS[1]:-}" == "$audio_tmp" ]]; then
            rebuilt="${PARSED_ARGS[0]}"
            for (( ai = 1; ai < ${#PARSED_ARGS[@]}; ai++ )); do
              arg="${PARSED_ARGS[ai]}"
              (( ai == 1 )) && arg="$key"
              printf -v q '%q' "$arg"
              rebuilt+=" $q"
            done
            audio_code+="$rebuilt"$'\n'
          else
            fast=0; break
          fi ;;
        copy|clone)
          if (( ${#PARSED_ARGS[@]} == 3 )) && [[ "${PARSED_ARGS[1]:-}" == "$key" && -n "${PARSED_ARGS[2]:-}" && "${PARSED_ARGS[2]}" != "$key" && -z "$audio_tmp" ]]; then
            audio_tmp="${PARSED_ARGS[2]}"
          else
            fast=0; break
          fi ;;
        convert)
          if (( ${#PARSED_ARGS[@]} == 3 )) && [[ -n "$audio_tmp" && "${PARSED_ARGS[1]:-}" == "$audio_tmp" && "${PARSED_ARGS[2],,}" == "audio/wav" ]]; then
            :
          else
            fast=0; break
          fi ;;
        audioputreplace)
          if (( ${#PARSED_ARGS[@]} >= 3 && ${#PARSED_ARGS[@]} <= 5 )) && [[ -n "$audio_tmp" && "${PARSED_ARGS[1]:-}" == "$key" && "${PARSED_ARGS[2]:-}" == "$audio_tmp" ]]; then
            audio_tmp=""
          else
            fast=0; break
          fi ;;
        *) fast=0; break ;;
      esac
    done <<< "$code"
    (( has_frame )) || fast=0
    [[ -z "$audio_tmp" ]] || fast=0
    [[ -n "${MEDIA_DEFERRED[$key]:-}" ]] && fast=0
    if (( fast )); then
      fused=1
      local start_count="${MEDIA_FRAME_COUNT[$key]}" start_fps="${MEDIA_FPS[$key]}"
      local start_w="${MEDIA_W[$key]}" start_h="${MEDIA_H[$key]}"
      local dk cur prev_len=0
      for (( power = 1; power <= powers; power++ )); do
        LOOP_DEPTH=$((LOOP_DEPTH + 1))
        run_code "$frame_code"
        LOOP_DEPTH=$((LOOP_DEPTH - 1))
        cur="${MEDIA_DEFERRED[$key]:-}"
        if (( ${#cur} <= prev_len )) || [[ "${MEDIA_FRAME_COUNT[$key]}" != "$start_count" ]] ||
           [[ "${MEDIA_FPS[$key]}" != "$start_fps" ]] || [[ "${MEDIA_W[$key]}" != "$start_w" ]] ||
           [[ "${MEDIA_H[$key]}" != "$start_h" ]]; then
          fused=0; break
        fi
        for dk in "${!MEDIA_DEFERRED[@]}"; do
          [[ "$dk" == "$key" ]] || { fused=0; break; }
        done
        (( fused )) || break
        MEDIA_DEFERRED["$key"]+=$'\n''snap'
        prev_len=${#MEDIA_DEFERRED["$key"]}
        echo "reexport: power $power/$powers done" >&2
      done

      if (( fused )); then
        local count="$start_count" spec
        total=$((count * powers))
        spec="$TMP_DIR/${key}_reexport_${RANDOM}${RANDOM}.spec"
        {
          printf '%s\n%s\n%s\n%s\n%s\n%s\n' \
            "${MEDIA_FRAMES_DIR[$key]}" "$all_frames" "$start_fps" "$count" \
            "$start_w" "$start_h"
          printf '%s\n' "${MEDIA_DEFERRED[$key]}"
        } > "$spec"
        local consume=1 other other_dir="${MEDIA_FRAMES_DIR[$key]}"
        for other in "${!MEDIA_FRAMES_DIR[@]}"; do
          [[ "$other" != "$key" && "${MEDIA_FRAMES_DIR[$other]}" == "$other_dir" ]] && { consume=0; break; }
        done
        VEGASWAVE_CONSUME_INPUT="$consume" "$NODE_BIN" "$VEGASWAVE_HELPER" "$spec" &
        local helper_pid=$! helper_status=0 audio_failed=0
        if [[ -n "$audio_code" ]]; then
          (
            local a_power audio_source audio_absolute
            for (( a_power = 1; a_power <= powers; a_power++ )); do
              LOOP_DEPTH=$((LOOP_DEPTH + 1))
              run_code "$audio_code"
              LOOP_DEPTH=$((LOOP_DEPTH - 1))
              audio_source="${MEDIA_AUDIO[$key]:-}"
              [[ -s "$audio_source" ]] || { echo "Error: reexport audio snapshot is missing for power $a_power." >&2; exit 1; }
              audio_absolute="$(cd "$(dirname "$audio_source")" && pwd)/$(basename "$audio_source")"
              ln -s -- "$audio_absolute" "$work/part_$a_power.wav"
              echo "file 'part_$a_power.wav'" >> "$list"
              echo "reexport: audio power $a_power/$powers done" >&2
            done
          ) || audio_failed=1
        fi
        if (( audio_failed )); then
          kill "$helper_pid" 2>/dev/null || true
          wait "$helper_pid" 2>/dev/null || true
        else
          wait "$helper_pid" || helper_status=$?
        fi
        rm -f -- "$spec"
        if (( audio_failed || helper_status != 0 )); then
          rm -rf -- "$all_frames"
          (( audio_failed )) && echo "Error: reexport audio processing failed for '$key'." >&2
          (( helper_status != 0 )) && echo "Error: reexport pipeline failed for '$key'." >&2
          exit 1
        fi
        local produced
        produced="$(find "$all_frames" -maxdepth 1 -type f -name 'frame_*.png' | wc -l | tr -d ' ')"
        if (( produced != total )); then
          echo "Error: reexport pipeline produced $produced frames, expected $total for '$key'." >&2; exit 1
        fi
        local dk_clean
        for dk_clean in "${!MEDIA_DEFERRED[@]}"; do
          [[ "$dk_clean" == "$key" ]] && continue
          unset 'MEDIA_DEFERRED[$dk_clean]' 'MEDIA_DEFERRED_W[$dk_clean]' 'MEDIA_DEFERRED_H[$dk_clean]'
        done
        unset 'MEDIA_DEFERRED[$key]' 'MEDIA_DEFERRED_W[$key]' 'MEDIA_DEFERRED_H[$key]'
        local in_use=0
        for other in "${!MEDIA_FRAMES_DIR[@]}"; do
          [[ "$other" != "$key" && "${MEDIA_FRAMES_DIR[$other]}" == "$other_dir" ]] && { in_use=1; break; }
        done
        (( in_use )) || rm -rf -- "$other_dir"
        set_frames "$key" "$all_frames" "$total"
        MEDIA_DURATION["$key"]="$(LC_ALL=C awk -v n="$total" -v f="$start_fps" 'BEGIN { printf "%.6f", n / f }')"
        if [[ -z "$audio_code" && -n "${MEDIA_AUDIO[$key]:-}" ]]; then
          local audio_source="${MEDIA_AUDIO[$key]}" audio_absolute
          [[ -s "$audio_source" ]] || { echo "Error: reexport audio snapshot is missing." >&2; exit 1; }
          audio_absolute="$(cd "$(dirname "$audio_source")" && pwd)/$(basename "$audio_source")"
          for (( power = 1; power <= powers; power++ )); do
            ln -s -- "$audio_absolute" "$work/part_$power.wav"
            echo "file 'part_$power.wav'" >> "$list"
          done
        fi
      else
        local dk_clean
        for dk_clean in "${!MEDIA_DEFERRED[@]}"; do
          unset 'MEDIA_DEFERRED[$dk_clean]' 'MEDIA_DEFERRED_W[$dk_clean]' 'MEDIA_DEFERRED_H[$dk_clean]'
        done
      fi
    fi
  fi

  if (( ! fused )); then
    for (( power = 1; power <= powers; power++ )); do
      LOOP_DEPTH=$((LOOP_DEPTH + 1))
      run_code "$code"
      LOOP_DEPTH=$((LOOP_DEPTH - 1))
      require_timeline reexport "$key"
      trim_end "$key" "$duration"
      if [[ "${MEDIA_KIND[$key]}" != audio ]]; then
        for (( i = 1; i <= MEDIA_FRAME_COUNT[$key]; i++ )); do
          total=$((total + 1))
          fast_copy "$(printf '%s/frame_%06d.png' "${MEDIA_FRAMES_DIR[$key]}" "$i")" "$(printf '%s/frame_%06d.png' "$all_frames" "$total")"
        done
      fi
      if [[ -n "${MEDIA_AUDIO[$key]:-}" ]]; then
        local audio_source="${MEDIA_AUDIO[$key]}" audio_absolute
        [[ -s "$audio_source" ]] || { echo "Error: reexport audio snapshot is missing for power $power." >&2; exit 1; }
        audio_absolute="$(cd "$(dirname "$audio_source")" && pwd)/$(basename "$audio_source")"
        # Audio files are immutable snapshots in TMP_DIR, so a symlink avoids a full WAV copy.
        ln -s -- "$audio_absolute" "$work/part_$power.wav"
        echo "file 'part_$power.wav'" >> "$list"
      fi
      echo "reexport: power $power/$powers done" >&2
    done
  fi

  if [[ "${MEDIA_KIND[$key]}" != audio ]]; then
    set_frames "$key" "$all_frames" "$total"
    MEDIA_DURATION["$key"]="$(LC_ALL=C awk -v n="$total" -v f="${MEDIA_FPS[$key]}" 'BEGIN { printf "%.6f", n / f }')"
  fi
  if [[ -s "$list" ]]; then
    local out="$work/joined.wav"
    # The per-pass audio snapshots are already PCM WAV with matching parameters;
    # stream-copy avoids decoding and re-encoding the concatenated result.
    ffmpeg -nostdin -hide_banner -loglevel error -y -f concat -safe 0 -i "$list" -c:a copy "$out"
    MEDIA_AUDIO["$key"]="$out"
    [[ "${MEDIA_KIND[$key]}" != audio ]] || MEDIA_SOURCE["$key"]="$out"
  fi
  if [[ -n "$parent" ]]; then
    unset 'BLOCKED[$parent]'
    cmd_copy "$key" "$parent"
  fi
  drop_new_keys "${before[@]}"
}

TVSIM_URL="https://file.garden/aX9mS1junENdw7e-/Project%20Name%209.mp4"

# Set TVSIM_FILE to the displacement video: MEDIASCRIPT_TVSIM, or tvsim.mov / tvsim.mp4 next to
# this script (downloaded there on first use).
find_tvsim() {
  if [[ -n "${MEDIASCRIPT_TVSIM:-}" ]]; then
    [[ -f "$MEDIASCRIPT_TVSIM" ]] || { echo "Error: MEDIASCRIPT_TVSIM '$MEDIASCRIPT_TVSIM' not found." >&2; exit 1; }
    TVSIM_FILE="$MEDIASCRIPT_TVSIM"
  else
    local dir name
    dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    for name in tvsim.mov tvsim.mp4; do
      [[ -s "$dir/$name" ]] && { TVSIM_FILE="$dir/$name"; break; }
    done
    if [[ -z "${TVSIM_FILE:-}" ]]; then
      local part="$TMP_DIR/tvsim_download.mp4"
      ( fetch_image_source "$TVSIM_URL" "$part" ) && [[ -s "$part" ]] || {
        echo "Error: could not download the tvsimulator displacement video. Save $TVSIM_URL as '$dir/tvsim.mp4'." >&2; exit 1; }
      if cp "$part" "$dir/tvsim.mp4" 2>/dev/null; then TVSIM_FILE="$dir/tvsim.mp4"; else TVSIM_FILE="$part"; fi
    fi
  fi
}

# tvsimulator MEDIA_KEY [LINE_SYNC=0.75] [DETAIL_ZOOM=1] [VERTICAL=false]
cmd_tvsimulator() {
  local key="${1:?tvsimulator requires MEDIA_KEY}"; shift
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  [[ "${MEDIA_KIND[$key]}" != audio ]] || { echo "Error: tvsimulator does not work on audio." >&2; exit 1; }
  local line_sync=0.75 zoom=1 vertical=false
  local -a names=(line_sync detail_zoom vertical)
  local arg name value position=0
  for arg in "$@"; do
    if [[ "$arg" == *=* ]]; then name="${arg%%=*}"; name="${name,,}"; value="${arg#*=}"
    else name="${names[$position]:-}"; value="$arg"; fi
    position=$((position + 1))
    case "$name" in
      line_sync) line_sync="$value" ;;
      detail_zoom) zoom="$value" ;;
      vertical) vertical="${value,,}" ;;
      *) echo "Error: unknown tvsimulator option '$arg'" >&2; exit 1 ;;
    esac
  done
  local number='^([0-9]+([.][0-9]*)?|[.][0-9]+)$'
  [[ "$line_sync" =~ $number ]] && LC_ALL=C awk -v v="$line_sync" 'BEGIN { exit !(v <= 1) }' ||
    { echo "Error: LINE_SYNC must be between 0 and 1 (got '$line_sync')." >&2; exit 1; }
  [[ "$zoom" =~ $number ]] && LC_ALL=C awk -v v="$zoom" 'BEGIN { exit !(v >= 1 && v <= 8) }' ||
    { echo "Error: DETAIL_ZOOM must be between 1 and 8 (got '$zoom')." >&2; exit 1; }
  [[ "$vertical" == true || "$vertical" == false ]] || { echo "Error: VERTICAL must be true or false." >&2; exit 1; }
  # A clean picture needs no displacement at all.
  LC_ALL=C awk -v v="$line_sync" 'BEGIN { exit !(v < 1) }' || return 0

  local TVSIM_FILE=""
  find_tvsim

  local animated=0 fps=25 w="${MEDIA_W[$key]}" h="${MEDIA_H[$key]}"
  if [[ "${MEDIA_KIND[$key]}" != image ]]; then
    # Only bake pending repeats or replaced audio; otherwise leave the audio exactly as it is.
    [[ -z "${MEDIA_REPEAT_COUNT[$key]+x}${MEDIA_REPEAT_DURATION[$key]+x}${MEDIA_REPLACE[$key]+x}" ]] || bake_timeline "$key"
    animated=1; fps="${MEDIA_FPS[$key]}"
  fi

  # The distortion video drives one axis; flat gray (128) leaves the other alone.
  local contrast turn="" order="[00][x][y]"
  contrast="$(LC_ALL=C awk -v v="$line_sync" 'BEGIN { printf "%.6f", (1 - v) * 3 }')"
  if [[ "$vertical" == true ]]; then turn=",transpose=0"; order="[00][y][x]"; fi
  local graph="[0:v]scale=1280:1280,format=bgr32[00];"
  graph+="[1:v]fps=${fps},format=yuv444p,geq='p(mod(X/${zoom},W),mod(Y/(4*${zoom}),H))',scale=1280:1280${turn},"
  graph+="eq=contrast=${contrast},format=bgr32[x];"
  graph+="color=s=1280x1280:c=gray:r=${fps},format=bgr32[y];"
  graph+="${order}displace=edge=wrap,scale=${w}:${h},setsar=1,format=rgba[o]"

  if (( animated )); then
    local count="${MEDIA_FRAME_COUNT[$key]}" dir
    dir="$(mktemp -d "$TMP_DIR/${key}_frames.XXXXXX")"
    ffmpeg -nostdin -hide_banner -loglevel error -y -framerate "$fps" -start_number 1 -i "${MEDIA_FRAMES_DIR[$key]}/frame_%06d.png" \
      -stream_loop -1 -i "$TVSIM_FILE" -filter_complex "$graph" -map "[o]" -frames:v "$count" -start_number 1 "$dir/frame_%06d.png"
    set_frames "$key" "$dir" "$count"
  else
    local out="$TMP_DIR/${key}_tvsim_${RANDOM}${RANDOM}.png"
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "${MEDIA_LAYER[$key]}" -i "$TVSIM_FILE" \
      -filter_complex "$graph" -map "[o]" -frames:v 1 "$out"
    MEDIA_LAYER["$key"]="$out"
    sync_svg_from_layer "$key"
  fi
}

cmd_invert() {
  local key="${1:?invert requires MEDIA_KEY}"
  if defer_ready "$key"; then
    queue_inv "$key"
    return 0
  fi
  materialize_deferred "$key"
  apply_im_effect "$key" -alpha set -channel RGB -negate +channel
}

cmd_flop() {
  local key="${1:?flop requires MEDIA_KEY}"
  if defer_ready "$key"; then
    queue_ff "$key" "hflip" "${MEDIA_W[$key]}" "${MEDIA_H[$key]}"
    return 0
  fi
  apply_im_effect "$key" -flop
}

cmd_flip() {
  local key="${1:?flip requires MEDIA_KEY}"
  if defer_ready "$key"; then
    queue_ff "$key" "vflip" "${MEDIA_W[$key]}" "${MEDIA_H[$key]}"
    return 0
  fi
  apply_im_effect "$key" -flip
}

cmd_cropcircle() {
  local key="${1:?cropcircle requires MEDIA_KEY}"
  local bin
  bin="$(magick_bin)"

  [[ -n "$bin" ]] || { echo "Error: ImageMagick (magick or convert) is required for cropcircle." >&2; exit 1; }
  [[ -n "${MEDIA_LAYER[$key]+x}" && -s "${MEDIA_LAYER[$key]}" ]] || {
    echo "Error: unknown or empty MEDIA_KEY '$key'" >&2
    exit 1
  }

  local w="${MEDIA_W[$key]}"
  local h="${MEDIA_H[$key]}"
  local cx cy r
  cx=$(LC_ALL=C awk "BEGIN { printf \"%.2f\", ${w}/2 }")
  cy=$(LC_ALL=C awk "BEGIN { printf \"%.2f\", ${h}/2 }")
  r=$(LC_ALL=C awk "BEGIN { m=(${w}<${h}?${w}:${h}); printf \"%.2f\", m/2 }")

  local mask_path="$TMP_DIR/${key}_circle_mask_${RANDOM}.png"
  local out_layer="$TMP_DIR/${key}_circle_${RANDOM}.png"

  "$bin" -size "${w}x${h}" xc:black \
    -fill white -draw "circle ${cx},${cy} ${cx},0" \
    -alpha off "$mask_path"

  # Adjust radius if w != h so the circle fits the smaller dimension centered on (cx, cy)
  if [[ "$w" -ne "$h" ]]; then
    local edge_x
    edge_x=$(LC_ALL=C awk "BEGIN { printf \"%.2f\", ${cx}+${r} }")
    "$bin" -size "${w}x${h}" xc:black \
      -fill white -draw "circle ${cx},${cy} ${edge_x},${cy}" \
      -alpha off "$mask_path"
  fi

  if [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif ]]; then
    local frames="${MEDIA_FRAMES_DIR[$key]}" count i frame
    local -a pids=()
    count="${MEDIA_FRAME_COUNT[$key]}"
    for ((i=1; i<=count; i++)); do
      printf -v frame '%s/frame_%06d.png' "$frames" "$i"
      [[ -s "$frame" ]] || continue
      out_layer="$TMP_DIR/${key}_circle_${i}_${RANDOM}.png"
      (
        MAGICK_THREAD_LIMIT=1 "$bin" "$frame" "$mask_path" -alpha set -compose CopyOpacity -composite "PNG32:$out_layer" &&
          mv -f -- "$out_layer" "$frame"
      ) &
      pids+=("$!")
      if (( ${#pids[@]} >= FRAME_JOBS )); then
        wait_frame_jobs "${pids[@]}" || { echo "Error: cropcircle processing failed for '$key'." >&2; exit 1; }
        pids=()
      fi
    done
    if (( ${#pids[@]} )); then
      wait_frame_jobs "${pids[@]}" || { echo "Error: cropcircle processing failed for '$key'." >&2; exit 1; }
    fi
    printf -v out_layer '%s/frame_%06d.png' "$frames" 1
  else
    "$bin" "${MEDIA_LAYER[$key]}" "$mask_path" \
      -alpha set -compose CopyOpacity -composite PNG32:"$out_layer"
  fi

  MEDIA_LAYER["$key"]="$out_layer"
  sync_svg_from_layer "$key"
}


cmd_repeat() {
  local key="${1:?repeat requires MEDIA_KEY}"
  local repeats="${2:?repeat requires REPEAT_COUNT}"
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif || "${MEDIA_KIND[$key]:-image}" == audio ]] || {
    echo "Error: repeat currently requires loaded video or GIF media." >&2; exit 1;
  }
  [[ "$repeats" =~ ^[1-9][0-9]*$ ]] || { echo "Error: REPEAT_COUNT must be a positive integer." >&2; exit 1; }
  MEDIA_REPEAT_COUNT["$key"]="$repeats"
  unset 'MEDIA_REPEAT_DURATION[$key]'
}

cmd_repeatduration() {
  local key="${1:?repeatduration requires MEDIA_KEY}"
  local duration="${2:?repeatduration requires DURATION in seconds}"
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif || "${MEDIA_KIND[$key]:-image}" == audio ]] || {
    echo "Error: repeatduration currently requires loaded video or GIF media." >&2; exit 1;
  }
  [[ "$duration" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] || {
    echo "Error: DURATION must be a positive number of seconds." >&2; exit 1;
  }
  awk -v d="$duration" 'BEGIN { exit !(d > 0) }' || {
    echo "Error: DURATION must be greater than zero." >&2; exit 1;
  }
  MEDIA_REPEAT_DURATION["$key"]="$duration"
  unset 'MEDIA_REPEAT_COUNT[$key]'
}

cmd_render() {
  local key="${1:?render requires MEDIA_KEY}"
  local mime="${2:-image/png}"

  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }

  local audio_ext=""
  case "${mime,,}" in
    audio/mpeg|audio/mp3|mp3) audio_ext=mp3 ;;
    audio/aac|aac) audio_ext=aac ;;
    audio/wav|audio/x-wav|audio/wave|wav) audio_ext=wav ;;
    audio/ogg|ogg) audio_ext=ogg ;;
    audio/flac|flac) audio_ext=flac ;;
  esac
  if [[ "${MEDIA_KIND[$key]:-image}" == audio && -z "$audio_ext" ]]; then
    [[ $# -lt 2 || "$mime" == audio ]] || { echo "Error: audio can only be rendered as mp3, aac, wav, ogg or flac." >&2; exit 1; }
    audio_ext=mp3
  fi
  if [[ -n "$audio_ext" ]]; then render_audio "$key" "$audio_ext"; return 0; fi

  if [[ -n "${VEG_PENDING[$key]+x}" ]]; then
    local veg_out="${OUTPUT_DIR%/}/${key}.overlay.${RANDOM}.mp4"
    cp "${VEG_PENDING[$key]}" "$veg_out"
    echo "$veg_out"
    return 0
  fi

  if [[ "${MEDIA_KIND[$key]:-image}" == video || "${MEDIA_KIND[$key]:-image}" == gif ]]; then
    command -v ffmpeg >/dev/null 2>&1 || { echo "Error: ffmpeg is required to render animated media." >&2; exit 1; }
    local anim_ext anim_path frames fps count source
    case "$mime" in
      image/gif|gif) anim_ext=gif ;;
      video/mp4|mp4|video) anim_ext=mp4 ;;
      video/webm|webm) anim_ext=webm ;;
      *) if [[ "${MEDIA_KIND[$key]}" == gif ]]; then anim_ext=gif; else anim_ext=mp4; fi ;;
    esac
    local tag="${MEDIA_TAG[$key]:-}"
    if [[ -z "$tag" ]]; then tag="$RANDOM"; MEDIA_TAG["$key"]="$tag"; fi
    anim_path="${OUTPUT_DIR%/}/${key}.overlay.${tag}.${anim_ext}"

    if [[ "${MEDIA_STREAM_VIDEO[$key]:-0}" == 1 && -n "${MEDIA_DEFERRED[$key]:-}" && ( "$anim_ext" == mp4 || "$anim_ext" == webm ) ]]; then
      render_stream_video "$key" "$anim_ext" "$anim_path"
      echo "$anim_path"
      return 0
    fi

    frames="${MEDIA_FRAMES_DIR[$key]}"; fps="${MEDIA_FPS[$key]}"; count="${MEDIA_FRAME_COUNT[$key]}"
    source="${MEDIA_SOURCE[$key]:-}"

    # Loop the processed frame stream at render time; do not duplicate frame files.
    # repeat N = N total plays. repeatduration = loop until the requested -t.
    local -a frame_loop=() audio_loop=() duration_arg=()
    local base_duration="${MEDIA_DURATION[$key]:-0}"
    if ! awk -v d="$base_duration" 'BEGIN{exit !(d>0)}'; then
      base_duration="$(awk -v n="$count" -v f="$fps" 'BEGIN{if(f<=0)f=25;printf "%.6f",n/f}')"
    fi
    if [[ -n "${MEDIA_REPEAT_DURATION[$key]+x}" ]]; then
      frame_loop=(-stream_loop -1)
      duration_arg=(-t "${MEDIA_REPEAT_DURATION[$key]}")
      [[ -z "$source" ]] || audio_loop=(-stream_loop -1)
    else
      local repeat_count="${MEDIA_REPEAT_COUNT[$key]:-1}"
      if (( repeat_count > 1 )); then
        frame_loop=(-stream_loop "$((repeat_count - 1))")
        duration_arg=(-t "$(awk -v d="$base_duration" -v n="$repeat_count" 'BEGIN{printf "%.6f",d*n}')")
        [[ -z "$source" ]] || audio_loop=(-stream_loop "$((repeat_count - 1))")
      fi
    fi

    local -a audio_pad=()
    local hold=""
    if [[ -n "${MEDIA_REPLACE[$key]+x}" ]]; then
      local longest noloop
      read -r longest noloop <<< "${MEDIA_REPLACE[$key]}"
      duration_arg=(-t "$(replaced_length "$key")")
      audio_pad=(,apad)
      if (( noloop )); then
        # Keep only the requested repeats; hold the last frame if the audio is longer.
        audio_loop=()
        hold="tpad=stop_mode=clone:stop_duration=$(replaced_length "$key"),"
      else
        frame_loop=(-stream_loop -1); audio_loop=(-stream_loop -1)
      fi
    fi
    local -a video_filter=()
    [[ "$anim_ext" == gif ]] || video_filter=(-vf "${hold}pad=ceil(iw/2)*2:ceil(ih/2)*2")

    if [[ "$anim_ext" == gif ]]; then
      ffmpeg -nostdin -hide_banner -loglevel error -y "${frame_loop[@]}" -framerate "$fps" -start_number 1 -i "$frames/frame_%06d.png" \
        "${duration_arg[@]}" -vf "${hold}split[s0][s1];[s0]palettegen=max_colors=256[p];[s1][p]paletteuse=dither=sierra2_4a" -loop 0 "$anim_path"
    else
      if has_audio "${MEDIA_AUDIO[$key]:-$source}"; then
        if [[ "$anim_ext" == webm ]]; then
          ffmpeg -nostdin -hide_banner -loglevel error -y "${frame_loop[@]}" -framerate "$fps" -start_number 1 -i "$frames/frame_%06d.png" \
            "${audio_loop[@]}" -i "${MEDIA_AUDIO[$key]:-$source}" -map 0:v:0 -map 1:a:0 "${duration_arg[@]}" "${video_filter[@]}" \
            -c:v libvpx-vp9 -deadline good -cpu-used "${MEDIASCRIPT_VP9_CPU_USED:-5}" -row-mt 1 \
            -pix_fmt yuv420p -r "$fps" -c:a libopus -b:a 128k \
            -af "aresample=async=1:first_pts=0${audio_pad[*]}" "$anim_path"
        else
          ffmpeg -nostdin -hide_banner -loglevel error -y "${frame_loop[@]}" -framerate "$fps" -start_number 1 -i "$frames/frame_%06d.png" \
            "${audio_loop[@]}" -i "${MEDIA_AUDIO[$key]:-$source}" -map 0:v:0 -map 1:a:0 "${duration_arg[@]}" "${video_filter[@]}" \
            -c:v libx264 -preset "${MEDIASCRIPT_X264_PRESET:-veryfast}" \
            -pix_fmt yuv420p -r "$fps" -c:a aac -b:a 192k \
            -af "aresample=async=1:first_pts=0${audio_pad[*]}" -movflags +faststart "$anim_path"
        fi
      else
        if [[ "$anim_ext" == webm ]]; then
          ffmpeg -nostdin -hide_banner -loglevel error -y "${frame_loop[@]}" -framerate "$fps" -start_number 1 -i "$frames/frame_%06d.png" \
            "${duration_arg[@]}" "${video_filter[@]}" -c:v libvpx-vp9 \
          -deadline good -cpu-used "${MEDIASCRIPT_VP9_CPU_USED:-5}" -row-mt 1 \
          -pix_fmt yuv420p -r "$fps" "$anim_path"
        else
          ffmpeg -nostdin -hide_banner -loglevel error -y "${frame_loop[@]}" -framerate "$fps" -start_number 1 -i "$frames/frame_%06d.png" \
            "${duration_arg[@]}" "${video_filter[@]}" -c:v libx264 \
          -preset "${MEDIASCRIPT_X264_PRESET:-veryfast}" \
          -pix_fmt yuv420p -r "$fps" -movflags +faststart "$anim_path"
        fi
      fi
    fi
    echo "$anim_path"
    return 0
  fi

  local ext
  case "$mime" in
    image/png|png)            ext="png" ;;
    image/jpeg|image/jpg|jpg) ext="jpg" ;;
    image/webp|webp)          ext="webp" ;;
    image/svg+xml|svg)        ext="svg" ;;
    *)                        ext="png" ;;
  esac

  local svg_path="${MEDIA_SVG[$key]}"
  local tag="${MEDIA_TAG[$key]:-}"

  if [[ -z "$tag" ]]; then
    tag="$RANDOM"
    local saved_svg="${IMAGES_DIR%/}/${key}.overlay.${tag}.svg"
    cp "$svg_path" "$saved_svg"
    MEDIA_SVG["$key"]="$saved_svg"
    MEDIA_TAG["$key"]="$tag"
    svg_path="$saved_svg"
    echo "$svg_path"
  fi

  local out_path="${OUTPUT_DIR%/}/${key}.overlay.${tag}.${ext}"
  local w="${MEDIA_W[$key]}"
  local h="${MEDIA_H[$key]}"

  if [[ "$ext" == "svg" ]]; then
    cp "$svg_path" "$out_path"
  elif [[ -n "${MEDIA_LAYER[$key]+x}" && -s "${MEDIA_LAYER[$key]}" && ( "$ACTIVE_BACKEND" == "magick" || "$ACTIVE_BACKEND" == "convert" ) ]]; then
    local bin
    bin="$(magick_bin)"
    if [[ "$ext" == "jpg" ]]; then
      "$bin" "${MEDIA_LAYER[$key]}" -background white -alpha remove -alpha off "$out_path"
    else
      cp "${MEDIA_LAYER[$key]}" "$out_path"
    fi
  else
    convert_svg_to_output "$key" "$svg_path" "$out_path" "$mime" "$w" "$h" "$ext"
  fi

  echo "$out_path"
}

# ---------- Loops, conditions and functions ----------

declare -A FUNCTIONS
declare -A BLOCKED      # parent keys that loop code may not touch
LOOP_DEPTH=0
CALL_DEPTH=0
LOOP_IDX=""
LOOP_TIME=""

# Set EXPR_VALUE to the number $1 works out to; return 1 if it is not an expression.
eval_number() {
  local rest="${1//\*\*/^}" out="" name value k suffix
  while [[ "$rest" =~ ^([^A-Za-z_\$]*)([A-Za-z_\$][A-Za-z0-9_\$]*)(.*)$ ]]; do
    out+="${BASH_REMATCH[1]}"; name="${BASH_REMATCH[2]}"; rest="${BASH_REMATCH[3]}"
    value=""
    case "$name" in
      rand|max|min|abs|floor|ceil|round|sin|cos|sqrt)
        [[ "$rest" == \(* ]] || return 1
        out+="f_$name"; continue ;;
      pi)   value=3.14159265358979 ;;
      idx)  value="$LOOP_IDX" ;;
      time) value="$LOOP_TIME" ;;
      *)
        for suffix in fps fc w h d; do
          [[ "$name" == *"$suffix" ]] || continue
          k="${name%"$suffix"}"
          [[ -n "$k" && -n "${MEDIA_W[$k]+x}" ]] || continue
          case "$suffix" in
            w) value="${MEDIA_W[$k]}" ;;
            h) value="${MEDIA_H[$k]}" ;;
            fc) value=1; [[ "${MEDIA_KIND[$k]}" != video && "${MEDIA_KIND[$k]}" != gif ]] || value="${MEDIA_FRAME_COUNT[$k]}" ;;
            fps) value="${MEDIA_FPS[$k]:-0}" ;;
            d) value=0; [[ "${MEDIA_KIND[$k]}" != video && "${MEDIA_KIND[$k]}" != gif ]] || value="$(video_length "$k")" ;;
          esac
          break
        done ;;
    esac
    [[ -n "$value" ]] || return 1
    out+="($value)"
  done
  out+="$rest"
  local check="$out"
  for name in rand max min abs floor ceil round sin cos sqrt; do check="${check//f_$name/}"; done
  [[ "$check" =~ ^[0-9.\ +*/()%^,-]+$ && "$check" =~ [0-9] ]] || return 1
  EXPR_VALUE="$(LC_ALL=C awk -v seed="$((RANDOM * 32768 + RANDOM))" '
    function f_rand(a, b) { return a + rand() * (b - a) }
    function f_max(a, b) { return a > b ? a : b }
    function f_min(a, b) { return a < b ? a : b }
    function f_abs(a) { return a < 0 ? -a : a }
    function f_floor(a) { return int(a) - (int(a) > a) }
    function f_ceil(a) { return int(a) + (int(a) < a) }
    function f_round(a) { return f_floor(a + 0.5) }
    function f_sin(a) { return sin(a) }
    function f_cos(a) { return cos(a) }
    function f_sqrt(a) { return sqrt(a) }
    BEGIN { srand(seed); s = sprintf("%.6f", ('"$out"')); sub(/0+$/, "", s); sub(/[.]$/, "", s); print (s == "-0" ? "0" : s) }' 2>/dev/null)" || return 1
}

# True when $1 mentions a variable or function, so it is worth working out.
uses_variables() {
  local text="$1" k
  [[ -z "${MEDIA_W[$text]+x}" ]] || return 1
  [[ "$text" =~ (^|[^A-Za-z0-9_])(idx|time|pi)($|[^A-Za-z0-9_]) ]] && return 0
  [[ "$text" =~ (^|[^A-Za-z0-9_])(rand|max|min|abs|floor|ceil|round|sin|cos|sqrt)\( ]] && return 0
  for k in "${!MEDIA_W[@]}"; do
    [[ "$text" =~ (^|[^A-Za-z0-9_])"$k"(fps|fc|w|h|d)($|[^A-Za-z0-9_]) ]] && return 0
  done
  return 1
}

# Work out variables in the arguments of an ordinary command (PARSED_ARGS), keeping any NAME= prefix.
expand_arguments() {
  local cmd="$1" i arg prefix value
  [[ "$cmd" != load && "$cmd" != asciitext ]] || return 0
  for (( i = 1; i < ${#PARSED_ARGS[@]}; i++ )); do
    arg="${PARSED_ARGS[i]}"; prefix=""
    if [[ "$arg" =~ ^([A-Za-z_]+=)(.*)$ ]]; then prefix="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
    else value="$arg"; [[ "$cmd" != text ]] || continue; fi   # never rewrite the words of a caption
    uses_variables "$value" || continue
    eval_number "$value" || continue
    PARSED_ARGS[i]="$prefix$EXPR_VALUE"
  done
}

require_number() {
  eval_number "$2" || { echo "Error: $1 is not a number or expression I understand: '$2'" >&2; exit 1; }
}

# Split the first $2 words off line $1 into HEAD; TAIL is the untouched rest (the code).
split_head() {
  local line="$1" want="$2" i=0 ch quote="" token="" started=0
  HEAD=(); TAIL=""
  while (( i < ${#line} && ${#HEAD[@]} < want )); do
    ch="${line:i:1}"; i=$((i + 1))
    if [[ -n "$quote" ]]; then
      if [[ "$ch" == "$quote" ]]; then quote=""; else token+="$ch"; fi
    elif [[ "$ch" == '"' || "$ch" == "'" ]]; then quote="$ch"; started=1
    elif [[ "$ch" == [[:space:]] ]]; then
      (( ! started )) || HEAD+=("$token"); token=""; started=0
    else token+="$ch"; started=1; fi
  done
  if (( started && ${#HEAD[@]} < want )); then HEAD+=("$token"); fi
  TAIL="${line:i}"
  TAIL="${TAIL#"${TAIL%%[![:space:]]*}"}"
}

# Code at the end of a line is either a JSON string (from {jsonify:}) or one bare command.
decode_code() {
  local src="$1" out="" i ch next q
  q="${src:0:1}"
  if (( ${#src} < 2 )) || [[ "$q" != '"' && "$q" != "'" ]] || [[ "${src: -1}" != "$q" ]]; then
    CODE="$src"; return 0
  fi
  src="${src:1:${#src}-2}"
  for (( i = 0; i < ${#src}; i++ )); do
    ch="${src:i:1}"
    if [[ "$ch" == "\\" ]] && (( i + 1 < ${#src} )); then
      i=$((i + 1)); next="${src:i:1}"
      case "$next" in
        n) out+=$'\n' ;;
        t) out+=$'\t' ;;
        r) ;;
        '"'|"'"|"\\"|/) out+="$next" ;;
        *) out+="\\$next" ;;
      esac
    else out+="$ch"; fi
  done
  CODE="$out"
}

run_code() {
  local -a code_lines=()
  local code_line
  mapfile -t code_lines <<< "$1"
  for code_line in "${code_lines[@]}"; do run_line "$code_line"; done
}

# Turn every {jsonify:...} block into a one-line JSON string, innermost first.
expand_jsonify() {
  local text="$1" head body ch depth i
  while [[ "$text" == *"{jsonify:"* ]]; do
    head="${text%\{jsonify:*}"
    body="${text:${#head}+9}"
    depth=1
    for (( i = 0; i < ${#body}; i++ )); do
      ch="${body:i:1}"
      if [[ "$ch" == "{" ]]; then depth=$((depth + 1))
      elif [[ "$ch" == "}" ]]; then depth=$((depth - 1)); (( depth )) || break; fi
    done
    (( depth == 0 )) || { echo "Error: {jsonify: is missing its closing }" >&2; return 1; }
    local tail="${body:i+1}"
    body="${body:0:i}"
    while [[ "$body" == $'\n'* || "$body" == $'\r'* ]]; do body="${body:1}"; done
    while [[ "$body" == *$'\n' || "$body" == *$'\r' ]]; do body="${body%?}"; done
    body="${body//\\/\\\\}"
    body="${body//\"/\\\"}"
    body="${body//$'\r'/}"
    body="${body//$'\n'/\\n}"
    text="$head\"$body\"$tail"
  done
  printf '%s' "$text"
}

# Forget media keys that are not listed in $@.
drop_new_keys() {
  local k old keep
  for k in "${!MEDIA_SVG[@]}"; do
    keep=0
    for old in "$@"; do [[ "$old" != "$k" ]] || { keep=1; break; }; done
    (( keep )) && continue
    unset 'MEDIA_W[$k]' 'MEDIA_H[$k]' 'MEDIA_SVG[$k]' 'MEDIA_TAG[$k]' 'MEDIA_LAYER[$k]' 'MEDIA_KIND[$k]' \
      'MEDIA_FRAMES_DIR[$k]' 'MEDIA_FRAME_COUNT[$k]' 'MEDIA_FPS[$k]' 'MEDIA_SOURCE[$k]' 'MEDIA_DURATION[$k]' \
      'MEDIA_REPEAT_COUNT[$k]' 'MEDIA_REPEAT_DURATION[$k]' 'MEDIA_AUDIO[$k]' 'MEDIA_REPLACE[$k]' \
      'MEDIA_DEFERRED[$k]' 'MEDIA_DEFERRED_W[$k]' 'MEDIA_DEFERRED_H[$k]'
  done
}

# setframecount MEDIA_KEY COUNT: repeat the frames from the start, or cut them off.
cmd_setframecount() {
  local key="${1:?setframecount requires MEDIA_KEY}" want="${2:?setframecount requires COUNT}"
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  require_number COUNT "$want"; want="$EXPR_VALUE"
  [[ "$want" =~ ^[1-9][0-9]{0,4}$ ]] || { echo "Error: COUNT must be a whole number from 1 to 99999 (got '$want')." >&2; exit 1; }
  case "${MEDIA_KIND[$key]}" in
    audio) echo "Error: setframecount does not work on audio." >&2; exit 1 ;;
    image)
      local still="${MEDIA_LAYER[$key]}"
      MEDIA_KIND["$key"]=gif; MEDIA_FPS["$key"]=25; MEDIA_FRAME_COUNT["$key"]=1
      MEDIA_FRAMES_DIR["$key"]="$(mktemp -d "$TMP_DIR/${key}_frames.XXXXXX")"
      fast_copy "$still" "${MEDIA_FRAMES_DIR[$key]}/frame_000001.png" ;;
    *) bake_timeline "$key" ;;
  esac
  local old="${MEDIA_FRAMES_DIR[$key]}" count="${MEDIA_FRAME_COUNT[$key]}" new i
  new="$(mktemp -d "$TMP_DIR/${key}_frames.XXXXXX")"
  for (( i = 0; i < want; i++ )); do
    fast_copy "$(printf '%s/frame_%06d.png' "$old" $((i % count + 1)))" "$(printf '%s/frame_%06d.png' "$new" $((i + 1)))"
  done
  set_frames "$key" "$new" "$want"
  MEDIA_DURATION["$key"]="$(LC_ALL=C awk -v n="$want" -v f="${MEDIA_FPS[$key]}" 'BEGIN { printf "%.6f", n / f }')"
  local input="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}"
  if [[ -n "$input" ]] && has_audio "$input"; then
    local out="$TMP_DIR/${key}_count_${RANDOM}${RANDOM}.wav"
    ffmpeg -nostdin -hide_banner -loglevel error -y -stream_loop -1 -i "$input" -map 0:a:0 \
      -t "${MEDIA_DURATION[$key]}" -c:a pcm_s16le "$out"
    MEDIA_AUDIO["$key"]="$out"
  fi
}

# foreachframe KEY START END CODE
cmd_foreachframe() {
  split_head "$1" 4
  (( ${#HEAD[@]} == 4 )) && [[ -n "$TAIL" ]] || { echo "Error: use foreachframe MEDIA_KEY START END CODE" >&2; exit 1; }
  local key="${HEAD[1]}" start end code
  [[ -n "${MEDIA_SVG[$key]+x}" ]] || { echo "Error: unknown MEDIA_KEY '$key'" >&2; exit 1; }
  [[ -z "${BLOCKED[$key]+x}" ]] || { echo "Error: '$key' cannot be used inside its own loop; use '${key}x'." >&2; exit 1; }
  [[ "${MEDIA_KIND[$key]}" != audio ]] || { echo "Error: foreachframe does not work on audio." >&2; exit 1; }
  require_number START "${HEAD[2]}"; start="$EXPR_VALUE"
  require_number END "${HEAD[3]}"; end="$EXPR_VALUE"
  decode_code "$TAIL"; code="$CODE"

  local animated=0 count=1 fps=25
  if [[ "${MEDIA_KIND[$key]}" != image ]]; then
    bake_timeline "$key"; animated=1
    count="${MEDIA_FRAME_COUNT[$key]}"; fps="${MEDIA_FPS[$key]}"
  fi
  [[ "$start" =~ ^[0-9]+$ && "$end" =~ ^[0-9]+$ ]] || { echo "Error: START and END must be whole numbers, 0 or more." >&2; exit 1; }
  (( end <= count )) || end=$count

  local x="${key}x" i frame w="${MEDIA_W[$key]}" h="${MEDIA_H[$key]}" new_w="" new_h="" changed=0
  local outer_idx="$LOOP_IDX" outer_time="$LOOP_TIME"
  local -a before=("${!MEDIA_SVG[@]}")
  local IMAGES_DIR; IMAGES_DIR="$(mktemp -d "$TMP_DIR/loop.XXXXXX")"
  BLOCKED["$key"]=1; LOOP_DEPTH=$((LOOP_DEPTH + 1))
  for (( i = start; i < end; i++ )); do
    if (( animated )); then printf -v frame '%s/frame_%06d.png' "${MEDIA_FRAMES_DIR[$key]}" $((i + 1))
    else frame="${MEDIA_LAYER[$key]}"; fi
    drop_new_keys "${before[@]}"
    MEDIA_KIND["$x"]=image; MEDIA_W["$x"]="$w"; MEDIA_H["$x"]="$h"
    MEDIA_LAYER["$x"]="$IMAGES_DIR/current.png"; fast_copy "$frame" "${MEDIA_LAYER[$x]}"
    unset 'MEDIA_TAG[$x]'; sync_svg_from_layer "$x"
    LOOP_IDX="$i"
    LOOP_TIME="$(LC_ALL=C awk -v n="$i" -v f="$fps" 'BEGIN { printf "%.6f", n / f }')"
    run_code "$code"
    [[ "${MEDIA_KIND[$x]}" == image ]] || { echo "Error: code in foreachframe must leave '$x' a single still image." >&2; exit 1; }
    if [[ -z "$new_w" ]]; then new_w="${MEDIA_W[$x]}"; new_h="${MEDIA_H[$x]}"
    elif [[ "$new_w $new_h" != "${MEDIA_W[$x]} ${MEDIA_H[$x]}" ]]; then
      echo "Error: foreachframe left frames with different sizes." >&2; exit 1
    fi
    if (( animated )); then fast_copy "${MEDIA_LAYER[$x]}" "$frame"
    else frame="$TMP_DIR/${key}_each_${RANDOM}${RANDOM}.png"; fast_copy "${MEDIA_LAYER[$x]}" "$frame"; MEDIA_LAYER["$key"]="$frame"; fi
    changed=$((changed + 1))
  done
  drop_new_keys "${before[@]}"
  unset 'BLOCKED[$key]'; LOOP_DEPTH=$((LOOP_DEPTH - 1)); LOOP_IDX="$outer_idx"; LOOP_TIME="$outer_time"
  (( changed )) || return 0
  if [[ "$new_w $new_h" != "$w $h" ]]; then
    (( changed == count )) || { echo "Error: resizing needs the loop to cover every frame." >&2; exit 1; }
    MEDIA_W["$key"]="$new_w"; MEDIA_H["$key"]="$new_h"
  fi
  if (( animated )); then set_frames "$key" "${MEDIA_FRAMES_DIR[$key]}" "$count"; else sync_svg_from_layer "$key"; fi
}

# dobetween KEY START END CODE (seconds)
cmd_dobetween() {
  split_head "$1" 4
  (( ${#HEAD[@]} == 4 )) && [[ -n "$TAIL" ]] || { echo "Error: use dobetween MEDIA_KEY START END CODE" >&2; exit 1; }
  local key="${HEAD[1]}" start end code
  require_timeline dobetween "$key"
  [[ -z "${BLOCKED[$key]+x}" ]] || { echo "Error: '$key' cannot be used inside its own loop; use '${key}x'." >&2; exit 1; }
  require_number START "${HEAD[2]}"; start="$EXPR_VALUE"
  require_number END "${HEAD[3]}"; end="$EXPR_VALUE"
  decode_code "$TAIL"; code="$CODE"
  bake_timeline "$key"

  local kind="${MEDIA_KIND[$key]}" input="${MEDIA_AUDIO[$key]:-${MEDIA_SOURCE[$key]:-}}" total a b count=0 fps=0
  if [[ "$kind" == audio ]]; then
    total="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$input")"
  else
    count="${MEDIA_FRAME_COUNT[$key]}"; fps="${MEDIA_FPS[$key]}"
    total="$(LC_ALL=C awk -v n="$count" -v f="$fps" 'BEGIN { printf "%.9f", n / f }')"
  fi
  # Clamp to the media and, for pictures, snap to whole frames.
  read -r a b start end <<< "$(LC_ALL=C awk -v s="$start" -v e="$end" -v t="$total" -v f="$fps" 'BEGIN {
    if (s < 0) s = 0; if (s > t) s = t; if (e > t) e = t; if (e < s) e = s
    a = b = 0; if (f > 0) { a = int(s * f + 0.5); b = int(e * f + 0.5); s = a / f; e = b / f }
    printf "%d %d %.9f %.9f", a, b, s, e }')"
  LC_ALL=C awk -v s="$start" -v e="$end" 'BEGIN { exit !(e > s) }' || return 0

  local work x="${key}x" i n
  work="$(mktemp -d "$TMP_DIR/between.XXXXXX")"
  local -a before=("${!MEDIA_SVG[@]}")
  local IMAGES_DIR="$work"

  local rate=44100 channels=2
  if [[ -n "$input" ]] && has_audio "$input"; then
    IFS=, read -r rate channels <<< "$(ffprobe -v error -select_streams a:0 -show_entries stream=sample_rate,channels -of csv=p=0 "$input")"
  fi
  cut_audio() {   # IN OUT FROM LENGTH: exactly LENGTH seconds, silent where IN has nothing
    local samples filter
    samples="$(LC_ALL=C awk -v l="$4" -v r="$rate" 'BEGIN { printf "%d", l * r + 0.5 }')"
    local -a source=(-f lavfi -i "anullsrc=r=$rate")
    filter="atrim=end_sample=$samples"
    if [[ -n "$1" ]] && has_audio "$1"; then
      source=(-i "$1")
      filter="aresample=$rate,atrim=start=$3,asetpts=PTS-STARTPTS,apad,$filter"
    fi
    ffmpeg -nostdin -hide_banner -loglevel error -y "${source[@]}" -map 0:a:0 -af "$filter" -ac "$channels" -c:a pcm_s16le "$2"
  }
  local length; length="$(LC_ALL=C awk -v s="$start" -v e="$end" 'BEGIN { printf "%.9f", e - s }')"

  # The slice becomes KEYx.
  MEDIA_KIND["$x"]="$kind"; MEDIA_W["$x"]="${MEDIA_W[$key]}"; MEDIA_H["$x"]="${MEDIA_H[$key]}"; MEDIA_SVG["$x"]=""
  unset 'MEDIA_AUDIO[$x]' 'MEDIA_REPLACE[$x]' 'MEDIA_REPEAT_COUNT[$x]' 'MEDIA_REPEAT_DURATION[$x]' 'MEDIA_SOURCE[$x]' 'MEDIA_TAG[$x]'
  if [[ -n "$input" ]] && has_audio "$input"; then
    cut_audio "$input" "$work/slice.wav" "$start" "$length"
    MEDIA_AUDIO["$x"]="$work/slice.wav"; MEDIA_SOURCE["$x"]="$work/slice.wav"
  fi
  if [[ "$kind" != audio ]]; then
    mkdir "$work/slice"
    for (( i = a; i < b; i++ )); do
      fast_copy "$(printf '%s/frame_%06d.png' "${MEDIA_FRAMES_DIR[$key]}" $((i + 1)))" "$(printf '%s/frame_%06d.png' "$work/slice" $((i - a + 1)))"
    done
    MEDIA_FPS["$x"]="$fps"; MEDIA_DURATION["$x"]="$length"
    set_frames "$x" "$work/slice" $((b - a))
  fi

  BLOCKED["$key"]=1; LOOP_DEPTH=$((LOOP_DEPTH + 1))
  run_code "$code"
  unset 'BLOCKED[$key]'; LOOP_DEPTH=$((LOOP_DEPTH - 1))

  [[ "${MEDIA_KIND[$x]}" == "$kind" || ( "$kind" != audio && ( "${MEDIA_KIND[$x]}" == gif || "${MEDIA_KIND[$x]}" == video ) ) ]] || {
    echo "Error: code in dobetween changed '$x' into a different type of media." >&2; exit 1; }
  bake_timeline "$x"
  local new_audio="${MEDIA_AUDIO[$x]:-}" middle="$length"

  # Stitch: before + KEYx + after.
  if [[ "$kind" != audio ]]; then
    [[ "${MEDIA_W[$x]} ${MEDIA_H[$x]}" == "${MEDIA_W[$key]} ${MEDIA_H[$key]}" ]] || {
      echo "Error: code in dobetween must keep '$x' the same size." >&2; exit 1; }
    mkdir "$work/joined"; n=0
    add_frames() {   # DIR FIRST LAST
      local j
      for (( j = $2; j <= $3; j++ )); do
        n=$((n + 1)); fast_copy "$(printf '%s/frame_%06d.png' "$1" "$j")" "$(printf '%s/frame_%06d.png' "$work/joined" "$n")"
      done
    }
    add_frames "${MEDIA_FRAMES_DIR[$key]}" 1 "$a"
    add_frames "${MEDIA_FRAMES_DIR[$x]}" 1 "${MEDIA_FRAME_COUNT[$x]}"
    add_frames "${MEDIA_FRAMES_DIR[$key]}" $((b + 1)) "$count"
    middle="$(LC_ALL=C awk -v c="${MEDIA_FRAME_COUNT[$x]}" -v f="$fps" 'BEGIN { printf "%.9f", c / f }')"
  elif [[ -n "$new_audio" ]]; then
    middle="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$new_audio")"
  fi

  if { [[ -n "$input" ]] && has_audio "$input"; } || [[ -n "$new_audio" ]]; then
    local after; after="$(LC_ALL=C awk -v t="$total" -v e="$end" 'BEGIN { printf "%.9f", t - e }')"
    : > "$work/list.txt"
    if LC_ALL=C awk -v l="$start" 'BEGIN { exit !(l > 0.00001) }'; then
      cut_audio "$input" "$work/head.wav" 0 "$start"; echo "file 'head.wav'" >> "$work/list.txt"; fi
    cut_audio "$new_audio" "$work/middle.wav" 0 "$middle"; echo "file 'middle.wav'" >> "$work/list.txt"
    if LC_ALL=C awk -v l="$after" 'BEGIN { exit !(l > 0.00001) }'; then
      cut_audio "$input" "$work/tail.wav" "$end" "$after"; echo "file 'tail.wav'" >> "$work/list.txt"; fi
    ffmpeg -nostdin -hide_banner -loglevel error -y -f concat -safe 0 -i "$work/list.txt" -c:a pcm_s16le "$work/audio.wav"
    MEDIA_AUDIO["$key"]="$work/audio.wav"
    [[ "$kind" != audio ]] || MEDIA_SOURCE["$key"]="$work/audio.wav"
  fi
  if [[ "$kind" != audio ]]; then
    MEDIA_DURATION["$key"]="$(LC_ALL=C awk -v c="$n" -v f="$fps" 'BEGIN { printf "%.6f", c / f }')"
    set_frames "$key" "$work/joined" "$n"
  fi
  drop_new_keys "${before[@]}"
}

# if LEFT OPERATOR RIGHT CODE
cmd_if() {
  split_head "$1" 4
  (( ${#HEAD[@]} == 4 )) && [[ -n "$TAIL" ]] || { echo "Error: use if LEFT OPERATOR RIGHT CODE" >&2; exit 1; }
  local op="${HEAD[2]}" left right
  case "$op" in '=='|'!='|'<'|'>'|'<='|'>=') ;; *) echo "Error: unknown operator '$op' (use == != < > <= >=)." >&2; exit 1 ;; esac
  require_number LEFT "${HEAD[1]}"; left="$EXPR_VALUE"
  require_number RIGHT "${HEAD[3]}"; right="$EXPR_VALUE"
  LC_ALL=C awk -v a="$left" -v b="$right" "BEGIN { exit !(a + 0 $op b + 0) }" || return 0
  decode_code "$TAIL"
  run_code "$CODE"
}

# function NAME CODE
cmd_function() {
  split_head "$1" 2
  (( ${#HEAD[@]} == 2 )) && [[ -n "$TAIL" && "${HEAD[1]}" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "Error: use function NAME CODE" >&2; exit 1; }
  decode_code "$TAIL"
  FUNCTIONS["${HEAD[1]}"]="$CODE"
}

# call NAME ARGUMENTS: $1, $2... in the saved code are replaced by the arguments.
cmd_call() {
  tokenize_command_line "$1"
  local name="${PARSED_ARGS[1]:-}"
  [[ -n "$name" && -n "${FUNCTIONS[$name]+x}" ]] || { echo "Error: unknown function '$name'" >&2; exit 1; }
  local -a args=("${PARSED_ARGS[@]:2}")
  local rest="${FUNCTIONS[$name]}" code="" number value
  # One pass, so a "$1" inside an argument is left alone; a lone $ (a media key) is untouched.
  while [[ "$rest" =~ \$([1-9][0-9]*) ]]; do
    number="${BASH_REMATCH[1]}"
    (( number <= ${#args[@]} )) || { echo "Error: function '$name' needs argument \$$number." >&2; exit 1; }
    value="${args[number-1]}"
    [[ -n "$value" && "$value" != *[[:space:]]* ]] || value="\"$value\""
    code+="${rest%%"\$$number"*}$value"
    rest="${rest#*"\$$number"}"
  done
  code+="$rest"
  (( CALL_DEPTH < 30 )) || { echo "Error: functions are calling each other too deeply." >&2; exit 1; }
  CALL_DEPTH=$((CALL_DEPTH + 1))
  run_code "$code"
  CALL_DEPTH=$((CALL_DEPTH - 1))
}

# ---------- Script Runner ----------

tokenize_command_line() {
  local line="$1" token="" quote="" ch next
  local i=0 started=0
  PARSED_ARGS=()
  while (( i < ${#line} )); do
    ch="${line:i:1}"
    if [[ -n "$quote" ]]; then
      if [[ "$ch" == "\\" ]] && (( i + 1 < ${#line} )); then
        next="${line:i+1:1}"
        case "$next" in
          n) token+="\\n" ;;
          t) token+="\\t" ;;
          *) token+="$next" ;;
        esac
        ((i+=2)); started=1; continue
      elif [[ "$ch" == "$quote" ]]; then
        quote=""
      else
        token+="$ch"
      fi
      started=1
    else
      case "$ch" in
        '"'|"'") quote="$ch"; started=1 ;;
        ' '|$'\t')
          if (( started )); then PARSED_ARGS+=("$token"); token=""; started=0; fi
          ;;
        \\)
          if (( i + 1 < ${#line} )); then
            next="${line:i+1:1}"
            token+="$next"; ((i+=1)); started=1
          else token+="$ch"; started=1; fi
          ;;
        *) token+="$ch"; started=1 ;;
      esac
    fi
    ((i+=1))
  done
  [[ -z "$quote" ]] || { echo "Error: unmatched quote in command line" >&2; return 2; }
  if (( started )); then PARSED_ARGS+=("$token"); fi
}

decode_script_escapes() {
  local src="$1" out="" quote="" ch next i=0
  while (( i < ${#src} )); do
    ch="${src:i:1}"
    if [[ -n "$quote" ]]; then
      if [[ "$ch" == "\\" ]] && (( i + 1 < ${#src} )); then
        next="${src:i+1:1}"
        out+="\\$next"; ((i+=2)); continue
      elif [[ "$ch" == "$quote" ]]; then quote=""; fi
      out+="$ch"
    else
      case "$ch" in
        '"'|"'") quote="$ch"; out+="$ch" ;;
        \\)
          if (( i + 1 < ${#src} )); then
            next="${src:i+1:1}"
            case "$next" in
              n) out+=$'\n' ;;
              t) out+=$'\t' ;;
              \\) out+='\\' ;;
              *) out+="\\$next" ;;
            esac
            ((i+=1))
          else out+="$ch"; fi
          ;;
        *) out+="$ch" ;;
      esac
    fi
    ((i+=1))
  done
  printf '%s' "$out"
}

run_line() {
  local line="${1%$'\r'}"
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [[ -z "$line" || "$line" == \#* ]] && return 0
  # Commands that carry code keep the rest of their line raw.
  local first="${line%%[[:space:]]*}"
  case "${first,,}" in
    foreachframe) flush_all_deferred; cmd_foreachframe "$line"; return 0 ;;
    dobetween)    flush_all_deferred; cmd_dobetween "$line"; return 0 ;;
    reexport)     flush_all_deferred; cmd_reexport "$line"; return 0 ;;
    if)           cmd_if "$line"; return 0 ;;
    function)     cmd_function "$line"; return 0 ;;
    call)         cmd_call "$line"; return 0 ;;
  esac
  tokenize_command_line "$line"
  [[ ${#PARSED_ARGS[@]} -gt 0 ]] || return 0
  flush_deferred_for_command "${PARSED_ARGS[0],,}" "${PARSED_ARGS[@]:1}"
  if (( LOOP_DEPTH )); then
    [[ "${first,,}" != render ]] || { echo "Error: you cannot render from inside a loop." >&2; exit 1; }
    local used
    for used in "${PARSED_ARGS[@]:1:2}"; do
      [[ -z "$used" || -z "${BLOCKED[$used]+x}" ]] || {
        echo "Error: '$used' cannot be used inside its own loop; use '${used}x'." >&2; exit 1; }
    done
  fi
  [[ "${first,,}" == setframecount ]] || expand_arguments "${first,,}"
  local cmd="${PARSED_ARGS[0],,}"
  local -a rest=("${PARSED_ARGS[@]:1}")
  unpack_vegrender "$cmd" "${rest[@]}"
  # Picture commands cannot work on audio-only media.
  case "$cmd" in
    load|loadveg|vegrender|copy|clone|reverse|seesaw|audiopitch|audiodestroy|multipitch|convert|audioputreplace|audioputmix|audioputconcat|concat|concatmultiple|repeat|repeatduration|render|create) ;;
    *)
      local arg
      for arg in "${rest[@]:0:2}"; do
        if [[ "$arg" =~ ^[A-Za-z0-9_-]+$ && "${MEDIA_KIND[$arg]:-}" == audio ]]; then
          echo "Error: '$cmd' does not work on audio media '$arg'." >&2; exit 1
        fi
      done ;;
  esac
  case "$cmd" in
    audioputreplace) cmd_audioputreplace "${rest[@]}" ;;
    audioputmix)     cmd_audioputmix "${rest[@]}" ;;
    audioputconcat)  cmd_audioputconcat "${rest[@]}" ;;
    concat)          cmd_concat "${rest[@]}" ;;
    concatmultiple)  cmd_concatmultiple "${rest[@]}" ;;
    reverse)     cmd_reverse "${rest[@]}" ;;
    seesaw)      cmd_seesaw "${rest[@]}" ;;
    wiggle)      cmd_wiggle "${rest[@]}" ;;
    audiopitch)  cmd_audiopitch "${rest[@]}" ;;
    audiodestroy) cmd_audiodestroy "${rest[@]}" ;;
    multipitch)  cmd_multipitch "${rest[@]}" ;;
    load)        cmd_load "${rest[@]}" ;;
    loadveg)     cmd_loadveg "${rest[@]}" ;;
    vegrender)   cmd_vegrender "${rest[@]}" ;;
    create)      cmd_create "${rest[@]}" ;;
    overlay)     cmd_overlay "${rest[@]}" ;;
    copy|clone)  cmd_copy "${rest[@]}" ;;
    get)         cmd_get "${rest[@]}" ;;
    explode)     cmd_explode "${rest[@]}" ;;
    implode)     cmd_implode "${rest[@]}" ;;
    magik|magick) cmd_magik "${rest[@]}" ;;
    magikanimated) cmd_magikanimated "${rest[@]}" ;;
    swirl)       cmd_swirl "${rest[@]}" ;;
    rain)        cmd_rain "${rest[@]}" ;;
    derain)      cmd_derain "${rest[@]}" ;;
    hueshifthsv) cmd_hueshifthsv "${rest[@]}" ;;
    hueshifthsvffmpeg) cmd_hueshifthsvffmpeg "${rest[@]}" ;;
    hueshiftccs) cmd_hueshiftccs "${rest[@]}" ;;
    hueshiftyiq) cmd_hueshiftyiq "${rest[@]}" ;;
    lightrays)   cmd_lightrays "${rest[@]}" ;;
    phosimp)     cmd_phosimp "${rest[@]}" ;;
    vegaswave) cmd_vegaswave "${rest[@]}" ;;
    wave) cmd_wave "${rest[@]}" ;;
    waves) cmd_waves "${rest[@]}" ;;
    gradientmap) cmd_gradientmap "${rest[@]}" ;;
    pinchpunch) cmd_pinchpunch "${rest[@]}" ;;
    invert)      cmd_invert "${rest[@]}" ;;
    tvsimulator) cmd_tvsimulator "${rest[@]}" ;;
    convert)     cmd_convert "${rest[@]}" ;;
    setframecount) cmd_setframecount "${rest[@]}" ;;
    swaprgba)    cmd_swaprgba "${rest[@]}" ;;
    flop)        cmd_flop "${rest[@]}" ;;
    flip)        cmd_flip "${rest[@]}" ;;
    cropcircle)  cmd_cropcircle "${rest[@]}" ;;
    haah|mirrorleft)     cmd_mirror left "${rest[@]}" ;;
    waaw|mirrorright)    cmd_mirror right "${rest[@]}" ;;
    woow|mirrortop)      cmd_mirror top "${rest[@]}" ;;
    hooh|mirrorbottom)   cmd_mirror bottom "${rest[@]}" ;;
    text)        cmd_text "${rest[@]}" ;;
    asciitext)   cmd_asciitext "${rest[@]}" ;;
    repeat)      cmd_repeat "${rest[@]}" ;;
    repeatduration) cmd_repeatduration "${rest[@]}" ;;
    render)      cmd_render "${rest[@]}" ;;
    *)           echo "Error: unknown command '$cmd'" >&2; exit 1 ;;
  esac
}

# If a loaded video is immediately trimmed by the next top-level command
# (reexport or setframecount), only extract the frames that command can keep.
collect_load_hints() {
  local text="$1" line pending="" cmd key limit seen first arg val mime
  local -A load_count=()
  local -A stream_state=()
  local allow_stream=1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    first="${line%%[[:space:]]*}"
    case "${first,,}" in
      foreachframe|dobetween|reexport|if|function|call)
        allow_stream=0 ;;
    esac
    tokenize_command_line "$line" || { pending=""; allow_stream=0; continue; }
    (( ${#PARSED_ARGS[@]} > 0 )) || continue
    cmd="${PARSED_ARGS[0],,}"
    if [[ "$cmd" == load ]]; then
      pending="${PARSED_ARGS[2]:-}"
      if [[ -n "$pending" ]]; then
        load_count["$pending"]=$(( ${load_count["$pending"]:-0} + 1 ))
        if (( ${load_count["$pending"]} == 1 )); then
          stream_state["$pending"]="loaded"
        else
          stream_state["$pending"]="invalid"
        fi
      fi
      continue
    fi
    key="${PARSED_ARGS[1]:-}"
    # Effects that run in the streaming pipeline. lightrays, pinchpunch and invert
    # always queue work ("queued"); hueshiftccs may be a no-op, so it keeps the state.
    if [[ "$cmd" =~ ^(lightrays|pinchpunch|invert|hueshiftccs)$ && -n "$key" && -n "${stream_state["$key"]+x}" ]]; then
      if [[ "${stream_state["$key"]}" != loaded && "${stream_state["$key"]}" != queued ]]; then
        stream_state["$key"]="invalid"
      elif [[ "$cmd" != hueshiftccs ]]; then
        stream_state["$key"]="queued"
      fi
    elif [[ "$cmd" == multipitch && -n "$key" && -n "${stream_state["$key"]+x}" ]]; then
      : # audio only, so the picture can still be streamed
    elif [[ "$cmd" == render && -n "$key" && -n "${stream_state["$key"]+x}" ]]; then
      mime="${PARSED_ARGS[2]:-}"
      mime="${mime,,}"
      if [[ "${stream_state["$key"]}" == queued && ${#PARSED_ARGS[@]} -le 3 ]] &&
         [[ -z "$mime" || "$mime" == video/mp4 || "$mime" == mp4 || "$mime" == video || "$mime" == video/webm || "$mime" == webm ]]; then
        stream_state["$key"]="ready"
      else
        stream_state["$key"]="invalid"
      fi
    else
      for seen in "${!stream_state[@]}"; do
        [[ "${stream_state["$seen"]}" == invalid ]] && continue
        for arg in "${PARSED_ARGS[@]:1}"; do
          val="$arg"
          [[ "$arg" == *=* ]] && val="${arg#*=}"
          if [[ "$arg" == "$seen" || "$val" == "$seen" ]]; then
            stream_state["$seen"]="invalid"
            break
          fi
        done
      done
    fi
    [[ -n "$pending" ]] || continue
    if [[ "$key" == "$pending" ]]; then
      case "$cmd" in
        reexport)
          limit="${PARSED_ARGS[3]:-}"
          if [[ "$limit" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] && LC_ALL=C awk -v d="$limit" 'BEGIN { exit !(d > 0) }'; then
            LOAD_TRIM_SECONDS["$pending"]="$limit"
          fi ;;
        setframecount)
          limit="${PARSED_ARGS[2]:-}"
          if [[ "$limit" =~ ^[1-9][0-9]{0,4}$ ]]; then
            LOAD_TRIM_FRAMES["$pending"]="$limit"
          fi ;;
      esac
    fi
    pending=""
  done <<< "$text"
  for seen in "${!load_count[@]}"; do
    if (( ${load_count["$seen"]:-0} > 1 )); then
      unset 'LOAD_TRIM_SECONDS[$seen]' 'LOAD_TRIM_FRAMES[$seen]'
    fi
  done
  if (( allow_stream )); then
    for seen in "${!stream_state[@]}"; do
      if [[ "${stream_state["$seen"]}" == ready && ${load_count["$seen"]:-0} -eq 1 ]]; then
        LOAD_STREAM_VIDEO["$seen"]=1
      fi
    done
  fi
}

main() {
  local input="${1:?Usage: mediascript.sh <commands-string-or-file.txt>}"
  local script_text=""
  if [[ -f "$input" ]]; then script_text="$(<"$input")"
  else script_text="$(decode_script_escapes "$input")"; fi
  # Allow a script pasted with its TagScript wrapper, {mediascript:...}.
  script_text="${script_text#"${script_text%%[![:space:]]*}"}"
  script_text="${script_text%"${script_text##*[![:space:]]}"}"
  if [[ "$script_text" == "{mediascript:"*"}" ]]; then script_text="${script_text:13:${#script_text}-14}"; fi
  script_text="$(expand_jsonify "$script_text")"
  collect_load_hints "$script_text"
  while IFS= read -r line || [[ -n "$line" ]]; do run_line "$line"; done <<< "$script_text"
}

main "$@"