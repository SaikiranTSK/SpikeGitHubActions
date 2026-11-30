. (Join-Path $PSScriptRoot 'sidepc-diagnostic-service.ps1')

Describe 'Diagnostic service configuration' {
    It 'fails closed unless explicitly enabled as a boolean' {
        $settings = [pscustomobject]@{ winrm_username = 'DOMAIN\test-user' }
        { Get-DiagnosticConfiguration $settings } | Should Throw
        $settings | Add-Member -NotePropertyName diagnostics -NotePropertyValue ([pscustomobject]@{ enabled = 'true'; targets = @() })
        { Get-DiagnosticConfiguration $settings } | Should Throw
        $settings.diagnostics.enabled = $true
        (Get-DiagnosticConfiguration $settings).username | Should Be 'DOMAIN\test-user'
    }
}

Describe 'Scoped diagnostic targets' {
    BeforeEach {
        $script:inventory = @(
            [pscustomobject]@{ name = 'TestPC'; host = 'TESTHOST.example.test' },
            [pscustomobject]@{ name = 'OtherPC'; host = 'OTHERHOST.example.test' }
        )
        $script:config = [pscustomobject]@{
            username = 'DOMAIN\test-user'
            targets = @([pscustomobject]@{
                name = 'TestPC'; fqdn = 'TESTHOST.example.test'; expected_hostname = 'TESTHOST'; approved = $true
            })
        }
        [IO.File]::WriteAllText((Join-Path $TestDrive 'winrm-password.txt'), 'test-password')
        $global:diagnosticTestSessions = 0
        $global:diagnosticTestInvocations = 0
        $global:diagnosticTestConnectionFailure = $false
        $global:diagnosticTestCorrectHost = $false
        $global:diagnosticTestSessionParameters = $null
        function global:New-PSSession {
            param($ComputerName, $Port, $Authentication, $Credential, $SessionOption, $ErrorAction)
            $global:diagnosticTestSessions++
            $global:diagnosticTestSessionParameters = @($ComputerName, $Port, $Authentication)
            if ($global:diagnosticTestConnectionFailure) { throw 'Access denied for DOMAIN\test-user with test-password' }
            'fake-session'
        }
        function global:Remove-PSSession {}
        function global:Invoke-Command {
            $global:diagnosticTestInvocations++
            if (-not $global:diagnosticTestCorrectHost) { return 'WRONGHOST' }
            if ($global:diagnosticTestInvocations -eq 1) { return 'TESTHOST' }
            $good = [pscustomobject]@{ success = $true; output = @('TESTHOST'); error = $null }
            [pscustomobject]@{
                hostname = $good; ipv4_interfaces = $good; winrm_listeners = $good
                winrm_auth = $good; winrm_service = $good; listening_processes = $good
            }
        }
    }

    AfterEach {
        Remove-Item Function:\New-PSSession, Function:\Remove-PSSession, Function:\Invoke-Command
        Remove-Variable diagnosticTestSessions, diagnosticTestInvocations, diagnosticTestConnectionFailure, diagnosticTestCorrectHost, diagnosticTestSessionParameters -Scope Global
    }

    It 'skips unconfigured entries without opening a session' {
        $result = @(Invoke-Diagnostics $script:inventory $script:config 'OtherPC' $TestDrive)
        $result[0].status | Should Be 'skipped'
        $global:diagnosticTestSessions | Should Be 0
    }

    It 'does not connect when the reviewed FQDN differs from inventory' {
        $script:config.targets[0].fqdn = 'other.example.test'
        $result = @(Invoke-Diagnostics $script:inventory $script:config 'TestPC' $TestDrive)
        $result[0].status | Should Be 'skipped'
        $global:diagnosticTestSessions | Should Be 0
    }

    It 'rejects duplicate configuration without connecting' {
        $script:config.targets += $script:config.targets[0]
        $result = @(Invoke-Diagnostics $script:inventory $script:config 'TestPC' $TestDrive)
        $result[0].status | Should Be 'skipped'
        $global:diagnosticTestSessions | Should Be 0
    }

    It 'skips incomplete target configuration without connecting' {
        $script:config.targets = @([pscustomobject]@{ name = 'TestPC' })
        $result = @(Invoke-Diagnostics $script:inventory $script:config 'TestPC' $TestDrive)
        $result[0].error | Should Be 'Target diagnostics configuration is incomplete.'
        $global:diagnosticTestSessions | Should Be 0
    }

    It 'stops after the authenticated hostname does not match' {
        $result = @(Invoke-Diagnostics $script:inventory $script:config 'TestPC' $TestDrive)
        $result[0].status | Should Be 'error'
        $result[0].error | Should Be 'Authenticated target hostname does not match the reviewed hostname.'
        $global:diagnosticTestInvocations | Should Be 1
    }

    It 'collects only after identity validation using Kerberos and the reviewed FQDN' {
        $global:diagnosticTestCorrectHost = $true
        $results = @(Invoke-Diagnostics $script:inventory $script:config 'ALL' $TestDrive)
        $results[0].status | Should Be 'complete'
        $results[1].status | Should Be 'skipped'
        $global:diagnosticTestInvocations | Should Be 2
        ($global:diagnosticTestSessionParameters -join ',') | Should Be 'TESTHOST.example.test,5985,Kerberos'
    }

    It 'does not treat a string approval as an explicit boolean approval' {
        $script:config.targets[0].approved = 'true'
        $result = @(Invoke-Diagnostics $script:inventory $script:config 'TestPC' $TestDrive)
        $result[0].status | Should Be 'skipped'
        $global:diagnosticTestSessions | Should Be 0
    }

    It 'reports connection errors without exposing credentials' {
        $global:diagnosticTestConnectionFailure = $true
        $result = @(Invoke-Diagnostics $script:inventory $script:config 'TestPC' $TestDrive)
        $result[0].status | Should Be 'error'
        $result[0].error | Should Be 'Access denied for [redacted] with [redacted]'
        $global:diagnosticTestInvocations | Should Be 0
    }

    It 'rejects an unknown target' {
        { Invoke-Diagnostics $script:inventory $script:config 'Missing' $TestDrive } | Should Throw
        $global:diagnosticTestSessions | Should Be 0
    }

    It 'reads each repository inventory entry separately in Windows PowerShell' {
        $entries = @(Read-DiagnosticInventory (Join-Path $PSScriptRoot 'sidepc-inventory.json'))
        ($entries.Count -gt 1) | Should Be $true
        @($entries | Where-Object { $_.name -eq 'Kanava_BLR' }).Count | Should Be 1
        $script:config.targets = @()
        $results = @(Invoke-Diagnostics $entries $script:config 'ALL' $TestDrive)
        $results.Count | Should Be $entries.Count
        @($results | Where-Object { $_.status -ne 'skipped' }).Count | Should Be 0
        $global:diagnosticTestSessions | Should Be 0
    }
}

Describe 'Diagnostic report handoff' {
    It 'writes a correlated report once and refuses replacement' {
        $dir = Join-Path $TestDrive 'reports'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $results = @([pscustomobject]@{ system_name = 'TestPC'; status = 'skipped' })
        Write-DiagnosticReport $dir 123 $results
        $report = Get-Content -LiteralPath (Join-Path $dir '123.json') -Raw | ConvertFrom-Json
        $report.run_id | Should Be 123
        $report.targets[0].status | Should Be 'skipped'
        { Write-DiagnosticReport $dir 123 $results } | Should Throw
        { Write-DiagnosticReport $dir 0 $results } | Should Throw
    }

    It 'cleans up only old report and temporary filenames' {
        $dir = Join-Path $TestDrive 'retention'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $old = Join-Path $dir '123.json'
        $temp = Join-Path $dir ('123.' + ('a' * 32) + '.tmp')
        $unrelated = Join-Path $dir 'notes.json'
        $recent = Join-Path $dir '456.json'
        foreach ($path in @($old, $temp, $unrelated, $recent)) { [IO.File]::WriteAllText($path, '{}') }
        foreach ($path in @($old, $temp, $unrelated)) { (Get-Item -LiteralPath $path).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-8) }
        Remove-ExpiredDiagnosticReports $dir
        Test-Path -LiteralPath $old | Should Be $false
        Test-Path -LiteralPath $temp | Should Be $false
        Test-Path -LiteralPath $unrelated | Should Be $true
        Test-Path -LiteralPath $recent | Should Be $true
    }
}
