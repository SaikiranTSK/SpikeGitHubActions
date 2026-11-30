. (Join-Path $PSScriptRoot 'install-service.ps1')

Describe 'Diagnostic service request handling' {
    BeforeEach {
        $script:journal = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:journal | Out-Null
        $script:sha = 'a' * 40
        $script:run = [pscustomobject]@{
            id = 123; run_attempt = 1; event = 'workflow_dispatch'; head_branch = 'main'
            conclusion = 'success'; head_sha = $script:sha
            head_repository = [pscustomobject]@{ full_name = 'philips-internal/STA-jenkinsToGithubActions' }
        }
        Mock Read-InstallArtifact { 'ALL' }
        Mock Start-Job { [pscustomobject]@{ State = 'Running' } }
        Mock Set-InstallStatus {}
        Mock Write-ServiceEvent {}
    }

    It 'claims an eligible request once and does not interrupt an active diagnostic job' {
        $active = Start-DiagnosticRun $script:run @{} @{} $script:journal $script:sha
        Sync-InstallRecords @{} $script:journal 123
        (Get-Content (Join-Path $script:journal '123.json') -Raw | ConvertFrom-Json).state | Should Be 'pending'
        Start-DiagnosticRun $script:run @{} @{} $script:journal $script:sha
        Assert-MockCalled Start-Job -Times 1 -Exactly -Scope It
        $active.record.operation | Should Be 'diagnostics'
    }

    It 'refuses a stale commit and never starts a job' {
        Start-DiagnosticRun $script:run @{} @{} $script:journal ('b' * 40)
        (Get-Content (Join-Path $script:journal '123.json') -Raw | ConvertFrom-Json).state | Should Be 'failure'
        Assert-MockCalled Start-Job -Times 0 -Exactly -Scope It
    }

    It 'marks an interrupted request as an error without replay' {
        Start-DiagnosticRun $script:run @{} @{} $script:journal $script:sha | Out-Null
        Sync-InstallRecords @{} $script:journal
        Start-DiagnosticRun $script:run @{} @{} $script:journal $script:sha | Out-Null
        (Get-Content (Join-Path $script:journal '123.json') -Raw | ConvertFrom-Json).state | Should Be 'error'
        Assert-MockCalled Start-Job -Times 1 -Exactly -Scope It
    }
}

Describe 'Diagnostic worker completion' {
    BeforeEach {
        $script:journal = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:journal | Out-Null
        $script:sha = 'a' * 40
        Mock Set-InstallStatus {}
        Mock Write-ServiceEvent {}
    }

    It 'records a completed worker report with per-target errors' {
        $job = Start-Job -ScriptBlock { 'failure' }
        try {
            $job | Wait-Job -Timeout 20 | Out-Null
            $record = [pscustomobject]@{
                run_id = 123; sha = $script:sha; operation = 'diagnostics'
                state = 'pending'; description = 'Diagnostics in progress'; reported = $false
            }
            $path = Join-Path $script:journal '123.json'
            New-InstallClaim $path $record
            $active = [pscustomobject]@{ job = $job; record = $record; path = $path; started = [DateTime]::UtcNow }
            Complete-DiagnosticRun $active @{} | Should Be $true
            $saved = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $saved.state | Should Be 'failure'
            $saved.description | Should Be 'Diagnostics report ready with errors'
            $saved.reported | Should Be $true
        } finally {
            if (Get-Job -Id $job.Id -ErrorAction SilentlyContinue) { Remove-Job -Job $job -Force }
        }
    }

    It 'stops and records a timed-out worker' {
        $job = Start-Job -ScriptBlock { Start-Sleep -Seconds 60 }
        try {
            $record = [pscustomobject]@{
                run_id = 123; sha = $script:sha; operation = 'diagnostics'
                state = 'pending'; description = 'Diagnostics in progress'; reported = $false
            }
            $path = Join-Path $script:journal '123.json'
            New-InstallClaim $path $record
            $active = [pscustomobject]@{ job = $job; record = $record; path = $path; started = [DateTime]::UtcNow.AddMinutes(-46) }
            Complete-DiagnosticRun $active @{} | Should Be $true
            $saved = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $saved.state | Should Be 'failure'
            $saved.description | Should Be 'Diagnostics timed out; no report is available'
        } finally {
            if (Get-Job -Id $job.Id -ErrorAction SilentlyContinue) { Remove-Job -Job $job -Force }
        }
    }
}
