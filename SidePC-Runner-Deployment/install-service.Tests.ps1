. (Join-Path $PSScriptRoot 'install-service.ps1')

function New-TestArchive([string] $entryName, [string] $content) {
    Add-Type -AssemblyName System.IO.Compression
    $stream = [IO.MemoryStream]::new()
    $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create, $true)
    try {
        $writer = [IO.StreamWriter]::new($zip.CreateEntry($entryName).Open())
        try { $writer.Write($content) } finally { $writer.Dispose() }
    } finally { $zip.Dispose() }
    return $stream
}

Describe 'Install request artifact validation' {
    It 'accepts the expected request for this run' {
        $zip = New-TestArchive 'install-request.json' '{"run_id":"123","system_name":"Test PC"}'
        try { Read-InstallPayload $zip 123 | Should Be 'Test PC' } finally { $zip.Dispose() }
    }

    It 'rejects a request for another run' {
        $zip = New-TestArchive 'install-request.json' '{"run_id":"124","system_name":"TestPC"}'
        try { { Read-InstallPayload $zip 123 } | Should Throw } finally { $zip.Dispose() }
    }

    It 'rejects unexpected archive paths and unsafe names' {
        $zip = New-TestArchive '../install-request.json' '{"run_id":"123","system_name":"TestPC"}'
        try { { Read-InstallPayload $zip 123 } | Should Throw } finally { $zip.Dispose() }
        $zip = New-TestArchive 'install-request.json' '{"run_id":"123","system_name":"Test&PC"}'
        try { { Read-InstallPayload $zip 123 } | Should Throw } finally { $zip.Dispose() }
    }

    It 'requires the expected operation-specific artifact entry' {
        $zip = New-TestArchive 'update-request.json' '{"run_id":"123","system_name":"TestPC"}'
        try {
            Read-InstallPayload $zip 123 'update' | Should Be 'TestPC'
            { Read-InstallPayload $zip 123 'uninstall' } | Should Throw
        } finally { $zip.Dispose() }
    }
}

Describe 'Install service request handling' {
    BeforeEach {
        $script:journal = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:journal | Out-Null
        $script:sha = 'a' * 40
        $script:run = [pscustomobject]@{
            id = 123
            run_attempt = 1
            event = 'workflow_dispatch'
            head_branch = 'main'
            conclusion = 'success'
            head_sha = $script:sha
            head_repository = [pscustomobject]@{ full_name = 'philips-internal/STA-jenkinsToGithubActions' }
        }

        Mock Write-ServiceEvent {}
        Mock Read-InstallArtifact { 'TestPC' }
        Mock Invoke-RequestedInstall {}
        Mock Set-InstallStatus {}
    }

    It 'installs a valid request once and reports success' {
        Process-InstallRun $script:run @{} @{} @{} $script:journal $script:sha
        Process-InstallRun $script:run @{} @{} @{} $script:journal $script:sha
        Assert-MockCalled Invoke-RequestedInstall -Times 1 -Exactly -Scope It
        Assert-MockCalled Set-InstallStatus -Times 1 -Exactly -Scope It
        $record = Get-Content (Join-Path $script:journal '123.json') -Raw | ConvertFrom-Json
        $record.state | Should Be 'success'
        $record.reported | Should Be $true
    }

    It 'fails closed when the request commit is not the current main commit' {
        Process-InstallRun $script:run @{} @{} @{} $script:journal ('b' * 40)
        Assert-MockCalled Read-InstallArtifact -Times 0 -Scope It
        Assert-MockCalled Invoke-RequestedInstall -Times 0 -Scope It
        (Get-Content (Join-Path $script:journal '123.json') -Raw | ConvertFrom-Json).state | Should Be 'failure'
    }

    It 'reports failure and does not install when the artifact is invalid' {
        Mock Read-InstallArtifact { throw 'Invalid artifact' }
        Process-InstallRun $script:run @{} @{} @{} $script:journal $script:sha
        Assert-MockCalled Invoke-RequestedInstall -Times 0 -Scope It
        (Get-Content (Join-Path $script:journal '123.json') -Raw | ConvertFrom-Json).state | Should Be 'failure'
    }

    It 'records an installation failure without retrying the request' {
        Mock Invoke-RequestedInstall { throw 'Installation failed' }
        Process-InstallRun $script:run @{} @{} @{} $script:journal $script:sha
        Process-InstallRun $script:run @{} @{} @{} $script:journal $script:sha
        (Get-Content (Join-Path $script:journal '123.json') -Raw | ConvertFrom-Json).state | Should Be 'failure'
        Assert-MockCalled Invoke-RequestedInstall -Times 1 -Exactly -Scope It
    }

    It 'does not process a rerun or an unrelated repository' {
        $script:run.run_attempt = 2
        Process-InstallRun $script:run @{} @{} @{} $script:journal $script:sha
        $script:run.run_attempt = 1
        $script:run.head_repository.full_name = 'other/repository'
        Process-InstallRun $script:run @{} @{} @{} $script:journal $script:sha
        Assert-MockCalled Read-InstallArtifact -Times 0 -Scope It
        Assert-MockCalled Invoke-RequestedInstall -Times 0 -Scope It
    }

    It 'does not retry an interrupted installation' {
        $record = [pscustomobject]@{
            run_id = 123; sha = $script:sha; state = 'pending'
            description = 'Installation in progress'; reported = $false
        }
        New-InstallClaim (Join-Path $script:journal '123.json') $record
        Sync-InstallRecords @{} $script:journal
        Process-InstallRun $script:run @{} @{} @{} $script:journal $script:sha
        (Get-Content (Join-Path $script:journal '123.json') -Raw | ConvertFrom-Json).state | Should Be 'error'
        Assert-MockCalled Invoke-RequestedInstall -Times 0 -Scope It
    }

    It 'retries failed status reporting without reinstalling' {
        Mock Set-InstallStatus { throw 'Status unavailable' }
        Process-InstallRun $script:run @{} @{} @{} $script:journal $script:sha
        (Get-Content (Join-Path $script:journal '123.json') -Raw | ConvertFrom-Json).reported | Should Be $false
        Mock Set-InstallStatus {}
        Sync-InstallRecords @{} $script:journal
        Process-InstallRun $script:run @{} @{} @{} $script:journal $script:sha
        (Get-Content (Join-Path $script:journal '123.json') -Raw | ConvertFrom-Json).reported | Should Be $true
        Assert-MockCalled Invoke-RequestedInstall -Times 1 -Exactly -Scope It
    }
}
