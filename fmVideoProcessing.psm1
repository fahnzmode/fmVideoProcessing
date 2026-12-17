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
    $titles = Get-MakeMkvTitle (& makemkvcon64 -r --cache=1 --minlength=0 info $sourceArg)
    Write-Progress -Id 1 -Activity "Ripping '$destinationFolderName'" -Completed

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
            Id       = $id
            Seconds  = [int][TimeSpan]::Parse($f[9]).TotalSeconds
            Bytes    = [int64]$f[11]
            Chapters = [int]$f[8]
            Segments = $f[26]   # source clip numbers, e.g. "7,2"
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
        [switch]$SkipOcrSubtitles,   # don't add SRT copies of English PGS subtitles (see Add-OcrSubtitle)
        # Log file, or folder for an auto-named one; '' for none (see the Output and logging region)
        [string]$LogFile = $script:DefaultLogDirectory
    )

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
                    if ($LASTEXITCODE -eq 0 -and !$SkipOcrSubtitles) {
                        Add-OcrSubtitle $fullDestinationPath
                    }
                }
            }
        }
    Write-VpLog "Processed $($filesToProcess.Count) file(s) into '$(Join-Path $DestinationDirectory $sourceDirectoryName)'" -Level Done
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
        Invoke-Handbrake -SourceDirectory $movie.FullName -DestinationDirectory $work -SkipUpdateCheck -SkipOcrSubtitles:$SkipOcrSubtitles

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
    }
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

Export-ModuleMember -Function Invoke-MakeMkv
Export-ModuleMember -Function Invoke-Handbrake
Export-ModuleMember -Function Invoke-ReencodeQueue
Export-ModuleMember -Function Get-HandbrakeAudioPlan
Export-ModuleMember -Function Get-VideoToolStatus
Export-ModuleMember -Function Confirm-VideoToolUpdate
Export-ModuleMember -Function Install-VideoTool
Export-ModuleMember -Function Add-OcrSubtitle
Export-ModuleMember -Function Invoke-SubtitleReview
