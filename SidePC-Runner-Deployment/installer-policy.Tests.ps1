$installerSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\GitHub-Runner-Client\install.ps1') -Raw

Describe 'Runner installer automatic update policy' {
    BeforeEach {
        $script:package = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:zip = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).zip"
        $script:installDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:package | Out-Null
        [IO.File]::WriteAllText((Join-Path $script:package 'config.cmd'), "@echo off`r`necho %* > `"%~dp0arguments.txt`"`r`n")
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::CreateFromDirectory($script:package, $script:zip)
        $principal = [pscustomobject]@{}
        $principal | Add-Member -MemberType ScriptMethod -Name IsInRole -Value { return $true }
        Mock New-Object { return $principal } -ParameterFilter { $TypeName -eq 'Security.Principal.WindowsPrincipal' }
        Mock Invoke-WebRequest { Copy-Item -LiteralPath $script:zip -Destination $OutFile }
        Mock Get-Service { return [pscustomobject]@{ Name = 'actions.runner.example.TestPC' } }
        Mock Get-CimInstance { return [pscustomobject]@{ Name = 'actions.runner.example.TestPC'; State = 'Running'; StartName = 'NetworkService' } }
    }

    It 'passes --disableupdate to the runner configuration when requested' {
        $installer = [scriptblock]::Create($installerSource)
        & $installer -RunnerName 'TestPC' -Token 'test-token' -InstallDir $script:installDir -UseNetworkService -DisableUpdate
        $arguments = [IO.File]::ReadAllText((Join-Path $script:installDir 'arguments.txt'))
        $arguments | Should Match '(^| )--disableupdate( |$)'
    }

    It 'does not change the default for other installer callers' {
        $installer = [scriptblock]::Create($installerSource)
        & $installer -RunnerName 'TestPC' -Token 'test-token' -InstallDir $script:installDir -UseNetworkService
        $arguments = [IO.File]::ReadAllText((Join-Path $script:installDir 'arguments.txt'))
        $arguments | Should Not Match '(^| )--disableupdate( |$)'
    }
}
