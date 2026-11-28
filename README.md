# fmVideoProcessing

PowerShell module wrapping MakeMKV, HandBrakeCLI, MediaInfo, MKVToolNix and Subtitle Edit for ripping and re-encoding discs.

`Invoke-MakeMkv | Invoke-Handbrake`

## Tools

Every tool is called by name from `PATH` (no aliases), so they work the same from a terminal:

| Tool | Command | Installed via |
|---|---|---|
| MakeMKV | `makemkvcon64` | winget `GuinpinSoft.MakeMKV` |
| HandBrakeCLI | `HandBrakeCLI` | winget `HandBrake.HandBrake.CLI` |
| MediaInfo CLI | `mediainfo` | winget `MediaArea.MediaInfo` |
| MKVToolNix | `mkvmerge`, `mkvextract` | winget `MoritzBunkus.MKVToolNix` |
| Tesseract | `tesseract` | winget `UB-Mannheim.TesseractOCR` |
| Subtitle Edit CLI | `seconv` | GitHub release `SubtitleEdit/subtitleedit` (`SeConv-Windows-x64.zip`, not on winget) |
| FFmpeg | `ffmpeg`, `ffprobe` | winget `Gyan.FFmpeg` (not used by the module; kept on the same update path) |

`Install-VideoTool *` installs/upgrades everything and adds install folders that the installers leave off `PATH` (MakeMKV, MKVToolNix, Tesseract, seconv) to the user `PATH`. `Add-OcrSubtitle` also uses the nOCR database and dictionaries that the Subtitle Edit app (winget `Nikse.SubtitleEdit`) creates under `%APPDATA%\Subtitle Edit`.

## Tool update checks

`Invoke-MakeMkv` and `Invoke-Handbrake` check (at most once a day) whether any tool is missing from `PATH` or has a newer release, and prompt to update now, show the commands, skip for the day, or cancel. Pass `-SkipUpdateCheck` to bypass, or run `Get-VideoToolStatus` / `Confirm-VideoToolUpdate -Force` manually.

## Subtitles

Plex on Xbox can't draw PGS (Blu-ray image) subtitles: it asks the server to burn them in, which forces a full transcode and hangs on 4K HDR. `Invoke-Handbrake` therefore runs `Add-OcrSubtitle` on each encode (skip with `-SkipOcrSubtitles`): English PGS tracks are OCR'd to SRT (Subtitle Edit nOCR + OCR error fixes), added ahead of the original subtitles and set as default. The PGS tracks are kept. It can also be run on existing files:

```powershell
Add-OcrSubtitle '\\plex-svr\Media\Video\Movies\Some Movie (2020)' -Recurse
```

The OCR output is then proofread by Claude Code running headless (`claude -p`, no tools, Sonnet by default; uses your Claude login). It fixes clear OCR misreads only (commas read as periods, `l`/`I`, broken apostrophes) and never touches timings. A correction is applied only if it keeps the cue's line breaks, italics and ♪ and changes just a few characters (case and spacing fixes don't count, since some disc fonts make OCR mix up `o`/`O`, `s`/`S`, `u`/`U` etc. and drop spaces throughout). Every applied or rejected change is written to `<name>.subtitle-review.txt` next to the MKV. Skip with `-SkipReview`; choose the model with `-ReviewModel`; run it on any SRT with `Invoke-SubtitleReview`. If `claude` isn't on `PATH` the review is skipped with a warning.

A forced-only English text track (e.g. alien-language dialogue) doesn't count as existing English subtitles. HandBrake drops the forced/default flags and names of the subtitle tracks it copies, so `Invoke-Handbrake` copies them back from the source after encoding.

## Audio

`Invoke-Handbrake` keeps every audio track (foreign films keep their original language), decided per track by `Get-HandbrakeAudioPlan`:

- Atmos (TrueHD Atmos, or E-AC-3 named Atmos) and 7.1 lossless tracks are passed through unchanged, behind an AC3 5.1 version — or behind an existing AC3/E-AC-3 5.1 track in the same language, moved in front. The first track is the default, so Plex on Xbox (which converts TrueHD to AAC) plays AC3 5.1, while the full track stays available.
- AC3, E-AC-3 and AAC are passed through; everything else (DTS, 5.1/2.0 lossless, ...) becomes AC3.
- Tracks are named for what they now are (`Dolby Digital 5.1`, `TrueHD Atmos 7.1`); descriptive source names such as commentaries are kept.
