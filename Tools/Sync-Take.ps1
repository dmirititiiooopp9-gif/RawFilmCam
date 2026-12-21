# Windows PowerShell 5.1 / PowerShell 7
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string] $Take,
    [switch] $Copy
)
$ErrorActionPreference = 'Stop'
$root = (Get-Item -LiteralPath $Take).FullName
$info = @{}
foreach ($line in Get-Content -LiteralPath (Join-Path $root 'take_info.txt') -Encoding UTF8) {
    $parts = $line -split '=', 2
    if ($parts.Length -eq 2) { $info[$parts[0]] = $parts[1] }
}
$fps = [int]$info['fps']
$seconds = [double]$info['audio_duration_s']
if ($fps -notin 18,24,25,30 -or $seconds -le 0) { throw 'Invalid FPS or WAV duration.' }
$frames = @(Import-Csv -LiteralPath (Join-Path $root 'frames.csv') -Encoding UTF8)
if ($frames.Count -eq 0 -or $frames.Count -ne [int]$info['writtenFrames']) {
    throw 'No usable frames or incomplete frames.csv.'
}
$samples = foreach ($frame in $frames) {
    if ($frame.file -notmatch '^frame_[0-9]+\.dng$') { throw 'Invalid DNG filename.' }
    $source = Join-Path $root $frame.file
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Missing $source" }
    $time = $frame.capture_since_rec_s
    if ([string]::IsNullOrWhiteSpace($time)) { $time = $frame.request_s }
    [pscustomobject]@{ Time = [double]$time; Source = $source }
}
$samples = @($samples | Sort-Object Time)
$folder = $root + '_' + $fps + 'fps'
if (Test-Path -LiteralPath $folder) { throw "Destination already exists: $folder" }
$count = [Math]::Max(1, [int][Math]::Round($seconds * $fps))
New-Item -ItemType Directory -Path $folder | Out-Null
$j = 0
for ($i = 0; $i -lt $count; $i++) {
    $t = $i / $fps
    while ($j + 1 -lt $samples.Count -and
           [Math]::Abs($samples[$j + 1].Time - $t) -lt [Math]::Abs($samples[$j].Time - $t)) {
        $j++
    }
    $path = Join-Path $folder ('frame_{0:D5}.dng' -f ($i + 1))
    if ($Copy) {
        Copy-Item -LiteralPath $samples[$j].Source -Destination $path
    } else {
        New-Item -ItemType HardLink -Path $path -Target $samples[$j].Source | Out-Null
    }
}
Write-Output "$count frames at $fps fps in $folder"
Write-Output "Use the original audio.wav from $root"
