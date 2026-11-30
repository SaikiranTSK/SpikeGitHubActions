function Assert-DiagnosticDirectory([string] $path) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    while ($null -ne $item) {
        if ($item -isnot [IO.DirectoryInfo] -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Diagnostics directory or an ancestor is not a normal directory.'
        }
        $item = $item.Parent
    }
}

function Remove-ExpiredDiagnosticReports([string] $directory) {
    Assert-DiagnosticDirectory $directory
    foreach ($file in (Get-ChildItem -LiteralPath $directory -File -Force)) {
        if ($file.Name -match '^(?:[1-9][0-9]*\.json|[1-9][0-9]*\.[0-9a-f]{32}\.tmp)$' -and
            -not ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
            $file.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-7)) {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
        }
    }
}
