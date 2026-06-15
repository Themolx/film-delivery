# deliver.sh

A no-frills **ffmpeg delivery pipeline** for getting a finished render out the door to
festivals and online. One beautiful master in, production-ready deliverables out.

Built for VFX/film delivery where you want the highest-quality master, a loudness-correct
festival version, and a streaming version, without clicking through an NLE export dialog
every time.

## What it does

```
1. PROBE       reads resolution, fps, codec, pixel format, audio channels
2. FRAME RATE  sanity-checks fps and warns on nonsense (6 fps, 1000 fps, ...)
3. AUDIO QC    measures each channel separately, finds a dead/silent channel from
               a bad recording, and repairs it (takes the live channel -> dual mono)
4. LOUDNESS    two-pass EBU R128 loudnorm, hits the target exactly (not an estimate)
5. ENCODE      master (ProRes), festival (ProRes, -23 LUFS), online (H.264, -14 LUFS)
6. REPORT      writes a QC log next to the files
```

Hardware **VideoToolbox** (Apple Media Engine) is the default encoder, so on Apple Silicon
a 2.5-minute 1080p file delivers in seconds rather than minutes. ProRes 4444 through
VideoToolbox keeps the full 12-bit; the software path (`prores_ks`) caps at 10-bit.

## The dead-channel fix

A common field-recording failure: one of the two audio channels is dead (cable, input,
phantom power) and the other carries the whole program. deliver.sh detects this by
comparing per-channel RMS. If one channel is far quieter than the other (default: below
-50 dB **and** at least 25 dB below the loud channel), it treats it as dead and rebuilds
the audio as dual mono from the live channel, so the sound plays on both speakers.

It triggers on the **gap between channels**, not on absolute silence, because a dead
channel often still carries faint room bleed. If you ever need to keep a genuine stereo
mix untouched, pass `--keep-stereo`.

## Requirements

- `ffmpeg` / `ffprobe` (tested on ffmpeg 8.0)
- `jq`
- `python3`
- macOS for the hardware path (`--sw` works anywhere ffmpeg does)

```bash
brew install ffmpeg jq
```

## Usage

```bash
./deliver.sh film.mov                          # 422 HQ, hardware, all three versions
./deliver.sh --prores 4444 film.mov            # 4444 master + festival
./deliver.sh --only online --online-codec h265 film.mov
./deliver.sh --conform-fps 24 film.mov         # retime if the fps is broken
./deliver.sh --keep-stereo film.mov            # leave audio channels alone
./deliver.sh --sw film.mov                      # software encoders (prores_ks/libx264)
./deliver.sh -n film.mov                        # dry-run, encodes nothing
./deliver.sh --help
```

### Outputs

By default everything lands in `./delivery/` next to the input:

| file              | format                          | loudness                 | for                       |
|-------------------|---------------------------------|--------------------------|---------------------------|
| `*_master.mov`    | ProRes (422 HQ / 4444), PCM 24  | original (channel fix only) | archive / mezzanine    |
| `*_festival.mov`  | ProRes (422 HQ / 4444), PCM 24  | -23 LUFS / -1 dBTP       | festivals, DCP source     |
| `*_online.mp4`    | H.264 / H.265, faststart        | -14 LUFS / -1 dBTP       | YouTube / Vimeo           |
| `*_QC.txt`        | plain text                      | -                        | what happened, for records |

## Options

```
  --hw / --sw               hardware VideoToolbox (default) or software
  --prores 422|422hq|4444   profile for master and festival (default: 422hq)
  --only LIST               comma list: master,festival,online
  --online-codec h264|h265  online codec (default: h264)
  --online-lufs N           online loudness target (default: -14 LUFS)
  --festival-lufs N         festival loudness target (default: -23 LUFS)
  --true-peak N             dBTP ceiling (default: -1.0)
  --conform-fps N           retime to N fps (default: keep original)
  --mono                    force a mono downmix even if both channels are fine
  --keep-stereo             never touch the audio channels
  --dead-db N               dead-channel RMS threshold (default: -50)
  -o, --out DIR             output directory (default: ./delivery)
  -y, --yes                 do not prompt
  -n, --dry-run             show what would happen, encode nothing
  -h, --help                help
```

## Notes

- **loudnorm is two-pass** (measure, then apply with the measured values and `linear=true`),
  so the targets are hit precisely instead of approximated.
- US festivals sometimes want -24 LUFS (ATSC A/85) instead of EBU R128 -23: `--festival-lufs -24`.
- The script is bash 3.2 compatible (stock macOS bash).

## License

MIT
