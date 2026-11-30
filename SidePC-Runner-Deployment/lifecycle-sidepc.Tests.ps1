$scriptPath = Join-Path $PSScriptRoot 'lifecycle-sidepc.ps1'
. (Join-Path $PSScriptRoot 'install-service.ps1')

Describe 'Lifecycle orchestration' {
    BeforeEach {
        $global:LifecyclePhases = @()
        $global:LifecycleRemoved = $false
        $global:LifecycleBusy = $false
        $global:LifecycleBusyAfterStage = $false
        $global:LifecycleRetainRegistration = $false
        $global:LifecycleFailure = ''
        $global:LifecycleMain = 'a' * 40
        $global:LifecycleBase = 'b' * 40
        $global:LifecycleHead = 'c' * 40
        $global:LifecycleMerge = 'd' * 40
        Mock Write-ServiceEvent {}
        Mock Get-Content {
            if ($LiteralPath -like '*sidepc-inventory.json') { return '[{"name":"TestPC","host":"testpc.example.test"}]' }
            return 'target script'
        }
        Mock New-PSSession {
            [System.Runtime.Serialization.FormatterServices]::GetUninitializedObject(
                [System.Management.Automation.Runspaces.PSSession])
        }
        Mock Remove-PSSession {}
        Mock Start-Sleep {}
        Mock Invoke-Command {
            $phase = $ArgumentList[1]
            $global:LifecyclePhases += $phase
            if ($phase -eq $global:LifecycleFailure) { throw 'Target phase failed' }
            if ($phase -eq 'stage' -and $global:LifecycleBusyAfterStage) { $global:LifecycleBusy = $true }
            if ($phase -eq 'unregister' -and -not $global:LifecycleRetainRegistration) { $global:LifecycleRemoved = $true }
        }
        Mock Invoke-RestMethod {
            if ($Uri -like '*/actions/runners`?*') {
                if ($global:LifecycleRemoved) { return @{ runners = @() } }
                return @{ runners = @(@{ id = 42; name = 'TestPC'; status = 'online'; busy = $global:LifecycleBusy }) }
            }
            if ($Uri -like '*/remove-token') { return @{ token = 'temporary-token' } }
            if ($Uri -like '*/commits/main') { return @{ sha = $global:LifecycleMain } }
            if ($Uri -like '*/contents/*') {
                $sha = ($Uri -split 'ref=')[1]
                $v = if ($sha -eq $global:LifecycleBase) { '2.336.0' } else { '2.337.0' }
                $text = "`$RunnerVersion = '$v'"
                return @{ encoding = 'base64'; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text)) }
            }
            if ($Uri -like '*/compare/*') { return @{ status = 'ahead' } }
            if ($Uri -like '*/pulls/*/files?*') { return @{ filename = 'GitHub-Runner-Client/install.ps1'; status = 'modified' } }
            if ($Uri -like '*/pulls?*') {
                return [pscustomobject]@{
                    number = 1; merged_at = '2026-01-01T00:00:00Z'; merge_commit_sha = $global:LifecycleMerge
                    base = [pscustomobject]@{ ref = 'main'; sha = $global:LifecycleBase }
                    head = [pscustomobject]@{
                        ref = 'runner-update-2.337.0'; sha = $global:LifecycleHead
                        repo = [pscustomobject]@{ full_name = 'philips-internal/STA-jenkinsToGithubActions' }
                    }
                }
            }
            if ($Uri -like '*/releases/tags/*') {
                return @{ prerelease = $false; draft = $false; assets = @(
                    @{ name = 'actions-runner-win-x64-2.337.0.zip'; digest = "sha256:$('e' * 64)" }) }
            }
            throw 'Unexpected API request.'
        }
        $script:parameters = @{
            Name = 'TestPC'; RunId = 123; Settings = @{ winrm_username = 'DOMAIN\test' }
            ReadHeaders = @{}; MainSha = $global:LifecycleMain
            AdminToken = 'test-pat'; WinrmPassword = 'test-password'
        }
    }

    It 'checks, stages, applies, and verifies an approved update in order' {
        & $scriptPath -Operation update @script:parameters
        $global:LifecyclePhases -join ',' | Should Be 'preflight,stage,update'
        Assert-MockCalled Invoke-RestMethod -Scope It -ParameterFilter { $Uri -like '*/releases/tags/*' } -Times 1 -Exactly
    }

    It 'backs up before unregistering and finalizing uninstall' {
        & $scriptPath -Operation uninstall @script:parameters
        $global:LifecyclePhases -join ',' | Should Be 'preflight,backup,unregister,finalize'
    }

    It 'does not unregister when the work backup fails' {
        $global:LifecycleFailure = 'backup'
        { & $scriptPath -Operation uninstall @script:parameters } | Should Throw
        $global:LifecyclePhases -join ',' | Should Be 'preflight,backup'
        Assert-MockCalled Invoke-RestMethod -Scope It -ParameterFilter { $Uri -like '*/remove-token' } -Times 0
    }

    It 'refuses a busy runner before opening a remote session' {
        $global:LifecycleBusy = $true
        { & $scriptPath -Operation uninstall @script:parameters } | Should Throw
        Assert-MockCalled New-PSSession -Scope It -Times 0
    }

    It 'does not apply an update if the runner becomes busy during staging' {
        $global:LifecycleBusyAfterStage = $true
        { & $scriptPath -Operation update @script:parameters } | Should Throw
        $global:LifecyclePhases -join ',' | Should Be 'preflight,stage'
    }

    It 'does not move the installation if GitHub still shows the registration' {
        $global:LifecycleRetainRegistration = $true
        { & $scriptPath -Operation uninstall @script:parameters } | Should Throw
        $global:LifecyclePhases -join ',' | Should Be 'preflight,backup,unregister'
    }

    It 'refuses an approved version from a different main commit' {
        $script:parameters.MainSha = 'f' * 40
        { & $scriptPath -Operation update @script:parameters } | Should Throw
        Assert-MockCalled New-PSSession -Scope It -Times 0
    }
}
