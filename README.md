# fmVideoProcessing

PowerShell module wrapping MakeMKV, HandBrakeCLI, MediaInfo, MKVToolNix and Subtitle Edit for ripping and re-encoding discs.

```powershell
Invoke-DiscRip                                            # the disc in D:
Invoke-DiscRip -Title 'Thriller A Cruel Picture (1973)'   # when the disc isn't in TheDiscDB and its volume name says little
Invoke-DiscRip -Title 'PlayTime (1967)' -Edition Criterion   # PlayTime (1967)\PlayTime (1967){edition-Criterion}.2160p.mkv
```

`Invoke-DiscRip` runs the four steps in turn, each of which can also be run on its own (or piped, `Invoke-MakeMkv | Invoke-Handbrake | Add-OcrSubtitle -PassThru | Rename-DiscExtra`):

1. `Invoke-MakeMkv`: rips the disc's titles (skipping duplicate playlists and "play all" titles) and records the disc in `disc.json`
2. `Invoke-Handbrake`: encodes them (see [Audio](#audio) and [Re-encoding](#re-encoding-existing-rips) for the settings)
3. `Add-OcrSubtitle`: adds SRT versions of the English image subtitles ([Subtitles](#subtitles); skip with `-SkipOcrSubtitles`)
4. `Rename-DiscExtra`: names the film and its extras and moves them into a Plex movie folder, after you confirm ([Naming](#naming-the-film-and-its-extras); `-Force` applies the plan without asking, `-SkipRename` skips the step)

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
| FFmpeg | `ffmpeg` | winget `Gyan.FFmpeg` (frames for `Rename-DiscExtra`) |

`Install-VideoTool *` installs/upgrades everything and adds install folders that the installers leave off `PATH` (MakeMKV, MKVToolNix, Tesseract, seconv) to the user `PATH`. `Add-OcrSubtitle` also uses the nOCR database and dictionaries that the Subtitle Edit app (winget `Nikse.SubtitleEdit`) creates under `%APPDATA%\Subtitle Edit`.

## Tool update checks

`Invoke-MakeMkv` and `Invoke-Handbrake` check (at most once a day) whether any tool is missing from `PATH` or has a newer release, and prompt to update now, show the commands, skip for the day, or cancel. Pass `-SkipUpdateCheck` to bypass, or run `Get-VideoToolStatus` / `Confirm-VideoToolUpdate -Force` manually.

## Output and logs

The terminal shows one line per step (rip, encode, OCR, proofread, remux) with progress bars for the long-running tools; warnings still show there. The tools' own output (MakeMKV messages, HandBrake's encode log including the x265 settings, seconv, mkvmerge) and per-file details go to a log file, and to the terminal too with `-Verbose`.

Logs go to `%TEMP%\fmVideoProcessing\logs` by default (one per command run, e.g. `20261216-180118 Dogma (1999) encode.log`), which Windows' temp-file cleanup offers to clear. Subtitle review files (`<name>.subtitle-review.txt`) go next to the log instead of next to the MKV. Every command takes `-LogFile <file or folder>` to log elsewhere, or `-LogFile ''` for no log. To turn logging off for a whole session (e.g. in your profile):

```powershell
$PSDefaultParameterValues['*:LogFile'] = ''
```

## Subtitles

Plex on Xbox can't draw PGS (Blu-ray image) subtitles: it asks the server to burn them in, which forces a full transcode and hangs on full-height (2160 px) 4K. `Invoke-DiscRip` and `Invoke-ReencodeQueue` therefore run `Add-OcrSubtitle` on each encode (skip with `-SkipOcrSubtitles`): English PGS tracks (and DVD VobSub ones) are OCR'd to SRT (Subtitle Edit nOCR + OCR error fixes, dropping cues the OCR couldn't read at all) and added; the image tracks are kept. Which one is the default (`-DefaultSubtitle`, `Auto` by default):

- **Full-height 4K (over 2100 px tall):** the SRT goes ahead of the original subtitles and is the default.
- **Everything else (1080p, letterboxed 4K):** burning PGS in works there, so the original PGS stays first and default, as the disc intended (styling, positioning), with the SRT right after it as an alternative.

It can also be run on existing files:

```powershell
Add-OcrSubtitle '\\plex-svr\Media\Video\Movies\Some Movie (2020)' -Recurse
```

The OCR output is then proofread by Claude Code running headless (`claude -p`, no tools, Sonnet by default; uses your Claude login). It fixes clear OCR misreads only (commas read as periods, `l`/`I`, broken apostrophes) and never touches timings. A correction is applied only if it keeps the cue's line breaks, italics and ♪ and changes just a few characters (case and spacing fixes don't count, since some disc fonts make OCR mix up `o`/`O`, `s`/`S`, `u`/`U` etc. and drop spaces throughout). Every applied or rejected change is written to `<name>.subtitle-review.txt` next to the log. Skip with `-SkipReview`; choose the model with `-ReviewModel`; run it on any SRT with `Invoke-SubtitleReview`. If `claude` isn't on `PATH` the review is skipped with a warning.

A forced-only English text track (e.g. alien-language dialogue) doesn't count as existing English subtitles. HandBrake drops the forced/default flags and names of the subtitle tracks it copies, so `Invoke-Handbrake` copies them back from the source after encoding.

When the file has a forced English text track:

- OCR cues with the same timing (±40 ms) take its text, since alien-language lines are often drawn in a stylized font that OCR turns into garbage.
- It stays the default and moves to the first subtitle position, so Plex shows it without subtitles being switched on (Plex: *Shown with foreign audio*).

New SRT tracks are labeled, and so are their unnamed PGS originals:

- **Commentary:** under 20% of cues start with the film's dialogue cues. Commentary tracks are never made the default.
- **SDH:** sound descriptions in brackets in over 3% of cues.

## Naming the film and its extras

`Rename-DiscExtra` turns a folder of encoded titles (`MARTYRS - 4K_t05.mkv`, ...) into a Plex movie folder: `Martyrs (2008)\Martyrs (2008).2160p.mkv` plus the extras in Plex's local-extras folders (`Behind the Scenes`, `Deleted Scenes`, `Featurettes`, `Interviews`, `Scenes`, `Shorts`, `Trailers`, `Other`). Names come from, in order:

1. **[TheDiscDB](https://thediscdb.com)**, a community database of what each title on a disc is. `Invoke-MakeMkv` records the disc's identifiers (the ones TheDiscDB's contribute page computes) and each title's source playlist in `disc.json`, which `Invoke-Handbrake` carries along, so a known disc is matched exactly. It also logs at rip time whether TheDiscDB knows the disc. Older rips without `disc.json` are found by title search and matched by runtime.
2. **[DVDCompare](https://www.dvdcompare.net)**: every release of the film, with its extras and their runtimes.
3. **Frames** (ffmpeg) of every title TheDiscDB doesn't name. Disc menus are worth having: they often list the extras by name, in order.

Claude Code (headless, Sonnet by default, `-Model`) weighs all of it and proposes the plan, which is shown and saved as JSON next to the log. Nothing moves until you confirm (`-Force` skips the question, `-WhatIf` only shows the plan). To change names, edit the saved plan and apply it with `-PlanFile`.

- The film is `<Title (Year)>.mkv`, with `.2160p` for 4K and `{edition-<Cut>}` for a different cut. When the Plex library (`-LibraryPath`, `M:\Video\Movies` by default) already has the film, its folder's spelling and its extras' names are reused, so a new copy of an extra replaces the old one.
- Warnings, logos and menu loops go to `_junk\<movie>`; anything uncertain (and duplicates, such as a 1080p copy of the film on a bonus disc) to `_check\<movie>` under its original name. Nothing is deleted, and every move is logged.
- Several discs of one film: name them together, `Rename-DiscExtra .\VS396A, .\VS396B -Title 'Thriller A Cruel Picture (1973)'`, or one at a time with the same `-Title`.
- `disc.json` ends up in the log folder. Together with the plan, it records which title is what, which helps when you contribute a disc TheDiscDB doesn't have yet.

## Audio

`Invoke-Handbrake` keeps every audio track (foreign films keep their original language), decided per track by `Get-HandbrakeAudioPlan`:

- Atmos (TrueHD Atmos, or E-AC-3 named Atmos) and 7.1 lossless tracks are passed through unchanged, behind an AC3 5.1 version — or behind an existing AC3/E-AC-3 5.1 track in the same language, moved in front. The first track is the default, so Plex on Xbox (which converts TrueHD to AAC) plays AC3 5.1, while the full track stays available.
- AC3, E-AC-3 and AAC are passed through; everything else (DTS, 5.1/2.0 lossless, ...) becomes AC3.
- A 5.1/2.0 lossless track directly followed by an AC3/E-AC-3 track with the same language and channels (the disc's Dolby Digital version of the same mix) is dropped and that track kept, instead of ending up with two copies of the mix.
- Tracks are named for what they now are (`Dolby Digital 5.1`, `TrueHD Atmos 7.1`); descriptive source names such as commentaries are kept.

## Re-encoding existing rips

Video is x265 at RF 20 (10-bit for HDR/>8-bit sources; never cropped). RF 24 visibly smoothed film grain in side-by-side tests on a TV; RF 20 stays close to the Blu-ray at a fraction of the size. 4K encodes are capped at Level 5.1 Main tier with a 40 Mbps VBV, which Plex on Xbox Series X plays reliably.

`Invoke-ReencodeQueue` re-encodes every movie folder under a source folder (e.g. originals copied from the Plex server to a portable drive) into a destination folder:

```powershell
Invoke-ReencodeQueue -SourceRoot F:\tmp\reencode\source -DestinationRoot F:\tmp\reencode\done -SkipUpdateCheck
```

Each output is encoded into `_inprogress\<movie>`, checked against its source (duration, resolution, audio/subtitle track counts, chapter start times) and only then moved to `<movie>` with a `reencode.json` record. Finished movies are skipped, so an interrupted run can simply be restarted; failed ones stay in `_inprogress` for inspection. Use `-Limit` to process only the first few folders.
