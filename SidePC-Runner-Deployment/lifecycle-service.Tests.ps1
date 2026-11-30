. (Join-Path $PSScriptRoot 'install-service.ps1')

Describe 'Lifecycle commit status' {
    It 'uses the operation context and keeps old installation records compatible' {
        Mock Invoke-RestMethod { }
        $record = [pscustomobject]@{ run_id = 321; sha = ('a' * 40); operation = 'uninstall'; state = 'success'; description = 'done' }
        Set-InstallStatus @{} $record
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter {
            ($Body | ConvertFrom-Json).context -ceq 'sidepc-uninstall/321'
        }
        $old = [pscustomobject]@{ run_id = 123; sha = ('a' * 40); state = 'success'; description = 'done' }
        Set-InstallStatus @{} $old
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter {
            ($Body | ConvertFrom-Json).context -ceq 'sidepc-install/123'
        }
    }
}

Describe 'Lifecycle service request handling' {
    BeforeEach {
        $script:journal = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:journal | Out-Null
        $script:sha = 'a' * 40
        $script:run = [pscustomobject]@{
            id = 321; run_attempt = 1; event = 'workflow_dispatch'; head_branch = 'main'
            conclusion = 'success'; head_sha = $script:sha
            head_repository = [pscustomobject]@{ full_name = 'philips-internal/STA-jenkinsToGithubActions' }
        }
        Mock Write-ServiceEvent {}
        Mock Read-InstallArtifact { 'TestPC' }
        Mock Invoke-RequestedLifecycle {}
        Mock Set-InstallStatus {}
    }

    It 'processes each update only once with its own status context' {
        Process-LifecycleRun $script:run 'update' @{} @{} @{} $script:journal $script:sha
        Process-LifecycleRun $script:run 'update' @{} @{} @{} $script:journal $script:sha
        Assert-MockCalled Invoke-RequestedLifecycle -Times 1 -Exactly -Scope It -ParameterFilter { $operation -eq 'update' }
        $record = Get-Content (Join-Path $script:journal '321.json') -Raw | ConvertFrom-Json
        $record.operation | Should Be 'update'
        $record.state | Should Be 'success'
    }

    It 'fails closed for a stale main commit' {
        Process-LifecycleRun $script:run 'uninstall' @{} @{} @{} $script:journal ('b' * 40)
        Assert-MockCalled Invoke-RequestedLifecycle -Times 0 -Scope It
        (Get-Content (Join-Path $script:journal '321.json') -Raw | ConvertFrom-Json).state | Should Be 'failure'
    }

    It 'does not repeat interrupted uninstall requests' {
        $record = [pscustomobject]@{
            run_id = 321; sha = $script:sha; operation = 'uninstall'; state = 'pending'
            description = 'uninstall in progress'; reported = $false
        }
        New-InstallClaim (Join-Path $script:journal '321.json') $record
        Sync-InstallRecords @{} $script:journal
        Process-LifecycleRun $script:run 'uninstall' @{} @{} @{} $script:journal $script:sha
        (Get-Content (Join-Path $script:journal '321.json') -Raw | ConvertFrom-Json).state | Should Be 'error'
        Assert-MockCalled Invoke-RequestedLifecycle -Times 0 -Scope It
    }

    It 'records an execution failure without repeating the action' {
        Mock Invoke-RequestedLifecycle { throw 'secret-value from target' }
        Process-LifecycleRun $script:run 'uninstall' @{} @{} @{} $script:journal $script:sha
        Process-LifecycleRun $script:run 'uninstall' @{} @{} @{} $script:journal $script:sha
        $record = Get-Content (Join-Path $script:journal '321.json') -Raw | ConvertFrom-Json
        $record.state | Should Be 'failure'
        $record.description | Should Not Match 'secret-value'
        Assert-MockCalled Invoke-RequestedLifecycle -Times 1 -Exactly -Scope It
    }

    It 'reports an allowlisted busy-runner reason' {
        Mock Invoke-RequestedLifecycle { throw 'Runner is no longer online and idle.' }
        Process-LifecycleRun $script:run 'update' @{} @{} @{} $script:journal $script:sha
        $record = Get-Content (Join-Path $script:journal '321.json') -Raw | ConvertFrom-Json
        $record.description | Should Match 'busy or offline'
    }
}
