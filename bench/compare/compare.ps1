[CmdletBinding()]
param(
    # The compiler to measure. A shipped lokec is built with -o:speed, so measure
    # one built that way: odin build src -out:lokec-bench.exe -o:speed
    [string]$Lokec = "$PSScriptRoot/../../lokec-bench.exe",
    # Each figure is the fastest of this many runs.
    [ValidateRange(1, 100)] [int]$Repeat = 5,
    [ValidateRange(1, 100)] [int]$CompileRepeat = 3,
    # Size of the generated program for the compile-speed test.
    [ValidateRange(1, 100000)] [int]$Functions = 2000,
    # The benchmark programs to measure; `-Benchmarks @()` runs only the
    # generated program.
    [string[]]$Benchmarks = @('nbody', 'fannkuch', 'spectralnorm', 'binarytrees', 'hashmap', 'sort'),
    # Where to write the results as CSV.
    [string]$Out = "$PSScriptRoot/results.csv"
)

# Compares Loke with C, Rust, Go, and Odin: the run time of six benchmark
# programs, the time to build each in debug and release modes, and the time to
# build one large generated program. Every executable's output must match the
# Loke one's before it is timed. See README.md.

$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
$Lokec = (Resolve-Path $Lokec).Path
$work = Join-Path ([IO.Path]::GetTempPath()) "loke-compare-$PID"
New-Item -ItemType Directory -Force $work | Out-Null

# Clang needs the MSVC toolset and SDK that lokec finds; reuse them.
$toolchain = & $Lokec -print-toolchain
$clang = ($toolchain | Where-Object { $_ -like 'clang=*' }) -replace '^clang=', ''
$clangFlags = @($toolchain | Where-Object { $_ -like 'flag=*' } | ForEach-Object { $_ -replace '^flag=', '' } |
    Where-Object { $_ -notlike '-march=*' -and $_ -ne '-ffp-contract=off' })
$env:GOCACHE = Join-Path $work 'gocache'

# Each language's build, as a script block taking the source, the output, and
# 'debug' or 'release'. Release is what each language's own tooling ships:
# clang -O2, rustc -C opt-level=3 (cargo's release profile), go build,
# odin -o:speed, lokec -opt=speed.
$langs = [ordered]@{
    loke = @{ ext = 'loke'; build = { param($src, $exe, $mode)
        $opt = if ($mode -eq 'release') { '-opt=speed' } else { '-opt=none' }
        & $Lokec $src $opt -o $exe } }
    c = @{ ext = 'c'; build = { param($src, $exe, $mode)
        $opt = if ($mode -eq 'release') { '-O2' } else { '-O0' }
        & $clang $opt @clangFlags -D_CRT_SECURE_NO_WARNINGS -w $src -o $exe } }
    rust = @{ ext = 'rs'; build = { param($src, $exe, $mode)
        $opt = if ($mode -eq 'release') { 'opt-level=3' } else { 'opt-level=0' }
        & rustc -C $opt -A warnings $src -o $exe } }
    go = @{ ext = 'go'; build = { param($src, $exe, $mode)
        # Go caches compiled packages by content. The standard library stays
        # cached, as it does for a developer; a fresh comment makes the main
        # package compile again every time, as an edit would.
        $copy = Join-Path $work "go-$([guid]::NewGuid())"
        New-Item -ItemType Directory $copy | Out-Null
        $main = Join-Path $copy 'main.go'
        Copy-Item $src $main
        Add-Content $main "// $([guid]::NewGuid())"
        if ($mode -eq 'release') { & go build -o $exe $main } else { & go build "-gcflags=all=-N -l" -o $exe $main } } }
    odin = @{ ext = 'odin'; build = { param($src, $exe, $mode)
        $opt = if ($mode -eq 'release') { '-o:speed' } else { '-o:none' }
        & odin build (Split-Path $src) $opt "-out:$exe" } }
}

function Source($lang, $bench) {
    switch ($lang) {
        'go' { "$PSScriptRoot/go/$bench/main.go" }
        'odin' { "$PSScriptRoot/odin/$bench/main.odin" }
        default { "$PSScriptRoot/$lang/$bench.$($langs[$lang].ext)" }
    }
}

# The fastest of $count runs of $block, in seconds. A failed run stops everything.
function Time-Best($count, [scriptblock]$block) {
    $best = [double]::MaxValue
    foreach ($k in 1..$count) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $output = & $block 2>&1
        $sw.Stop()
        if ($LASTEXITCODE -ne 0) { throw "failed: $block`n$($output -join "`n")" }
        $best = [Math]::Min($best, $sw.Elapsed.TotalSeconds)
    }
    $best
}

function Run-Output($exe) { ((& $exe) -join "`n").Trim() }

$results = [Collections.Generic.List[object]]::new()
function Record($bench, $lang, $metric, $value) {
    $results.Add([pscustomobject]@{ benchmark = $bench; language = $lang; metric = $metric; value = $value })
}

# Warm Go's standard-library cache so the first measured build is not charged for it.
$warm = Join-Path $work 'warm.exe'
& go build -o $warm "$PSScriptRoot/go/sort/main.go"
& go build "-gcflags=all=-N -l" -o $warm "$PSScriptRoot/go/sort/main.go"

foreach ($bench in $Benchmarks) {
    $reference = $null
    foreach ($lang in $langs.Keys) {
        $src = Source $lang $bench
        $build = $langs[$lang].build
        $debugExe = Join-Path $work "${lang}_${bench}_debug.exe"
        $exe = Join-Path $work "${lang}_${bench}.exe"
        Write-Host "$bench / $lang"
        Record $bench $lang 'build_debug_s' (Time-Best $CompileRepeat { & $build $src $debugExe 'debug' })
        Record $bench $lang 'build_release_s' (Time-Best $CompileRepeat { & $build $src $exe 'release' })
        Record $bench $lang 'exe_bytes' (Get-Item $exe).Length
        $output = Run-Output $exe
        if ($null -eq $reference) { $reference = $output }
        elseif ($output -ne $reference) { throw "$lang $bench printed`n$output`nbut loke printed`n$reference" }
        Record $bench $lang 'run_s' (Time-Best $Repeat { & $exe })
    }
}

# A large generated program: $Functions procedures, each with a struct, a loop,
# and a branch, all called from main. It measures how a compiler scales with the
# amount of code more than how fast it handles a small file.
function Generate($lang) {
    $sb = [Text.StringBuilder]::new()
    $add = { param($line) [void]$sb.AppendLine($line) }
    switch ($lang) {
        'loke' { & $add 'package main;'; & $add 'import "core:fmt";'; & $add 'import "core:os";' }
        'c' { & $add '#include <stdio.h>' }
        'go' { & $add 'package main'; & $add 'import ("fmt"; "os")' }
        'odin' { & $add 'package main'; & $add 'import "core:fmt"'; & $add 'import "core:os"' }
    }
    foreach ($i in 0..($Functions - 1)) {
        $m = $i % 7 + 2
        switch ($lang) {
            'loke' {
                & $add "P$i :: struct { a, b: int }"
                & $add "f$i :: proc(n: int) -> int {"
                & $add "`tp := P$i{a = $i, b = n + $m};"
                & $add "`tacc := p.a;"
                & $add "`tforeach (j in 0 ..< n) {"
                & $add "`t`tif (j % $m == 0) { acc += j * p.b; } else { acc += $m; }"
                & $add "`t`tacc = acc % 1000003;"
                & $add "`t}"
                & $add "`treturn acc;"
                & $add "}"
            }
            'c' {
                & $add "typedef struct { long long a, b; } P$i;"
                & $add "static long long f$i(long long n) {"
                & $add "    P$i p = {$i, n + $m};"
                & $add "    long long acc = p.a;"
                & $add "    for (long long j = 0; j < n; j++) {"
                & $add "        if (j % $m == 0) { acc += j * p.b; } else { acc += $m; }"
                & $add "        acc = acc % 1000003;"
                & $add "    }"
                & $add "    return acc;"
                & $add "}"
            }
            'rust' {
                & $add "struct P$i { a: i64, b: i64 }"
                & $add "fn f$i(n: i64) -> i64 {"
                & $add "    let p = P$i { a: $i, b: n + $m };"
                & $add "    let mut acc = p.a;"
                & $add "    for j in 0..n {"
                & $add "        if j % $m == 0 { acc += j * p.b; } else { acc += $m; }"
                & $add "        acc = acc % 1000003;"
                & $add "    }"
                & $add "    acc"
                & $add "}"
            }
            'go' {
                & $add "type P$i struct{ a, b int }"
                & $add "func f$i(n int) int {"
                & $add "`tp := P$i{a: $i, b: n + $m}"
                & $add "`tacc := p.a"
                & $add "`tfor j := 0; j < n; j++ {"
                & $add "`t`tif j%$m == 0 {"
                & $add "`t`t`tacc += j * p.b"
                & $add "`t`t} else {"
                & $add "`t`t`tacc += $m"
                & $add "`t`t}"
                & $add "`t`tacc = acc % 1000003"
                & $add "`t}"
                & $add "`treturn acc"
                & $add "}"
            }
            'odin' {
                & $add "P$i :: struct { a, b: int }"
                & $add "f$i :: proc(n: int) -> int {"
                & $add "`tp := P$i{a = $i, b = n + $m}"
                & $add "`tacc := p.a"
                & $add "`tfor j in 0 ..< n {"
                & $add "`t`tif j % $m == 0 { acc += j * p.b } else { acc += $m }"
                & $add "`t`tacc = acc % 1000003"
                & $add "`t}"
                & $add "`treturn acc"
                & $add "}"
            }
        }
    }
    # main calls every function through a table, with arguments that depend on
    # the argument count (1 here). Called directly with constant arguments, clang
    # folds the whole C program into one printf; called directly with runtime
    # arguments, every LLVM-based compiler inlines all of them into one huge
    # main, which measures that one pathological function, not a program.
    $names = (0..($Functions - 1) | ForEach-Object { "f$_" }) -join ', '
    $n = $Functions
    switch ($lang) {
        'loke' {
            & $add 'F :: proc(n: int) -> int;'
            & $add 'main :: proc() {'
            & $add "`tseed := os.args.len();"
            & $add "`ttable := [$n]F{$names};"
            & $add "`ttotal := 0;"
            & $add "`tforeach (k in 0 ..< $n) { total += table[k](seed + k % 50); }"
            & $add "`tfmt.println(total);"
        }
        'c' {
            & $add 'typedef long long (*F)(long long);'
            & $add "static F const table[$n] = {$names};"
            & $add 'int main(int argc, char **argv) {'
            & $add '    long long total = 0;'
            & $add "    for (long long k = 0; k < $n; k++) total += table[k](argc + k % 50);"
            & $add '    printf("%lld\n", total);'
        }
        'rust' {
            & $add 'fn main() {'
            & $add '    let seed = std::env::args().count() as i64;'
            & $add "    let table: [fn(i64) -> i64; $n] = [$names];"
            & $add '    let mut total: i64 = 0;'
            & $add '    for (k, f) in table.iter().enumerate() { total += f(seed + (k % 50) as i64); }'
            & $add '    println!("{}", total);'
        }
        'go' {
            & $add 'func main() {'
            & $add "`tseed := len(os.Args)"
            & $add "`ttable := [...]func(int) int{$names}"
            & $add "`ttotal := 0"
            & $add "`tfor k, f := range table {"
            & $add "`t`ttotal += f(seed + k%50)"
            & $add "`t}"
            & $add "`tfmt.Println(total)"
        }
        'odin' {
            & $add 'main :: proc() {'
            & $add "`tseed := len(os.args)"
            & $add "`ttable := [?]proc(int) -> int{$names}"
            & $add "`ttotal := 0"
            & $add "`tfor f, k in table { total += f(seed + k % 50) }"
            & $add "`tfmt.println(total)"
        }
    }
    & $add '}'
    $sb.ToString()
}

$reference = $null
foreach ($lang in $langs.Keys) {
    $dir = Join-Path $work "generated-$lang"
    New-Item -ItemType Directory -Force $dir | Out-Null
    $name = if ($lang -in 'go', 'odin') { 'main' } else { 'generated' }
    $src = Join-Path $dir "$name.$($langs[$lang].ext)"
    [IO.File]::WriteAllText($src, (Generate $lang))
    $lines = (Get-Content $src).Count
    $build = $langs[$lang].build
    $exe = Join-Path $work "${lang}_generated.exe"
    Write-Host "generated / $lang ($lines lines)"
    Record 'generated' $lang 'lines' $lines
    Record 'generated' $lang 'build_debug_s' (Time-Best $CompileRepeat { & $build $src $exe 'debug' })
    Record 'generated' $lang 'build_release_s' (Time-Best $CompileRepeat { & $build $src $exe 'release' })
    $output = Run-Output $exe
    if ($null -eq $reference) { $reference = $output }
    elseif ($output -ne $reference) { throw "$lang generated printed $output but loke printed $reference" }
    if ($lang -eq 'loke') {
        # The front end alone: checking and LLVM IR, without Clang or the linker.
        Record 'generated' $lang 'frontend_s' (Time-Best $CompileRepeat { & $Lokec $src -emit-ll -o (Join-Path $dir 'generated.exe') })
    }
}

$results | Export-Csv $Out
Write-Host "`nWrote $Out"

# Tables: one row per benchmark, one column per language.
foreach ($metric in 'run_s', 'build_debug_s', 'build_release_s', 'exe_bytes') {
    Write-Host "`n$metric"
    $results | Where-Object metric -eq $metric | Group-Object benchmark | ForEach-Object {
        $row = [ordered]@{ benchmark = $_.Name }
        foreach ($r in $_.Group) { $row[$r.language] = if ($metric -eq 'exe_bytes') { [int]($r.value / 1024) } else { '{0:N3}' -f $r.value } }
        [pscustomobject]$row
    } | Format-Table -AutoSize | Out-String | Write-Host
}
Remove-Item -Recurse -Force $work
