#!/usr/bin/env bash
#
# deliver.sh — VFX / festival delivery pipeline (ffmpeg)
# ---------------------------------------------------------------------------
# Bere tvuj krasny render a vyplivne hotove deliverables.
#
# Co to dela:
#   1. PROBE     · precte rozliseni, fps, kodek, pixel format, audio kanaly
#   2. FRAME RATE· zkontroluje fps a varuje kdyz je to nesmysl (6 fps, 1000 fps...)
#   3. AUDIO QC  · zmeri kazdy kanal zvlast, najde mrtvy/tichy kanal z nahravani
#                  a opravi ho (vezme zivy kanal a udela dual-mono)
#   4. LOUDNESS  · dvoupruchodovy EBU R128 loudnorm, presne na cil
#   5. ENCODE    · master (ProRes), festival (ProRes, -23 LUFS), online (H.264, -14 LUFS)
#   6. REPORT    · vedle souboru polozi QC log s cim presne se stalo
#
# Pouziti:
#   ./deliver.sh muj_film.mov
#   ./deliver.sh --prores 4444 --only master,festival film.mov
#   ./deliver.sh --conform-fps 24 --online-codec h265 film.mov
#
# Vsechny prepinace: ./deliver.sh --help
# ---------------------------------------------------------------------------
set -euo pipefail

# ------------------------------- defaults ----------------------------------
ENCODER="hw"                # hw (VideoToolbox, Apple Media Engine) | sw (prores_ks/libx264)
PRORES_PROFILE="422hq"      # 422 | 422hq | 4444   (master + festival kvalita)
DO="master,festival,online" # ktere verze vyrobit
OUTDIR=""                   # default: ./delivery vedle vstupu
ONLINE_CODEC="h264"         # h264 | h265
ONLINE_LUFS="-14"           # YouTube / Vimeo / streaming standard
FESTIVAL_LUFS="-23"         # EBU R128 broadcast/festival standard
TRUE_PEAK="-1.0"            # dBTP strop pro oba
LRA="11"                    # loudness range cil
CONFORM_FPS=""              # napr. 24 -> pretahne na 24 fps (jinak zachova original)
DEAD_DB="-50"               # kanal pod touhle RMS urovni = podezreni na mrtvy
DEAD_GAP="25"               # ...a musi byt aspon o tolik dB tissi nez druhy kanal
FORCE_MONO=0                # vynutit mono i kdyz oba kanaly zijou
NOFIX=0                     # --keep-stereo: nikdy nesahat na kanaly
ASSUME_YES=0
DRYRUN=0

# ------------------------------- pretty ------------------------------------
if [ -t 1 ]; then
  B=$'\033[1m'; DIM=$'\033[2m'; R=$'\033[0m'
  RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; BLU=$'\033[36m'
else B=""; DIM=""; R=""; RED=""; GRN=""; YEL=""; BLU=""; fi

LOG=""   # nastaveno pozdeji; tee do reportu
say()  { printf '%s\n' "$*"; [ -n "$LOG" ] && printf '%s\n' "$*" >>"$LOG" || true; }
head() { say "";  say "${B}${BLU}== $* ==${R}"; }
ok()   { say "${GRN}  ok${R}  $*"; }
warn() { say "${YEL} warn${R} $*"; }
info() { say "${DIM}      $*${R}"; }
die()  { printf '%s%s%s\n' "$RED" "error: $*" "$R" >&2; exit 1; }

usage() {
  sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF

Prepinace:
  --hw / --sw               HW VideoToolbox (default) nebo SW (prores_ks/libx264)
  --prores 422|422hq|4444   profil pro master a festival (default: $PRORES_PROFILE)
  --only LIST               carkou oddeleny vyber: master,festival,online
  --online-codec h264|h265  kodek online verze (default: $ONLINE_CODEC)
  --online-lufs N           cilova hlasitost online (default: $ONLINE_LUFS LUFS)
  --festival-lufs N         cilova hlasitost festival (default: $FESTIVAL_LUFS LUFS)
  --true-peak N             dBTP strop (default: $TRUE_PEAK)
  --conform-fps N           pretahnout na N fps (default: zachovat original)
  --mono                    vynutit mono mix i kdyz jsou oba kanaly v poradku
  --keep-stereo             nesahat na audio kanaly (vypne opravu mrtveho kanalu)
  --dead-db N               prah mrtveho kanalu v dB RMS (default: $DEAD_DB)
  -o, --out DIR             vystupni slozka (default: ./delivery)
  -y, --yes                 nedotazovat se
  -n, --dry-run             jen ukaz co by se delo, nic neenkoduj
  -h, --help                tahle napoveda
EOF
}

# ------------------------------- args --------------------------------------
INPUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --hw)            ENCODER="hw"; shift;;
    --sw)            ENCODER="sw"; shift;;
    --prores)        PRORES_PROFILE="$2"; shift 2;;
    --only)          DO="$2"; shift 2;;
    --online-codec)  ONLINE_CODEC="$2"; shift 2;;
    --online-lufs)   ONLINE_LUFS="$2"; shift 2;;
    --festival-lufs) FESTIVAL_LUFS="$2"; shift 2;;
    --true-peak)     TRUE_PEAK="$2"; shift 2;;
    --conform-fps)   CONFORM_FPS="$2"; shift 2;;
    --mono)          FORCE_MONO=1; shift;;
    --keep-stereo)   NOFIX=1; shift;;
    --dead-db)       DEAD_DB="$2"; shift 2;;
    -o|--out)        OUTDIR="$2"; shift 2;;
    -y|--yes)        ASSUME_YES=1; shift;;
    -n|--dry-run)    DRYRUN=1; shift;;
    -h|--help)       usage; exit 0;;
    -*)              die "neznamy prepinac: $1";;
    *)               INPUT="$1"; shift;;
  esac
done

[ -n "$INPUT" ] || { usage; exit 1; }
[ -f "$INPUT" ] || die "soubor neexistuje: $INPUT"
command -v ffmpeg  >/dev/null || die "ffmpeg neni v PATH"
command -v ffprobe >/dev/null || die "ffprobe neni v PATH"
command -v jq      >/dev/null || die "jq neni v PATH (brew install jq)"

case "$PRORES_PROFILE" in 422|422hq|4444) ;; *) die "neplatny --prores: $PRORES_PROFILE";; esac
case "$ONLINE_CODEC" in h264|h265) ;; *) die "neplatny --online-codec: $ONLINE_CODEC";; esac

BASE="$(basename "${INPUT%.*}")"
SRCDIR="$(cd "$(dirname "$INPUT")" && pwd)"
[ -n "$OUTDIR" ] || OUTDIR="$SRCDIR/delivery"
mkdir -p "$OUTDIR"
LOG="$OUTDIR/${BASE}_QC.txt"
: >"$LOG"

say "${B}deliver.sh${R}  ${DIM}$(date '+%Y-%m-%d %H:%M:%S')${R}"
say "vstup:   $INPUT"
say "vystup:  $OUTDIR"
say "encoder: $([ "$ENCODER" = hw ] && echo 'HW · VideoToolbox (Apple Media Engine)' || echo 'SW · prores_ks / libx264')"

# ------------------------------- 1. PROBE ----------------------------------
head "1 · PROBE"
PROBE="$(ffprobe -v error -print_format json -show_streams -show_format "$INPUT")"

VIDX="$(jq -r '[.streams[]|select(.codec_type=="video")][0].index // empty' <<<"$PROBE")"
[ -n "$VIDX" ] || die "ve vstupu neni video stream"

vget() { jq -r "[.streams[]|select(.codec_type==\"video\")][0].$1 // empty" <<<"$PROBE"; }
WIDTH="$(vget width)"; HEIGHT="$(vget height)"
VCODEC="$(vget codec_name)"; PIXFMT="$(vget pix_fmt)"
RFR="$(vget r_frame_rate)"; DURSEC="$(jq -r '.format.duration // "0"' <<<"$PROBE")"

# fps jako desetinne cislo
FPS="$(python3 - "$RFR" <<'PY'
import sys
n,d=(sys.argv[1].split('/')+['1'])[:2]
try: print(round(float(n)/float(d),3))
except Exception: print(0)
PY
)"

# audio
ACOUNT="$(jq -r '[.streams[]|select(.codec_type=="audio")]|length' <<<"$PROBE")"
HAS_AUDIO=0; [ "$ACOUNT" -gt 0 ] && HAS_AUDIO=1
if [ "$HAS_AUDIO" -eq 1 ]; then
  ACODEC="$(jq -r '[.streams[]|select(.codec_type=="audio")][0].codec_name' <<<"$PROBE")"
  NCH="$(jq -r '[.streams[]|select(.codec_type=="audio")][0].channels' <<<"$PROBE")"
  ARATE="$(jq -r '[.streams[]|select(.codec_type=="audio")][0].sample_rate' <<<"$PROBE")"
else
  ACODEC="-"; NCH=0; ARATE="-"
fi

HASALPHA=0
case "$PIXFMT" in *a|*argb|*rgba|*abgr|*bgra|yuva*) HASALPHA=1;; esac

info "video    ${WIDTH}x${HEIGHT}  ${VCODEC}  ${PIXFMT}$([ $HASALPHA -eq 1 ] && echo '  (+alpha)')"
info "fps      ${FPS}   (${RFR})"
info "trvani   ${DURSEC}s"
if [ "$HAS_AUDIO" -eq 1 ]; then
  info "audio    ${ACODEC}  ${NCH}ch  ${ARATE} Hz"
else
  warn "audio    zadne audio ve vstupu"
fi

# ------------------------------- 2. FRAME RATE -----------------------------
head "2 · FRAME RATE"
fps_is_sane() {
  python3 - "$1" <<'PY'
import sys
f=float(sys.argv[1])
common=[23.976,24,25,29.97,30,47.952,48,50,59.94,60]
print("ok" if any(abs(f-c)<0.05 for c in common) else ("low" if f<23 else "odd"))
PY
}
case "$(fps_is_sane "$FPS")" in
  ok)  ok "fps ${FPS} je standardni";;
  low) warn "fps ${FPS} je PODEZRELE NIZKE — nahravani nebo export se nejspis posral";
       warn "kdyz to ma byt napr. 24p, oprav to: --conform-fps 24";;
  odd) warn "fps ${FPS} neni bezna festivalova hodnota (24/25/30/48/50/60)";
       warn "pokud je to zamer, ignoruj; jinak: --conform-fps 25";;
esac
if [ -n "$CONFORM_FPS" ]; then
  ok "konformuji vystup na ${CONFORM_FPS} fps"
fi

# ------------------------------- 3. AUDIO QC -------------------------------
head "3 · AUDIO QC"
AUDIO_FIX=""          # pan filtr pro opravu mrtveho kanalu (prazdny = nic)
AUDIO_FIX_DESC="beze zmeny"

if [ "$HAS_AUDIO" -eq 0 ]; then
  warn "preskakuji — zadne audio"
elif [ "$NOFIX" -eq 1 ]; then
  ok "--keep-stereo: audio se nechava beze zmeny"
else
  # per-kanal RMS pres astats; bereme prvnich NCH hodnot (pak nasleduje Overall)
  ASTATS="$(ffmpeg -hide_banner -nostats -i "$INPUT" \
            -map "0:a:0" -af "astats=metadata=1:measure_overall=none" \
            -f null - 2>&1 || true)"
  # vytahni cisla (vc. -inf) z radku "RMS level dB:"
  RMS_RAW="$(printf '%s\n' "$ASTATS" | grep -i "RMS level dB" \
             | grep -oE -- '-?[0-9]+\.[0-9]+|-?inf' | awk -v n="$NCH" 'NR<=n')"
  NFOUND="$(printf '%s\n' "$RMS_RAW" | grep -c . || true)"

  if [ "$NFOUND" -lt "$NCH" ]; then
    warn "nepodarilo se zmerit vsechny kanaly, beru audio jak je"
  else
    # vsechno rozhodnuti v jednom python passu: vypis, nejhlasitejsi kanal, mrtve kanaly
    # RMS hodnoty jdou jako argv (nelze pres stdin, ten zere program u `python3 -`)
    # shellcheck disable=SC2086
    VERDICT="$(python3 -c '
import sys
dead_db=float(sys.argv[1]); gap=float(sys.argv[2])
vals=[float("-999") if x=="-inf" else float(x) for x in sys.argv[3:]]
best=max(range(len(vals)), key=lambda i: vals[i])
dead=[i for i,v in enumerate(vals) if v<dead_db and (vals[best]-v)>=gap]
for i,v in enumerate(vals):
    print("CH %d: %s dB" % (i+1, "-inf" if v<=-999 else ("%.1f"%v)))
print("BEST %d" % best)
print("DEAD %s" % (",".join(str(i) for i in dead) if dead else "-"))
' "$DEAD_DB" "$DEAD_GAP" $RMS_RAW)"
    while IFS= read -r ln; do
      case "$ln" in
        "CH "*)  info "kanal ${ln#CH }";;
        "BEST "*) best_i="${ln#BEST }";;
        "DEAD "*) dead_csv="${ln#DEAD }";;
      esac
    done <<<"$VERDICT"

    if [ "${dead_csv:-}" != "-" ] && [ -n "${dead_csv:-}" ]; then
      old="$IFS"; IFS=','; for d in $dead_csv; do warn "kanal $((d+1)) vypada MRTVE"; done; IFS="$old"
      # vezmi zivy (nejhlasitejsi) kanal a poloz ho do obou L/R = dual mono
      AUDIO_FIX="pan=stereo|c0=c${best_i}|c1=c${best_i}"
      AUDIO_FIX_DESC="mrtvy kanal opraven · zivy kanal $((best_i+1)) -> dual mono (L=R)"
      ok "$AUDIO_FIX_DESC"
    elif [ "$FORCE_MONO" -eq 1 ]; then
      mix="$(seq -s'+' 0 $((NCH-1)) | sed -E 's/([0-9]+)/0.5*c\1/g')"
      AUDIO_FIX="pan=mono|c0=${mix},pan=stereo|c0=c0|c1=c0"
      AUDIO_FIX_DESC="vynuceny mono mix -> dual mono"
      ok "$AUDIO_FIX_DESC"
    else
      ok "oba kanaly zijou, audio v poradku"
    fi
  fi
fi

# ------------------------------- helpers: loudnorm -------------------------
# Vrati pres stdout pas-2 loudnorm filtr (dvoupruchodovy, presny).
# $1 = cilove LUFS
build_loudnorm() {
  local I="$1" pre="$2"
  local chain="${pre:+$pre,}"
  # pass 1 — zmer
  local j
  j="$(ffmpeg -hide_banner -nostats -i "$INPUT" -map 0:a:0 \
        -af "${chain}loudnorm=I=${I}:TP=${TRUE_PEAK}:LRA=${LRA}:print_format=json" \
        -f null - 2>&1 | awk '/^\{/{f=1} f{print} /^\}/{f=0}')"
  local mi mtp mlra mth moff
  mi="$(jq -r '.input_i' <<<"$j" 2>/dev/null || echo '')"
  mtp="$(jq -r '.input_tp' <<<"$j" 2>/dev/null || echo '')"
  mlra="$(jq -r '.input_lra' <<<"$j" 2>/dev/null || echo '')"
  mth="$(jq -r '.input_thresh' <<<"$j" 2>/dev/null || echo '')"
  moff="$(jq -r '.target_offset' <<<"$j" 2>/dev/null || echo '')"

  if [ -z "$mi" ] || [ "$mi" = "null" ] || [ "$mi" = "-inf" ]; then
    # nezmereno nebo ticho — jen jednopruchodove, bez linearizace
    printf '%sloudnorm=I=%s:TP=%s:LRA=%s' "$chain" "$I" "$TRUE_PEAK" "$LRA" >&2 2>/dev/null || true
    printf '%sloudnorm=I=%s:TP=%s:LRA=%s' "$chain" "$I" "$TRUE_PEAK" "$LRA"
    return
  fi
  info "  (zmereno: ${mi} LUFS, TP ${mtp} dBTP, LRA ${mlra}) -> cil ${I} LUFS" >&2
  printf '%sloudnorm=I=%s:TP=%s:LRA=%s:measured_I=%s:measured_TP=%s:measured_LRA=%s:measured_thresh=%s:offset=%s:linear=true' \
    "$chain" "$I" "$TRUE_PEAK" "$LRA" "$mi" "$mtp" "$mlra" "$mth" "$moff"
}

# ------------------------------- helpers: video opts ----------------------
prores_opts() {
  if [ "$ENCODER" = "hw" ]; then
    # VideoToolbox ProRes (Apple Media Engine) — rychle, 4444 drzi i 12bit
    case "$PRORES_PROFILE" in
      422)   echo "-c:v prores_videotoolbox -profile:v standard -pix_fmt p210le -allow_sw 1";;
      422hq) echo "-c:v prores_videotoolbox -profile:v hq -pix_fmt p210le -allow_sw 1";;
      4444)
        if [ "$HASALPHA" -eq 1 ]; then
          echo "-c:v prores_videotoolbox -profile:v 4444 -pix_fmt ayuv64le -allow_sw 1"
        else
          echo "-c:v prores_videotoolbox -profile:v 4444 -pix_fmt p410le -allow_sw 1"
        fi;;
    esac
  else
    case "$PRORES_PROFILE" in
      422)   echo "-c:v prores_ks -profile:v 2 -pix_fmt yuv422p10le -vendor apl0";;
      422hq) echo "-c:v prores_ks -profile:v 3 -pix_fmt yuv422p10le -vendor apl0";;
      4444)
        if [ "$HASALPHA" -eq 1 ]; then
          echo "-c:v prores_ks -profile:v 4 -pix_fmt yuva444p10le -vendor apl0 -alpha_bits 16"
        else
          echo "-c:v prores_ks -profile:v 4 -pix_fmt yuv444p10le -vendor apl0"
        fi;;
    esac
  fi
}
FPS_ARG=""; [ -n "$CONFORM_FPS" ] && FPS_ARG="-r $CONFORM_FPS"

run() {
  say "${DIM}\$ ffmpeg ${*}${R}"
  if [ "$DRYRUN" -eq 1 ]; then return 0; fi
  # shellcheck disable=SC2086
  ffmpeg -hide_banner -loglevel error -stats -y "$@" </dev/null
}

# audio enkoder pro daný kontejner
encode_one() {
  local kind="$1" out="$2"; shift 2
  local vopts="$1"; shift
  local aopts="$1"; shift
  local lufs="$1"; shift

  head "ENCODE · $kind"
  say "-> $out"

  local afilter=""
  if [ "$HAS_AUDIO" -eq 1 ]; then
    if [ -n "$lufs" ]; then
      info "merim loudness..."
      afilter="$(build_loudnorm "$lufs" "$AUDIO_FIX")"
    else
      afilter="$AUDIO_FIX"
    fi
  fi

  local -a cmd=( -i "$INPUT" -map 0:v:0 )
  [ "$HAS_AUDIO" -eq 1 ] && cmd+=( -map 0:a:0 )
  # shellcheck disable=SC2206
  cmd+=( $vopts $FPS_ARG )
  if [ "$HAS_AUDIO" -eq 1 ]; then
    [ -n "$afilter" ] && cmd+=( -af "$afilter" )
    # shellcheck disable=SC2206
    cmd+=( $aopts )
  else
    cmd+=( -an )
  fi
  cmd+=( "$out" )
  run "${cmd[@]}"
  [ "$DRYRUN" -eq 0 ] && ok "hotovo: $(basename "$out")"
}

# ------------------------------- 5. ENCODE ---------------------------------
want() { case ",$DO," in *",$1,"*) return 0;; *) return 1;; esac; }

PRORES_V="$(prores_opts)"
PRORES_A="-c:a pcm_s24le -ar 48000"

if want master; then
  # master = nejvyssi kvalita, audio jen opraveny kanal, loudness ZACHOVANA
  encode_one "MASTER (${PRORES_PROFILE} / PCM24)" \
    "$OUTDIR/${BASE}_master.mov" "$PRORES_V" "$PRORES_A" ""
fi

if want festival; then
  # festival = ProRes, audio opraveny + normalizovany na -23 LUFS / -1 dBTP
  encode_one "FESTIVAL (${PRORES_PROFILE} / ${FESTIVAL_LUFS} LUFS)" \
    "$OUTDIR/${BASE}_festival.mov" "$PRORES_V" "$PRORES_A" "$FESTIVAL_LUFS"
fi

if want online; then
  CTAGS="-color_primaries bt709 -color_trc bt709 -colorspace bt709"
  if [ "$ONLINE_CODEC" = "h265" ]; then
    if [ "$ENCODER" = "hw" ]; then
      OV="-c:v hevc_videotoolbox -q:v 60 -tag:v hvc1 -pix_fmt yuv420p -allow_sw 1 -movflags +faststart $CTAGS"
    else
      OV="-c:v libx265 -preset slow -crf 18 -pix_fmt yuv420p -tag:v hvc1 -movflags +faststart $CTAGS"
    fi
  else
    if [ "$ENCODER" = "hw" ]; then
      OV="-c:v h264_videotoolbox -profile:v high -q:v 62 -pix_fmt yuv420p -allow_sw 1 -movflags +faststart $CTAGS"
    else
      OV="-c:v libx264 -preset slow -crf 17 -pix_fmt yuv420p -profile:v high -movflags +faststart $CTAGS"
    fi
  fi
  OEXT="mp4"
  OA="-c:a aac -b:a 320k -ar 48000"
  encode_one "ONLINE (${ONLINE_CODEC} / ${ONLINE_LUFS} LUFS)" \
    "$OUTDIR/${BASE}_online.${OEXT}" "$OV" "$OA" "$ONLINE_LUFS"
fi

# ------------------------------- 6. REPORT ---------------------------------
head "HOTOVO"
say "QC report: $LOG"
say ""
say "Souhrn:"
say "  zdroj      ${WIDTH}x${HEIGHT} ${VCODEC} ${FPS}fps ${PIXFMT}"
say "  audio fix  ${AUDIO_FIX_DESC}"
[ -n "$CONFORM_FPS" ] && say "  fps        konformovano na ${CONFORM_FPS}"
want master   && say "  master     ${BASE}_master.mov   (ProRes ${PRORES_PROFILE}, PCM24, loudness zachovana)"
want festival && say "  festival   ${BASE}_festival.mov (ProRes ${PRORES_PROFILE}, ${FESTIVAL_LUFS} LUFS, ${TRUE_PEAK} dBTP)"
want online   && say "  online     ${BASE}_online.${OEXT:-mp4}  (${ONLINE_CODEC}, ${ONLINE_LUFS} LUFS, faststart)"
[ "$DRYRUN" -eq 1 ] && say "  ${YEL}(dry-run: nic se reálne neenkodovalo)${R}"
