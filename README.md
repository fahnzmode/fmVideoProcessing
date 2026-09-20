# fmVideoProcessing

PowerShell module wrapping MakeMKV, HandBrakeCLI and MediaInfo CLI for ripping and re-encoding discs.

`Invoke-MakeMkv | Invoke-Handbrake`

## Tool update checks

`Invoke-MakeMkv` and `Invoke-Handbrake` check (at most once a day, via winget) whether MakeMKV, HandBrakeCLI and MediaInfo CLI have newer releases, and prompt to update now, show the winget commands, skip for the day, or cancel. Pass `-SkipUpdateCheck` to bypass, or run `Get-VideoToolStatus` / `Confirm-VideoToolUpdate -Force` manually.
