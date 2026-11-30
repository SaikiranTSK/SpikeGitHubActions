function Get-ApprovedRunnerVersion {
    param(
        [Parameter(Mandatory)] [hashtable] $Headers
    )

    Set-StrictMode -Version Latest
    $api = 'https://api.github.com/repos/philips-internal/STA-jenkinsToGithubActions'
    $path = 'GitHub-Runner-Client/install.ps1'
    $versionPattern = '\$RunnerVersion\s*=\s*[''"]([0-9]+\.[0-9]+\.[0-9]+)[''"]'

    function Read-VersionAtCommit([string] $sha) {
        if ($sha -notmatch '^[0-9a-f]{40}$') { throw 'Invalid commit SHA.' }
        $file = Invoke-RestMethod -Headers $Headers -Uri "$api/contents/${path}?ref=$sha" -ErrorAction Stop
        if ($file.encoding -ne 'base64' -or -not $file.content) {
            throw 'Cannot read the runner installer from GitHub.'
        }
        $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($file.content))
        $matches = [regex]::Matches($text, $versionPattern)
        if ($matches.Count -ne 1) { throw 'Expected exactly one runner version in the installer.' }
        return $matches[0].Groups[1].Value
    }

    $main = Invoke-RestMethod -Headers $Headers -Uri "$api/commits/main" -ErrorAction Stop
    $mainSha = [string]$main.sha
    $version = Read-VersionAtCommit $mainSha
    $branch = [uri]::EscapeDataString("philips-internal:runner-update-$version")
    $page = 1
    $candidates = @()
    do {
        $batch = @(Invoke-RestMethod -Headers $Headers -Uri "$api/pulls?state=closed&base=main&head=$branch&per_page=100&page=$page" -ErrorAction Stop | ForEach-Object { $_ })
        $candidates += $batch
        $page++
    } while ($batch.Count -eq 100)

    foreach ($pr in $candidates) {
        if (-not $pr.merged_at -or -not $pr.head.repo -or $pr.base.ref -cne 'main' -or
            $pr.head.ref -cne "runner-update-$version" -or
            $pr.head.repo.full_name -cne 'philips-internal/STA-jenkinsToGithubActions') { continue }
        $mergeSha = [string]$pr.merge_commit_sha
        if ($mergeSha -notmatch '^[0-9a-f]{40}$') { throw 'Merged pull request has an invalid merge commit.' }
        $comparison = Invoke-RestMethod -Headers $Headers -Uri "$api/compare/$mergeSha...$mainSha" -ErrorAction Stop
        if ($comparison.status -notin @('ahead', 'identical')) { continue }

        $files = @()
        $page = 1
        do {
            $batch = @(Invoke-RestMethod -Headers $Headers -Uri "$api/pulls/$($pr.number)/files?per_page=100&page=$page" -ErrorAction Stop | ForEach-Object { $_ })
            $files += $batch
            $page++
        } while ($batch.Count -eq 100)
        if (@($files | Where-Object { $_.filename -ceq $path -and $_.status -eq 'modified' }).Count -ne 1) { continue }

        $before = Read-VersionAtCommit ([string]$pr.base.sha)
        $after = Read-VersionAtCommit ([string]$pr.head.sha)
        $merged = Read-VersionAtCommit $mergeSha
        if ($after -cne $version -or $merged -cne $version -or
            [version]$after -le [version]$before) { continue }

        return [pscustomobject]@{ Version = $version; MainSha = $mainSha; PullRequest = [int]$pr.number }
    }
    throw "No merged runner-version pull request authorizes version $version on main."
}
