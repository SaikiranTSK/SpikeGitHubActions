. (Join-Path $PSScriptRoot 'runner-version-gate.ps1')

Describe 'Merged runner version gate' {
    BeforeEach {
        $script:mainSha = 'a' * 40
        $script:mergeSha = 'b' * 40
        $script:baseSha = 'c' * 40
        $script:headSha = 'd' * 40
        $script:versions = @{
            $script:mainSha = '2.337.0'
            $script:baseSha = '2.336.0'
            $script:headSha = '2.337.0'
            $script:mergeSha = '2.337.0'
        }
        $script:comparison = 'ahead'
        $script:fileStatus = 'modified'
        $script:pr = [pscustomobject]@{
            number = 42
            merged_at = '2026-01-01T00:00:00Z'
            merge_commit_sha = $script:mergeSha
            base = [pscustomobject]@{ ref = 'main'; sha = $script:baseSha }
            head = [pscustomobject]@{
                ref = 'runner-update-2.337.0'
                sha = $script:headSha
                repo = [pscustomobject]@{ full_name = 'philips-internal/STA-jenkinsToGithubActions' }
            }
        }
        Mock Invoke-RestMethod {
            if ($Uri -like '*/commits/main') { return @{ sha = $script:mainSha } }
            if ($Uri -like '*/contents/*') {
                $sha = ($Uri -split 'ref=')[1]
                $text = "`$RunnerVersion = '$($script:versions[$sha])'"
                return @{ encoding = 'base64'; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text)) }
            }
            if ($Uri -like '*/compare/*') { return @{ status = $script:comparison } }
            if ($Uri -like '*/pulls/*/files?*') {
                return @{ filename = 'GitHub-Runner-Client/install.ps1'; status = $script:fileStatus }
            }
            if ($Uri -like '*/pulls?*') { return $script:pr }
            throw 'Unexpected API request.'
        }
    }

    It 'accepts a merged version increase present on main' {
        $result = Get-ApprovedRunnerVersion -Headers @{}
        $result.Version | Should Be '2.337.0'
        $result.PullRequest | Should Be 42
        $result.MainSha | Should Be $script:mainSha
    }

    It 'rejects a closed but unmerged pull request' {
        $script:pr.merged_at = $null
        { Get-ApprovedRunnerVersion -Headers @{} } | Should Throw
    }

    It 'rejects a merge outside main history' {
        $script:comparison = 'diverged'
        { Get-ApprovedRunnerVersion -Headers @{} } | Should Throw
    }

    It 'rejects a pull request that did not modify the installer' {
        $script:fileStatus = 'added'
        { Get-ApprovedRunnerVersion -Headers @{} } | Should Throw
    }

    It 'rejects a pull request that does not increase the pinned version' {
        $script:versions[$script:baseSha] = '2.337.0'
        { Get-ApprovedRunnerVersion -Headers @{} } | Should Throw
    }

    It 'rejects a PR head that does not match the main pin' {
        $script:versions[$script:headSha] = '2.336.0'
        { Get-ApprovedRunnerVersion -Headers @{} } | Should Throw
    }

    It 'rejects a PR whose merge commit did not include the approved version' {
        $script:versions[$script:mergeSha] = '2.336.0'
        { Get-ApprovedRunnerVersion -Headers @{} } | Should Throw
    }
}
