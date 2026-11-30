. (Join-Path $PSScriptRoot 'sidepc-diagnostic-commands.ps1')

Describe 'Fixed Side PC diagnostic commands' {
    BeforeEach {
        $global:diagnosticTestFailInterfaces = $false
        $global:diagnosticTestFailWinrm = $false
        $global:diagnosticTestWinrmCalls = @()
        function global:hostname { $global:LASTEXITCODE = 0; 'TEST-HOST' }
        function global:Get-NetIPAddress {
            param($AddressFamily, $ErrorAction)
            if ($global:diagnosticTestFailInterfaces) { throw 'Access denied' }
            [pscustomobject]@{ InterfaceAlias = 'PGN'; IPAddress = '192.0.2.10' }
        }
        function global:winrm {
            $global:diagnosticTestWinrmCalls += ($args -join ' ')
            if ($global:diagnosticTestFailWinrm) {
                $global:LASTEXITCODE = 5
                'Access is denied'
            } else {
                $global:LASTEXITCODE = 0
                'configuration output'
            }
        }
        function global:Get-NetTCPConnection {
            param($State, $ErrorAction)
            [pscustomobject]@{ LocalAddress = '0.0.0.0'; LocalPort = 5985; OwningProcess = 123 }
            [pscustomobject]@{ LocalAddress = '0.0.0.0'; LocalPort = 443; OwningProcess = 456 }
            [pscustomobject]@{ LocalAddress = '::'; LocalPort = 22; OwningProcess = 789 }
            [pscustomobject]@{ LocalAddress = '::'; LocalPort = 5986; OwningProcess = 999 }
        }
    }

    AfterEach {
        Remove-Item Function:\hostname, Function:\Get-NetIPAddress, Function:\winrm, Function:\Get-NetTCPConnection
        Remove-Variable diagnosticTestFailInterfaces, diagnosticTestFailWinrm, diagnosticTestWinrmCalls -Scope Global
    }

    It 'captures only the requested outputs and ports' {
        $result = & (Get-SidePcDiagnosticCommands)
        $result.hostname.output | Should Be 'TEST-HOST'
        $result.ipv4_interfaces.output[0].InterfaceAlias | Should Be 'PGN'
        $result.ipv4_interfaces.output[0].IPAddress | Should Be '192.0.2.10'
        @($result.listening_processes.output).Count | Should Be 3
        $result.listening_processes.output[0].LocalPort | Should Be 5985
        $result.listening_processes.output[1].LocalPort | Should Be 22
        $result.listening_processes.output[2].LocalPort | Should Be 5986
        ($global:diagnosticTestWinrmCalls -join ';') | Should Be 'enumerate winrm/config/listener;get winrm/config/service/auth;get winrm/config/service'
    }

    It 'reports a PowerShell command failure without hiding other results' {
        $global:diagnosticTestFailInterfaces = $true
        $result = & (Get-SidePcDiagnosticCommands)
        $result.ipv4_interfaces.success | Should Be $false
        $result.ipv4_interfaces.error | Should Be 'Access denied'
        $result.winrm_service.success | Should Be $true
    }

    It 'reports a native command exit failure without treating it as empty output' {
        $global:diagnosticTestFailWinrm = $true
        $result = & (Get-SidePcDiagnosticCommands)
        $result.winrm_auth.success | Should Be $false
        $result.winrm_auth.error | Should Be 'winrm exited with code 5'
        $result.winrm_auth.output | Should Be 'Access is denied'
    }
}
