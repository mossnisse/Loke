# Compares each Odin source with src/phases.txt, which names the phases that use it
# (docs/self-hosting.md "While there are two compilers"). Exits non-zero when a
# source is not listed, a listed one is gone, or one a ported phase uses has changed
# since its digest was recorded, naming those phases. Reads the checkout alone, so a
# shallow one will do.
#
# -Update records the digest of every file a ported phase uses. Run it once the
# change is in both compilers, or after adding a phase to the `ported` line.
[CmdletBinding()]
param([switch]$Update, [string]$Root = $PSScriptRoot)

$ErrorActionPreference = 'Stop'
$manifest = "$Root/src/phases.txt"
$known = 'syntax', 'check', 'ownership', 'emission', 'borrow', 'tools'

# Without the line endings, which differ between checkouts.
function Get-Digest([string]$Path) {
    $text = [System.IO.File]::ReadAllText($Path).Replace("`r", '')
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($text))
    [System.BitConverter]::ToString($hash, 0, 8).Replace('-', '').ToLowerInvariant()
}

$problems = @()
$ported = $null
$listed = @{}
$lines = foreach ($line in [System.IO.File]::ReadAllLines($manifest)) {
    if ($line -eq '' -or $line.StartsWith('#')) { $line; continue }
    $words = $line -split ' +'
    if ($words[0] -eq 'ported') {
        $ported = @($words | Select-Object -Skip 1)
        $problems += @($ported | Where-Object { $_ -notin $known } | ForEach-Object { "phases.txt: no phase is named ``$_``" })
        $line
        continue
    }
    if ($null -eq $ported) { throw "$manifest lists a file before its ``ported`` line" }
    $file, $digest = $words[0], $words[1]
    $phases = @($words | Select-Object -Skip 2)
    $unknown = @($phases | Where-Object { $_ -notin $known })
    if (-not $phases -or $unknown) { $problems += "${file}: needs one phase or more of $($known -join ', ')" }
    if ($listed[$file]) { $problems += "${file}: listed twice" }
    $listed[$file] = $true
    if (-not (Test-Path -LiteralPath "$Root/$file")) { $problems += "${file}: listed, and does not exist"; $line; continue }
    $using = @($phases | Where-Object { $_ -in $ported })
    $current = if ($using) { Get-Digest "$Root/$file" } else { '-' }
    if ($current -ne $digest -and -not $Update) {
        $problems += if ($using) { "${file}: changed since it was ported; the ported phases that use it: $($using -join ', ')" }
        else { "${file}: has a digest, and no phase that uses it is ported" }
    }
    (@($file, $current) + $phases) -join ' '
}
foreach ($source in Get-ChildItem -Path "$Root/src", "$Root/lsp" -Recurse -Filter *.odin -ErrorAction SilentlyContinue) {
    $file = $source.FullName.Substring((Resolve-Path -LiteralPath $Root).Path.Length + 1).Replace('\', '/')
    if ($source.Name -notmatch '_test(_windows|_linux)?\.odin$' -and -not $listed[$file]) {
        $problems += "${file}: src/phases.txt assigns it to no phase"
    }
}
if ($problems) {
    $problems | ForEach-Object { Write-Host $_ }
    Write-Host "Port the change and run check-phases.ps1 -Update, or assign the file, in the same commit."
    exit 1
}
if ($Update) { [System.IO.File]::WriteAllText($manifest, ($lines -join "`n") + "`n") }
exit 0
