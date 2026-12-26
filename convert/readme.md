# SNES FMV Video Converter

Converts standard video files into a custom `.msu` stream formatted for a 256×192 (32×24 tile) SNES FMV engine using 8×16 (128-color) palettes.

## How It Works

1. **Frame Extraction & Denoising (`ffmpeg`)**
   - Deinterlaces, crops to 4:3, scales to `256x192`, and adjusts the framerate.
   - Applies temporal denoising (`atadenoise`) to remove compression noise that would otherwise cause dithering flicker.

2. **Scene Cut Detection (`ffmpeg`)**
   - Analyzes frame-to-frame changes using `SCENE_THRESHOLD` to find camera cuts.
   - Splits shots longer than `MAX_SCENE_LEN` (150 frames) to prevent color banding during slow fades or camera pans.

3. **Shared Scene Palette (`superfamiconv palette`)**
   - Samples up to 16 evenly spaced frames per scene and stitches them into a single image.
   - Generates one locked 8×16 palette (256 bytes) for the entire scene so colors and dithering stay stable between frames.

4. **Tile & Map Quantization (`superfamiconv convert` + `map`)**
   - Converts each frame into 4bpp 8×8 tiles (`.chr`) and a quantized preview image using the locked scene palette and `bayer2` ordered dithering.
   - Runs a separate `superfamiconv map` pass to generate the 32×24 tilemap (`.map`) cleanly.

5. **MSU Stream Packaging**
   - Appends each frame sequentially into the output `.msu` file in the following binary layout:
     - **Tile Data Size:** 2 bytes (little-endian `uint16`)
     - **Tile Data (`.chr`):** Variable size (32 bytes per 8×8 tile)
     - **Tilemap Data (`.map`):** 1,536 bytes (32×24 entries)
     - **Palette Data (`.pal`):** 256 bytes (8 subpalettes × 16 colors)
   - Writes a final `0x0000` word at the end of the file to mark the end of the stream.

## Configuration

Edit the variables at the top of the script before running:

| Variable | Description |
| :--- | :--- |
| `MOVIE_TO_CONVERT` | Path to the source video file. |
| `MSU_FILE` | Output `.msu` stream path. |
| `SCENE_THRESHOLD` | Cut sensitivity (`0.2` for dark/live-action, `0.3` for animation). |
| `MAX_SCENE_LEN` | Max frames before forcing a palette refresh (default: `150`). |

## Requirements

- `bash`
- `ffmpeg`
- `superfamiconv` (Rust CLI build)
