#region Prerequisites
<#
Set-Alias mediainfo 'C:\Program Files\MediaInfo\CLI\MediaInfo.exe'
Set-Alias makemkvcon64 'C:\Program Files (x86)\MakeMKV\makemkvcon64.exe'
Set-Alias makemkvcon 'C:\Program Files (x86)\MakeMKV\makemkvcon.exe'
Set-Alias HandBrakeCLI 'C:\Program Files\HandBrake\CLI\HandBrakeCLI.exe'
#>
#endregion

# C:\Program Files\WindowsPowerShell\Modules\{module name}\{module name}.psm1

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
        [switch]$NoDedupe
    )

    if ($SourceDirectory -match "^([A-Za-z]{1}:)\\?$") {
        Write-Host "Root drive path detected" -ForegroundColor Blue
        $driveInfoRaw = & makemkvcon64 -r --cache=1 info disc:9999 | Select-String "DRV:.*\`"$($matches.1)\`"$"
        $driveInfo = $driveInfoRaw -split ','
        $driveIndex = $driveInfo[0] -replace 'DRV:', ''
        $volumeName = $driveInfo[5] -replace '"', ''
        Write-Host "Found drive index '$driveIndex'" -ForegroundColor Blue
        Write-Host "Found volume name '$volumeName'" -ForegroundColor Blue
        $destinationFolderName = $volumeName
        $sourceArg += "disc:$driveIndex"
    }
    else {
        $sourceArg += "file:$SourceDirectory"
        $destinationFolderName = Split-Path $SourceDirectory.TrimEnd('\') -Leaf
    }

    $fullWorkingPath = (Join-Path $DestinationDirectory $destinationFolderName)
    if (Test-Path $fullWorkingPath) {
        $destinationFolderName = "$destinationFolderName $(Get-Date -Format 'yyyyMMdd_HHmmss')"
        $fullWorkingPath = (Join-Path $DestinationDirectory $destinationFolderName)
    }
    New-Item -Path $fullWorkingPath -ItemType Directory | Out-Null

    Write-Host "Scanning disc titles" -ForegroundColor Blue
    $titles = Get-MakeMkvTitle (& makemkvcon64 -r --cache=1 --minlength=0 info $sourceArg)

    # --minlength must match the info scan above (0): MakeMKV renumbers titles when it filters them out, which would shift every title id
    $baseArgs = '--decrypt', '--directio=true', '--cache=1024', '--minlength=0', 'mkv', '--progress=stdout', $sourceArg
    if ($titles) {
        $selected = if ($NoDedupe) { $titles | Where-Object { $_.Seconds -ge $MinLengthSeconds } }
                    else { Select-MakeMkvTitle $titles -MinLengthSeconds $MinLengthSeconds }
        $ripCommands = $selected | ForEach-Object { , ($baseArgs + $_.Id + $fullWorkingPath) }
    }
    else {
        Write-Warning "Could not read title list, ripping all titles"
        $ripCommands = , ($baseArgs + 'all' + $fullWorkingPath)
    }

    $failedRips = 0
    foreach ($ripArgs in $ripCommands) {
        Write-Host "[COMMAND] makemkvcon64 $ripArgs" -ForegroundColor Green
        if ($PSCmdlet.ShouldProcess("$ripArgs", "MakeMkvCon64")) {
            & makemkvcon64 $ripArgs | Write-Host
            if ($LASTEXITCODE -ne 0) {
                Write-Error "makemkvcon64 exited with code $LASTEXITCODE for: $ripArgs"
                $failedRips++
            }
        }
    }

    # Not emitting the path stops a piped Invoke-Handbrake from encoding a partial rip
    if ($failedRips) {
        throw "$failedRips rip(s) failed, see errors above. Files so far are in '$fullWorkingPath'"
    }
    if (!$WhatIfPreference -and $selected) {
        $ripped = @(Get-ChildItem $fullWorkingPath -Filter *.mkv).Count
        if ($ripped -lt @($selected).Count) {
            Write-Warning "Expected $(@($selected).Count) files but found $ripped in '$fullWorkingPath'"
        }
    }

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
            Write-Host "Skipping title $($t.Id) - duplicate of title $($winner.Id)" -ForegroundColor Blue
        }
        $winner
    }

    # "Play all" playlists: every clip already exists as its own title
    $singleClips = $kept | Where-Object { $_.Segments -notmatch ',' } | ForEach-Object { $_.Segments }
    $kept = $kept | Where-Object {
        $isPlayAll = $_.Segments -match ',' -and !($_.Segments -split ',' | Where-Object { $_ -notin $singleClips })
        if ($isPlayAll) {
            Write-Host "Skipping title $($_.Id) - plays clips $($_.Segments), each ripped as its own title" -ForegroundColor Blue
        }
        !$isPlayAll
    }

    $kept | Where-Object {
        if ($_.Seconds -lt $MinLengthSeconds) {
            Write-Host "Skipping title $($_.Id) - $($_.Seconds)s is under the $($MinLengthSeconds)s minimum" -ForegroundColor Blue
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
        [int]$MaxLengthMins
    )

    if (Test-Path $SourceDirectory) {
        $sourceDirectoryName = (Get-Item $SourceDirectory).Name
    }
    else {
        throw "Source directory '$SourceDirectory' not found"
    }
    # https://handbrake.fr/docs/en/latest/cli/cli-options.html
    # https://handbrake.fr/docs/en/latest/technical/official-presets.html
    $filesToProcess = @()
    Get-ChildItem $SourceDirectory -Filter *.mkv | 
        ForEach-Object {
            Write-Host "Inspecting '$_'" -ForegroundColor Blue
            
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
                    Write-Host "Skipping file - $($durationMinutes)m outside of target range" -ForegroundColor Blue
                }
            }
            
            if ($doAdd) {
                $numAudio = mediainfo --Inform='General;%AudioCount%' $_.FullName
                if (!$numAudio) { $numAudio = 0 }
                $audioLangs = (mediainfo --Inform='Audio;%Language%,' $_.FullName) -split ','
                Write-Host "Found $numAudio audio tracks - $audioLangs" -ForegroundColor Blue
                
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
                Write-Host "Found $numSubtitle subtitle tracks - $subtitleLangs" -ForegroundColor Blue
    
                $includeSubtitleTracks = @()
                for ($i = 1; $i -le $subtitleLangs.Count; $i++) {
                    $index = $i - 1
                    if ($subtitleLangs[$index]) {
                        #if (Confirm-EnglishCode($subtitleLangs[$index])) {
                            $includeSubtitleTracks += $i
                        #    break
                        #}
                    }
                }

                $videoFormat, $scanType, $bitDepth, $hdrFormat = ((mediainfo --Inform='Video;%Format%|%ScanType%|%BitDepth%|%HDR_Format%' $_.FullName) | Select-Object -First 1) -split '\|'
                $isHighBitDepth = ([int]$bitDepth -gt 8) -or [bool]$hdrFormat
                # MediaInfo reports no scan type for HEVC (UHD Blu-ray is progressive-only), so treat it as progressive.
                # Otherwise only an explicit "Progressive" skips decomb; unknown/empty is treated as possibly interlaced.
                $needsDecomb = -not ($scanType -eq 'Progressive' -or $videoFormat -eq 'HEVC')
                Write-Host "Video $videoFormat, scan type '$scanType', bit depth '$bitDepth', HDR '$hdrFormat'" -ForegroundColor Blue

                $fullDestinationDirectory = Join-Path $DestinationDirectory $sourceDirectoryName
                if (!(Test-Path $fullDestinationDirectory)) {
                    New-Item -Path $fullDestinationDirectory -ItemType Directory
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
                    $handbrakeArgs += "--quality", "24.0"    # video quality (lower is better but larger file size)
                    $handbrakeArgs += "--cfr"                # constant framerate
        
                ### Audio Options
                    if ($numAudio -gt 0) {
                        $handbrakeArgs += "--audio", ($includeAudioTracks -join ',')             # audio tracks
                        $handbrakeArgs += "--aencoder", "ac3"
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
                Write-Host "COMMAND: HandBrakeCLI $handbrakeArgs" -ForegroundColor Green
                if ($PSCmdlet.ShouldProcess("$handbrakeArgs", "HandBrakeCli")) {
                    & HandBrakeCLI $handbrakeArgs
                }
            }
        }
    Write-Host "Processed $($filesToProcess.Count) files" -ForegroundColor Blue
}

Export-ModuleMember -Function Invoke-MakeMkv
Export-ModuleMember -Function Invoke-Handbrake
