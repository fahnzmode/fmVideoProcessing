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
        [switch]$NoDedupe,
        [switch]$SkipUpdateCheck
    )

    if (!$SkipUpdateCheck) { Confirm-VideoToolUpdate }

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
        # @() keeps this a list of argument arrays when only one title is selected
        $ripCommands = @($selected | ForEach-Object { , ($baseArgs + $_.Id + $fullWorkingPath) })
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
        [int]$MaxLengthMins,
        [switch]$SkipUpdateCheck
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

#region Tool update checks
# Tools this module shells out to. WingetId is used to look up the latest release.
$script:VideoTools = @(
    [pscustomobject]@{ Name = 'MakeMKV';      Command = 'makemkvcon64'; WingetId = 'GuinpinSoft.MakeMKV';      Exe = 'makemkvcon64.exe' }
    [pscustomobject]@{ Name = 'HandBrakeCLI'; Command = 'HandBrakeCLI'; WingetId = 'HandBrake.HandBrake.CLI'; Exe = 'HandBrakeCLI.exe' }
    [pscustomobject]@{ Name = 'MediaInfo';    Command = 'mediainfo';    WingetId = 'MediaArea.MediaInfo';     Exe = 'MediaInfo.exe' }
)
$script:UpdateStatePath = Join-Path $env:LOCALAPPDATA 'fmVideoProcessing\updatecheck.json'

function ConvertTo-ToolVersion {
    param([string]$Text)
    if ($Text -match '\d+(\.\d+){1,3}') { [version]$matches[0] }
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

function Get-ToolPath {
    param($Tool)
    $cmd = Get-Command $Tool.Command -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) {
        if ($cmd.CommandType -eq 'Alias') { $cmd.ResolvedCommand.Source } else { $cmd.Source }
    }
}

function Get-ToolInstalledVersion {
    param($Tool, [string]$Path)
    if ($Tool.Name -eq 'HandBrakeCLI') {
        # HandBrakeCLI.exe has no version resource, so read it from --version
        ConvertTo-ToolVersion ("$(& $Path --version 2>&1 | Select-String 'HandBrake\s+\d' | Select-Object -First 1)")
    }
    else {
        ConvertTo-ToolVersion (Get-Item $Path).VersionInfo.ProductVersion
    }
}

<#
.SYNOPSIS
Compares the installed MakeMKV, HandBrakeCLI and MediaInfo against the latest winget releases.
.DESCRIPTION
The installed version is read from the executable the module actually uses (the alias target).
The latest versions come from winget and are cached for the rest of the day; -Refresh forces a new lookup.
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
                $line = winget show --id $tool.WingetId --exact --source winget --accept-source-agreements 2>$null |
                    Select-String '^Version:\s*(.+)$' | Select-Object -First 1
                if ($line) { [pscustomobject]@{ Id = $tool.WingetId; Version = $line.Matches[0].Groups[1].Value.Trim() } }
            }
            catch { Write-Verbose "winget lookup failed for $($tool.WingetId): $_" }
        }
        # Saved even when empty (winget missing / offline) so we don't retry on every run today
        $state.CheckedOn = $today
        $state.Latest = @($latest)
        Save-UpdateState $state
    }

    foreach ($tool in $script:VideoTools) {
        $path = Get-ToolPath $tool
        $installed = if ($path) { Get-ToolInstalledVersion $tool $path }
        $latestVersion = ConvertTo-ToolVersion (($state.Latest | Where-Object { $_.Id -eq $tool.WingetId }).Version)
        [pscustomobject]@{
            Name      = $tool.Name
            Command   = $tool.Command
            WingetId  = $tool.WingetId
            Exe       = $tool.Exe
            Path      = $path
            Installed = $installed
            Latest    = $latestVersion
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

    $outdated = @(Get-VideoToolStatus -Refresh:$Force | Where-Object { $_.Outdated })
    if (!$outdated) { return }

    Write-Host "Newer versions of tools used by this module are available:" -ForegroundColor Yellow
    foreach ($tool in $outdated) {
        Write-Host ("  {0,-13} {1} -> {2}" -f $tool.Name, $tool.Installed, $tool.Latest) -ForegroundColor Yellow
    }
    $commands = $outdated | ForEach-Object {
        "winget install --id $($_.WingetId) --exact --source winget --accept-package-agreements --accept-source-agreements"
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
            foreach ($command in $commands) {
                Write-Host "[COMMAND] $command" -ForegroundColor Green
                Invoke-Expression $command
                if ($LASTEXITCODE -eq -1978335189) {
                    # 0x8A15002B: winget sees nothing newer, so this shell's alias is likely pointing at an older copy
                    Write-Host "Already up to date per winget. If it still shows as outdated, this session's alias points at an older copy." -ForegroundColor Yellow
                }
                elseif ($LASTEXITCODE -ne 0) { Write-Warning "winget exited with code $LASTEXITCODE" }
            }
            # winget installs some of these as portable packages in a new folder, leaving your Set-Alias lines pointing at the old exe
            foreach ($tool in $outdated) {
                $roots = "$env:LOCALAPPDATA\Microsoft\WinGet\Packages", "$env:ProgramFiles\WinGet\Packages"
                $newExe = $roots | Where-Object { Test-Path $_ } | ForEach-Object {
                    Get-ChildItem $_ -Directory -Filter "$($tool.WingetId)_*" | ForEach-Object {
                        Get-ChildItem $_.FullName -Recurse -File -Filter $tool.Exe
                    }
                } | Select-Object -First 1
                if ($newExe -and $newExe.FullName -ne $tool.Path) {
                    Write-Host "$($tool.Name) installed to a new location. Update your profile alias:" -ForegroundColor Yellow
                    Write-Host "  Set-Alias $($tool.Command) '$($newExe.FullName)'" -ForegroundColor Yellow
                }
            }
            throw "Tools updated - start a new PowerShell session and re-run"
        }
        'Cancel' { throw "Cancelled" }
    }
}
#endregion

Export-ModuleMember -Function Invoke-MakeMkv
Export-ModuleMember -Function Invoke-Handbrake
Export-ModuleMember -Function Get-VideoToolStatus
Export-ModuleMember -Function Confirm-VideoToolUpdate
