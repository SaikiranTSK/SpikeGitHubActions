$scriptPath = Join-Path $PSScriptRoot 'lifecycle-target.ps1'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw 'Target script has syntax errors.' }
foreach ($function in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    Invoke-Expression $function.Extent.Text
}
$script:phaseBody = $ast.Find({ param($node) $node -is [Management.Automation.Language.SwitchStatementAst] }, $true).Extent.Text
function Invoke-TestTargetPhase([string] $Phase) {
    Invoke-Expression $script:phaseBody
}

Describe 'Work backup verification' {
    BeforeEach {
        $script:work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:requestDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:work, $script:requestDir | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:requestDir '_work') | Out-Null
    }

    It 'accepts an empty work folder and its empty backup' {
        { Assert-BackupMatches } | Should Not Throw
    }

    It 'detects missing or changed files in the backup' {
        [IO.File]::WriteAllText((Join-Path $script:work 'file.txt'), 'original')
        [IO.File]::WriteAllText((Join-Path $script:requestDir '_work\file.txt'), 'original')
        { Assert-BackupMatches } | Should Not Throw
        [IO.File]::WriteAllText((Join-Path $script:requestDir '_work\file.txt'), 'different')
        { Assert-BackupMatches } | Should Throw
    }

    It 'rejects junctions within the work folder rather than following them' {
        $outside = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $outside | Out-Null
        New-Item -ItemType Junction -Path (Join-Path $script:work 'link') -Target $outside | Out-Null
        { Get-WorkManifest $script:work } | Should Throw
    }
}

Describe 'Runner update policy' {
    It 'refuses a runner that has not disabled automatic updates' {
        $state = [pscustomobject]@{ Config = [pscustomobject]@{ AgentName = 'TestPC' } }
        { Assert-UpdatePolicy $state } | Should Throw
    }

    It 'refuses a non-LocalSystem service before replacing binaries' {
        $state = [pscustomobject]@{
            Config = [pscustomobject]@{ DisableUpdate = $true }
            Service = [pscustomobject]@{ StartName = 'NT AUTHORITY\NETWORK SERVICE' }
        }
        { Assert-UpdatePolicy $state } | Should Throw
    }
}

Describe 'Runner target identity' {
    BeforeEach {
        $script:root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:work = Join-Path $script:root '_work'
        $script:Name = 'TestPC'
        $script:RunnerId = 42
        $script:repoUrl = 'https://github.com/philips-internal/STA-jenkinsToGithubActions'
        New-Item -ItemType Directory -Path $script:root, $script:work | Out-Null
        @{
            AgentName = 'TestPC'; AgentId = 42
            GitHubUrl = $script:repoUrl; WorkFolder = '_work'; DisableUpdate = $true
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:root '.runner')
        [IO.File]::WriteAllText((Join-Path $script:root '.service'), 'actions.runner.example.TestPC')
        Mock Get-CimInstance {
            [pscustomobject]@{
                Name = 'actions.runner.example.TestPC'
                PathName = "`"$script:root\bin\RunnerService.exe`""
                StartName = 'LocalSystem'; State = 'Running'; StartMode = 'Auto'
            }

        }
    }

    It 'accepts a matching local identity and service executable' {
        (Get-RunnerState).ServiceName | Should Be 'actions.runner.example.TestPC'
    }

    It 'refuses a different runner registration' {
        $script:RunnerId = 43
        { Get-RunnerState } | Should Throw
    }

    It 'refuses a service pointing outside the installation folder' {
        Mock Get-CimInstance {
            [pscustomobject]@{ Name = 'actions.runner.example.TestPC'; PathName = '"C:\other\RunnerService.exe"' }
        }
        { Get-RunnerState } | Should Throw
    }
}

Describe 'Uninstall filesystem phases' {
    BeforeEach {
        $script:root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:work = Join-Path $script:root '_work'
        $script:requestDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Name = 'TestPC'
        $script:RunnerId = 42
        $script:RunId = 123
        $script:RemovalToken = 'test-removal-token'
        New-Item -ItemType Directory -Path $script:root, $script:work | Out-Null
        [IO.File]::WriteAllText((Join-Path $script:work 'file.txt'), 'preserved contents')
        [IO.File]::WriteAllText((Join-Path $script:root '.runner'), 'configured')
        [IO.File]::WriteAllText((Join-Path $script:root 'config.cmd'), "@echo off`r`ndel `"%~dp0.runner`"`r`nexit /b 0`r`n")
        Mock New-ProtectedRequestDirectory { New-Item -ItemType Directory -Path $script:requestDir | Out-Null }
        Mock Stop-Runner {}
        Mock Get-CimInstance {}
        Mock Get-RunnerState {
            [pscustomobject]@{
                ServiceName = 'actions.runner.example.TestPC'
                Service = [pscustomobject]@{ State = 'Stopped'; StartMode = 'Disabled' }
            }
        }
    }

    It 'backs up and verifies work before unregistering and moving the original installation' {
        Invoke-TestTargetPhase 'backup'
        [IO.File]::ReadAllText((Join-Path $script:requestDir '_work\file.txt')) | Should Be 'preserved contents'
        Test-Path -LiteralPath (Join-Path $script:root '.runner') | Should Be $true
        Invoke-TestTargetPhase 'unregister'
        Invoke-TestTargetPhase 'finalize'
        Test-Path -LiteralPath $script:root | Should Be $false
        [IO.File]::ReadAllText((Join-Path $script:requestDir 'installation\_work\file.txt')) | Should Be 'preserved contents'
    }

    It 'refuses to unregister after a verified backup is changed' {
        Invoke-TestTargetPhase 'backup'
        [IO.File]::WriteAllText((Join-Path $script:requestDir '_work\file.txt'), 'changed')
        { Invoke-TestTargetPhase 'unregister' } | Should Throw
        Test-Path -LiteralPath (Join-Path $script:root '.runner') | Should Be $true
    }
}

Describe 'Update filesystem phases' {
    BeforeEach {
        $script:root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:work = Join-Path $script:root '_work'
        $script:requestDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Name = 'TestPC'
        $script:RunnerId = 42
        $script:RunId = 123
        $script:Version = '2.337.0'
        $script:Digest = 'a' * 64
        $oldBin = Join-Path $script:root 'bin'
        $oldExternals = Join-Path $script:root 'externals'
        $newBin = Join-Path $script:requestDir 'package\bin'
        $newExternals = Join-Path $script:requestDir 'package\externals'
        New-Item -ItemType Directory -Path $script:work, $oldBin, $oldExternals, $newBin, $newExternals -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $script:work 'file.txt'), 'preserved contents')
        [IO.File]::WriteAllText((Join-Path $oldExternals 'version.txt'), 'old')
        [IO.File]::WriteAllText((Join-Path $newExternals 'version.txt'), 'new')
        $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
        $oldSource = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).cs"
        $newSource = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).cs"
        [IO.File]::WriteAllText($oldSource, 'class OldRunner { static void Main() { System.Console.Write("2.336.0"); } }')
        [IO.File]::WriteAllText($newSource, 'class NewRunner { static void Main() { System.Console.Write("2.337.0"); } }')
        & $compiler /nologo /target:exe "/out:$(Join-Path $oldBin 'Runner.Listener.exe')" $oldSource
        if ($LASTEXITCODE -ne 0) { throw 'Could not compile old test runner.' }
        & $compiler /nologo /target:exe "/out:$(Join-Path $newBin 'Runner.Listener.exe')" $newSource
        if ($LASTEXITCODE -ne 0) { throw 'Could not compile new test runner.' }
        @{
            operation = 'update'; runner_id = 42; run_id = 123; name = 'TestPC'; version = '2.337.0'
            service = 'actions.runner.example.TestPC'; start_mode = 'Auto'; start_account = 'LocalSystem'
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:requestDir 'request.json')
        $global:LifecycleStartSawNewFiles = $false
        Mock Get-RunnerState {
            [pscustomobject]@{
                Config = [pscustomobject]@{ DisableUpdate = $true }
                ServiceName = 'actions.runner.example.TestPC'
                Service = [pscustomobject]@{ StartName = 'LocalSystem'; StartMode = 'Auto'; State = 'Running' }
            }
        }
        Mock Stop-Runner {}
        Mock Set-Service {}
        Mock Stop-Service {}
        Mock Start-Service {
            $global:LifecycleStartSawNewFiles = ([IO.File]::ReadAllText((Join-Path $script:root 'externals\version.txt')) -eq 'new')
        }
        Mock Get-Service {
            $service = [pscustomobject]@{}
            $service | Add-Member -MemberType ScriptMethod -Name WaitForStatus -Value {}
            return $service
        }
    }

    It 'retains work and old binaries and starts only after replacing both binary folders' {
        Invoke-TestTargetPhase 'update'
        $global:LifecycleStartSawNewFiles | Should Be $true
        [IO.File]::ReadAllText((Join-Path $script:work 'file.txt')) | Should Be 'preserved contents'
        [IO.File]::ReadAllText((Join-Path $script:root 'externals.previous-123\version.txt')) | Should Be 'old'
        Test-Path -LiteralPath (Join-Path $script:root 'bin.previous-123\Runner.Listener.exe') | Should Be $true
    }

    It 'preserves existing runner junction targets while replacing the active binaries' {
        $bin = Join-Path $script:root 'bin'
        $versioned = Join-Path $script:root 'bin.2.336.0'
        [IO.Directory]::Move($bin, $versioned)
        New-Item -ItemType Junction -Path $bin -Target $versioned | Out-Null
        Invoke-TestTargetPhase 'update'
        Test-Path -LiteralPath (Join-Path $versioned 'Runner.Listener.exe') | Should Be $true
        ((Get-Item -LiteralPath (Join-Path $script:root 'bin.previous-123') -Force).Attributes -band
            [IO.FileAttributes]::ReparsePoint) | Should Be ([IO.FileAttributes]::ReparsePoint)
        $global:LifecycleStartSawNewFiles | Should Be $true
    }

    It 'disables the service if restart fails after replacement' {
        Mock Start-Service { throw 'Start failed' }
        { Invoke-TestTargetPhase 'update' } | Should Throw
        Assert-MockCalled Set-Service -Times 1 -Exactly -Scope It -ParameterFilter { $StartupType -eq 'Disabled' }
        [IO.File]::ReadAllText((Join-Path $script:work 'file.txt')) | Should Be 'preserved contents'
    }

    It 'does not start the service when a binary swap fails' {
        $global:LifecycleMoveCount = 0
        Mock Move-RunnerDirectory {
            $global:LifecycleMoveCount++
            if ($global:LifecycleMoveCount -eq 3) { throw 'Swap failed' }
        }
        { Invoke-TestTargetPhase 'update' } | Should Throw
        Assert-MockCalled Start-Service -Times 0 -Scope It
        [IO.File]::ReadAllText((Join-Path $script:work 'file.txt')) | Should Be 'preserved contents'
    }
}
