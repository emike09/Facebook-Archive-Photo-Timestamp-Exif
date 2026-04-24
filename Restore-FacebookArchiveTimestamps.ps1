[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$ArchiveRoot = (Get-Location).Path,
    [string]$ExifToolPath,
    [string]$OutputRoot,
    [string]$ReportPath,
    [ValidateSet('Earliest', 'Latest')]
    [string]$ConflictMode = 'Earliest',
    [switch]$IncludeVideos,
    [switch]$ResumeFromOutputRoot,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ImageExtensions = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
@('.jpg', '.jpeg', '.png', '.webp', '.heic', '.bmp', '.tif', '.tiff') | ForEach-Object {
    [void]$script:ImageExtensions.Add($_)
}

$script:VideoExtensions = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
@('.mp4', '.mov', '.m4v', '.avi') | ForEach-Object {
    [void]$script:VideoExtensions.Add($_)
}

$script:TimestampFormats = @(
    'MMM d, yyyy h:mm:ss tt',
    'MMM dd, yyyy h:mm:ss tt',
    'MMM d, yyyy h:mm tt',
    'MMM dd, yyyy h:mm tt'
)

$script:SourcePriorityRules = @(
    @{ Pattern = '\\posts\\album\\'; Score = 300 },
    @{ Pattern = '\\messages\\inbox\\'; Score = 250 },
    @{ Pattern = '\\messages\\archived_threads\\'; Score = 250 },
    @{ Pattern = '\\posts\\'; Score = 200 },
    @{ Pattern = '\\messages\\'; Score = 150 }
)

$script:Summary = [ordered]@{
    HtmlFilesScanned    = 0
    SectionsMatched     = 0
    MediaCandidates     = 0
    UniqueMediaMapped   = 0
    ExistingOutputFiles = 0
    ResumeSkipped       = 0
    MissingSourceFiles  = 0
    ConflictsDetected   = 0
    OutputFilesPlanned  = 0
    OutputFilesWritten  = 0
    ExifWritesSucceeded = 0
    ExifWriteFailures   = 0
}

$script:LogEntries = [System.Collections.Generic.List[object]]::new()

function Add-LogEntry {
    param(
        [string]$Level,
        [string]$HtmlFile,
        [string]$MediaPath,
        [string]$ResolvedPath,
        [string]$TimestampText,
        [Nullable[datetime]]$Timestamp,
        [string]$Message,
        [string]$OutputPath
    )

    $timestampValue = $null
    if ($null -ne $Timestamp) {
        if ($Timestamp -is [datetime]) {
            $timestampValue = $Timestamp.ToString('o')
        }
        elseif ($Timestamp.PSObject.Properties.Name -contains 'HasValue' -and $Timestamp.HasValue) {
            $timestampValue = $Timestamp.Value.ToString('o')
        }
    }

    $script:LogEntries.Add([pscustomobject]@{
        LoggedAt      = (Get-Date).ToString('o')
        Level         = $Level
        HtmlFile      = $HtmlFile
        MediaPath     = $MediaPath
        ResolvedPath  = $ResolvedPath
        TimestampText = $TimestampText
        Timestamp     = $timestampValue
        OutputPath    = $OutputPath
        Message       = $Message
    })
}

function Resolve-FullPath {
    param([string]$Path)

    try {
        return [System.IO.Path]::GetFullPath($Path)
    }
    catch {
        return $null
    }
}

function Resolve-ExifToolCommand {
    param(
        [string]$ArchiveRoot,
        [string]$ExifToolPath
    )

    if (-not [string]::IsNullOrWhiteSpace($ExifToolPath)) {
        $resolved = Resolve-FullPath -Path $ExifToolPath
        if (-not $resolved -or -not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
            throw "ExifToolPath does not exist: $ExifToolPath"
        }

        if ([System.IO.Path]::GetExtension($resolved) -ieq '.pl') {
            $perlCandidate = Join-Path -Path (Split-Path -Parent $resolved) -ChildPath 'perl.exe'
            if (-not (Test-Path -LiteralPath $perlCandidate -PathType Leaf)) {
                throw "ExifToolPath points to a .pl file but perl.exe was not found beside it: $resolved"
            }

            return [pscustomobject]@{
                Executable = $perlCandidate
                PrefixArgs = @($resolved)
                Display    = "$perlCandidate $resolved"
            }
        }

        return [pscustomobject]@{
            Executable = $resolved
            PrefixArgs = @()
            Display    = $resolved
        }
    }

    $bundledPerl = Join-Path -Path $ArchiveRoot -ChildPath 'exiftool_files\perl.exe'
    $bundledPl = Join-Path -Path $ArchiveRoot -ChildPath 'exiftool_files\exiftool.pl'
    if ((Test-Path -LiteralPath $bundledPerl -PathType Leaf) -and (Test-Path -LiteralPath $bundledPl -PathType Leaf)) {
        return [pscustomobject]@{
            Executable = $bundledPerl
            PrefixArgs = @($bundledPl)
            Display    = "$bundledPerl $bundledPl"
        }
    }

    $localExe = Join-Path -Path $ArchiveRoot -ChildPath 'exiftool.exe'
    if (Test-Path -LiteralPath $localExe -PathType Leaf) {
        return [pscustomobject]@{
            Executable = $localExe
            PrefixArgs = @()
            Display    = $localExe
        }
    }

    try {
        $command = Get-Command -Name 'exiftool' -ErrorAction Stop | Select-Object -First 1
        return [pscustomobject]@{
            Executable = $command.Source
            PrefixArgs = @()
            Display    = $command.Source
        }
    }
    catch {
    }

    throw "Unable to find ExifTool. Supply -ExifToolPath or keep exiftool_files\perl.exe and exiftool_files\exiftool.pl beside this script."
}

function Invoke-ExifTool {
    param([string[]]$Arguments)

    $allArgs = @()
    $allArgs += $script:ExifToolCommand.PrefixArgs
    $allArgs += $Arguments

    $output = & $script:ExifToolCommand.Executable @allArgs 2>&1
    $exitCode = $LASTEXITCODE

    return [pscustomobject]@{
        ExitCode = $exitCode
        Output   = ($output | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
    }
}

function Get-BaseDirectoryForHtml {
    param(
        [string]$HtmlFile,
        [string]$Content
    )

    $htmlDirectory = Split-Path -Path $HtmlFile -Parent
    $baseMatch = [regex]::Match($Content, '<base\s+href="(?<href>[^"]+)"', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $baseMatch.Success) {
        return $htmlDirectory
    }

    $baseHref = [System.Net.WebUtility]::HtmlDecode($baseMatch.Groups['href'].Value)
    $resolved = Resolve-FullPath -Path (Join-Path -Path $htmlDirectory -ChildPath $baseHref)
    if ($resolved) {
        return $resolved
    }

    return $htmlDirectory
}

function Get-SourcePriority {
    param([string]$HtmlFile)

    foreach ($rule in $script:SourcePriorityRules) {
        if ($HtmlFile -match $rule.Pattern) {
            return [int]$rule.Score
        }
    }

    return 100
}

function Normalize-TimestampText {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }

    $normalized = [System.Net.WebUtility]::HtmlDecode($Text)
    $normalized = $normalized -replace '\s+', ' '
    $normalized = $normalized.Trim()
    return $normalized
}

function Try-ParseFacebookTimestamp {
    param([string]$Text)

    $normalized = Normalize-TimestampText -Text $Text
    if ([string]::IsNullOrWhiteSpace($normalized)) {
        return $null
    }

    $culture = [System.Globalization.CultureInfo]::GetCultureInfo('en-US')
    $styles = [System.Globalization.DateTimeStyles]::AllowWhiteSpaces
    $parsed = [datetime]::MinValue

    if ([datetime]::TryParseExact($normalized, $script:TimestampFormats, $culture, $styles, [ref]$parsed)) {
        return $parsed
    }

    if ([datetime]::TryParse($normalized, $culture, $styles, [ref]$parsed)) {
        return $parsed
    }

    return $null
}

function Test-IsEligibleMediaReference {
    param(
        [string]$RawReference,
        [string]$ResolvedPath,
        [switch]$IncludeVideos
    )

    if ([string]::IsNullOrWhiteSpace($ResolvedPath)) {
        return $false
    }

    $normalized = $ResolvedPath.Replace('/', '\')
    $extension = [System.IO.Path]::GetExtension($normalized)
    if ([string]::IsNullOrWhiteSpace($extension)) {
        return $false
    }

    if ($normalized -match '\\messages\\stickers_used\\') {
        return $false
    }

    if ($normalized -match '\\comments_and_reactions\\icons\\') {
        return $false
    }

    if ($script:ImageExtensions.Contains($extension)) {
        return $true
    }

    if ($IncludeVideos -and $script:VideoExtensions.Contains($extension)) {
        return $true
    }

    return $false
}

function Resolve-ArchiveMediaPath {
    param(
        [string]$Reference,
        [string]$BaseDirectory,
        [string]$ArchiveRoot
    )

    if ([string]::IsNullOrWhiteSpace($Reference)) {
        return $null
    }

    $decoded = [System.Net.WebUtility]::HtmlDecode($Reference.Trim().Trim('"', "'"))
    $decoded = $decoded.Split('#')[0]
    $decoded = $decoded.Split('?')[0]

    if ($decoded -match '^(?:data|mailto):') {
        return $null
    }

    if ([Uri]::IsWellFormedUriString($decoded, [UriKind]::Absolute)) {
        $uri = [Uri]$decoded
        if ($uri.Scheme -in @('http', 'https')) {
            return $null
        }

        if ($uri.IsFile) {
            return Resolve-FullPath -Path $uri.LocalPath
        }
    }

    if ($decoded -match '^[A-Za-z]:[\\/]') {
        return Resolve-FullPath -Path $decoded
    }

    if ($decoded.StartsWith('/')) {
        return Resolve-FullPath -Path (Join-Path -Path $ArchiveRoot -ChildPath $decoded.TrimStart('/'))
    }

    return Resolve-FullPath -Path (Join-Path -Path $BaseDirectory -ChildPath $decoded)
}

function Get-UniqueMediaReferences {
    param(
        [string]$SectionBody,
        [string]$BaseDirectory,
        [string]$ArchiveRoot,
        [switch]$IncludeVideos
    )

    $refs = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    $pattern = '(?is)<(?:img|video)\b[^>]*\bsrc="(?<path>[^"]+)"|<a\b[^>]*\bhref="(?<path>[^"]+)"'
    $matches = [regex]::Matches($SectionBody, $pattern)

    foreach ($match in $matches) {
        $rawReference = $match.Groups['path'].Value
        if ([string]::IsNullOrWhiteSpace($rawReference)) {
            continue
        }

        $resolvedPath = Resolve-ArchiveMediaPath -Reference $rawReference -BaseDirectory $BaseDirectory -ArchiveRoot $ArchiveRoot
        if (-not (Test-IsEligibleMediaReference -RawReference $rawReference -ResolvedPath $resolvedPath -IncludeVideos:$IncludeVideos)) {
            continue
        }

        if ($seen.Add($resolvedPath)) {
            $refs.Add([pscustomobject]@{
                RawReference = [System.Net.WebUtility]::HtmlDecode($rawReference)
                ResolvedPath = $resolvedPath
            })
        }
    }

    return $refs
}

function Select-BetterCandidate {
    param(
        [pscustomobject]$Existing,
        [pscustomobject]$Candidate,
        [string]$ConflictMode
    )

    if ($Candidate.SourcePriority -gt $Existing.SourcePriority) {
        return $Candidate
    }

    if ($Candidate.SourcePriority -lt $Existing.SourcePriority) {
        return $Existing
    }

    switch ($ConflictMode) {
        'Latest' {
            if ($Candidate.Timestamp -gt $Existing.Timestamp) {
                return $Candidate
            }
        }
        Default {
            if ($Candidate.Timestamp -lt $Existing.Timestamp) {
                return $Candidate
            }
        }
    }

    return $Existing
}

function Get-DateBasedOutputPath {
    param(
        [string]$OutputRoot,
        [datetime]$Timestamp,
        [string]$Extension,
        [System.Collections.Generic.HashSet[string]]$ReservedPaths
    )

    $baseName = $Timestamp.ToString('yyyy-MM-dd HH.mm.ss')
    $extension = $Extension.ToLowerInvariant()
    $candidate = Join-Path -Path $OutputRoot -ChildPath ($baseName + $extension)

    if ((-not (Test-Path -LiteralPath $candidate)) -and ($null -eq $ReservedPaths -or -not $ReservedPaths.Contains($candidate))) {
        return $candidate
    }

    for ($index = 1; $index -le 500; $index++) {
        $candidate = Join-Path -Path $OutputRoot -ChildPath ('{0} ({1}){2}' -f $baseName, $index, $extension)
        if ((-not (Test-Path -LiteralPath $candidate)) -and ($null -eq $ReservedPaths -or -not $ReservedPaths.Contains($candidate))) {
            return $candidate
        }
    }

    throw "Unable to find an available output name for timestamp $($Timestamp.ToString('o'))."
}

function Get-PreferredOutputExtension {
    param([string]$SourcePath)

    $originalExtension = [System.IO.Path]::GetExtension($SourcePath)
    try {
        $stream = [System.IO.File]::OpenRead($SourcePath)
        try {
            $buffer = New-Object byte[] 16
            $bytesRead = $stream.Read($buffer, 0, $buffer.Length)
            if ($bytesRead -ge 8) {
                if (
                    $buffer[0] -eq 0x89 -and
                    $buffer[1] -eq 0x50 -and
                    $buffer[2] -eq 0x4E -and
                    $buffer[3] -eq 0x47 -and
                    $buffer[4] -eq 0x0D -and
                    $buffer[5] -eq 0x0A -and
                    $buffer[6] -eq 0x1A -and
                    $buffer[7] -eq 0x0A
                ) {
                    return '.png'
                }

                if ($buffer[0] -eq 0xFF -and $buffer[1] -eq 0xD8 -and $buffer[2] -eq 0xFF) {
                    return '.jpg'
                }

                if (
                    $buffer[0] -eq 0x47 -and
                    $buffer[1] -eq 0x49 -and
                    $buffer[2] -eq 0x46 -and
                    $buffer[3] -eq 0x38
                ) {
                    return '.gif'
                }

                if (
                    $buffer[0] -eq 0x42 -and
                    $buffer[1] -eq 0x4D
                ) {
                    return '.bmp'
                }

                if (
                    $bytesRead -ge 12 -and
                    $buffer[0] -eq 0x52 -and
                    $buffer[1] -eq 0x49 -and
                    $buffer[2] -eq 0x46 -and
                    $buffer[3] -eq 0x46 -and
                    $buffer[8] -eq 0x57 -and
                    $buffer[9] -eq 0x45 -and
                    $buffer[10] -eq 0x42 -and
                    $buffer[11] -eq 0x50
                ) {
                    return '.webp'
                }
            }
        }
        finally {
            $stream.Dispose()
        }
    }
    catch {
    }

    return $originalExtension
}

function Get-SectionMatches {
    param([string]$Content)

    $pattern = '(?is)<section\b[^>]*class="[^"]*\b_a6-g\b[^"]*"[^>]*>(?<body>.*?)<footer\b[^>]*class="[^"]*\b_a6-o\b[^"]*"[^>]*>.*?<div class="_a72d">\s*(?<timestamp>.*?)\s*</div>.*?</footer>\s*</section>'
    return [regex]::Matches($Content, $pattern)
}

function Set-MediaTimestampWithExifTool {
    param(
        [string]$TargetPath,
        [datetime]$Timestamp
    )

    $exifTimestamp = $Timestamp.ToString('yyyy:MM:dd HH:mm:ss')
    $extension = [System.IO.Path]::GetExtension($TargetPath)
    $arguments = @(
        '-overwrite_original',
        "-FileModifyDate=$exifTimestamp",
        "-FileCreateDate=$exifTimestamp"
    )

    if ($script:ImageExtensions.Contains($extension)) {
        $arguments += @(
            "-DateTimeOriginal=$exifTimestamp",
            "-CreateDate=$exifTimestamp",
            "-ModifyDate=$exifTimestamp",
            "-XMP:DateCreated=$exifTimestamp",
            "-XMP:CreateDate=$exifTimestamp",
            "-XMP:ModifyDate=$exifTimestamp"
        )
    }
    elseif ($script:VideoExtensions.Contains($extension)) {
        $arguments += @(
            "-CreateDate=$exifTimestamp",
            "-ModifyDate=$exifTimestamp",
            "-MediaCreateDate=$exifTimestamp",
            "-MediaModifyDate=$exifTimestamp",
            "-TrackCreateDate=$exifTimestamp",
            "-TrackModifyDate=$exifTimestamp"
        )
    }

    $arguments += $TargetPath
    return Invoke-ExifTool -Arguments $arguments
}

if (-not (Test-Path -LiteralPath $ArchiveRoot -PathType Container)) {
    throw "ArchiveRoot does not exist or is not a directory: $ArchiveRoot"
}

$ArchiveRoot = Resolve-FullPath -Path $ArchiveRoot
if (-not $ArchiveRoot) {
    throw "Unable to resolve ArchiveRoot: $ArchiveRoot"
}

if ([string]::IsNullOrWhiteSpace($OutputRoot)) {
    $OutputRoot = Join-Path -Path $ArchiveRoot -ChildPath 'exif_output'
}

if ([string]::IsNullOrWhiteSpace($ReportPath)) {
    $ReportPath = Join-Path -Path $ArchiveRoot -ChildPath ('facebook-archive-restore-report-{0}.json' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
}

$OutputRoot = Resolve-FullPath -Path $OutputRoot
$ReportPath = Resolve-FullPath -Path $ReportPath
$script:ExifToolCommand = Resolve-ExifToolCommand -ArchiveRoot $ArchiveRoot -ExifToolPath $ExifToolPath

Write-Verbose "ArchiveRoot: $ArchiveRoot"
Write-Verbose "OutputRoot: $OutputRoot"
Write-Verbose "ReportPath: $ReportPath"
Write-Verbose "ExifTool: $($script:ExifToolCommand.Display)"

$mapping = @{}
$htmlFiles = Get-ChildItem -Path $ArchiveRoot -Filter '*.html' -File -Recurse | Sort-Object -Property FullName

foreach ($htmlFile in $htmlFiles) {
    $script:Summary.HtmlFilesScanned++
    $content = Get-Content -LiteralPath $htmlFile.FullName -Raw -Encoding UTF8
    $baseDirectory = Get-BaseDirectoryForHtml -HtmlFile $htmlFile.FullName -Content $content
    $sectionMatches = Get-SectionMatches -Content $content

    foreach ($sectionMatch in $sectionMatches) {
        $script:Summary.SectionsMatched++
        $timestampText = $sectionMatch.Groups['timestamp'].Value
        $timestamp = Try-ParseFacebookTimestamp -Text $timestampText
        if (-not $timestamp) {
            Add-LogEntry -Level 'Warning' -HtmlFile $htmlFile.FullName -MediaPath $null -ResolvedPath $null -TimestampText $timestampText -Timestamp $null -Message 'Unable to parse timestamp.' -OutputPath $null
            continue
        }

        $mediaRefs = Get-UniqueMediaReferences -SectionBody $sectionMatch.Groups['body'].Value -BaseDirectory $baseDirectory -ArchiveRoot $ArchiveRoot -IncludeVideos:$IncludeVideos
        foreach ($mediaRef in $mediaRefs) {
            $script:Summary.MediaCandidates++

            $candidate = [pscustomobject]@{
                HtmlFile       = $htmlFile.FullName
                RawReference   = $mediaRef.RawReference
                ResolvedPath   = $mediaRef.ResolvedPath
                TimestampText  = Normalize-TimestampText -Text $timestampText
                Timestamp      = $timestamp
                SourcePriority = Get-SourcePriority -HtmlFile $htmlFile.FullName
            }

            if ($mapping.ContainsKey($candidate.ResolvedPath)) {
                $script:Summary.ConflictsDetected++
                $mapping[$candidate.ResolvedPath] = Select-BetterCandidate -Existing $mapping[$candidate.ResolvedPath] -Candidate $candidate -ConflictMode $ConflictMode
            }
            else {
                $mapping[$candidate.ResolvedPath] = $candidate
            }
        }
    }
}

$script:Summary.UniqueMediaMapped = $mapping.Count

if (-not $DryRun -and -not (Test-Path -LiteralPath $OutputRoot -PathType Container)) {
    New-Item -Path $OutputRoot -ItemType Directory -Force | Out-Null
}

$orderedMappings = $mapping.Values | Sort-Object -Property Timestamp, ResolvedPath
$reservedOutputPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

if (Test-Path -LiteralPath $OutputRoot -PathType Container) {
    $existingOutputFiles = Get-ChildItem -LiteralPath $OutputRoot -File
    $script:Summary.ExistingOutputFiles = @($existingOutputFiles).Count
}

if ($ResumeFromOutputRoot) {
    if (-not (Test-Path -LiteralPath $OutputRoot -PathType Container)) {
        throw "ResumeFromOutputRoot was specified, but OutputRoot does not exist: $OutputRoot"
    }

    if ($script:Summary.ExistingOutputFiles -gt $orderedMappings.Count) {
        throw "OutputRoot contains more files than the number of mapped media items. Resume would be unsafe."
    }

    if ($script:Summary.ExistingOutputFiles -gt 0) {
        $orderedMappings = @($orderedMappings | Select-Object -Skip $script:Summary.ExistingOutputFiles)
        $script:Summary.ResumeSkipped = $script:Summary.ExistingOutputFiles
    }
}

foreach ($item in $orderedMappings) {
    if (-not (Test-Path -LiteralPath $item.ResolvedPath -PathType Leaf)) {
        $script:Summary.MissingSourceFiles++
        Add-LogEntry -Level 'Warning' -HtmlFile $item.HtmlFile -MediaPath $item.RawReference -ResolvedPath $item.ResolvedPath -TimestampText $item.TimestampText -Timestamp $item.Timestamp -Message 'Source media file was not found.' -OutputPath $null
        continue
    }

    $preferredExtension = Get-PreferredOutputExtension -SourcePath $item.ResolvedPath
    $destinationPath = Get-DateBasedOutputPath -OutputRoot $OutputRoot -Timestamp $item.Timestamp -Extension $preferredExtension -ReservedPaths $reservedOutputPaths
    [void]$reservedOutputPaths.Add($destinationPath)
    $script:Summary.OutputFilesPlanned++

    if ($DryRun) {
        Add-LogEntry -Level 'Info' -HtmlFile $item.HtmlFile -MediaPath $item.RawReference -ResolvedPath $item.ResolvedPath -TimestampText $item.TimestampText -Timestamp $item.Timestamp -Message 'Dry run: file would be copied and timestamped.' -OutputPath $destinationPath
        continue
    }

    $actionDescription = "Copy and timestamp '$($item.ResolvedPath)' to '$destinationPath'"
    if (-not $PSCmdlet.ShouldProcess($destinationPath, $actionDescription)) {
        continue
    }

    Copy-Item -LiteralPath $item.ResolvedPath -Destination $destinationPath -Force
    $script:Summary.OutputFilesWritten++

    $result = Set-MediaTimestampWithExifTool -TargetPath $destinationPath -Timestamp $item.Timestamp
    if ($result.ExitCode -eq 0) {
        $script:Summary.ExifWritesSucceeded++
        Add-LogEntry -Level 'Info' -HtmlFile $item.HtmlFile -MediaPath $item.RawReference -ResolvedPath $item.ResolvedPath -TimestampText $item.TimestampText -Timestamp $item.Timestamp -Message 'Copied file and wrote timestamp metadata successfully.' -OutputPath $destinationPath
    }
    else {
        $script:Summary.ExifWriteFailures++
        Add-LogEntry -Level 'Error' -HtmlFile $item.HtmlFile -MediaPath $item.RawReference -ResolvedPath $item.ResolvedPath -TimestampText $item.TimestampText -Timestamp $item.Timestamp -Message ("ExifTool failed: {0}" -f $result.Output) -OutputPath $destinationPath
    }
}

$report = [pscustomobject]@{
    ArchiveRoot = $ArchiveRoot
    OutputRoot  = $OutputRoot
    ReportPath  = $ReportPath
    ExifTool    = $script:ExifToolCommand.Display
    DryRun      = [bool]$DryRun
    ConflictMode = $ConflictMode
    IncludeVideos = [bool]$IncludeVideos
    Summary     = [pscustomobject]$script:Summary
    Entries     = $script:LogEntries
}

$report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ReportPath -Encoding UTF8
$report.Summary
