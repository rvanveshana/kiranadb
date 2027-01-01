$ErrorActionPreference = "Stop"
$krnLimit = 450
$zigLimit = 800
$ps1Limit = 450
$violations = @()
$roots = @("src", "lib", "tests", "tools")

foreach ($r in $roots) {
    if (-not (Test-Path $r)) { continue }
    Get-ChildItem -Path $r -Recurse -File | Where-Object { $_.Extension -in @(".zig", ".krn", ".ps1") } | ForEach-Object {
        $content = Get-Content $_.FullName
        $lines = if ($_.Extension -eq ".krn") {
            @($content | Where-Object { $_.TrimStart() -notlike '##*' }).Count
        } else {
            @($content).Count
        }
        $limit = switch ($_.Extension) {
            ".krn" { $krnLimit }
            ".zig" { $zigLimit }
            default { $ps1Limit }
        }
        if ($lines -gt $limit) {
            $violations += [PSCustomObject]@{ File = $_.FullName; Lines = $lines; Limit = $limit }
        }
    }
}

if ($violations.Count -gt 0) {
    $violations | Format-Table -AutoSize
    exit 1
}

Write-Host "All kiranadb source, library, test, and tool files satisfy line budgets (.krn <= $krnLimit, .zig <= $zigLimit)."
