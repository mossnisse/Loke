# Source comments cite the documents by section name, roughly 2,500 times. A
# renamed heading breaks every citation silently, so the convention is only
# worth having if it is checked. Exits non-zero and lists every citation with no
# matching heading, and every citation in a doc comment of a bundled package.
#
# Matching is ordinal (case-sensitive) on purpose: a hashtable lookup ignores
# case, which let three citations drift to a lower-case spelling of a real
# heading and still pass.
#
# It also checks that every relative link in a Markdown file names a file, and
# a heading of it where it has an #anchor.
[CmdletBinding()]
param([string[]]$Specs = @('docs/design.md', 'docs/grammar.md', 'docs/standard-library.md', 'docs/compiler-architecture.md',
    'docs/compiler-guide.md', 'docs/comments.md', 'docs/open-questions.md', 'readme.md'))

function Get-Line([string]$Text, [int]$Index) { $Text.Substring(0, $Index).Split("`n").Count }

$repoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
Push-Location -LiteralPath $repoRoot
try {
    # The repository's own files, tracked or new, and not what git ignores: a
    # walk of the directory also read tests/tmp's copies and other sessions'
    # worktrees under .claude, which cite headings this checkout lacks. The
    # tutorials link to the sections they teach from as `design.md "X"`.
    $listed = @(git ls-files --cached --others --exclude-standard)
    if ($LASTEXITCODE -ne 0) { throw "git ls-files failed ($LASTEXITCODE)" }
    # The extensions match in any case, as tests/pkg/spelling's z.LOKE needs,
    # which git's pathspecs would not; a tracked file deleted from the working
    # tree is still listed.
    # .NET reads them, as a cmdlet for each of the thousands is slow.
    $texts = @{}
    foreach ($rel in $listed) {
        if ($rel -notmatch '\.(odin|loke|c|h)$' -and $rel -notmatch '^tutorials/[^/]+\.md$') { continue }
        $path = "$repoRoot/$rel"
        if ([System.IO.File]::Exists($path)) { $texts[$rel] = [System.IO.File]::ReadAllText($path) }
    }

    $broken = @()
    $checked = 0
    foreach ($spec in $Specs) {
        $headings = [System.Collections.Generic.HashSet[string]]::new(
            [System.StringComparer]::Ordinal)
        foreach ($line in Get-Content -LiteralPath $spec) {
            if ($line -match '^#+\s+(.*?)\s*$') {
                [void]$headings.Add($Matches[1])
                [void]$headings.Add($Matches[1].Replace('`', ''))
            }
        }

        # `design.md "X"` and `standard-library "X"` are both written, so
        # the extension is optional. The name may wrap onto the next comment
        # line before its opening quote.
        $base = [regex]::Escape([System.IO.Path]::GetFileNameWithoutExtension($spec))
        $pattern = "$base(?:\.md)?\s+(?:(?:///?|\*)\s*)?`"([^`"]+)`""

        foreach ($rel in $texts.Keys) {
            $text = $texts[$rel]
            foreach ($m in [regex]::Matches($text, $pattern)) {
                $checked++
                # A citation may wrap across comment lines; fold it back to one line.
                $name = [regex]::Replace($m.Groups[1].Value, '\s*(\r?\n)\s*(///?|\*)?\s*', ' ').Trim()
                if (-not $headings.Contains($name)) {
                    $line = Get-Line $text $m.Index
                    $broken += "{0}:{1}: {2} `"{3}`" is not a heading" -f $rel, $line, $spec, $name
                }
                # design.md "Doc comments": a bundled package's doc comments are
                # for its users, and a spec citation is for its maintainers.
                # A char, since searching for a string compares by culture, which is slow.
                $start = $text.LastIndexOf([char]10, $m.Index) + 1
                if ($rel -match '^(core|base)/' -and $text.Substring($start, $m.Index - $start) -match '^\s*///(?!/)') {
                    $line = Get-Line $text $m.Index
                    $broken += "{0}:{1}: {2} `"{3}`" is cited in a doc comment; cite it in a // comment" -f $rel, $line, $spec, $name
                }
            }
        }
    }

    # The headings of each document as GitHub names them in an #anchor: lower
    # case, without punctuation, a hyphen for each space, and numbered from the
    # second of a name. Fenced code holds neither headings nor links.
    $lines = @{}
    $anchors = @{}
    foreach ($rel in $listed) {
        if ($rel -notmatch '\.md$' -or -not [System.IO.File]::Exists("$repoRoot/$rel")) { continue }
        $lines[$rel] = [System.IO.File]::ReadAllLines("$repoRoot/$rel")
        $anchors[$rel] = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $fence = $null
        for ($i = 0; $i -lt $lines[$rel].Count; $i++) {
            $line = $lines[$rel][$i]
            if ($fence) {
                if ($line.Trim().StartsWith($fence)) { $fence = $null }
                $lines[$rel][$i] = ''
            } elseif ($line -match '^\s*(```+|~~~+)') {
                $fence = $Matches[1]
                $lines[$rel][$i] = ''
            } elseif ($line -match '^#{1,6}\s+(.*?)\s*$') {
                $name = $Matches[1] -replace '\[([^\]]*)\]\([^)]*\)', '$1'
                $name = ($name.ToLowerInvariant() -replace '[^\w\- ]', '').Replace(' ', '-')
                $slug = $name
                for ($n = 1; -not $anchors[$rel].Add($slug); $n++) { $slug = "$name-$n" }
            }
        }
    }
    $links = 0
    foreach ($rel in $lines.Keys) {
        for ($i = 0; $i -lt $lines[$rel].Count; $i++) {
            if (-not $lines[$rel][$i].Contains('](')) { continue }
            # `f[int](x)` in a code span is no link; a code span in a link's text stays.
            $line = [regex]::Replace($lines[$rel][$i], '(`+)[^`]+?\1(?!`)', '')
            foreach ($m in [regex]::Matches($line, '\]\((?![a-zA-Z][\w+.-]*:)([^)#\s]*)(?:#([^)\s]*))?\)')) {
                $links++
                $target = $rel
                if ($m.Groups[1].Value) {
                    $full = [System.IO.Path]::GetFullPath("$repoRoot/$rel/../$($m.Groups[1].Value)")
                    if (-not [System.IO.File]::Exists($full) -and -not [System.IO.Directory]::Exists($full)) {
                        $broken += "{0}:{1}: no file {2}" -f $rel, ($i + 1), $m.Groups[1].Value
                        continue
                    }
                    $target = $full.Substring($repoRoot.Length + 1).Replace('\', '/')
                }
                if ($m.Groups[2].Value -and $anchors.ContainsKey($target) -and -not $anchors[$target].Contains($m.Groups[2].Value)) {
                    $broken += "{0}:{1}: {2} has no heading #{3}" -f $rel, ($i + 1), $target, $m.Groups[2].Value
                }
            }
        }
    }

    if ($broken.Count -gt 0) {
        $broken | Sort-Object | ForEach-Object { Write-Host $_ }
        Write-Host "$($broken.Count) problem(s) in $checked citation(s) and $links link(s)"
        exit 1
    }
    Write-Host "$checked spec citations and $links document links: all resolve"
}
finally { Pop-Location }
exit 0
