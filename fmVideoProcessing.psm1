#region Prerequisites
<#
Every tool is called by name and must be on PATH (no aliases). See $script:VideoTools for the list.
Get-VideoToolStatus shows what's installed; Confirm-VideoToolUpdate -Force -Action Update installs/upgrades
everything (winget, plus seconv from Subtitle Edit's GitHub releases) and adds install folders to the user PATH.
#>
#endregion

# C:\Program Files\WindowsPowerShell\Modules\{module name}\{module name}.psm1

#region Output and logging
<#
The terminal shows one line per step plus progress bars; the tools' own output (MakeMKV messages, HandBrake's
encode log, seconv, mkvmerge) and per-file details go to the verbose stream (-Verbose) and to a timestamped log file.
Logs (and subtitle review files) default to %TEMP%\fmVideoProcessing\logs, which Windows' temp-file cleanup
(Disk Cleanup, Storage Sense) offers to clear; -LogFile <file or folder> puts them elsewhere, -LogFile '' turns
the log off. A command's log also covers the commands it calls (Invoke-Handbrake -> Add-OcrSubtitle): the path is
held in $vpLogFile, which PowerShell's dynamic scoping makes visible to everything called below.
#>
$script:DefaultLogDirectory = Join-Path $env:TEMP 'fmVideoProcessing\logs'

function Resolve-VpLogFile {
    # The log for a command: the caller's log when the command runs inside another one and wasn't given -LogFile,
    # otherwise a new file (a folder gets an auto-named log in it). $null when logging is off.
    param([Collections.IDictionary]$BoundParameters, [string]$LogFile, [string]$Name)
    $inherited = Get-Variable -Name vpLogFile -ValueOnly -ErrorAction SilentlyContinue
    # (a '' from $PSDefaultParameterValues doesn't switch off the log of a command that was given -LogFile)
    if ($inherited -and (!$LogFile -or $BoundParameters.Keys -notcontains 'LogFile')) { return $inherited }
    if (!$LogFile) { return $null }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogFile)
    # a folder (existing, or a new path without an extension) gets an auto-named log
    if ((Test-Path -LiteralPath $full -PathType Container) -or ![IO.Path]::GetExtension($full)) {
        $safe = ($Name -replace '[\\/:*?"<>|]', '_').Trim()
        $full = Join-Path $full "$(Get-Date -Format 'yyyyMMdd-HHmmss') $safe.log"
    }
    New-Item -ItemType Directory -Path (Split-Path $full) -Force | Out-Null
    Write-Host "Log: $full" -ForegroundColor DarkGray
    $full
}

function Get-VpLogDirectory {
    # Where side files such as subtitle review logs go: next to the current log, else the default log folder
    $file = Get-Variable -Name vpLogFile -ValueOnly -ErrorAction SilentlyContinue
    $dir = if ($file) { Split-Path $file } else { $script:DefaultLogDirectory }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $dir
}

function Write-VpLog {
    # Step: a new step (cyan). Info/Done: an indented result line (Done in green). Warn: a warning.
    # Detail: verbose stream only. Every level is written to the log file, if there is one.
    param([Parameter(Position = 0)][string]$Message, [ValidateSet('Detail', 'Step', 'Info', 'Done', 'Warn')][string]$Level = 'Detail')
    $file = Get-Variable -Name vpLogFile -ValueOnly -ErrorAction SilentlyContinue
    if ($file) { Add-Content -LiteralPath $file "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $($Level.ToUpper().PadRight(6)) $Message" -Encoding utf8 }
    switch ($Level) {
        'Step' { Write-Host $Message -ForegroundColor Cyan }
        'Info' { Write-Host "  $Message" }
        'Done' { Write-Host "  $Message" -ForegroundColor Green }
        'Warn' { Write-Warning $Message }
        default { Write-Verbose $Message }
    }
}

function Format-VpDuration([timespan]$Span) {
    if ($Span.TotalHours -ge 1) { '{0}h{1:00}m' -f [int][math]::Floor($Span.TotalHours), $Span.Minutes } else { '{0}m{1:00}s' -f $Span.Minutes, $Span.Seconds }
}

function Invoke-VpMakeMkvCon {
    # Runs makemkvcon in robot mode (-r --progress=-same): PRGV lines drive a progress bar, messages go to the log;
    # messages mentioning errors are shown as warnings.
    param([string[]]$Arguments, [string]$Activity)
    $operation = ''
    & makemkvcon64 @Arguments 2>&1 | ForEach-Object {
        $line = "$_"
        if ($line -match '^PRGV:\d+,(\d+),(\d+)') {
            if ([int]$Matches[2] -gt 0) {
                $pct = [math]::Min(100, [int](100 * [int]$Matches[1] / [int]$Matches[2]))
                Write-Progress -Id 1 -Activity $Activity -Status "$operation $pct%" -PercentComplete $pct
            }
        }
        elseif ($line -match '^PRGC:\d+,\d+,"(.*)"$') { $operation = $Matches[1] }
        elseif ($line -match '^PRGT:') { }
        elseif ($line -match '^MSG:\d+,\d+,\d+,"((?:[^"\\]|\\.)*)"') {
            $msg = $Matches[1] -replace '\\"', '"'
            Write-VpLog "MakeMKV: $msg" -Level $(if ($msg -match '(?i)\berror\b|\bfail') { 'Warn' } else { 'Detail' })
        }
        elseif ($line) { Write-VpLog "MakeMKV: $line" }
    }
    Write-Progress -Id 1 -Activity $Activity -Completed
}

function Invoke-VpHandbrakeCli {
    # Runs HandBrakeCLI with --json: progress blocks on stdout drive a progress bar, the encode log (stderr) goes to
    # the log. The last log lines are kept for the warning if the encode fails.
    param([string[]]$Arguments, [string]$Activity)
    $block = $null; $name = $null
    $script:HandbrakeTail = [Collections.Generic.Queue[string]]::new()
    & HandBrakeCLI --json @Arguments 2>&1 | ForEach-Object {
        if ($_ -is [Management.Automation.ErrorRecord]) {
            $line = "$_"; if (!$line.Trim()) { return }; Write-VpLog "HandBrake: $line"
            $script:HandbrakeTail.Enqueue($line); if ($script:HandbrakeTail.Count -gt 5) { [void]$script:HandbrakeTail.Dequeue() }
            return
        }
        $line = "$_"
        if ($null -eq $block) {
            if ($line -match '^(\w+): \{$') { $name = $Matches[1]; $block = [Text.StringBuilder]::new("{`n") }
            elseif ($line) { Write-VpLog "HandBrake: $line" }
            return
        }
        if ($line -ne '}') { [void]$block.AppendLine($line); return }
        [void]$block.Append('}'); $text = $block.ToString(); $block = $null
        if ($name -ne 'Progress') { return }
        $json = $text | ConvertFrom-Json
        if ($json.State -eq 'WORKING') {
            $w = $json.Working
            $pct = [math]::Min(100, [math]::Round(100 * $w.Progress, 1))
            $status = "$pct%"
            if ($w.PassCount -gt 1) { $status = "pass $($w.Pass) of $($w.PassCount), $status" }
            if ($w.RateAvg -gt 0) { $status += ", $([math]::Round($w.RateAvg, 1)) fps" }
            if ($w.ETASeconds -gt 0) { $status += ", $(Format-VpDuration ([timespan]::FromSeconds($w.ETASeconds))) left" }
            Write-Progress -Id 1 -Activity $Activity -Status $status -PercentComplete ([int]$pct)
        }
        elseif ($json.State -eq 'MUXING') { Write-Progress -Id 1 -Activity $Activity -Status 'Muxing' -PercentComplete 100 }
    }
    Write-Progress -Id 1 -Activity $Activity -Completed
}
#endregion

<#
.SYNOPSIS
Synopsis
.DESCRIPTION
Description
.EXAMPLE
Example 1
.EXAMPLE
Example 2
.PARAMETER SourceDirectory
Param 1
.PARAMETER DestinationDirectory
Param 2
.PARAMETER MinLengthMins
Param 3
#>
function Invoke-MakeMkv {
    [cmdletbinding(SupportsShouldProcess=$true)]
    param(
        [parameter(Position=0,ValueFromPipeline=$true)]
        [string]$SourceDirectory = 'D:\',
        [string]$DestinationDirectory = 'C:\Users\tony\Desktop\Video\_tmp\.rip\MakeMKV',
        [int]$MinLengthSeconds = 5,
        [switch]$NoDedupe,
        [switch]$SkipUpdateCheck,
        # Log file, or folder for an auto-named one; '' for none (see the Output and logging region)
        [string]$LogFile = $script:DefaultLogDirectory
    )

    if (!$SkipUpdateCheck) { Confirm-VideoToolUpdate }

    if ($SourceDirectory -match "^([A-Za-z]{1}:)\\?$") {
        $discRoot = "$($Matches[1])\"
        $driveInfoRaw = & makemkvcon64 -r --cache=1 info disc:9999 | Select-String "DRV:.*\`"$($matches.1)\`"$"
        $driveInfo = $driveInfoRaw -split ','
        $driveIndex = $driveInfo[0] -replace 'DRV:', ''
        $volumeName = $driveInfo[5] -replace '"', ''
        $destinationFolderName = $volumeName
        $sourceArg += "disc:$driveIndex"
    }
    else {
        $sourceArg += "file:$SourceDirectory"
        $destinationFolderName = Split-Path $SourceDirectory.TrimEnd('\') -Leaf
        $discRoot = $SourceDirectory
    }
    $vpLogFile = Resolve-VpLogFile $PSBoundParameters $LogFile "$destinationFolderName rip"
    Write-VpLog "Ripping '$destinationFolderName' with MakeMKV" -Level Step
    if ($driveIndex) { Write-VpLog "Drive index $driveIndex, volume name '$volumeName'" }

    $fullWorkingPath = (Join-Path $DestinationDirectory $destinationFolderName)
    if (Test-Path $fullWorkingPath) {
        $destinationFolderName = "$destinationFolderName $(Get-Date -Format 'yyyyMMdd_HHmmss')"
        $fullWorkingPath = (Join-Path $DestinationDirectory $destinationFolderName)
    }
    New-Item -Path $fullWorkingPath -ItemType Directory | Out-Null

    Write-Progress -Id 1 -Activity "Ripping '$destinationFolderName'" -Status 'Scanning disc titles'
    $infoLines = @(& makemkvcon64 -r --cache=1 --minlength=0 info $sourceArg)
    $titles = Get-MakeMkvTitle $infoLines
    Write-Progress -Id 1 -Activity "Ripping '$destinationFolderName'" -Completed

    # Recorded in disc.json for Rename-DiscExtra: which playlist each MKV came from, and the disc's TheDiscDB identifiers
    $discIds = Get-VpDiscId $discRoot
    $discName = @($infoLines | Where-Object { $_ -match '^CINFO:2,\d+,"(.*)"$' } | ForEach-Object { $Matches[1] })[0]
    if ($discIds) {
        Write-VpLog "Disc identifiers: content hash $($discIds.ContentHash), disc id $($discIds.GlobalDiscId)"
        $known = Get-VpTheDiscDbDisc $discIds.GlobalDiscId $discIds.ContentHash
        Write-VpLog $(if ($known) { "TheDiscDB knows this disc: $($known.Movie), $($known.Release) / $($known.Disc)" } else { "Disc not in TheDiscDB" }) -Level Info
    }

    # --minlength must match the info scan above (0): MakeMKV renumbers titles when it filters them out, which would shift every title id
    $baseArgs = '-r', '--decrypt', '--directio=true', '--cache=1024', '--minlength=0', 'mkv', '--progress=-same', $sourceArg
    if ($titles) {
        $selected = @(if ($NoDedupe) { $titles | Where-Object { $_.Seconds -ge $MinLengthSeconds } }
                      else { Select-MakeMkvTitle $titles -MinLengthSeconds $MinLengthSeconds })
        Write-VpLog "$($selected.Count) of $(@($titles).Count) titles to rip" -Level Info
        $rips = @($selected | ForEach-Object { [pscustomobject]@{ Label = "title $($_.Id) ($([timespan]::FromSeconds($_.Seconds).ToString('h\:mm\:ss')))"; Args = $baseArgs + $_.Id + $fullWorkingPath } })
    }
    else {
        Write-VpLog "Could not read title list, ripping all titles" -Level Warn
        $rips = @([pscustomobject]@{ Label = 'all titles'; Args = $baseArgs + 'all' + $fullWorkingPath })
    }

    $failedRips = 0; $n = 0
    foreach ($rip in $rips) {
        $n++
        Write-VpLog "[COMMAND] makemkvcon64 $($rip.Args)"
        if ($PSCmdlet.ShouldProcess("$($rip.Args)", "MakeMkvCon64")) {
            $started = Get-Date
            Invoke-VpMakeMkvCon $rip.Args -Activity "Ripping $($rip.Label) - $n of $($rips.Count)"
            if ($LASTEXITCODE -ne 0) {
                Write-VpLog "makemkvcon64 exited with code $LASTEXITCODE for $($rip.Label)" -Level Warn
                $failedRips++
            }
            else { Write-VpLog "Ripped $($rip.Label) in $(Format-VpDuration ((Get-Date) - $started)) ($n of $($rips.Count))" -Level Info }
        }
    }

    if (!$WhatIfPreference -and $titles) {
        $ripIds = @($selected | ForEach-Object Id)
        [pscustomobject]@{
            Volume       = $volumeName
            DiscName     = $discName
            Format       = $discIds.Format
            ContentHash  = $discIds.ContentHash
            GlobalDiscId = $discIds.GlobalDiscId
            Ripped       = (Get-Date).ToString('s')
            Titles       = @($titles | Select-Object Id, Name, Duration, Seconds, SourceFile, Segments, OutputFile, @{ n = 'Ripped'; e = { $_.Id -in $ripIds } })
        } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $fullWorkingPath 'disc.json') -Encoding utf8
    }

    # Not emitting the path stops a piped Invoke-Handbrake from encoding a partial rip
    if ($failedRips) {
        throw "$failedRips rip(s) failed, see warnings above$(if ($vpLogFile) { " and the log ($vpLogFile)" }). Files so far are in '$fullWorkingPath'"
    }
    if (!$WhatIfPreference -and $selected) {
        $ripped = @(Get-ChildItem $fullWorkingPath -Filter *.mkv).Count
        if ($ripped -lt @($selected).Count) {
            Write-VpLog "Expected $(@($selected).Count) files but found $ripped in '$fullWorkingPath'" -Level Warn
        }
    }

    Write-VpLog "Rip finished: $fullWorkingPath" -Level Done
    Write-Output $fullWorkingPath
}

# Parses `makemkvcon -r info` output (TINFO lines) into one object per title
function Get-MakeMkvTitle {
    param(
        [string[]]$InfoLines
    )

    $fields = @{}
    foreach ($line in $InfoLines) {
        if ($line -match '^TINFO:(\d+),(\d+),\d+,"(.*)"$') {
            $id = [int]$matches[1]
            if (!$fields.ContainsKey($id)) { $fields[$id] = @{} }
            $fields[$id][[int]$matches[2]] = $matches[3]
        }
    }

    foreach ($id in ($fields.Keys | Sort-Object)) {
        $f = $fields[$id]
        [pscustomobject]@{
            Id         = $id
            Name       = $f[2]    # the disc's own name for the title, e.g. "SF_06_Unstoppable" (often empty)
            Duration   = $f[9]
            Seconds    = [int][TimeSpan]::Parse($f[9]).TotalSeconds
            Bytes      = [int64]$f[11]
            Chapters   = [int]$f[8]
            SourceFile = $f[16]   # playlist (Blu-ray, e.g. "00800.mpls") or title set (DVD) it comes from
            Segments   = $f[26]   # source clip numbers, e.g. "7,2"
            OutputFile = $f[27]   # the MKV it is ripped to
        }
    }
}

# Drops titles that would just rip the same video twice, and titles shorter than MinLengthSeconds
function Select-MakeMkvTitle {
    param(
        [pscustomobject[]]$Title,
        [int]$MinLengthSeconds
    )

    # Same clips, length and size: playlist variants of one title. Keep the one with the most chapters.
    $kept = $Title | Group-Object { "$($_.Segments)|$($_.Seconds)|$($_.Bytes)" } | ForEach-Object {
        $winner, $rest = $_.Group | Sort-Object @{ Expression = 'Chapters'; Descending = $true }, Id
        foreach ($t in $rest) {
            Write-VpLog "Skipping title $($t.Id) - duplicate of title $($winner.Id)"
        }
        $winner
    }

    # "Play all" playlists: every clip already exists as its own title
    $singleClips = $kept | Where-Object { $_.Segments -notmatch ',' } | ForEach-Object { $_.Segments }
    $kept = $kept | Where-Object {
        $isPlayAll = $_.Segments -match ',' -and !($_.Segments -split ',' | Where-Object { $_ -notin $singleClips })
        if ($isPlayAll) {
            Write-VpLog "Skipping title $($_.Id) - plays clips $($_.Segments), each ripped as its own title"
        }
        !$isPlayAll
    }

    $kept | Where-Object {
        if ($_.Seconds -lt $MinLengthSeconds) {
            Write-VpLog "Skipping title $($_.Id) - $($_.Seconds)s is under the $($MinLengthSeconds)s minimum"
        }
        $_.Seconds -ge $MinLengthSeconds
    }
}

function Confirm-EnglishCode {
    param(
        [parameter(Mandatory=$true)]
        [string]$code
    )
    if ($code -in 'en', 'eng', 'en-us') {
        return $true
    }
    else {
        return $false
    }
}

function Get-HandbrakeAudioPlan {
    <#
    Decides what HandBrake does with each audio track. Every source track is kept, in order, except that a
    track Plex on Xbox can't use well gets an AC3 version placed in front of it:
      - Atmos (TrueHD Atmos, or E-AC-3 named Atmos) and 7.1 lossless (TrueHD, DTS-HD MA, FLAC, PCM): the
        original is passed through, preceded by an AC3 5.1 version made from it - unless the file already has
        an AC3/E-AC-3 5.1 track in the same language, which is then moved in front of it instead.
      - AC3, E-AC-3 and AAC are passed through unchanged (re-encoding a lossy track only loses quality).
      - Everything else (DTS, 5.1/2.0 lossless, MP2, ...) is converted to AC3 (5.1 max).
    The first output track is the default, so Plex picks the AC3 5.1 track rather than the passthrough.
    Returns @{ Tracks = '1,1,2'; Encoders = 'ac3,copy:truehd,copy:ac3'; Summary = '...' } or $null if no audio.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)
    $audio = @((& mkvmerge -J $Path | ConvertFrom-Json).tracks | Where-Object { $_.type -eq 'audio' })
    if (!$audio) { return $null }
    $copyFor = @{ 'TrueHD' = 'copy:truehd'; 'DTS-HD Master Audio' = 'copy:dtshd'; 'FLAC' = 'copy:flac'; 'PCM' = 'copy:pcm' }
    $items = for ($i = 0; $i -lt $audio.Count; $i++) {
        $t = $audio[$i]
        $codec = "$($t.codec)"
        $channels = [int]$t.properties.audio_channels
        $lossless = $copyFor.Keys | Where-Object { $codec -like "$_*" } | Select-Object -First 1
        [pscustomobject]@{
            Index    = $i + 1
            Lang     = "$($t.properties.language)"
            Codec    = $codec
            Channels = $channels
            Atmos    = ($codec -match 'Atmos') -or ($codec -match 'E-AC-3' -and "$($t.properties.track_name)" -match 'Atmos')
            Lossless = $lossless
            IsAc3    = $codec -match '^(AC-3|E-AC-3)' -and $codec -notmatch 'Atmos'
            Name     = ("$($t.properties.track_name)" -replace ',', ' -') -creplace '^commentary', 'Commentary'
        }
    }
    # Track names: HandBrake otherwise copies the source name onto converted tracks ("DTS-HD MA 5.1" on an AC3
    # track) and names unnamed tracks after a stereo mixdown ("Stereo" on a 7.1 TrueHD track)
    $layout = { param($ch) switch ($ch) { 1 { '1.0' } 2 { '2.0' } 6 { '5.1' } 8 { '7.1' } default { "$($ch)ch" } } }
    $passName = {
        param($t)
        if ($t.Name) { return $t.Name }
        $c = switch -Regex ($t.Codec) { '^E-AC-3' { 'Dolby Digital Plus' } '^AC-3' { 'Dolby Digital' } default { $t.Codec -replace ' Master Audio', ' MA' } }
        "$c $(& $layout $t.Channels)"
    }
    $ac3Name = {
        param($t)
        # keep a descriptive source name (e.g. "Commentary with ..."), not one describing the old format
        if ($t.Name -and $t.Name -notmatch '(?i)dts|truehd|atmos|pcm|flac|master|dolby|surround|stereo|mono|\d\.\d') { return $t.Name }
        "Dolby Digital $(& $layout ([math]::Min($t.Channels, 6)))"
    }
    $used = @{}
    $tracks = @(); $encoders = @(); $names = @(); $summary = @()
    foreach ($t in $items) {
        if ($used[$t.Index]) { continue }
        $keepBig = $t.Atmos -or ($t.Lossless -and $t.Channels -gt 6)
        if ($keepBig) {
            $passthru = if ($t.Lossless) { $copyFor[$t.Lossless] } else { 'copy:eac3' }
            $compat = $items | Where-Object { !$used[$_.Index] -and $_.Index -ne $t.Index -and $_.IsAc3 -and $_.Channels -ge 6 -and $_.Lang -eq $t.Lang } | Select-Object -First 1
            if ($compat) {
                $tracks += $compat.Index; $encoders += $(if ($compat.Codec -match 'E-AC-3') { 'copy:eac3' } else { 'copy:ac3' }); $names += & $passName $compat
                $summary += "$($compat.Index) $($compat.Lang) $($compat.Codec) $($compat.Channels)ch: copy (moved in front of track $($t.Index))"
                $used[$compat.Index] = $true
            }
            else {
                $tracks += $t.Index; $encoders += 'ac3'; $names += & $ac3Name $t
                $summary += "$($t.Index) $($t.Lang) $($t.Codec) $($t.Channels)ch: AC3 5.1 version"
            }
            $tracks += $t.Index; $encoders += $passthru; $names += & $passName $t
            $summary += "$($t.Index) $($t.Lang) $($t.Codec) $($t.Channels)ch: $passthru"
        }
        elseif ($t.Lossless -and ($companion = $items | Where-Object {
                    $_.Index -eq $t.Index + 1 -and !$used[$_.Index] -and $_.IsAc3 -and $_.Channels -eq $t.Channels -and $_.Lang -eq $t.Lang })) {
            # Discs often follow a lossless 5.1 track with a Dolby Digital version of the same mix. Converting the
            # lossless track to AC3 as well would leave two copies of that mix, so keep only the disc's own version.
            $enc = if ($companion.Codec -match '^E-AC-3') { 'copy:eac3' } else { 'copy:ac3' }
            $name = & $ac3Name $t
            if ($name -like 'Dolby Digital *') { $name = & $passName $companion }
            $tracks += $companion.Index; $encoders += $enc; $names += $name
            # one summary line per output track (the names are appended by position below)
            $summary += "$($companion.Index) $($companion.Lang) $($companion.Codec) $($companion.Channels)ch: $enc (same mix as track $($t.Index) $($t.Codec), which is dropped)"
            $used[$companion.Index] = $true
        }
        elseif ($t.Codec -match '^(AC-3|E-AC-3|AAC)') {
            $enc = switch -Regex ($t.Codec) { '^E-AC-3' { 'copy:eac3' } '^AC-3' { 'copy:ac3' } default { 'copy:aac' } }
            $tracks += $t.Index; $encoders += $enc; $names += & $passName $t
            $summary += "$($t.Index) $($t.Lang) $($t.Codec) $($t.Channels)ch: $enc"
        }
        else {
            $tracks += $t.Index; $encoders += 'ac3'; $names += & $ac3Name $t
            $summary += "$($t.Index) $($t.Lang) $($t.Codec) $($t.Channels)ch: ac3"
        }
        $used[$t.Index] = $true
    }
    for ($i = 0; $i -lt $summary.Count; $i++) { $summary[$i] += " '$($names[$i])'" }
    @{ Tracks = $tracks -join ','; Encoders = $encoders -join ','; Names = $names -join ','; Summary = $summary }
}

function Invoke-Handbrake {
    [cmdletbinding(SupportsShouldProcess=$true)]
    param(
        [parameter(Position=0,ValueFromPipeline=$true)]
        [string]$SourceDirectory,
        [Parameter(Position=1)]
        [string]$DestinationDirectory = 'C:\Users\tony\Desktop\Video\_tmp\.rip\Handbrake',
        [string[]]$AudioLang,
        [string[]]$SubtitleLang,
        [int]$MinLengthMins,
        [int]$MaxLengthMins,
        [switch]$SkipUpdateCheck,
        # Log file, or folder for an auto-named one; '' for none (see the Output and logging region)
        [string]$LogFile = $script:DefaultLogDirectory
    )
    # Encodes only, and outputs the folder it encoded into: subtitles (Add-OcrSubtitle) and naming
    # (Rename-DiscExtra) are separate steps, all run in turn by Invoke-DiscRip.

    if (!$SkipUpdateCheck) { Confirm-VideoToolUpdate }

    if (Test-Path $SourceDirectory) {
        $sourceDirectoryName = (Get-Item $SourceDirectory).Name
    }
    else {
        throw "Source directory '$SourceDirectory' not found"
    }
    # https://handbrake.fr/docs/en/latest/cli/cli-options.html
    # https://handbrake.fr/docs/en/latest/technical/official-presets.html
    $vpLogFile = Resolve-VpLogFile $PSBoundParameters $LogFile "$sourceDirectoryName encode"
    $sources = @(Get-ChildItem $SourceDirectory -Filter *.mkv)
    Write-VpLog "Encoding '$sourceDirectoryName' with HandBrake ($($sources.Count) file(s))" -Level Step
    $filesToProcess = @(); $n = 0
    $sources |
        ForEach-Object {
            $n++
            Write-VpLog "Inspecting '$_'"
            
            $doAdd = $true
            if ($MinLengthMins -or $MaxLengthMins) {
                $durationMs = (& mediainfo $_.FullName --Inform='General;%Duration%')
                $durationMinutes = [Math]::Round($durationMs / 1000 / 60, 2)

                if ($MinLengthMins -and $durationMinutes -lt $MinLengthMins) {
                    $doAdd = $false
                }
                if ($doAdd -and $MaxLengthMins -and $durationMinutes -gt $MaxLengthMins) {
                    $doAdd = $false
                }    
                if (!$doAdd) {
                    Write-VpLog "Skipping '$($_.Name)' - $($durationMinutes)m outside of target range"
                }
            }
            
            if ($doAdd) {
                $numAudio = mediainfo --Inform='General;%AudioCount%' $_.FullName
                if (!$numAudio) { $numAudio = 0 }
                $audioLangs = (mediainfo --Inform='Audio;%Language%,' $_.FullName) -split ','
                Write-VpLog "Found $numAudio audio tracks - $audioLangs"
                
                $includeAudioTracks = @()
                #$includeAudioTracks = @(1) # always include the first track (usually will be the original language on foreign films)
                #$isFirstAudioTrackEnglish = $false
                for ($i = 1; $i -le $numAudio; $i++) {
                    $index = $i - 1
                    #if ($audioLangs[$index]) {
                        #if (Confirm-EnglishCode($audioLangs[$index])) {
                        #    if ($i -eq 1) { 
                        #        $isFirstAudioTrackEnglish = $true 
                        #    }
                        #    else {
                                $includeAudioTracks += $i
                        #    }
                            #break
                        #}
                    #}
                }
    
                $numSubtitle = mediainfo --Inform='General;%TextCount%' $_.FullName
                if (!$numSubtitle) { $numSubtitle = 0 }
                $subtitleLangs = (mediainfo --Inform='Text;%Language%,' $_.FullName) -split ','
                Write-VpLog "Found $numSubtitle subtitle tracks - $subtitleLangs"
    
                # All subtitle tracks are kept, including ones with no language tag (which used to be dropped)
                $includeSubtitleTracks = if ([int]$numSubtitle -gt 0) { @(1..[int]$numSubtitle) } else { @() }

                $videoFormat, $scanType, $bitDepth, $hdrFormat, $width = ((mediainfo --Inform='Video;%Format%|%ScanType%|%BitDepth%|%HDR_Format%|%Width%' $_.FullName) | Select-Object -First 1) -split '\|'
                $isHighBitDepth = ([int]$bitDepth -gt 8) -or [bool]$hdrFormat
                $isUhd = [int]$width -gt 1920
                # MediaInfo reports no scan type for HEVC (UHD Blu-ray is progressive-only), so treat it as progressive.
                # Otherwise only an explicit "Progressive" skips decomb; unknown/empty is treated as possibly interlaced.
                $needsDecomb = -not ($scanType -eq 'Progressive' -or $videoFormat -eq 'HEVC')
                Write-VpLog "Video $videoFormat, scan type '$scanType', bit depth '$bitDepth', HDR '$hdrFormat'"

                $fullDestinationDirectory = Join-Path $DestinationDirectory $sourceDirectoryName
                if (!(Test-Path $fullDestinationDirectory)) {
                    New-Item -Path $fullDestinationDirectory -ItemType Directory | Out-Null
                }
                $fullDestinationPath = Join-Path $fullDestinationDirectory $_.Name
        
                ### Source Options
                    $handbrakeArgs = @()
                    #$handbrakeArgs += "--verbose"
                    $handbrakeArgs += "--input", $_.FullName        # source file
        
                ### Destination Options
                    $handbrakeArgs += "--output", $fullDestinationPath # destination file
                    $handbrakeArgs += "--format", "av_mkv"        # container file type
                    $handbrakeArgs += "--markers"                 # add chapter markers
        
                ### Video Options
                    # 10-bit encode for HDR / >8-bit sources so PQ gradients don't band; plain 8-bit x265 otherwise for device compatibility
                    $handbrakeArgs += "--encoder", $(if ($isHighBitDepth) { "x265_10bit" } else { "x265" })
                    # video quality (lower is better but larger). RF 24 visibly smoothed film grain in side-by-side
                    # tests on a TV (Lost in Translation: 1.3 Mbps); RF 20 stayed close to the Blu-ray at ~3.4 Mbps.
                    $handbrakeArgs += "--quality", "20.0"
                    $handbrakeArgs += "--cfr"                # constant framerate
                    # Matches the 4K encodes that play reliably in Plex on Xbox Series X (Level 5.1 Main tier,
                    # 40 Mbps VBV cap, closed GOPs). Without these, HandBrake signalled High tier with a 130 Mbps VBV.
                    # Dolby Vision is passed through (HandBrake's default); the Xbox plays the HDR10 base layer.
                    $x265Opts = @("no-open-gop", "keyint=250", "min-keyint=23")
                    if ($isUhd) {
                        $handbrakeArgs += "--encoder-level", "5.1"
                        $x265Opts += "high-tier=0", "vbv-maxrate=40000", "vbv-bufsize=40000"
                    }
                    $handbrakeArgs += "--encopts", ($x265Opts -join ':')
        
                ### Audio Options
                    # All tracks kept; Atmos / 7.1 lossless passed through behind an AC3 5.1 default (see Get-HandbrakeAudioPlan)
                    $audioPlan = Get-HandbrakeAudioPlan $_.FullName
                    if ($audioPlan) {
                        $audioPlan.Summary | ForEach-Object { Write-VpLog "  audio $_" }
                        $handbrakeArgs += "--audio", $audioPlan.Tracks
                        $handbrakeArgs += "--aencoder", $audioPlan.Encoders
                        $handbrakeArgs += "--aname", $audioPlan.Names
                        $handbrakeArgs += "--audio-fallback", "ac3"   # if a passthrough isn't possible
                    }
        
                ### Picture Settings
                    $handbrakeArgs += "--crop", "0:0:0:0"
                    $handbrakeArgs += "--loose-anamorphic"
        
                ### Filters
                    if ($needsDecomb) {
                        $handbrakeArgs += "--decomb=bob"
                    }
        
                ### Subtitle Options
                    if ($numSubtitle -gt 0) {
                        # if ($firstAudioTrackIsEnglish) {
                        #     $handbrakeArgs += "--subtitle", "scan,$($includeSubtitleTracks -join ',')" # forced subtitle scan if first track is english
                        #     $handbrakeArgs += "--subtitle-burned", "scan"
                        #     $handbrakeArgs += "--native-language", "eng"
                        # }
                        # else {
                            $handbrakeArgs += "--subtitle", ($includeSubtitleTracks -join ',')
                        # }
                    }
                
                $filesToProcess += $_.FullName
                Write-VpLog "[COMMAND] HandBrakeCLI $handbrakeArgs"
                if ($PSCmdlet.ShouldProcess("$handbrakeArgs", "HandBrakeCli")) {
                    $started = Get-Date
                    Write-VpLog "Encoding '$($_.Name)' ($n of $($sources.Count))" -Level Info
                    Invoke-VpHandbrakeCli $handbrakeArgs -Activity "Encoding '$($_.Name)' - $n of $($sources.Count)"
                    if ($LASTEXITCODE -eq 0) {
                        $gb = { param($f) [math]::Round((Get-Item -LiteralPath $f).Length / 1GB, 2) }
                        Write-VpLog "  done in $(Format-VpDuration ((Get-Date) - $started)): $(& $gb $_.FullName) GB -> $(& $gb $fullDestinationPath) GB" -Level Info
                        Copy-SubtitleFlag -Source $_.FullName -Output $fullDestinationPath
                    }
                    else {
                        Write-VpLog "HandBrakeCLI exited with code $LASTEXITCODE for '$($_.Name)'. Last log lines:`n$($script:HandbrakeTail -join "`n")" -Level Warn
                    }
                }
            }
        }
    $outputDirectory = Join-Path $DestinationDirectory $sourceDirectoryName
    Write-VpLog "Processed $($filesToProcess.Count) file(s) into '$outputDirectory'" -Level Done
    if (!$WhatIfPreference -and (Test-Path -LiteralPath $outputDirectory)) {
        # MakeMKV's record of the disc, for Rename-DiscExtra
        $sidecar = Join-Path $SourceDirectory 'disc.json'
        if (Test-Path -LiteralPath $sidecar) { Copy-Item -LiteralPath $sidecar -Destination $outputDirectory -Force }
        Write-Output $outputDirectory
    }
}

function Copy-SubtitleFlag {
    # HandBrake drops the forced/default flags and names of subtitle tracks it passes through, so a forced track
    # (e.g. alien-language dialogue) would no longer show automatically. Copies them back from the source by position.
    param([string]$Source, [string]$Output)
    $s = @((& mkvmerge -J $Source | ConvertFrom-Json).tracks | Where-Object type -eq 'subtitles')
    $o = @((& mkvmerge -J $Output | ConvertFrom-Json).tracks | Where-Object type -eq 'subtitles')
    if (!$s -or $s.Count -ne $o.Count) {
        if ($s) { Write-VpLog "Subtitle flags not copied: $($o.Count) subtitle tracks in output vs $($s.Count) in source" -Level Warn }
        return
    }
    $editArgs = @()
    for ($i = 0; $i -lt $s.Count; $i++) {
        $p = $s[$i].properties
        $editArgs += '--edit', "track:s$($i + 1)", '--set', "flag-forced=$([int][bool]$p.forced_track)", '--set', "flag-default=$([int][bool]$p.default_track)"
        if ($p.track_name) { $editArgs += '--set', "name=$($p.track_name)" }
    }
    $log = & mkvpropedit $Output @editArgs 2>&1
    $log | ForEach-Object { Write-VpLog "mkvpropedit: $_" }
    if ($LASTEXITCODE -ge 2) { Write-VpLog "mkvpropedit failed: $($log | Select-Object -Last 2)" -Level Warn }
    $global:LASTEXITCODE = 0
}

function Test-ReencodeOutput {
    # Compares a re-encode with its source. Returns the problems found (empty = OK) and some stats.
    param([string]$Source, [string]$Output, [int]$ExpectedAudio)
    $problems = @()
    if (!(Test-Path -LiteralPath $Output)) { return @{ Problems = @('output file missing') } }
    $s = & mkvmerge -J $Source | ConvertFrom-Json
    $o = & mkvmerge -J $Output | ConvertFrom-Json
    if (!$o.tracks) { return @{ Problems = @('output unreadable by mkvmerge') } }
    $sDur = [double]$s.container.properties.duration / 1e9
    $oDur = [double]$o.container.properties.duration / 1e9
    if ([math]::Abs($sDur - $oDur) -gt 3) { $problems += "duration $([math]::Round($oDur))s vs source $([math]::Round($sDur))s" }
    $sv = @($s.tracks | Where-Object type -eq 'video')[0]; $ov = @($o.tracks | Where-Object type -eq 'video')[0]
    if ("$($sv.properties.pixel_dimensions)" -ne "$($ov.properties.pixel_dimensions)") { $problems += "video $($ov.properties.pixel_dimensions) vs source $($sv.properties.pixel_dimensions)" }
    $oa = @($o.tracks | Where-Object type -eq 'audio').Count
    if ($ExpectedAudio -and $oa -ne $ExpectedAudio) { $problems += "$oa audio tracks, expected $ExpectedAudio" }
    $ss = @($s.tracks | Where-Object type -eq 'subtitles').Count; $os = @($o.tracks | Where-Object type -eq 'subtitles').Count
    if ($os -lt $ss) { $problems += "$os subtitle tracks vs $ss in source" }
    # Chapters: compare start times, not counts. MakeMKV rips of branching discs can list every chapter twice
    # (1 ms apart) and HandBrake merges those; it can also drop a last chapter that starts in the end credits.
    $chapterTimes = {
        param($path)
        $tmp = [IO.Path]::GetTempFileName()
        try {
            & mkvextract $path chapters --simple $tmp 2>&1 | Out-Null
            $times = @(Get-Content $tmp | Where-Object { $_ -match '^CHAPTER\d+=(.+)$' } | ForEach-Object { ([timespan]$Matches[1]).TotalSeconds } | Sort-Object)
            $unique = @(); foreach ($t in $times) { if ($unique.Count -eq 0 -or $t - $unique[-1] -gt 1) { $unique += $t } }
            , $unique
        }
        finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
    }
    $sc = & $chapterTimes $Source
    if ($sc.Count -gt 1) {
        $oc = & $chapterTimes $Output
        $missing = @($sc | Where-Object { $t = $_; @($oc | Where-Object { [math]::Abs($_ - $t) -le 1 }).Count -eq 0 })
        $missingLast = $missing.Count -eq 1 -and $missing[0] -eq $sc[-1] -and $sDur - $missing[0] -lt 300
        if ($missing -and !$missingLast) { $problems += "$($missing.Count) of $($sc.Count) chapters missing (first at $([timespan]::FromSeconds($missing[0]).ToString('hh\:mm\:ss')))" }
    }
    @{
        Problems = $problems
        SourceGB = [math]::Round((Get-Item -LiteralPath $Source).Length / 1GB, 2)
        OutputGB = [math]::Round((Get-Item -LiteralPath $Output).Length / 1GB, 2)
        Audio    = @($o.tracks | Where-Object type -eq 'audio' | ForEach-Object { "$($_.properties.language) $($_.codec) $($_.properties.audio_channels)ch$(if ($_.properties.default_track) { ' default' })" })
        Subs     = @($o.tracks | Where-Object type -eq 'subtitles' | ForEach-Object { "$($_.properties.language) $($_.codec)$(if ($_.properties.default_track) { ' default' })" })
    }
}

function Invoke-ReencodeQueue {
    <#
    Re-encodes a queue of movies with Invoke-Handbrake's settings (plus OCR'd SRT subtitles), resumably.
    SourceRoot holds one folder per movie (named as in the library) with the movie's MKV in it. Each movie is
    encoded into DestinationRoot\_inprogress\<movie>, checked against its source (duration, resolution,
    audio/subtitle tracks, chapters), then moved to DestinationRoot\<movie> with a reencode.json record.
    Re-running skips movies that are already done and restarts any that were interrupted.
    Failed checks leave the output in _inprogress for inspection and move on to the next movie.
    #>
    [cmdletbinding(SupportsShouldProcess = $true)]
    param(
        [string]$SourceRoot = 'F:\tmp\reencode\source',
        [string]$DestinationRoot = 'F:\tmp\reencode\done',
        [int]$Limit,                    # stop after this many movies have been encoded in this run
        [switch]$SkipOcrSubtitles,
        [switch]$SkipUpdateCheck,
        # Log file, or folder for an auto-named one; '' for none (see the Output and logging region)
        [string]$LogFile = $script:DefaultLogDirectory
    )
    if (!$SkipUpdateCheck) { Confirm-VideoToolUpdate }
    $vpLogFile = Resolve-VpLogFile $PSBoundParameters $LogFile 'reencode queue'
    $work = Join-Path $DestinationRoot '_inprogress'
    $movies = @(Get-ChildItem -LiteralPath $SourceRoot -Directory | Sort-Object Name)
    $results = @(); $count = 0
    foreach ($movie in $movies) {
        $doneDir = Join-Path $DestinationRoot $movie.Name
        if (Test-Path -LiteralPath (Join-Path $doneDir 'reencode.json')) { Write-VpLog "Already done: $($movie.Name)"; continue }
        if ($Limit -and $count -ge $Limit) { Write-VpLog "Limit of $Limit reached" -Level Info; break }
        $sources = @(Get-ChildItem -LiteralPath $movie.FullName -Filter *.mkv -File)
        if (!$sources) { Write-VpLog "No MKV in $($movie.FullName)" -Level Warn; continue }
        if (!$PSCmdlet.ShouldProcess($movie.Name, 'Re-encode')) { continue }
        $count++
        $workDir = Join-Path $work $movie.Name
        if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force }   # left over from an interrupted run
        $started = Get-Date
        Write-VpLog "=== [$count] $($movie.Name) - started $($started.ToString('HH:mm'))" -Level Step
        $plans = @{}; foreach ($src in $sources) { $plans[$src.Name] = Get-HandbrakeAudioPlan $src.FullName }
        Invoke-Handbrake -SourceDirectory $movie.FullName -DestinationDirectory $work -SkipUpdateCheck | Out-Null
        if (!$SkipOcrSubtitles -and (Test-Path -LiteralPath $workDir)) { Add-OcrSubtitle $workDir }

        $files = foreach ($src in $sources) {
            $expected = if ($plans[$src.Name]) { @($plans[$src.Name].Tracks -split ',').Count } else { 0 }
            $check = Test-ReencodeOutput -Source $src.FullName -Output (Join-Path $workDir $src.Name) -ExpectedAudio $expected
            [pscustomobject]@{ File = $src.Name; SourceGB = $check.SourceGB; OutputGB = $check.OutputGB; Audio = $check.Audio; Subtitles = $check.Subs; Problems = $check.Problems }
        }
        $minutes = [math]::Round(((Get-Date) - $started).TotalMinutes)
        $bad = @($files | Where-Object { $_.Problems })
        if ($bad) {
            $bad | ForEach-Object { Write-VpLog "$($movie.Name) / $($_.File): $($_.Problems -join '; ')" -Level Warn }
            Write-VpLog "Left in $workDir for inspection" -Level Warn
            $results += [pscustomobject]@{ Movie = $movie.Name; Status = 'FAILED'; SourceGB = ($files | Measure-Object SourceGB -Sum).Sum; OutputGB = ($files | Measure-Object OutputGB -Sum).Sum; Minutes = $minutes }
            continue
        }
        if (Test-Path -LiteralPath $doneDir) { Remove-Item -LiteralPath $doneDir -Recurse -Force }
        New-Item -ItemType Directory -Path $DestinationRoot -Force | Out-Null
        Move-Item -LiteralPath $workDir -Destination $doneDir
        [pscustomobject]@{ Movie = $movie.Name; Finished = (Get-Date).ToString('s'); Minutes = $minutes; Files = $files } |
            ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $doneDir 'reencode.json') -Encoding utf8
        $src = ($files | Measure-Object SourceGB -Sum).Sum; $out = ($files | Measure-Object OutputGB -Sum).Sum
        Write-VpLog "=== Done: $($movie.Name) - $src GB -> $out GB ($([math]::Round(100 * (1 - $out / $src)))% smaller) in $minutes min" -Level Done
        $results += [pscustomobject]@{ Movie = $movie.Name; Status = 'OK'; SourceGB = $src; OutputGB = $out; Minutes = $minutes }
    }
    $results
}

#region OCR subtitles
# Fixes left over after Subtitle Edit's OCR-fix rules: nOCR misreads seen on Blu-ray subtitle fonts.
# Applied in order; English only.
$script:OcrTextFixes = [ordered]@{
    "(?<=[A-Za-z])! (?=(s|m|t|ll|re|ve|d)\b)" = "'"    # I! m -> I'm   (apostrophe read as '!')
    '\*\*'                                     = '--'   # you** -> you--
    '(?<=\w)\*(?=\w)'                          = '-'    # now*legendary -> now-legendary
    '(?m)^(<i>)?\*'                            = '$1-'  # *He's passed on -> -He's passed on (dialog dash)
    '\blt\b'                                   = 'It'
    '\blf\b'                                   = 'If'
    '\bln\b'                                   = 'In'
    '\bls\b'                                   = 'Is'
    'ï'                                        = 'i'
}
$script:OcrFceRules = 'FixCommonOcrErrors,FixAloneLowercaseIToUppercaseI,FixUppercaseIInsideWords,FixMisreadQuotes,FixDoubleApostrophes,FixMissingSpaces,FixUnneededSpaces,FixInvalidItalicTags'

# AI proofreading of OCR'd subtitles (headless Claude Code). Corrections are validated before they're applied:
# same line breaks/italics/music notes, and only small edits (OCR misreads, not rewrites).
$script:SubtitleReviewBatchSize = 300
$script:SubtitleReviewSchema = '{"type":"object","properties":{"corrections":{"type":"array","items":{"type":"object","properties":{"id":{"type":"integer"},"original":{"type":"string"},"text":{"type":"string"},"reason":{"type":"string"}},"required":["id","original","text","reason"]}}},"required":["corrections"]}'
$script:SubtitleReviewPrompt = @'
You are proofreading English movie subtitles that were produced by OCR from Blu-ray subtitle images.
Stdin is a JSON array of consecutive cues: {"id": n, "text": "..."}. "\n" separates the lines shown on
screen, <i>...</i> marks italics and ♪ marks song lyrics.

Fix ONLY clear OCR misreads, for example:
- wrong look-alike characters: l/I/1/|, rn/m, cl/d, vv/w, 0/O, 5/S, ii/ü
- a period that should be a comma (or the reverse), e.g. "Well. we went" -> "Well, we went". A period
  followed by a lowercase word inside a cue is almost always a misread comma.
- broken or misplaced apostrophes and quote marks, stray symbols, wrong spacing, words wrongly split or joined

Do NOT change anything else: wording, grammar, slang, dialect, deliberate misspellings, names, lyrics,
profanity, capitalization style, or punctuation that is plausible as written. Keep every "\n", <i>, </i>
and ♪ exactly as they are. Use neighbouring cues for context. If you are not sure a change is an OCR
fix, leave the cue alone. Most cues need no change.

A cue that starts in lowercase often continues the previous cue's sentence; leave it lowercase.

Return only the cues you changed, each with its id, its original text copied exactly, its full corrected
text and a short reason. If you consider a cue and decide to leave it alone, don't include it.
'@

function Get-SrtCue([string]$Text) {
    foreach ($m in [regex]::Matches($Text, '(?ms)^(\d+)\r?\n(\d\d:\d\d:\d\d[,.]\d{3} --> [^\r\n]+)\r?\n(.*?)(?=\r?\n\r?\n|\r?\n?\z)')) {
        [pscustomobject]@{ Id = [int]$m.Groups[1].Value; Timing = $m.Groups[2].Value; Text = $m.Groups[3].Value -replace '\r\n', "`n" }
    }
}

function Set-SrtForcedText {
    # Alien-language lines (Klingon, Vulcan) are often drawn in a stylized font in the full PGS track, which OCR
    # turns into garbage ("TACT! CAL, STANO *Y ON TO-P-OO-S"). If the file also has a forced text track, use its
    # clean text for every OCR cue with the same timing. Returns the replaced cues.
    param([string]$Path, [string]$ForcedPath)
    $toMs = { param($t) $p = $t -split '[:,.]'; (([int]$p[0] * 60 + [int]$p[1]) * 60 + [int]$p[2]) * 1000 + [int]$p[3] }
    $span = { param($timing) $a, $b = $timing -split ' --> '; @((& $toMs $a.Trim()), (& $toMs ($b.Trim() -split ' ')[0])) }
    $forced = @(Get-SrtCue (Get-Content -LiteralPath $ForcedPath -Raw -Encoding utf8) | ForEach-Object {
            $s = & $span $_.Timing; [pscustomobject]@{ Start = $s[0]; End = $s[1]; Text = $_.Text } })
    if (!$forced) { return }
    $cues = @(Get-SrtCue (Get-Content -LiteralPath $Path -Raw -Encoding utf8))
    $changed = foreach ($cue in $cues) {
        $s = & $span $cue.Timing
        $match = $forced | Where-Object { [Math]::Abs($_.Start - $s[0]) -le 40 -and [Math]::Abs($_.End - $s[1]) -le 40 } | Select-Object -First 1
        if ($match -and $match.Text -cne $cue.Text) {
            [pscustomobject]@{ Id = $cue.Id; Timing = $cue.Timing; Old = $cue.Text; New = $match.Text }
            $cue.Text = $match.Text
        }
    }
    if ($changed) {
        $srt = ($cues | ForEach-Object { "$($_.Id)`r`n$($_.Timing)`r`n$($_.Text -replace "`n", "`r`n")`r`n" }) -join "`r`n"
        Set-Content -LiteralPath $Path $srt -Encoding utf8 -NoNewline
    }
    $changed
}

function Test-SrtCommentary {
    # A commentary subtitle track transcribes people talking over the film, so almost none of its cues start with
    # the film's dialogue cues; a second dialogue track (SDH, alternative translation) shares most of them.
    param([string]$Path, [string]$ReferencePath, [double]$MaxShared = 0.2)
    $starts = {
        param($p)
        Get-SrtCue (Get-Content -LiteralPath $p -Raw -Encoding utf8) | ForEach-Object {
            $t = ($_.Timing -split ' --> ')[0] -split '[:,.]'
            [int][Math]::Floor(((([int]$t[0] * 60 + [int]$t[1]) * 60 + [int]$t[2]) * 1000 + [int]$t[3]) / 100)
        }
    }
    $reference = [Collections.Generic.HashSet[int]]::new()
    foreach ($b in & $starts $ReferencePath) { [void]$reference.Add($b - 1); [void]$reference.Add($b); [void]$reference.Add($b + 1) }
    $mine = @(& $starts $Path)
    if ($mine.Count -lt 20 -or $reference.Count -eq 0) { return $false }
    $shared = @($mine | Where-Object { $reference.Contains($_) }).Count / $mine.Count
    $shared -lt $MaxShared
}

function Get-EditDistance([string]$A, [string]$B) {
    $prev = 0..$B.Length
    for ($i = 1; $i -le $A.Length; $i++) {
        $cur = @($i) + (, 0 * $B.Length)
        for ($j = 1; $j -le $B.Length; $j++) {
            $cost = [int]($A[$i - 1] -cne $B[$j - 1])
            $cur[$j] = [Math]::Min([Math]::Min($cur[$j - 1] + 1, $prev[$j] + 1), $prev[$j - 1] + $cost)
        }
        $prev = $cur
    }
    $prev[$B.Length]
}

<#
.SYNOPSIS
Proofreads an OCR'd SRT file with Claude Code (headless) and fixes clear OCR misreads in place.
.DESCRIPTION
Sends the cues in batches to `claude -p` (no tools) and applies the returned corrections only if they keep the
cue's line breaks, italics and music notes and change just a few characters. Timings are never touched.
Applied and rejected corrections are returned (and written to -LogPath, if given).
.EXAMPLE
Invoke-SubtitleReview '.\Movie.en.srt' -LogPath '.\Movie.subtitle-review.txt'
#>
function Invoke-SubtitleReview {
    [cmdletbinding(SupportsShouldProcess = $true)]
    param(
        [parameter(Mandatory, Position = 0)]
        [string]$Path,
        [string]$Model = 'sonnet',
        [string]$LogPath
    )
    if (!(Get-Command claude -CommandType Application -ErrorAction SilentlyContinue)) {
        Write-VpLog "Claude Code ('claude') isn't on PATH; skipping subtitle review" -Level Warn
        return
    }
    $cues = @(Get-SrtCue (Get-Content -LiteralPath $Path -Raw -Encoding utf8))
    if (!$cues) { Write-VpLog "No cues found in '$Path'" -Level Warn; return }

    # A list, not loop output: PowerShell unrolls a single batch into its cues, which sent each cue on its own
    $batches = [Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $cues.Count; $i += $script:SubtitleReviewBatchSize) {
        $batches.Add(@($cues[$i..([Math]::Min($i + $script:SubtitleReviewBatchSize, $cues.Count) - 1)] | ForEach-Object { @{ id = $_.Id; text = $_.Text } }))
    }
    Write-VpLog "Reviewing $($cues.Count) subtitles with Claude ($Model, $($batches.Count) batches)"
    Write-Progress -Id 2 -Activity "Proofreading $($cues.Count) subtitles with Claude" -Status "$($batches.Count) batch(es) of up to $script:SubtitleReviewBatchSize cues"

    $prompt = $script:SubtitleReviewPrompt; $schema = $script:SubtitleReviewSchema
    $runDir = Join-Path $env:TEMP 'fmVideoProcessing\review'   # neutral working folder (no project CLAUDE.md)
    New-Item -ItemType Directory -Path $runDir -Force | Out-Null
    $results = $batches | ForEach-Object -ThrottleLimit 4 -Parallel {
        Set-Location $using:runDir
        $raw = ($_ | ConvertTo-Json -Compress) | claude -p $using:prompt --model $using:Model --tools "" --output-format json `
            --json-schema $using:schema --no-session-persistence --setting-sources "" 2>&1
        try { $r = ($raw -join "`n") | ConvertFrom-Json } catch { $r = $null }
        if (!$r -or $r.is_error -or !$r.structured_output) { [pscustomobject]@{ Error = "$($raw | Select-Object -Last 1)"; Corrections = @() } }
        else { [pscustomobject]@{ Error = $null; Corrections = @($r.structured_output.corrections) } }
    }
    Write-Progress -Id 2 -Activity "Proofreading $($cues.Count) subtitles with Claude" -Completed
    foreach ($e in $results | Where-Object Error) { Write-VpLog "A review batch failed: $($e.Error)" -Level Warn }

    $byId = @{}; foreach ($c in $cues) { $byId[$c.Id] = $c }
    $count = { param($s, $p) ([regex]::Matches($s, [regex]::Escape($p))).Count }
    $byText = $cues | Group-Object Text -CaseSensitive -AsHashTable
    $changes = foreach ($fix in $results.Corrections) {
        # The id can drift by a cue or two; the echoed original text is authoritative
        $original = ($fix.original -replace '\r\n', "`n").Trim()
        $new = ($fix.text -replace '\r\n', "`n").Trim()
        $cue = $byId[[int]$fix.id]
        if (!$cue -or $cue.Text -cne $original) {
            $match = @(if ($byText.ContainsKey($original)) { $byText[$original] })
            if ($match.Count -eq 1) { $cue = $match[0] }
            else {
                # Sometimes only the corrected line of a two-line cue comes back: replace just that line
                $near = @($cues | Where-Object { [Math]::Abs($_.Id - [int]$fix.id) -le 5 -and ($_.Text -split "`n") -ccontains $original })
                $cue = if ($near.Count -eq 1) { $near[0] } else { $null }
                if ($cue) { $new = ($cue.Text -split "`n" | ForEach-Object { if ($_ -ceq $original) { $new } else { $_ } }) -join "`n" }
            }
        }
        if (!$cue) { [pscustomobject]@{ Id = [int]$fix.id; Timing = ''; Old = $original; New = $new; Reason = $fix.reason; Applied = $false; Rejected = 'no matching cue' }; continue }
        if ($new -ceq $cue.Text) { continue }
        $limit = [Math]::Max(4, [int]($cue.Text.Length * 0.2))
        # Case and spacing fixes don't count: some disc fonts make OCR mix up o/O, s/S, c/C, u/U, v/V, w/W and
        # drop spaces throughout ("cOmmander sOnak", "traVelpodisnoW"), and fixing those is safe
        $squash = { param($s) ($s.ToLowerInvariant() -replace '\s', '') }
        $distance = Get-EditDistance (& $squash $cue.Text) (& $squash $new)
        $problem = if ((& $count $new "`n") -ne (& $count $cue.Text "`n")) { 'changes line breaks' }
        elseif ((& $count $new '<i>') -ne (& $count $cue.Text '<i>') -or (& $count $new '</i>') -ne (& $count $cue.Text '</i>')) { 'changes italics' }
        elseif ((& $count $new '♪') -ne (& $count $cue.Text '♪')) { 'changes music notes' }
        elseif ($distance -gt $limit) { "too big an edit ($distance characters)" }
        [pscustomobject]@{ Id = $cue.Id; Timing = $cue.Timing; Old = $cue.Text; New = $new; Reason = $fix.reason; Applied = !$problem; Rejected = $problem }
    }
    $changes = @($changes | Sort-Object Id)
    $applied = @($changes | Where-Object Applied)

    if ($applied -and $PSCmdlet.ShouldProcess($Path, "Apply $($applied.Count) subtitle corrections")) {
        foreach ($c in $applied) { $byId[$c.Id].Text = $c.New }
        $srt = ($cues | ForEach-Object { "$($_.Id)`r`n$($_.Timing)`r`n$($_.Text -replace "`n", "`r`n")`r`n" }) -join "`r`n"
        Set-Content -LiteralPath $Path $srt -Encoding utf8 -NoNewline
    }
    if ($LogPath) {
        $log = @("Subtitle review of $($cues.Count) cues by Claude ($Model): $($applied.Count) corrected, $($changes.Count - $applied.Count) rejected", '')
        foreach ($c in $changes) {
            $log += "#$($c.Id)  $($c.Timing)  $(if ($c.Applied) { $c.Reason } else { "REJECTED ($($c.Rejected)): $($c.Reason)" })"
            $log += ($c.Old -split "`n" | ForEach-Object { "  - $_" }) + ($c.New -split "`n" | ForEach-Object { "  + $_" }) + ''
        }
        Add-Content -LiteralPath $LogPath $log -Encoding utf8
    }
    Write-VpLog "    proofread: $($applied.Count) corrected, $($changes.Count - $applied.Count) rejected" -Level Info
    $changes
}

<#
.SYNOPSIS
OCRs English image subtitles (PGS or VobSub) to SRT and adds them to the MKV, so clients that can't draw them
(e.g. Plex on Xbox, which otherwise burns them in and forces a 4K transcode) can show subtitles.
.DESCRIPTION
For each MKV: extracts the English PGS/VobSub tracks (mkvextract), OCRs them with Subtitle Edit's nOCR engine
(seconv), applies OCR error fixes, drops cues the OCR couldn't read at all (mostly '*'), proofreads the result with Claude Code (Invoke-SubtitleReview; skip with
-SkipReview, changes logged to '<name>.subtitle-review.txt' in the log folder), then remuxes (mkvmerge). Original PGS
tracks are kept. For full-height 4K the SRT tracks go ahead of the original subtitles and the first full SRT is the
default; otherwise the original English PGS stay first with their default, followed by the SRTs (-DefaultSubtitle). Files that already have an
English text subtitle are skipped unless -Force. Files on network paths are processed in -WorkDirectory and
copied back, since mkvextract/mkvmerge read slowly over SMB.
.EXAMPLE
Add-OcrSubtitle '\\plex-svr\Media\Video\Movies\This is Spinal Tap (1984)' -Recurse
.EXAMPLE
Get-ChildItem *.mkv | Add-OcrSubtitle -WhatIf
#>
function Add-OcrSubtitle {
    [cmdletbinding(SupportsShouldProcess = $true)]
    param(
        [parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('FullName')]
        [string[]]$Path,
        [switch]$Recurse,
        [string]$WorkDirectory = (Join-Path $env:TEMP 'fmVideoProcessing\ocr'),
        [switch]$Force,
        # Skip proofreading the OCR output with Claude Code (Invoke-SubtitleReview)
        [switch]$SkipReview,
        [string]$ReviewModel = 'sonnet',
        # Which English subtitle is the default. Auto: the new SRT only for full-height 4K video (taller than
        # 2100 px), where Plex on Xbox freezes burning PGS in; otherwise the original PGS stays default and first, as
        # the disc intended (styling, positioning), and the SRT is an alternative after it.
        [ValidateSet('Auto', 'Srt', 'Pgs')]
        [string]$DefaultSubtitle = 'Auto',
        # Output the given paths when done, for the next command in a pipeline (e.g. Rename-DiscExtra)
        [switch]$PassThru,
        # Log file, or folder for an auto-named one; '' for none (see the Output and logging region). Subtitle review
        # files ('<name>.subtitle-review.txt') go in the same folder.
        [string]$LogFile = $script:DefaultLogDirectory
    )
    begin {
        $vpLogFile = Resolve-VpLogFile $PSBoundParameters $LogFile 'subtitles'
        $ocrDb = Join-Path $env:APPDATA 'Subtitle Edit\Ocr\Latin.nocr'
        $dictionaries = Join-Path $env:APPDATA 'Subtitle Edit\Dictionaries'
        $ocrArgs = if (Test-Path $ocrDb) { "--ocr-engine:nocr", "--ocr-db:$ocrDb" }
        else {
            Write-VpLog "nOCR database not found ($ocrDb; run Subtitle Edit once to create it). Using Tesseract, which loses italics and music notes." -Level Warn
            "--ocr-engine:tesseract", "--ocr-language:eng"
        }
        $fceArgs = if (Test-Path $dictionaries) {
            "--fix-common-errors-rules:$script:OcrFceRules", "--fce-language:en", "--dictionary-folder:$dictionaries"
        }
        else { Write-VpLog "Subtitle Edit dictionaries not found ($dictionaries); skipping OCR error fixes" -Level Warn }
    }
    process {
        $files = foreach ($p in $Path) {
            if (Test-Path -LiteralPath $p -PathType Container) { Get-ChildItem -LiteralPath $p -Filter *.mkv -File -Recurse:$Recurse }
            else { Get-Item -LiteralPath $p }
        }
        foreach ($file in $files) {
            Write-VpLog "Inspecting '$($file.FullName)'"
            $info = mkvmerge -J $file.FullName | ConvertFrom-Json
            if ($LASTEXITCODE -ge 2) { Write-VpLog "mkvmerge can't read '$($file.FullName)': $($info.errors)" -Level Warn; continue }

            $subs = @($info.tracks | Where-Object type -eq 'subtitles')
            $english = @($subs | Where-Object { $_.properties.language -in 'eng', 'en' -or $_.properties.language_ietf -like 'en*' })
            # a forced-only text track (foreign dialogue) doesn't count: the full subtitles still need converting
            $englishText = @($english | Where-Object { $_.properties.codec_id -like 'S_TEXT/*' -and !$_.properties.forced_track })
            # image subtitles: PGS (Blu-ray) or VobSub (DVD)
            $englishImage = @($english | Where-Object { $_.properties.codec_id -in 'S_HDMV/PGS', 'S_VOBSUB' })
            if (!$englishImage) { Write-VpLog "No English PGS/VobSub subtitles - skipping"; continue }
            if ($englishText -and !$Force) { Write-VpLog "Already has English text subtitles - skipping (use -Force to add anyway)"; continue }
            if (!$PSCmdlet.ShouldProcess($file.FullName, "OCR $($englishImage.Count) English image subtitle track(s) to SRT and remux")) { continue }
            Write-VpLog "Subtitles for '$($file.Name)': OCR of $($englishImage.Count) English image track(s)" -Level Info

            $work = Join-Path $WorkDirectory ([guid]::NewGuid().ToString('n').Substring(0, 8))
            New-Item -ItemType Directory -Path $work -Force | Out-Null
            try {
                # mkvextract/mkvmerge read slowly over SMB, so work on a local copy of network files
                $isNetwork = $file.FullName -like '\\*' -or ((Get-PSDrive $file.PSDrive.Name -ErrorAction SilentlyContinue).DisplayRoot -like '\\*')
                $source = $file.FullName
                if ($isNetwork) {
                    Write-VpLog "Copying to local work folder"
                    $source = Join-Path $work $file.Name
                    Copy-Item -LiteralPath $file.FullName -Destination $source
                }

                $reviewLog = Join-Path $work 'subtitle-review.txt'
                # mkvextract writes VobSub as track.idx + track.sub; seconv reads the .idx
                $isVobSub = { param($t) $t.properties.codec_id -eq 'S_VOBSUB' }
                $extract = @(foreach ($track in $englishImage) { "$($track.id):$(Join-Path $work "track$($track.id).$(if (& $isVobSub $track) { 'sub' } else { 'sup' })")" })
                $forcedText = @($english | Where-Object { $_.properties.codec_id -eq 'S_TEXT/UTF8' -and $_.properties.forced_track })[0]
                $forcedPath = Join-Path $work 'forced.srt'
                if ($forcedText) { $extract += "$($forcedText.id):$forcedPath" }
                $log = mkvextract $source tracks @extract 2>&1
                $log | Where-Object { "$_" -notmatch '^Progress: \d+%' } | ForEach-Object { Write-VpLog "mkvextract: $_" }
                if ($LASTEXITCODE -ge 2) { throw "mkvextract failed ($LASTEXITCODE): $($log | Select-Object -Last 3)" }

                $srts = foreach ($track in $englishImage) {
                    $out = Join-Path $work "ocr$($track.id)"
                    $trackLabel = "track $($track.id)$(if ($track.properties.track_name) { " ($($track.properties.track_name))" })"
                    $activity = "OCR of subtitle $trackLabel"
                    Write-Progress -Id 2 -Activity $activity -Status 'Starting'
                    seconv (Join-Path $work "track$($track.id).$(if (& $isVobSub $track) { 'idx' } else { 'sup' })") subrip @ocrArgs @fceArgs "--output-folder:$out" --overwrite 2>&1 | ForEach-Object {
                        $line = "$_"
                        if ($line -match '(\d{1,3})%') { Write-Progress -Id 2 -Activity $activity -Status "$($Matches[1])%" -PercentComplete ([math]::Min(100, [int]$Matches[1])) }
                        elseif ($line.Trim()) { Write-VpLog "seconv: $($line.Trim())" }
                    }
                    Write-Progress -Id 2 -Activity $activity -Completed
                    $srt = Get-ChildItem $out -Filter *.srt -ErrorAction SilentlyContinue | Select-Object -First 1
                    if (!$srt) { Write-VpLog "OCR produced nothing for track $($track.id)" -Level Warn; continue }

                    $text = Get-Content $srt.FullName -Raw -Encoding utf8
                    foreach ($pattern in $script:OcrTextFixes.Keys) { $text = [regex]::Replace($text, $pattern, $script:OcrTextFixes[$pattern]) }
                    # nOCR writes '*' for characters it can't match (the error fixes may turn them into '-'); cues
                    # that are mostly such symbols are corrupt or unreadable images (seen in VobSub), not dialogue,
                    # so drop them: fewer than a quarter of the characters are letters, digits or music notes
                    $isJunk = { param($cue) $c = $cue.Text -replace '<[^>]+>|\s', ''; ([regex]::Matches($c, '[\p{L}\p{N}♪]')).Count -lt $c.Length / 4 }
                    $all = @(Get-SrtCue $text)
                    $junk = @($all | Where-Object { & $isJunk $_ })
                    $kept = @($all | Where-Object { !(& $isJunk $_) })
                    if ($junk) {
                        $i = 0
                        $text = ($kept | ForEach-Object { $i++; "$i`r`n$($_.Timing)`r`n$($_.Text -replace "`n", "`r`n")`r`n" }) -join "`r`n"
                        Write-VpLog "    dropped $($junk.Count) unreadable cue(s)" -Level Info
                    }
                    Set-Content $srt.FullName $text -Encoding utf8 -NoNewline
                    $cues = ([regex]::Matches($text, '(?m)^\d+\r?\n\d\d:\d\d')).Count
                    if ($cues -eq 0) { Write-VpLog "No subtitles recognised in track $($track.id)" -Level Warn; continue }
                    Write-VpLog "  ${trackLabel}: $cues cues" -Level Info
                    Add-Content $reviewLog "== Track $($track.id) $($track.properties.track_name)" -Encoding utf8
                    if ($junk) { Add-Content $reviewLog "Dropped $($junk.Count) unreadable cue(s) at: $(($junk | ForEach-Object { ($_.Timing -split ' ')[0] }) -join ', ')" -Encoding utf8 }
                    if ($forcedText -and !$track.properties.forced_track) {
                        $fromForced = @(Set-SrtForcedText $srt.FullName $forcedPath)
                        if ($fromForced) {
                            Write-VpLog "    $($fromForced.Count) cues taken from the forced text track" -Level Info
                            Add-Content $reviewLog "Taken from the forced text track ($($fromForced.Count) cues):" -Encoding utf8
                            $fromForced | ForEach-Object { Add-Content $reviewLog "#$($_.Id)  $($_.Timing)`n  - $($_.Old -replace "`n", ' / ')`n  + $($_.New -replace "`n", ' / ')" -Encoding utf8 }
                        }
                    }
                    if (!$SkipReview) {
                        Invoke-SubtitleReview $srt.FullName -Model $ReviewModel -LogPath $reviewLog -WhatIf:$false | Out-Null
                    }
                    [pscustomobject]@{ Track = $track; Path = $srt.FullName }
                }
                if (!$srts) { continue }
                $srts = @($srts)
                # Label commentary subtitle tracks (compared with the first full English track, the film's dialogue)
                $reference = $srts | Where-Object { !$_.Track.properties.forced_track } | Select-Object -First 1
                foreach ($srt in $srts) {
                    $isCommentary = $reference -and $srt -ne $reference -and !$srt.Track.properties.forced_track -and
                        "$($srt.Track.properties.track_name)" -notmatch '(?i)sdh|deaf' -and (Test-SrtCommentary $srt.Path $reference.Path)
                    # SDH: sound descriptions in brackets ("[door slams]") in more than 3% of cues
                    $text = Get-Content -LiteralPath $srt.Path -Raw -Encoding utf8
                    $isSdh = !$isCommentary -and !$srt.Track.properties.forced_track -and
                        ([regex]::Matches($text, '\[[^\]\r\n]{2,}\]')).Count -gt 0.03 * ([regex]::Matches($text, '(?m)^\d+\r?\n\d\d:')).Count
                    $label = if ($isCommentary) { 'Commentary' } elseif ($isSdh) { 'SDH' }
                    $srt | Add-Member -NotePropertyName Commentary -NotePropertyValue ([bool]$isCommentary)
                    $srt | Add-Member -NotePropertyName Label -NotePropertyValue $label
                    if ($label) { Write-VpLog "  track $($srt.Track.id) looks like $label" -Level Info }
                }

                # Which subtitle is the default (see -DefaultSubtitle)
                $height = 0
                $video = $info.tracks | Where-Object type -eq 'video' | Select-Object -First 1
                if ($video.properties.pixel_dimensions -match 'x(\d+)$') { $height = [int]$Matches[1] }
                $srtDefault = $DefaultSubtitle -eq 'Srt' -or ($DefaultSubtitle -eq 'Auto' -and $height -gt 2100)
                # PGS default: the original of the first full (not forced, not commentary) SRT
                $pgsDefault = if (!$srtDefault) { ($srts | Where-Object { !$_.Track.properties.forced_track -and !$_.Commentary } | Select-Object -First 1).Track }
                Write-VpLog "  default subtitle: $(if ($forcedText) { 'forced English text track' } elseif ($srtDefault) { 'new SRT' } elseif ($pgsDefault) { "original PGS (track $($pgsDefault.id))" } else { 'none' }) - video $height px tall" -Level Info

                # Remux. A forced English text track (foreign dialogue in an English film) is always the default, so
                # players show it without subtitles being switched on. Otherwise the default is the first full new SRT
                # (full-height 4K) or its original PGS track.
                $output = Join-Path $work "$($file.BaseName).ocr.mkv"
                $mergeArgs = @('-o', $output)
                foreach ($sub in $subs) {
                    $isDefault = if ($forcedText) { $sub.id -eq $forcedText.id } else { $pgsDefault -and $sub.id -eq $pgsDefault.id }
                    $mergeArgs += '--default-track-flag', "$($sub.id):$([int][bool]$isDefault)"
                }
                foreach ($srt in ($srts | Where-Object { $_.Label -and !$_.Track.properties.track_name })) { $mergeArgs += '--track-name', "$($srt.Track.id):$($srt.Label)" }
                $mergeArgs += $source
                $defaultSet = [bool]$forcedText -or !$srtDefault
                foreach ($srt in $srts) {
                    $forced = [bool]$srt.Track.properties.forced_track
                    $isDefault = !$forced -and !$srt.Commentary -and !$defaultSet
                    if ($isDefault) { $defaultSet = $true }
                    $name = if ($srt.Commentary -and "$($srt.Track.properties.track_name)" -notmatch '(?i)comment') { 'Commentary (SRT)' }
                    elseif ($srt.Label -and !$srt.Track.properties.track_name) { "$($srt.Label) (SRT)" }
                    elseif ($srt.Track.properties.track_name) { "$($srt.Track.properties.track_name) (SRT)" } else { 'English (SRT)' }
                    $mergeArgs += '--language', '0:eng', '--track-name', "0:$name", '--sub-charset', '0:UTF-8',
                        '--default-track-flag', "0:$([int]$isDefault)", '--forced-display-flag', "0:$([int]$forced)", $srt.Path
                }
                # A forced text track goes first: Plex auto-selects an embedded forced track more reliably when it is
                # the first subtitle track. Then the SRTs (when one is the default), or the original English subtitles
                # followed by the SRTs, then the rest.
                $order = @($info.tracks | Where-Object type -ne 'subtitles' | ForEach-Object { "0:$($_.id)" })
                if ($forcedText) { $order += "0:$($forcedText.id)" }
                $rest = @($subs | Where-Object { !$forcedText -or $_.id -ne $forcedText.id })
                if (!$srtDefault) {
                    $order += $rest | Where-Object { $_.id -in $english.id } | ForEach-Object { "0:$($_.id)" }
                    $rest = @($rest | Where-Object { $_.id -notin $english.id })
                }
                $order += 1..$srts.Count | ForEach-Object { "$($_):0" }
                $order += $rest | ForEach-Object { "0:$($_.id)" }
                $mergeArgs += '--track-order', ($order -join ',')

                $activity = "Remuxing '$($file.Name)' with the new subtitles"
                $log = @(mkvmerge @mergeArgs 2>&1 | ForEach-Object {
                        $line = "$_"
                        if ($line -match '^Progress: (\d+)%') { Write-Progress -Id 2 -Activity $activity -Status "$($Matches[1])%" -PercentComplete ([int]$Matches[1]) }
                        elseif ($line.Trim()) { $line; Write-VpLog "mkvmerge: $line" }
                    })
                Write-Progress -Id 2 -Activity $activity -Completed
                if ($LASTEXITCODE -ge 2) { throw "mkvmerge failed ($LASTEXITCODE): $($log | Select-String 'Error' | Select-Object -First 3)" }
                $newTracks = @((mkvmerge -J $output | ConvertFrom-Json).tracks).Count
                if ($newTracks -ne $info.tracks.Count + @($srts).Count) { throw "Remuxed file has $newTracks tracks, expected $($info.tracks.Count + @($srts).Count)" }

                Write-Progress -Id 2 -Activity "Replacing '$($file.Name)' with the remuxed file" -Status 'Copying'
                Copy-Item -LiteralPath $output -Destination $file.FullName -Force
                Write-Progress -Id 2 -Activity "Replacing '$($file.Name)' with the remuxed file" -Completed
                if (Test-Path $reviewLog) {
                    $reviewCopy = Join-Path (Get-VpLogDirectory) "$(Get-Date -Format 'yyyyMMdd-HHmmss') $($file.BaseName).subtitle-review.txt"
                    Copy-Item -LiteralPath $reviewLog -Destination $reviewCopy -Force
                    Write-VpLog "Subtitle review: $reviewCopy"
                }
                Write-VpLog "  added $(@($srts).Count) SRT track(s)" -Level Done
            }
            catch { Write-VpLog "OCR subtitles failed for '$($file.FullName)': $_" -Level Warn }
            finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
        }
        if ($PassThru) { $Path }
    }
}
#endregion

#region Naming and organizing extras
<#
Rename-DiscExtra names a disc's encoded titles and moves them into a Plex movie folder: the film as
'<Movie (Year)>\<Movie (Year)>.mkv', extras in Plex's local-extras folders ($script:PlexExtraFolders). Sources:
- TheDiscDB (thediscdb.com): the disc looked up by the identifiers Invoke-MakeMkv records in disc.json, titles matched
  by source playlist; for older rips (no disc.json) found by title search and matched by runtime
- DVDCompare (dvdcompare.net): the film's release listings, with each extra's runtime
- frames of every title TheDiscDB doesn't name (ffmpeg contact sheets), including disc menus, which often list the extras
Claude Code (headless, as for the subtitle review) weighs all of it and proposes a plan, which is shown and saved as
JSON next to the log; nothing moves until it's confirmed. Warnings, logos and menu loops go to <root>\_junk\<movie>,
anything doubtful to <root>\_check\<movie>, under their original names. Nothing is deleted; every move is logged.
#>
$script:PlexExtraFolders = 'Behind the Scenes', 'Deleted Scenes', 'Featurettes', 'Interviews', 'Scenes', 'Shorts', 'Trailers', 'Other'
$script:TheDiscDbUrl = 'https://thediscdb.com'

function Get-VpDiscId {
    # TheDiscDB's identifiers for a disc (drive root or a folder with BDMV / VIDEO_TS), as its contribute page computes them:
    # ContentHash = MD5 of the file sizes (int64 little-endian), in ordinal name order, of BDMV\STREAM\*.m2ts (Blu-ray, UHD)
    # or VIDEO_TS\* (DVD); GlobalDiscId (Blu-ray) = SHA-1 of AACS\Unit_Key_RO.inf.
    param([string]$Root)
    if (!$Root) { return $null }
    $format = 'Blu-ray'
    $files = @(Get-ChildItem -LiteralPath (Join-Path $Root 'BDMV\STREAM') -Filter *.m2ts -File -ErrorAction SilentlyContinue)
    if (!$files) { $format = 'DVD'; $files = @(Get-ChildItem -LiteralPath (Join-Path $Root 'VIDEO_TS') -File -ErrorAction SilentlyContinue) }
    if (!$files) { return $null }
    $names = [string[]]$files.Name
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $sizes = @{}; foreach ($f in $files) { $sizes[$f.Name] = $f.Length }
    $bytes = [IO.MemoryStream]::new()
    foreach ($n in $names) { $bytes.Write([BitConverter]::GetBytes([int64]$sizes[$n]), 0, 8) }
    $globalId = $null
    $unitKey = Join-Path $Root 'AACS\Unit_Key_RO.inf'
    if (Test-Path -LiteralPath $unitKey) {
        try { $globalId = [Convert]::ToHexString([Security.Cryptography.SHA1]::HashData([IO.File]::ReadAllBytes($unitKey))) }
        catch { Write-VpLog "Couldn't read $unitKey`: $_" }
    }
    [pscustomobject]@{ Format = $format; ContentHash = [Convert]::ToHexString([Security.Cryptography.MD5]::HashData($bytes.ToArray())); GlobalDiscId = $globalId }
}

function ConvertTo-VpSeconds([string]$Duration) {
    if ($Duration -match '^\d+:\d\d:\d\d') { [int][timespan]::Parse($Matches[0]).TotalSeconds } else { 0 }
}

function Get-VpTheDiscDbDisc {
    # Looks a disc up in TheDiscDB by its identifiers. Returns the film, release and the disc's titles, or $null.
    param([string]$GlobalDiscId, [string]$ContentHash)
    foreach ($p in @(if ($GlobalDiscId) { "discid/$GlobalDiscId" }; if ($ContentHash) { "dischash/$ContentHash" })) {
        try { $r = @(Invoke-RestMethod "$script:TheDiscDbUrl/api/$p" -TimeoutSec 60 -ErrorAction Stop)[0] }
        catch { Write-VpLog "TheDiscDB lookup $p`: $($_.Exception.Message)"; continue }
        if (!$r.titles) { continue }
        return [pscustomobject]@{
            Match   = 'disc identifier'
            Movie   = "$($r.media.title) ($($r.media.year))"
            Release = $r.release.title
            Disc    = $r.disc.name
            Titles  = @($r.titles | ForEach-Object { [pscustomobject]@{ SourceFile = $_.source_file; Seconds = ConvertTo-VpSeconds $_.duration; Name = $_.item.title; Type = $_.item.type } })
        }
    }
}

function Get-VpTitleMatch {
    # The TheDiscDB titles that are this file: same source playlist (when both are known) and runtime within 2 s
    param($File, [object[]]$Titles)
    $Titles | Where-Object { [math]::Abs($_.Seconds - $File.Seconds) -le 2 -and (!$File.SourceFile -or !$_.SourceFile -or $_.SourceFile -eq $File.SourceFile) }
}

function Find-VpTheDiscDbDisc {
    # Finds a disc in TheDiscDB by film title and the runtimes of the files: the disc on which most of the files
    # (a minute or longer) match a title's runtime, if that's at least 60% of them.
    param([string]$Title, [object[]]$Files)
    $term = ($Title -replace '\{[^}]*\}|\(\d{4}\)', '').Trim()
    $ours = @($Files | Where-Object Seconds -ge 60)
    if (!$term -or !$ours) { return $null }
    $q = 'query($t: String!) { mediaItems(first: 10, where: { title: { contains: $t } }) { nodes { title year releases { title discs { name titles { sourceFile duration itemType item { title } } } } } } }'
    try { $r = Invoke-RestMethod "$script:TheDiscDbUrl/graphql" -Method Post -ContentType 'application/json' -Body (@{ query = $q; variables = @{ t = $term } } | ConvertTo-Json -Compress) -TimeoutSec 60 -ErrorAction Stop }
    catch { Write-VpLog "TheDiscDB search failed: $($_.Exception.Message)" -Level Warn; return $null }
    $year = if ($Title -match '\((\d{4})\)') { [int]$Matches[1] }
    $best = $null; $bestScore = 0
    foreach ($m in $r.data.mediaItems.nodes) {
        if ($year -and $m.year -and [math]::Abs($m.year - $year) -gt 1) { continue }
        foreach ($rel in $m.releases) {
            foreach ($d in $rel.discs) {
                $titles = @($d.titles | ForEach-Object { [pscustomobject]@{ SourceFile = $_.sourceFile; Seconds = ConvertTo-VpSeconds $_.duration; Name = $_.item.title; Type = $_.itemType } })
                $matched = @($ours | Where-Object { Get-VpTitleMatch $_ $titles }).Count
                if ($matched / $ours.Count -gt $bestScore) {
                    $bestScore = $matched / $ours.Count
                    $best = [pscustomobject]@{ Match = "title search, $matched of $($ours.Count) runtimes"; Movie = "$($m.title) ($($m.year))"; Release = $rel.title; Disc = $d.name; Titles = $titles }
                }
            }
        }
    }
    if ($bestScore -ge 0.6) { $best }
}

function Get-VpDvdCompareText {
    # The text of the film's DVDCompare pages (every release, with extras and runtimes): the 4K page first for a 4K
    # disc, then the Blu-ray one; at most two pages.
    param([string]$Title, [bool]$Uhd)
    $term = ($Title -replace '\{[^}]*\}|\(\d{4}\)', '').Trim()
    if (!$term) { return $null }
    $year = if ($Title -match '\((\d{4})\)') { $Matches[1] }
    $get = { param($u, $body) (Invoke-WebRequest $u -Method $(if ($body) { 'Post' } else { 'Get' }) -Body $body -UserAgent 'Mozilla/5.0' -TimeoutSec 60 -ErrorAction Stop).Content }
    try { $html = & $get 'https://www.dvdcompare.net/comparisons/search.php' @{ param = $term; searchtype = 'text' } }
    catch { Write-VpLog "DVDCompare search failed: $($_.Exception.Message)" -Level Warn; return $null }
    $hits = @([regex]::Matches($html, '<a[^>]+film\.php\?fid=(\d+)[^>]*>(.*?)</a>') | ForEach-Object {
            [pscustomobject]@{ Fid = $_.Groups[1].Value; Label = [Net.WebUtility]::HtmlDecode(($_.Groups[2].Value -replace '<[^>]+>', '' -replace '\s+', ' ').Trim()) } })
    if ($year) { $sameYear = @($hits | Where-Object Label -match "\($year\)"); if ($sameYear) { $hits = $sameYear } }
    $rank = { param($h) if ($h.Label -match 'Blu-ray 4K') { if ($Uhd) { 0 } else { 1 } } elseif ($h.Label -match 'Blu-ray') { if ($Uhd) { 1 } else { 0 } } else { 2 } }
    $pages = foreach ($h in @($hits | Sort-Object { & $rank $_ } | Select-Object -First 2)) {
        try { $page = & $get "https://www.dvdcompare.net/comparisons/film.php?fid=$($h.Fid)" }
        catch { Write-VpLog "DVDCompare page $($h.Fid) failed: $($_.Exception.Message)" -Level Warn; continue }
        $text = $page -replace '(?is)<(script|style|iframe)\b.*?</\1>', '' -replace '(?i)<br[^>]*>|</(div|li|p|tr|td|h\d)>', "`n" -replace '<[^>]+>', ''
        $text = ([Net.WebUtility]::HtmlDecode($text) -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join "`n"
        "=== DVDCompare: $($h.Label) (https://www.dvdcompare.net/comparisons/film.php?fid=$($h.Fid))`n$($text.Substring(0, [math]::Min(40000, $text.Length)))"
    }
    if ($pages) { $pages -join "`n`n" }
}

function New-VpContactSheet {
    # Frames from across a file for Claude to look at: a 4x2 contact sheet, plus a sheet of the first 100 seconds
    # (title cards) or, for short titles, one large frame (menus, whose text is too small on a sheet). Returns the image paths.
    param([string]$File, [int]$Seconds, [string]$Directory, [string]$Name)
    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $tmp = Join-Path $Directory "$Name-tmp"; New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        $length = [math]::Max(1, $Seconds)
        for ($i = 1; $i -le 8; $i++) {
            # input seeking (-ss before -i) jumps to a keyframe, so this stays quick on a two-hour 4K film
            & ffmpeg -v error -y -ss ([math]::Round($length * ($i - 0.5) / 8, 2)) -i $File -frames:v 1 -vf 'scale=480:-2' (Join-Path $tmp "$i.jpg") 2>&1 | Out-Null
        }
        $sheet = Join-Path $Directory "$Name.jpg"
        & ffmpeg -v error -y -i (Join-Path $tmp '%d.jpg') -vf 'tile=4x2' -frames:v 1 $sheet 2>&1 | Out-Null
        if (Test-Path -LiteralPath $sheet) { $sheet }
        if ($Seconds -gt 120) {
            # the opening, where extras show their title card
            Remove-Item (Join-Path $tmp '*.jpg')
            $i = 0
            foreach ($t in 4, 10, 18, 28, 40, 55, 75, 100) {
                $i++
                & ffmpeg -v error -y -ss $t -i $File -frames:v 1 -vf 'scale=480:-2' (Join-Path $tmp "$i.jpg") 2>&1 | Out-Null
            }
            $opening = Join-Path $Directory "$Name-opening.jpg"
            & ffmpeg -v error -y -i (Join-Path $tmp '%d.jpg') -vf 'tile=4x2' -frames:v 1 $opening 2>&1 | Out-Null
            if (Test-Path -LiteralPath $opening) { $opening }
        }
        else {
            $large = Join-Path $Directory "$Name-large.jpg"
            & ffmpeg -v error -y -ss ([math]::Round($length / 3, 2)) -i $File -frames:v 1 -vf 'scale=1600:-2' $large 2>&1 | Out-Null
            if (Test-Path -LiteralPath $large) { $large }
        }
    }
    finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

function Get-VpDiscFile {
    # The MKVs in a folder with their runtime, video size and, from disc.json (written by Invoke-MakeMkv), the disc
    # title each was ripped from
    param([string]$Folder)
    $sidecar = Join-Path $Folder 'disc.json'
    $disc = if (Test-Path -LiteralPath $sidecar) { Get-Content -LiteralPath $sidecar -Raw -Encoding utf8 | ConvertFrom-Json }
    $files = foreach ($f in Get-ChildItem -LiteralPath $Folder -Filter *.mkv -File | Sort-Object Name) {
        $j = mkvmerge -J $f.FullName | ConvertFrom-Json
        $v = @($j.tracks | Where-Object type -eq 'video')[0]
        $t = if ($disc) { @($disc.Titles | Where-Object OutputFile -eq $f.Name)[0] }
        [pscustomobject]@{
            Name = $f.Name; FullName = $f.FullName; Folder = $Folder
            Seconds = [int]([double]$j.container.properties.duration / 1e9); Video = "$($v.properties.pixel_dimensions)"
            SourceFile = $t.SourceFile; DiscTitleName = $t.Name
        }
    }
    [pscustomobject]@{ Folder = $Folder; Disc = $disc; Files = @($files) }
}

function ConvertTo-VpExtraPath {
    # A proposed path inside the movie folder, made safe: '<name>.mkv' or '<Plex extras folder>\<name>.mkv'; $null otherwise
    param([string]$Path)
    $parts = @($Path -split '[\\/]' | ForEach-Object { ($_ -replace ':', ' -' -replace '[*?"<>|]', '' -replace '\s+', ' ').Trim().TrimEnd('.', ' ') } | Where-Object { $_ })
    if ($parts.Count -eq 0 -or $parts.Count -gt 2 -or ($parts -match '^\.+$')) { return $null }
    if ($parts[-1] -notmatch '\.mkv$') { $parts[-1] += '.mkv' }
    if ($parts.Count -eq 2) {
        $folder = $script:PlexExtraFolders | Where-Object { $_ -eq $parts[0] }
        if (!$folder) { return $null }
        $parts[0] = $folder
    }
    $parts -join '\'
}

$script:ExtraNamingSchema = '{"type":"object","properties":{"movie":{"type":"string"},"files":{"type":"array","items":{"type":"object","properties":{"id":{"type":"integer"},"action":{"type":"string","enum":["keep","junk","check"]},"path":{"type":"string"},"source":{"type":"string"},"note":{"type":"string"}},"required":["id","action","path","source","note"]}}},"required":["movie","files"]}'
$script:ExtraNamingPrompt = @'
You organize the titles ripped from a Blu-ray, UHD or DVD (already encoded to MKV) into a Plex movie folder.

Stdin is JSON:
- titleGiven: the film as the person named it (may be empty)
- editionGiven: an edition label for the film's file, e.g. "{edition-Criterion}" (may be empty). The main film's file
  gets it right after the year: "PlayTime (1967){edition-Criterion}.2160p.mkv". The movie folder never has it.
- discs: each with its folder, volume name, TheDiscDB match (if the disc is in TheDiscDB) and files. Each file has an
  id, its name, duration, video size, the disc's internal name for it and its source playlist (when known), and
  theDiscDb: the item(s) TheDiscDB lists for it, "not listed" when the disc is in TheDiscDB but this title isn't
  (usually junk), or null when the disc isn't in TheDiscDB. Files TheDiscDB doesn't name have "frames": image files
  you can open with the Read tool: a contact sheet of 8 frames across the file, plus a sheet of its first 100 seconds
  (where extras show their title card; read it) or, for short files, one large frame.
- existingFolders: folders this film already has (the Plex library, earlier discs of the same film), with their files
- dvdcompare: the text of the film's DVDCompare.net pages: every release with its extras and their runtimes

Decide for every file, by id:
- keep: the film, or a real extra. path is relative to the movie folder:
  - the film: "<Movie (Year)>.mkv". A 2160p film gets ".2160p" before ".mkv". A different cut gets "{edition-<Cut>}"
    right after the year, e.g. "Thriller A Cruel Picture (1973){edition-They Call Her One Eye}.mkv"; follow an existing
    folder's edition naming.
  - an extra: "<Folder>\<Name>.mkv", Folder one of:
    Behind the Scenes (making-of documentaries, behind-the-scenes footage), Deleted Scenes (deleted, extended or
    alternate scenes, outtakes), Featurettes (featurettes, video essays, other programmes about the film),
    Interviews (interviews, Q&As, press conferences), Scenes, Shorts (short films), Trailers (trailers, teasers, TV and
    radio spots), Other (galleries, music videos, commercials, anything else)
- junk: not content: warnings, copyright and anti-piracy notices, logos and idents, menu backgrounds and loops, blank
  clips. A menu is junk, but read it: menus often list the extras by name, in order.
- check: anything you can't identify with confidence, and duplicates (e.g. a lower-resolution second copy of the film).
  When in doubt, check rather than guess: a person looks at these. For junk and check, path is ignored.

Names:
- Use official names: TheDiscDB's for the files it names; otherwise the disc's menus or DVDCompare (match a file to a
  listed extra by runtime, within about 2 seconds, in the release that fits the disc). Without an official name,
  describe the content plainly, e.g. "Interview with Director Pascal Laugier".
- Replace ":" with " - ". Don't use \ / * ? " < > |. Keep accents.
- If an existing folder already has the same extra, use exactly its path, so the new file replaces it.
- In a folder that gets several extras, number them "1. ", "2. " ... in the order of the disc's menu (or the listing).
- movie: the movie folder name, "Title (Year)" as the film is known, without colons. Use titleGiven if it has a year,
  else an existing folder's name if there is one.
- source: where the name came from (TheDiscDB, menu, DVDCompare, frames, runtime). note: a few words of why,
  especially for check and junk.
'@

function Rename-DiscExtra {
    <#
    .SYNOPSIS
    Names a disc's encoded titles and moves them into a Plex movie folder (see the region notes above).
    .EXAMPLE
    Rename-DiscExtra 'C:\Users\tony\Desktop\Video\_tmp\.rip\Handbrake\THE_TERMINATOR_1984'
    .EXAMPLE
    Rename-DiscExtra .\VS396A, .\VS396B -Title 'Thriller A Cruel Picture (1973)' -WhatIf
    #>
    [cmdletbinding(SupportsShouldProcess = $true)]
    param(
        # Folders of encoded titles, one per disc; several discs of one film go into one movie folder
        [parameter(Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('FullName')]
        [string[]]$Path,
        # The film, ideally as 'Title (Year)'; needed when the disc isn't in TheDiscDB and its volume name says little
        [string]$Title,
        # Edition for the film's file name, e.g. 'Criterion' -> 'PlayTime (1967){edition-Criterion}.2160p.mkv'
        [string]$Edition,
        # Where the movie, _junk and _check folders go; the folders' parent by default
        [string]$DestinationRoot,
        # The Plex library, to reuse an existing folder's names; skipped when it isn't reachable
        [string]$LibraryPath = 'M:\Video\Movies',
        [string]$Model = 'sonnet',
        # Apply a saved (possibly edited) plan instead of working one out
        [string]$PlanFile,
        # Apply the plan without asking
        [switch]$Force,
        # Log file, or folder for an auto-named one; '' for none (see the Output and logging region)
        [string]$LogFile = $script:DefaultLogDirectory
    )
    begin { $folders = [Collections.Generic.List[string]]::new() }
    process { foreach ($p in $Path) { if ($p) { $folders.Add((Resolve-Path -LiteralPath $p).ProviderPath.TrimEnd('\')) } } }
    end {
        # -WhatIf only holds back the moves: the frames, log, request and plan files are still written
        $showOnly = [bool]$WhatIfPreference
        $WhatIfPreference = $false
        $logName = if ($Title) { $Title } elseif ($folders.Count) { Split-Path $folders[0] -Leaf } else { 'plan' }
        $vpLogFile = Resolve-VpLogFile $PSBoundParameters $LogFile "$logName extras"
        if ($PlanFile) { $plan = Get-Content -LiteralPath $PlanFile -Raw -Encoding utf8 | ConvertFrom-Json }
        else {
            if (!$folders.Count) { throw 'Give the folder(s) of encoded titles, or -PlanFile' }
            $plan = New-VpExtraPlan -Folders $folders -Title $Title -Edition $Edition -DestinationRoot $DestinationRoot -LibraryPath $LibraryPath -Model $Model
            $planPath = Join-Path (Get-VpLogDirectory) "$(Get-Date -Format 'yyyyMMdd-HHmmss') $($plan.Movie -replace '[\\/:*?"<>|]', '_') extras plan.json"
            $plan | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $planPath -Encoding utf8
        }

        $relative = { param($p) if ($p.StartsWith("$($plan.Root)\")) { $p.Substring($plan.Root.Length + 1) } else { $p } }
        Write-VpLog "Plan for '$($plan.Movie)' in $($plan.Root):" -Level Step
        foreach ($item in @($plan.Items | Where-Object Action -ne 'junk' | Sort-Object { @{ keep = 0; check = 1 }[$_.Action] }, Target)) {
            Write-VpLog ("{0,-5} {1,8}  {2}  [{3}{4}]" -f $item.Action, $item.Duration, (& $relative $item.Target), $item.From, $(if ($item.Note -and $item.Action -ne 'keep') { ": $($item.Note)" })) -Level Info
        }
        $junk = @($plan.Items | Where-Object Action -eq 'junk')
        if ($junk) { Write-VpLog "junk  $($junk.Count) file(s) to _junk: $(($junk | ForEach-Object { Split-Path $_.Source -Leaf }) -join ', ')" -Level Info }
        $junk | ForEach-Object { Write-VpLog "junk: $($_.Source) - $($_.Note)" }
        if ($planPath) { Write-VpLog "Plan saved to $planPath (edit it and apply with -PlanFile to change names)" -Level Info }

        if ($showOnly) { Write-VpLog "What if: would move $(@($plan.Items).Count) file(s) for '$($plan.Movie)'" -Level Info; return }
        if (!$Force -and (Read-Host 'Apply this plan? [y/N]') -notmatch '^y') { Write-VpLog 'Plan not applied' -Level Info; return }

        $moved = 0
        foreach ($item in $plan.Items) {
            if (!(Test-Path -LiteralPath $item.Source)) { Write-VpLog "Missing, not moved: $($item.Source)" -Level Warn; continue }
            if (Test-Path -LiteralPath $item.Target) { Write-VpLog "Already exists, not moved: $($item.Target)" -Level Warn; continue }
            New-Item -ItemType Directory -Path (Split-Path $item.Target) -Force | Out-Null
            Move-Item -LiteralPath $item.Source -Destination $item.Target
            Write-VpLog "Moved '$($item.Source)' -> '$($item.Target)'"
            $moved++
        }
        # disc.json goes to the log folder (useful for contributing the disc to TheDiscDB); emptied folders are removed
        foreach ($folder in $plan.Folders) {
            $sidecar = Join-Path $folder 'disc.json'
            if (Test-Path -LiteralPath $sidecar) {
                Move-Item -LiteralPath $sidecar -Destination (Join-Path (Get-VpLogDirectory) "$(Get-Date -Format 'yyyyMMdd-HHmmss') $(Split-Path $folder -Leaf).disc.json") -Force
            }
            if ((Test-Path -LiteralPath $folder) -and !(Get-ChildItem -LiteralPath $folder -Force)) { Remove-Item -LiteralPath $folder }
        }
        Write-VpLog "Moved $moved of $(@($plan.Items).Count) file(s): $($plan.MovieDirectory)" -Level Done
        Write-Output $plan.MovieDirectory
    }
}

function New-VpExtraPlan {
    # Works out Rename-DiscExtra's plan: { Movie, MovieDirectory, Root, Folders, Items = Action/Source/Target/Duration/From/Note }
    param([string[]]$Folders, [string]$Title, [string]$Edition, [string]$DestinationRoot, [string]$LibraryPath, [string]$Model)
    # The edition goes in the film's file name, not the folder name ('{edition-X}' in -Title also works)
    $edition = if ($Edition) { "{edition-$(($Edition -replace '^\{?edition-|\}$', '' -replace '[\\/:*?"<>|{}]', '').Trim())}" }
    elseif ($Title -match '\{edition-[^}]+\}') { $Matches[0] }
    $Title = ($Title -replace '\{edition-[^}]+\}', '').Trim()
    $root = if ($DestinationRoot) { $DestinationRoot.TrimEnd('\') } else { Split-Path $Folders[0] }
    Write-VpLog "Naming the titles in $(($Folders | ForEach-Object { "'$(Split-Path $_ -Leaf)'" }) -join ', ')" -Level Step
    $discs = @($Folders | ForEach-Object { Get-VpDiscFile $_ })
    $id = 0
    foreach ($f in $discs.Files) { $id++; $f | Add-Member -NotePropertyName Id -NotePropertyValue $id }
    $all = @($discs.Files)
    if (!$all) { throw "No MKV files in $($Folders -join ', ')" }

    # 1. TheDiscDB: by the disc's identifiers, else by title and runtimes
    foreach ($d in $discs) {
        $tdd = if ($d.Disc.GlobalDiscId -or $d.Disc.ContentHash) { Get-VpTheDiscDbDisc $d.Disc.GlobalDiscId $d.Disc.ContentHash }
        if (!$tdd) {
            $hint = if ($Title) { $Title } elseif ($d.Disc.DiscName) { $d.Disc.DiscName } else { Split-Path $d.Folder -Leaf }
            $hint = ($hint -replace '_', ' ' -replace '(?i)\b(4K|UHD|Blu-?ray|disc \d+|\d{4})\b', '' -replace '\s+-\s*$|\s+', ' ').Trim(' ', '-')
            $tdd = Find-VpTheDiscDbDisc $hint $d.Files
        }
        $d | Add-Member -NotePropertyName TheDiscDb -NotePropertyValue $tdd
        foreach ($f in $d.Files) {
            # "<type>: <name>" (several joined with " OR " when runtimes alone can't tell them apart), 'not listed', or $null
            $named = @(if ($tdd) { Get-VpTitleMatch $f $tdd.Titles | Where-Object Name })
            $value = if (!$tdd) { $null } elseif ($named) { ($named | ForEach-Object { "$($_.Type): $($_.Name)" }) -join ' OR ' } else { 'not listed' }
            $f | Add-Member -NotePropertyName TheDiscDb -NotePropertyValue $value
        }
        Write-VpLog "$(Split-Path $d.Folder -Leaf): $(if ($tdd) { "TheDiscDB has $($tdd.Movie), $($tdd.Release) / $($tdd.Disc) ($($tdd.Match)); names $(@($d.Files | Where-Object { $_.TheDiscDb -and $_.TheDiscDb -ne 'not listed' }).Count) of $($d.Files.Count) files" } else { 'not in TheDiscDB' })" -Level Info
    }
    $movieGuess = if ($Title) { $Title } else { @($discs.TheDiscDb | Where-Object { $_ } | ForEach-Object Movie)[0] }
    if (!$movieGuess) { $movieGuess = ((Split-Path $discs[0].Folder -Leaf) -replace '_', ' ' -replace '(?i)\b(4K|UHD|Blu-?ray)\b', '' -replace '\s+', ' ').Trim(' ', '-') }

    # 2. For files TheDiscDB doesn't name: DVDCompare listings and frames
    $unnamed = @($all | Where-Object { !$_.TheDiscDb -or ($_.TheDiscDb -eq 'not listed' -and $_.Seconds -ge 120) })
    $dvdCompare = $null
    if ($unnamed) {
        $uhd = [bool]($all | Where-Object { $_.Video -match 'x(\d+)$' -and [int]$Matches[1] -gt 1100 })
        $dvdCompare = Get-VpDvdCompareText $movieGuess $uhd
        Write-VpLog "DVDCompare: $(if ($dvdCompare) { "$(([regex]::Matches($dvdCompare, '(?m)^=== ')).Count) page(s)" } else { 'nothing found' })" -Level Info
        $frameDir = Join-Path $env:TEMP "fmVideoProcessing\frames\$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        $n = 0
        foreach ($f in $unnamed) {
            $n++
            Write-Progress -Id 1 -Activity 'Taking frames of the unnamed titles' -Status "$($f.Name) ($n of $($unnamed.Count))" -PercentComplete (100 * $n / $unnamed.Count)
            $f | Add-Member -NotePropertyName Frames -NotePropertyValue @(New-VpContactSheet $f.FullName $f.Seconds $frameDir "file$($f.Id)")
        }
        Write-Progress -Id 1 -Activity 'Taking frames of the unnamed titles' -Completed
    }

    # Existing folders for the film (library, earlier discs), so names and numbering carry on
    $term = ($movieGuess -replace '\{[^}]*\}|\(\d{4}\)', '' -replace '[\\/:*?"<>|\[\]]', '').Trim()
    $existing = @(foreach ($base in @($LibraryPath, $root)) {
            if (!$base -or !$term) { continue }
            try { $dirs = @(Get-ChildItem -LiteralPath $base -Directory -ErrorAction Stop | Where-Object { $_.Name -like "$term*" -and $_.FullName -notin $Folders } | Select-Object -First 3) }
            catch { Write-VpLog "Couldn't read $base`: $_"; continue }
            foreach ($dir in $dirs) {
                [ordered]@{ folder = $dir.FullName; files = @(Get-ChildItem -LiteralPath $dir.FullName -Recurse -File -Filter *.mkv | ForEach-Object { $_.FullName.Substring($dir.FullName.Length + 1) }) }
            }
        })

    # 3. Claude weighs it all
    $request = [ordered]@{
        titleGiven      = $Title
        editionGiven    = $edition
        discs           = @(foreach ($d in $discs) {
                [ordered]@{
                    folder     = Split-Path $d.Folder -Leaf
                    volumeName = $d.Disc.Volume
                    theDiscDb  = if ($d.TheDiscDb) { [ordered]@{ movie = $d.TheDiscDb.Movie; release = $d.TheDiscDb.Release; disc = $d.TheDiscDb.Disc; matchedBy = $d.TheDiscDb.Match } }
                    files      = @(foreach ($f in $d.Files) {
                            [ordered]@{ id = $f.Id; file = $f.Name; duration = [timespan]::FromSeconds($f.Seconds).ToString('h\:mm\:ss'); video = $f.Video
                                discTitleName = $f.DiscTitleName; sourcePlaylist = $f.SourceFile; theDiscDb = $f.TheDiscDb; frames = $f.Frames }
                        })
                }
            })
        existingFolders = $existing
        dvdcompare      = $dvdCompare
    }
    $answer = $null
    if (Get-Command claude -CommandType Application -ErrorAction SilentlyContinue) {
        Write-Progress -Id 1 -Activity 'Naming the titles with Claude' -Status "$($all.Count) file(s), $($unnamed.Count) without a TheDiscDB name"
        $runDir = if ($frameDir -and (Test-Path -LiteralPath $frameDir)) { $frameDir } else { Join-Path $env:TEMP 'fmVideoProcessing\review' }
        New-Item -ItemType Directory -Path $runDir -Force | Out-Null
        Push-Location $runDir
        try {
            $requestJson = $request | ConvertTo-Json -Depth 8
            $requestPath = Join-Path (Get-VpLogDirectory) "$(Get-Date -Format 'yyyyMMdd-HHmmss') $($movieGuess -replace '[\\/:*?"<>|]', '_') extras request.json"
            Set-Content -LiteralPath $requestPath $requestJson -Encoding utf8
            Write-VpLog "What Claude is given: $requestPath"
            $raw = $requestJson | claude -p $script:ExtraNamingPrompt --model $Model --tools Read --allowedTools Read --output-format json `
                --json-schema $script:ExtraNamingSchema --no-session-persistence --setting-sources "" 2>&1
        }
        finally { Pop-Location; Write-Progress -Id 1 -Activity 'Naming the titles with Claude' -Completed }
        try { $r = ($raw -join "`n") | ConvertFrom-Json } catch { $r = $null }
        if ($r) { Write-VpLog "Claude: $($r.num_turns) turn(s), `$$([math]::Round([double]$r.total_cost_usd, 2)), $([math]::Round([double]$r.duration_ms / 1000))s" }
        if ($r -and !$r.is_error -and $r.structured_output) { $answer = $r.structured_output }
        else { Write-VpLog "Claude couldn't name the titles: $($raw | Select-Object -Last 1)" -Level Warn }
    }
    else { Write-VpLog "Claude Code ('claude') isn't on PATH: only TheDiscDB names are used" -Level Warn }
    if ($frameDir) { Remove-Item -LiteralPath $frameDir -Recurse -Force -ErrorAction SilentlyContinue }

    # The plan, checked: every file once, safe paths in Plex's folders, no clashes (those go to _check)
    $movie = if ($Title -match '\(\d{4}\)') { $Title } elseif ($answer.movie) { $answer.movie } else { $movieGuess }
    $movie = ($movie -replace ':', ' -' -replace '[\\/*?"<>|]', '' -replace '\s+', ' ').Trim()
    $libraryMatch = @($existing | Where-Object { (Split-Path $_.folder -Leaf) -eq $movie })[0]
    if ($libraryMatch) { $movie = Split-Path $libraryMatch.folder -Leaf }   # the library's exact spelling
    $movieDir = Join-Path $root $movie
    $taken = @{}
    $items = foreach ($f in $all) {
        $c = @($answer.files | Where-Object id -eq $f.Id)[0]
        $action = if ($c) { $c.action } else { 'check' }
        $from = if ($c) { $c.source } else { 'none' }
        $note = if ($c) { $c.note } else { 'not named' }
        if (!$c -and $f.TheDiscDb -and $f.TheDiscDb -ne 'not listed') {
            # no answer from Claude: TheDiscDB's name as is
            $type, $name = ($f.TheDiscDb -split ' OR ')[0] -split ': ', 2
            $folder = @{ MainMovie = ''; DeletedScene = 'Deleted Scenes'; Trailer = 'Trailers' }[$type]
            if ($null -eq $folder) { $folder = 'Featurettes' }
            $action = 'keep'; $from = 'TheDiscDB'; $note = ''
            $c = [pscustomobject]@{ path = $(if ($folder) { "$folder\$name" } else { $movie }) }
        }
        elseif (!$c -and $f.TheDiscDb -eq 'not listed' -and $f.Seconds -lt 120) { $action = 'junk'; $note = 'not listed by TheDiscDB' }
        $target = $null
        if ($action -eq 'keep') {
            $rel = ConvertTo-VpExtraPath $c.path
            # the given edition on the film's file (a file in the folder itself without an edition of its own)
            if ($rel -and $edition -and $rel -notmatch '\\|\{edition-' -and $rel.StartsWith($movie)) { $rel = $movie + $edition + $rel.Substring($movie.Length) }
            if ($rel) { $target = Join-Path $movieDir $rel } else { $action = 'check'; $note = "unusable name '$($c.path)'" }
        }
        if ($target -and ($taken[$target] -or (Test-Path -LiteralPath $target))) { $action = 'check'; $note = "name taken: $($c.path)"; $target = $null }
        if (!$target) {
            $prefix = if ($discs.Count -gt 1) { "$(Split-Path $f.Folder -Leaf) - " } else { '' }
            $target = Join-Path $root "_$action\$movie\$prefix$($f.Name)"
        }
        $taken[$target] = $true
        [pscustomobject]@{ Action = $action; Source = $f.FullName; Target = $target; Duration = [timespan]::FromSeconds($f.Seconds).ToString('h\:mm\:ss'); From = $from; Note = $note }
    }
    [pscustomobject]@{ Movie = $movie; MovieDirectory = $movieDir; Root = $root; Folders = @($Folders); Items = @($items) }
}

<#
.SYNOPSIS
Rips a disc and turns it into a Plex movie folder: Invoke-MakeMkv, Invoke-Handbrake, Add-OcrSubtitle, Rename-DiscExtra.
.EXAMPLE
Invoke-DiscRip
.EXAMPLE
Invoke-DiscRip -Title 'Thriller A Cruel Picture (1973)'   # a disc whose volume name says little (e.g. VS396A)
#>
function Invoke-DiscRip {
    [cmdletbinding(SupportsShouldProcess = $true)]
    param(
        [parameter(Position = 0)]
        [string]$Source = 'D:\',
        # The film, as 'Title (Year)'; helps naming when the disc isn't in TheDiscDB
        [string]$Title,
        # Edition for the film's file name, e.g. 'Criterion' (see Rename-DiscExtra)
        [string]$Edition,
        [string]$MakeMkvDirectory = 'C:\Users\tony\Desktop\Video\_tmp\.rip\MakeMKV',
        [string]$HandbrakeDirectory = 'C:\Users\tony\Desktop\Video\_tmp\.rip\Handbrake',
        [int]$MinLengthSeconds = 5,
        [switch]$SkipOcrSubtitles,
        # Leave the encoded titles under their MakeMKV names
        [switch]$SkipRename,
        # Apply the naming plan without asking (it's still shown, saved and logged; doubtful files still go to _check)
        [switch]$Force,
        [switch]$SkipUpdateCheck,
        # Log file, or folder for an auto-named one; '' for none (see the Output and logging region)
        [string]$LogFile = $script:DefaultLogDirectory
    )
    if (!$SkipUpdateCheck) { Confirm-VideoToolUpdate }
    $vpLogFile = Resolve-VpLogFile $PSBoundParameters $LogFile "$(if ($Title) { $Title } else { 'disc' }) rip"
    $started = Get-Date
    $ripped = Invoke-MakeMkv $Source -DestinationDirectory $MakeMkvDirectory -MinLengthSeconds $MinLengthSeconds -SkipUpdateCheck
    if (!$ripped) { return }
    $encoded = Invoke-Handbrake $ripped -DestinationDirectory $HandbrakeDirectory -SkipUpdateCheck
    if (!$encoded) { return }
    if (!$SkipOcrSubtitles) { Add-OcrSubtitle $encoded }
    Write-VpLog "Ripped, encoded$(if (!$SkipOcrSubtitles) { ' and subtitled' }) in $(Format-VpDuration ((Get-Date) - $started))" -Level Done
    if ($SkipRename) { $encoded } else { Rename-DiscExtra $encoded -Title $Title -Edition $Edition -Force:$Force }
}
#endregion

#region Tool update checks
# Tools this module shells out to (plus ffmpeg, kept on the same update path for ad-hoc use).
# Source 'winget': Id is the winget package id. Source 'github': Id is owner/repo and Asset the release zip,
# unpacked into InstallDir. PathDir is the folder that must be on PATH when the installer doesn't add it.
# VersionArgs is used for exes without a version resource.
$script:VideoTools = @(
    [pscustomobject]@{ Name = 'MakeMKV';      Command = 'makemkvcon64'; Source = 'winget'; Id = 'GuinpinSoft.MakeMKV';       VersionArgs = $null;       PathDir = "${env:ProgramFiles(x86)}\MakeMKV" }
    [pscustomobject]@{ Name = 'HandBrakeCLI'; Command = 'HandBrakeCLI'; Source = 'winget'; Id = 'HandBrake.HandBrake.CLI';   VersionArgs = '--version'; PathDir = $null }
    [pscustomobject]@{ Name = 'MediaInfo';    Command = 'mediainfo';    Source = 'winget'; Id = 'MediaArea.MediaInfo';       VersionArgs = $null;       PathDir = $null }
    [pscustomobject]@{ Name = 'MKVToolNix';   Command = 'mkvmerge';     Source = 'winget'; Id = 'MoritzBunkus.MKVToolNix';   VersionArgs = $null;       PathDir = "$env:ProgramFiles\MKVToolNix" }
    [pscustomobject]@{ Name = 'Tesseract';    Command = 'tesseract';    Source = 'winget'; Id = 'UB-Mannheim.TesseractOCR';  VersionArgs = '--version'; PathDir = "$env:ProgramFiles\Tesseract-OCR" }
    [pscustomobject]@{ Name = 'SeConv';       Command = 'seconv';       Source = 'github'; Id = 'SubtitleEdit/subtitleedit'; VersionArgs = $null;       PathDir = "$env:LOCALAPPDATA\Programs\SeConv"; Asset = 'SeConv-Windows-x64.zip' }
    [pscustomobject]@{ Name = 'FFmpeg';       Command = 'ffmpeg';       Source = 'winget'; Id = 'Gyan.FFmpeg';               VersionArgs = '-version';  PathDir = $null }
)
$script:UpdateStatePath = Join-Path $env:LOCALAPPDATA 'fmVideoProcessing\updatecheck.json'

# Adds a folder to the user PATH (persisted) and to this session's PATH
function Add-UserPathEntry {
    param([string]$Directory)
    $user = @([Environment]::GetEnvironmentVariable('Path', 'User') -split ';' | Where-Object { $_ })
    if ($Directory -notin $user) {
        [Environment]::SetEnvironmentVariable('Path', (($user + $Directory) -join ';'), 'User')
        Write-Host "Added to user PATH: $Directory" -ForegroundColor Yellow
    }
    if ($Directory -notin ($env:Path -split ';')) { $env:Path = "$env:Path;$Directory" }
}

function Get-LatestToolVersion {
    param($Tool)
    if ($Tool.Source -eq 'github') {
        (Invoke-RestMethod "https://api.github.com/repos/$($Tool.Id)/releases/latest" -ErrorAction Stop).tag_name
    }
    else {
        $line = winget show --id $Tool.Id --exact --source winget --accept-source-agreements 2>$null |
            Select-String '^Version:\s*(.+)$' | Select-Object -First 1
        if ($line) { $line.Matches[0].Groups[1].Value.Trim() }
    }
}

<#
.SYNOPSIS
Installs or upgrades a tool used by this module, then makes sure its command resolves on PATH.
.EXAMPLE
Install-VideoTool SeConv
.EXAMPLE
Install-VideoTool *    # everything
#>
function Install-VideoTool {
    [cmdletbinding()]
    param(
        [parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)]
        [string[]]$Name
    )
    process {
        foreach ($tool in $script:VideoTools | Where-Object { $toolName = $_.Name; $Name | Where-Object { $toolName -like $_ } }) {
            Install-VideoToolCore $tool
        }
    }
}

function Install-VideoToolCore {
    param($Tool)
    if ($Tool.Source -eq 'github') {
        $release = Invoke-RestMethod "https://api.github.com/repos/$($Tool.Id)/releases/latest" -ErrorAction Stop
        $asset = $release.assets | Where-Object { $_.name -eq $Tool.Asset } | Select-Object -First 1
        if (!$asset) { throw "$($Tool.Asset) not found in $($Tool.Id) release $($release.tag_name)" }
        $zip = Join-Path $env:TEMP $asset.name
        Write-Host "[DOWNLOAD] $($asset.browser_download_url)" -ForegroundColor Green
        Invoke-WebRequest $asset.browser_download_url -OutFile $zip
        New-Item -ItemType Directory -Path $Tool.PathDir -Force | Out-Null
        Expand-Archive $zip -DestinationPath $Tool.PathDir -Force
        Remove-Item $zip
    }
    else {
        $command = "winget install --id $($Tool.Id) --exact --source winget --accept-package-agreements --accept-source-agreements"
        Write-Host "[COMMAND] $command" -ForegroundColor Green
        Invoke-Expression $command
        if ($LASTEXITCODE -eq -1978335189) { Write-Host "$($Tool.Name) already up to date per winget" -ForegroundColor Yellow }
        elseif ($LASTEXITCODE -ne 0) { Write-Warning "winget exited with code $LASTEXITCODE" }
    }
    if (!(Get-Command $Tool.Command -CommandType Application -ErrorAction SilentlyContinue)) {
        if ($Tool.PathDir -and (Test-Path (Join-Path $Tool.PathDir "$($Tool.Command).exe"))) {
            Add-UserPathEntry $Tool.PathDir
        }
        else { Write-Warning "$($Tool.Command) still isn't on PATH after installing $($Tool.Name)" }
    }
}

function ConvertTo-ToolVersion {
    param([string]$Text)
    if ($Text -match '\d+(\.\d+){1,3}') {
        # Pad missing parts with 0 so 103.0 equals 103.0.0 ([version] treats a missing part as -1)
        $v = [version]$matches[0]
        [version]::new($v.Major, $v.Minor, [Math]::Max($v.Build, 0), [Math]::Max($v.Revision, 0))
    }
}

# Dates are stored as yyyyMMdd because ConvertFrom-Json turns ISO-looking dates into DateTime
function Read-UpdateState {
    $state = [pscustomobject]@{ CheckedOn = $null; PromptedOn = $null; Latest = @() }
    if (Test-Path $script:UpdateStatePath) {
        try {
            $json = Get-Content $script:UpdateStatePath -Raw | ConvertFrom-Json
            $state.CheckedOn = $json.CheckedOn
            $state.PromptedOn = $json.PromptedOn
            $state.Latest = @($json.Latest)
        }
        catch { Write-Verbose "Ignoring unreadable update state: $_" }
    }
    $state
}

function Save-UpdateState {
    param($State)
    New-Item -Path (Split-Path $script:UpdateStatePath) -ItemType Directory -Force | Out-Null
    $State | ConvertTo-Json -Depth 4 | Set-Content $script:UpdateStatePath
}

# Path of the exe the command resolves to on PATH, following winget's Links symlinks
function Get-ToolPath {
    param($Tool)
    $cmd = Get-Command $Tool.Command -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) {
        $item = Get-Item $cmd.Source
        if ($item.LinkTarget) { $item.LinkTarget } else { $item.FullName }
    }
}

function Get-ToolInstalledVersion {
    param($Tool, [string]$Path)
    if ($Tool.VersionArgs) {
        # No version resource on these exes, so read the version line of their output
        # (HandBrakeCLI prints hardware-encoder versions first, e.g. "nvenc: version 13.1")
        $pattern = if ($Tool.Name -eq 'HandBrakeCLI') { 'HandBrake\s+\d' } else { '\d+\.\d+' }
        ConvertTo-ToolVersion ("$(& $Path $Tool.VersionArgs 2>&1 | Select-String $pattern | Select-Object -First 1)")
    }
    else {
        ConvertTo-ToolVersion (Get-Item $Path).VersionInfo.ProductVersion
    }
}

<#
.SYNOPSIS
Compares the installed tools (on PATH) against their latest releases.
.DESCRIPTION
The installed version is read from the exe each command resolves to on PATH; Missing means it doesn't resolve.
The latest versions come from winget (GitHub releases for seconv) and are cached for the rest of the day;
-Refresh forces a new lookup.
#>
function Get-VideoToolStatus {
    [cmdletbinding()]
    param(
        [switch]$Refresh
    )

    $state = Read-UpdateState
    $today = Get-Date -Format 'yyyyMMdd'
    if ($Refresh -or $state.CheckedOn -ne $today) {
        $latest = foreach ($tool in $script:VideoTools) {
            try {
                $version = Get-LatestToolVersion $tool
                if ($version) { [pscustomobject]@{ Id = $tool.Id; Version = $version } }
            }
            catch { Write-Verbose "Latest-version lookup failed for $($tool.Id): $_" }
        }
        # Saved even when empty (winget missing / offline) so we don't retry on every run today
        $state.CheckedOn = $today
        $state.Latest = @($latest)
        Save-UpdateState $state
    }

    foreach ($tool in $script:VideoTools) {
        $path = Get-ToolPath $tool
        $installed = if ($path) { Get-ToolInstalledVersion $tool $path }
        $latestVersion = ConvertTo-ToolVersion (($state.Latest | Where-Object { $_.Id -eq $tool.Id }).Version)
        [pscustomobject]@{
            Name      = $tool.Name
            Command   = $tool.Command
            Source    = $tool.Source
            Id        = $tool.Id
            Path      = $path
            Installed = $installed
            Latest    = $latestVersion
            Missing   = !$path
            Outdated  = [bool]($installed -and $latestVersion -and $installed -lt $latestVersion)
        }
    }
}

<#
.SYNOPSIS
Warns when a wrapped tool is out of date and offers to update it, at most once per day.
.DESCRIPTION
Called at the start of Invoke-MakeMkv and Invoke-Handbrake. When something is outdated you can update now,
print the winget commands to run yourself, skip until tomorrow, or cancel the operation (asked again next run).
-Action answers without prompting, for scripts. Nothing is prompted when input is redirected.
#>
function Confirm-VideoToolUpdate {
    [cmdletbinding()]
    param(
        [ValidateSet('Prompt', 'Update', 'Commands', 'Skip', 'Cancel')]
        [string]$Action = 'Prompt',
        [switch]$Force
    )

    $today = Get-Date -Format 'yyyyMMdd'
    if (!$Force -and (Read-UpdateState).PromptedOn -eq $today) { return }

    $outdated = @(Get-VideoToolStatus -Refresh:$Force | Where-Object { $_.Outdated -or $_.Missing })
    if (!$outdated) { return }

    Write-Host "Tools used by this module need installing or updating:" -ForegroundColor Yellow
    foreach ($tool in $outdated) {
        $current = if ($tool.Missing) { 'not on PATH' } else { $tool.Installed }
        Write-Host ("  {0,-13} {1} -> {2}" -f $tool.Name, $current, $tool.Latest) -ForegroundColor Yellow
    }
    $commands = $outdated | ForEach-Object {
        if ($_.Source -eq 'github') { "Install-VideoTool $($_.Name)    # downloads the $($_.Id) GitHub release" }
        else { "winget install --id $($_.Id) --exact --source winget --accept-package-agreements --accept-source-agreements" }
    }

    if ($Action -eq 'Prompt') {
        if ([Console]::IsInputRedirected -or ![Environment]::UserInteractive) {
            Write-Warning "Not prompting (non-interactive). To update, run:`n$($commands -join "`n")"
            return
        }
        $choices = [System.Management.Automation.Host.ChoiceDescription[]]@(
            (New-Object System.Management.Automation.Host.ChoiceDescription '&Update now', 'Run winget for the outdated tools, then stop so you can restart with the new versions')
            (New-Object System.Management.Automation.Host.ChoiceDescription 'Show &commands', 'Print the winget commands to copy and run yourself, then stop')
            (New-Object System.Management.Automation.Host.ChoiceDescription '&Skip today', 'Continue with the current versions and stop asking until tomorrow')
            (New-Object System.Management.Automation.Host.ChoiceDescription 'C&ancel', 'Stop this operation (asked again next run)')
        )
        $Action = @('Update', 'Commands', 'Skip', 'Cancel')[$Host.UI.PromptForChoice('Tool updates', 'How do you want to proceed?', $choices, 2)]
    }

    switch ($Action) {
        'Skip' {
            $state = Read-UpdateState
            $state.PromptedOn = $today
            Save-UpdateState $state
        }
        'Commands' {
            Write-Host "Run these, then start a new PowerShell session and re-run:" -ForegroundColor Green
            $commands | ForEach-Object { Write-Host "  $_" -ForegroundColor Green }
            throw "Stopped so the tools can be updated"
        }
        'Update' {
            foreach ($status in $outdated) {
                try { Install-VideoTool $status.Name }
                catch { Write-Warning "Installing $($status.Name) failed: $_" }
            }
            throw "Tools updated - start a new PowerShell session and re-run"
        }
        'Cancel' { throw "Cancelled" }
    }
}
#endregion

Export-ModuleMember -Function Invoke-DiscRip
Export-ModuleMember -Function Rename-DiscExtra
Export-ModuleMember -Function Invoke-MakeMkv
Export-ModuleMember -Function Invoke-Handbrake
Export-ModuleMember -Function Invoke-ReencodeQueue
Export-ModuleMember -Function Get-HandbrakeAudioPlan
Export-ModuleMember -Function Get-VideoToolStatus
Export-ModuleMember -Function Confirm-VideoToolUpdate
Export-ModuleMember -Function Install-VideoTool
Export-ModuleMember -Function Add-OcrSubtitle
Export-ModuleMember -Function Invoke-SubtitleReview
