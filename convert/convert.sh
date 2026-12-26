#!/bin/bash

show_help() {
  cat << EOF
Usage: $(basename "$0") <input_video> <output_msu> [target_fps] [scene_threshold]

Converts a video into a 256x192 (32x24 tile) SNES MSU stream using
motion-adaptive 8x16 palettes (short blocks in fast action, long locked
blocks in static shots), ordered bayer2 dithering, and parallel workers.
Also outputs a quantized preview video at <output_msu>.mp4.

Mandatory Arguments:
  input_video       Path to the source video file (e.g. movie.mp4)
  output_msu        Path to the destination .msu file (e.g. out.msu)

Optional Arguments:
  target_fps        Output framerate (default: 24000/1001)
                    Common values: 24000/1001, 30000/1001, 25, 30
  scene_threshold   Scene-cut sensitivity from 0.0 to 1.0 (default: 0.3)
                    Lower = more sensitive (use 0.2 for dark live-action,
                    0.3 - 0.35 for cel animation)

Options:
  -h, --help        Show this help message and exit

Examples:
  $(basename "$0") /project/movies/Dragons_lair_intro.mp4 /project/examples/lair.msu
  $(basename "$0") /project/movies/T2_Truck_chase.mp4 /project/examples/t2.msu 30000/1001 0.22
EOF
}

if [[ "$1" == "-h" || "$1" == "--help" ]]; then
  show_help
  exit 0
fi

if [[ $# -lt 2 ]]; then
  echo "Error: Missing mandatory arguments." >&2
  echo "" >&2
  show_help >&2
  exit 1
fi

MOVIE_TO_CONVERT="$1"
FINAL_MSU_FILE="$2"
PREVIEW_MP4="${FINAL_MSU_FILE%.*}.mp4"
TARGET_FPS="${3:-24000/1001}"
SCENE_THRESHOLD="${4:-0.3}"

if [[ ! -f "$MOVIE_TO_CONVERT" ]]; then
  echo "Error: Input file '$MOVIE_TO_CONVERT' not found." >&2
  exit 1
fi

mkdir -p "$(dirname "$FINAL_MSU_FILE")"

# Use container-local /tmp (RAM/overlayFS) instead of /project bind-mount for maximum I/O speed
TMP_PATH="/tmp/snes_convert_tmp"
CONVERTED_PATH="/tmp/snes_convert_out"
PREVIEW_PATH="/tmp/snes_preview_frames"

# Cumulative normalized motion budget per palette block:
# - High motion triggers a new palette every ~4-6 frames
# - Low motion holds the same palette up to MAX_STATIC_LEN frames
MOTION_BUDGET="0.40"
MAX_STATIC_LEN=90
# Parallel worker count (defaults to all CPU cores)
JOBS=$(nproc 2>/dev/null || echo 4)

MSU_FILE="$TMP_PATH/output.msu"

dump_word_filesize() {
  local filesize=$1
  echo -en $( printf '\\x%x' "$((filesize & 0xff))" "$((filesize >> 8 & 0xff))" )'' >> "$MSU_FILE"
}

dump_data_from_file() {
  local file_full_path=$1
  cat "$file_full_path" >> "$MSU_FILE"
}

rm -rf "$TMP_PATH" "$CONVERTED_PATH" "$PREVIEW_PATH" "$FINAL_MSU_FILE" "$PREVIEW_MP4"
mkdir -p "$TMP_PATH" "$CONVERTED_PATH" "$PREVIEW_PATH"
: > "$MSU_FILE"

# Copy input locally into /tmp to avoid host bind-mount file locks (EDEADLK) and slow reads
LOCAL_INPUT="$TMP_PATH/input_$(basename "$MOVIE_TO_CONVERT")"
echo "[1/5] Copying source movie to local temp storage..."
cp "$MOVIE_TO_CONVERT" "$LOCAL_INPUT" || { echo "Failed to copy input movie." >&2; exit 1; }

echo "[2/5] Extracting frames at $TARGET_FPS with temporal denoising..."
ffmpeg -hide_banner -loglevel error -stats -i "$LOCAL_INPUT" \
  -vf "yadif,crop=ih*4/3:ih,fps=$TARGET_FPS,scale=256:192:flags=lanczos,atadenoise" \
  "$TMP_PATH/frame%06d.png"

rm -f "$LOCAL_INPUT"

shopt -s nullglob
ALL_FRAMES=("$TMP_PATH"/frame*.png)
shopt -u nullglob
TOTAL=${#ALL_FRAMES[@]}

if (( TOTAL == 0 )); then
  echo "Error: No frames extracted." >&2
  exit 1
fi

echo "[3/5] Analyzing motion & scene cuts across $TOTAL frames (threshold: $SCENE_THRESHOLD)..."
SCORES=($(ffmpeg -hide_banner -i "$TMP_PATH/frame%06d.png" \
  -vf "scdet=t=0.0,metadata=mode=print" -f null - 2>&1 \
  | sed -n 's/.*lavfi\.scd\.score=\([0-9.]*\).*/\1/p'))

BOUNDARIES=(0)
ACCUM_MOTION="0"
LAST_BOUND=0

for (( i=1; i<TOTAL; i++ )); do
  RAW_SCORE="${SCORES[$i]:-0}"
  SCORE=$(awk -v s="$RAW_SCORE" 'BEGIN { printf "%.6f", s / 100.0 }')
  LEN=$(( i - LAST_BOUND ))

  # Hard cut detected -> always start a new block immediately
  IS_CUT=$(awk -v s="$SCORE" -v t="$SCENE_THRESHOLD" 'BEGIN { print (s >= t) ? 1 : 0 }')
  if (( IS_CUT == 1 )); then
    BOUNDARIES+=("$i")
    LAST_BOUND=$i
    ACCUM_MOTION="0"
    continue
  fi

  # Accumulate motion; split block when motion budget is exceeded OR max static length is reached
  ACCUM_MOTION=$(awk -v a="$ACCUM_MOTION" -v s="$SCORE" 'BEGIN { printf "%.6f", a + s }')
  OVER_BUDGET=$(awk -v a="$ACCUM_MOTION" -v b="$MOTION_BUDGET" 'BEGIN { print (a >= b) ? 1 : 0 }')

  if (( OVER_BUDGET == 1 || LEN >= MAX_STATIC_LEN )); then
    BOUNDARIES+=("$i")
    LAST_BOUND=$i
    ACCUM_MOTION="0"
  fi
done

BOUNDARIES+=("$TOTAL")

TOTAL_BLOCKS=$((${#BOUNDARIES[@]} - 1))
echo "[4/5] Converting $TOTAL_BLOCKS adaptive blocks ($TOTAL frames, --dither bayer2) using $JOBS workers..."

PROCESSED_FRAMES=0

for (( s=0; s<TOTAL_BLOCKS; s++ )); do
  START=${BOUNDARIES[$s]}
  END=${BOUNDARIES[$((s+1))]}
  LEN=$((END - START))
  (( LEN <= 0 )) && continue

  OVERALL_PCT=$(( PROCESSED_FRAMES * 100 / TOTAL ))
  printf "\r[Block %d/%d | Frames %d..%d (%d frames) | Overall: %d/%d (%d%%)]   \n" \
    "$((s+1))" "$TOTAL_BLOCKS" "$START" "$((END-1))" "$LEN" "$PROCESSED_FRAMES" "$TOTAL" "$OVERALL_PCT"

  # Sample up to 16 evenly spaced frames directly into superfamiconv palette
  STEP=$(( LEN > 16 ? LEN / 16 : 1 ))
  SAMPLE_ARGS=()
  COUNT=0
  for (( idx=START; idx<END && COUNT<16; idx+=STEP )); do
    SAMPLE_ARGS+=(-i "${ALL_FRAMES[$idx]}")
    ((COUNT++))
  done

  superfamiconv palette \
    "${SAMPLE_ARGS[@]}" \
    -d "$TMP_PATH/block.pal" \
    -C 16 -N 8 -Z 000000 -Q --round

  truncate -s 256 "$TMP_PATH/block.pal"

  # Convert all frames in this block concurrently in a single pass with bayer2 ordered dithering
  printf '%s\n' "${ALL_FRAMES[@]:START:LEN}" | xargs -n 1 -P "$JOBS" -I {} bash -c '
    f="$1"
    filename="$(basename "$f")"
    basename="${filename%.*}"
    CONVERTED_PATH="'"$CONVERTED_PATH"'"
    TMP_PATH="'"$TMP_PATH"'"
    PREVIEW_PATH="'"$PREVIEW_PATH"'"

    superfamiconv tiles \
      -i "$f" \
      -p "$TMP_PATH/block.pal" \
      -d "$CONVERTED_PATH/${basename}_quant.chr" \
      -W 8 -H 8 -B 4 \
      -Q --dither bayer2 --round

    superfamiconv map \
      -i "$f" \
      -p "$TMP_PATH/block.pal" \
      -t "$CONVERTED_PATH/${basename}_quant.chr" \
      -d "$CONVERTED_PATH/${basename}_quant.map" \
      -o "$PREVIEW_PATH/${filename}" \
      -W 8 -H 8 -B 4 --map-width 32 --map-height 24 \
      -Q --dither bayer2 --round

    rm -f "$f"
  ' _ {}

  # Append completed frames sequentially in exact frame order
  for (( f_idx=START; f_idx<END; f_idx++ )); do
    filename="$(basename "${ALL_FRAMES[$f_idx]}")"
    basename="${filename%.*}"

    tile_filesize=$(wc -c < "$CONVERTED_PATH/${basename}_quant.chr")

    dump_word_filesize "$tile_filesize"
    dump_data_from_file "$CONVERTED_PATH/${basename}_quant.chr"
    dump_data_from_file "$CONVERTED_PATH/${basename}_quant.map"
    dump_data_from_file "$TMP_PATH/block.pal"

    rm -f "$CONVERTED_PATH/${basename}_quant."*
  done

  PROCESSED_FRAMES=$((PROCESSED_FRAMES + LEN))
  rm -f "$TMP_PATH/block.pal"
done

echo ""
echo "[5/5] Finalizing MSU stream and rendering preview MP4..."
dump_word_filesize 0

# Encode high-quality nearest-neighbor scaled (512x384) preview MP4 so pixels stay crisp
ffmpeg -hide_banner -loglevel error -y \
  -framerate "$TARGET_FPS" -i "$PREVIEW_PATH/frame%06d.png" \
  -vf "scale=512:384:flags=neighbor" \
  -c:v libx264 -crf 14 -pix_fmt yuv420p "$TMP_PATH/preview.mp4"

mv "$MSU_FILE" "$FINAL_MSU_FILE"
mv "$TMP_PATH/preview.mp4" "$PREVIEW_MP4"
rm -rf "$TMP_PATH" "$CONVERTED_PATH" "$PREVIEW_PATH"

echo "Done!"
echo "  -> MSU stream : $FINAL_MSU_FILE ($(du -h "$FINAL_MSU_FILE" | cut -f1))"
echo "  -> Preview MP4: $PREVIEW_MP4 ($(du -h "$PREVIEW_MP4" | cut -f1))"
