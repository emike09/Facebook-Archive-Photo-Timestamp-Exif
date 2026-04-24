# Restore Facebook Archive Timestamps

Restore Facebook-exported photo timestamps by reading the dates embedded in the archive's HTML files and writing those dates back into copied media files with ExifTool.

This is useful when Facebook's downloaded media files have been stripped of EXIF metadata, but the archive HTML still contains the date each photo was uploaded, shared, or sent. The script creates timestamped copies in an output folder, leaving the original Facebook archive untouched.

## What It Does

- Recursively scans a raw, extracted Facebook data archive for `.html` files.
- Finds local photo references inside Facebook activity, album, post, and message sections.
- Extracts the matching Facebook timestamp from the HTML section footer.
- Copies each matched media file into `exif_output` by default.
- Renames output files using the recovered timestamp, such as `2013-01-22 19.23.14.jpg`.
- Adds `(1)`, `(2)`, and so on when more than one file has the same timestamp.
- Writes date metadata with ExifTool, including EXIF/XMP date tags for images.
- Writes a JSON report describing what was found, skipped, copied, and timestamped.
- Supports a dry run and resume mode for large archives.

## Requirements

- Windows, macOS, or Linux with PowerShell 7.0 or newer.
- ExifTool.
- An extracted Facebook archive in HTML format.

This script was developed and tested on PowerShell 7 using the Windows ExifTool package. It can auto-detect either:

- `exiftool_files\perl.exe` plus `exiftool_files\exiftool.pl` inside the archive/script folder.
- `exiftool.exe` beside the script.
- `exiftool` available on your `PATH`.

You can also pass an explicit ExifTool path with `-ExifToolPath`.

## Quick Start

Place `Restore-FacebookArchiveTimestamps.ps1` in the root of your extracted Facebook archive, then run:

```powershell
pwsh -File .\Restore-FacebookArchiveTimestamps.ps1 -DryRun
```

If the dry run looks good, run the real restore:

```powershell
pwsh -File .\Restore-FacebookArchiveTimestamps.ps1
```

By default, output files are written to:

```text
.\exif_output
```

The original archive files are not modified.

## Example Commands

Run against the current directory:

```powershell
pwsh -File .\Restore-FacebookArchiveTimestamps.ps1
```

Run against a specific archive folder:

```powershell
pwsh -File .\Restore-FacebookArchiveTimestamps.ps1 -ArchiveRoot "G:\Backups\FB"
```

Use a specific ExifTool executable:

```powershell
pwsh -File .\Restore-FacebookArchiveTimestamps.ps1 -ArchiveRoot "G:\Backups\FB" -ExifToolPath "C:\Tools\exiftool.exe"
```

Write output somewhere else:

```powershell
pwsh -File .\Restore-FacebookArchiveTimestamps.ps1 -OutputRoot "D:\Immich Imports\Facebook"
```

Resume after an interrupted run:

```powershell
pwsh -File .\Restore-FacebookArchiveTimestamps.ps1 -ResumeFromOutputRoot
```

Include videos as well as photos:

```powershell
pwsh -File .\Restore-FacebookArchiveTimestamps.ps1 -IncludeVideos
```

Prefer the latest timestamp when the same file appears in multiple HTML contexts:

```powershell
pwsh -File .\Restore-FacebookArchiveTimestamps.ps1 -ConflictMode Latest
```

## Parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `-ArchiveRoot` | Current directory | Root folder of the extracted Facebook archive. |
| `-ExifToolPath` | Auto-detected | Path to `exiftool.exe` or `exiftool.pl`. |
| `-OutputRoot` | `<ArchiveRoot>\exif_output` | Folder where timestamped copies are written. |
| `-ReportPath` | Timestamped JSON report in `ArchiveRoot` | Path for the JSON run report. |
| `-ConflictMode` | `Earliest` | Chooses `Earliest` or `Latest` when the same source media file has multiple candidate timestamps at the same source priority. |
| `-IncludeVideos` | Off | Also processes `.mp4`, `.mov`, `.m4v`, and `.avi` files. |
| `-ResumeFromOutputRoot` | Off | Skips already-created output files and continues from the remaining mapped items. Useful after a timeout or interruption. |
| `-DryRun` | Off | Parses the archive and writes a report without copying or modifying media files. |

## Output

The script creates renamed media copies using this pattern:

```text
yyyy-MM-dd HH.mm.ss.ext
yyyy-MM-dd HH.mm.ss (1).ext
yyyy-MM-dd HH.mm.ss (2).ext
```

For images, ExifTool writes tags including:

- `DateTimeOriginal`
- `CreateDate`
- `ModifyDate`
- `XMP:DateCreated`
- `XMP:CreateDate`
- `XMP:ModifyDate`
- `FileCreateDate`
- `FileModifyDate`

For videos processed with `-IncludeVideos`, the script writes common file, media, and track date tags.

## Report

Each run writes a JSON report containing:

- Archive and output paths.
- ExifTool path used.
- Summary counts.
- Warnings for missing files or timestamp parse issues.
- Errors from ExifTool, if any.

The summary includes values such as:

- `HtmlFilesScanned`
- `MediaCandidates`
- `UniqueMediaMapped`
- `MissingSourceFiles`
- `ConflictsDetected`
- `OutputFilesWritten`
- `ExifWritesSucceeded`
- `ExifWriteFailures`

## Notes And Limitations

- Facebook timestamps are the dates Facebook recorded for the archive item, usually upload, share, post, or message time. They are not necessarily the original camera capture time.
- The parser is tuned for Facebook's generated HTML archive format, especially section blocks that contain local media references and a `_a72d` timestamp footer.
- The script filters out common non-photo assets such as message stickers and reaction icons.
- Some Facebook files may have the wrong extension. The script checks common file signatures and fixes obvious output extensions such as PNG files named `.jpg`.
- `-ResumeFromOutputRoot` assumes the output folder only contains files from a previous run with the same script options and archive.

## Privacy Warning

Facebook archives can contain private messages, names, metadata, and photos. Before publishing this project to GitHub, include only the script, README, and license. Do not commit your extracted archive, `exif_output`, or generated JSON reports.

A minimal `.gitignore` for this project would be:

```gitignore
exif_output/
facebook-archive-restore-report-*.json
exiftool_files/
*.zip
```

## License

MIT License. See [LICENSE](LICENSE).
