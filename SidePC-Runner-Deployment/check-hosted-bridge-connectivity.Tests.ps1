$checkScript = Join-Path $PSScriptRoot 'check-hosted-bridge-connectivity.ps1'

Describe 'Hosted runner to Side PC via Bhargava' {
    BeforeEach {
        $env:SIDEPC_SYSTEM_NAME = 'TestPC'
        $env:SIDEPC_PASSWORD = 'target-test-secret'
        $env:SIDEPC_WINRM_PORT = '5985'
        $env:SIDEPC_WINRM_TRANSPORT = 'http'
        $env:SIDEPC_WINRM_AUTHENTICATION = 'Kerberos'
        $env:BRIDGE_USERNAME = 'DOMAIN\bridge'
        $env:BRIDGE_PASSWORD = 'bridge-test-secret'
        $env:BRIDGE_WINRM_PORT = '5986'
        $env:BRIDGE_WINRM_TRANSPORT = 'https'
        $env:BRIDGE_WINRM_AUTHENTICATION = 'Negotiate'
        $env:GITHUB_STEP_SUMMARY = ''
        Mock Get-Content { '[{"name":"TestPC","host":"testpc.example.test","username":"DOMAIN\\target","approved":true}]' }
        Mock Resolve-DnsName { [pscustomobject]@{ Type = 'A' } }
        Mock Test-NetConnection { $true }
        Mock New-PSSession {
            [System.Runtime.Serialization.FormatterServices]::GetUninitializedObject(
                [System.Management.Automation.Runspaces.PSSession])
        }
        Mock Invoke-Command {
            $body = $ScriptBlock.ToString()
            if ($body -match '^\s*\$env:COMPUTERNAME\s*$') {
                'INGBTCPIC5DT152'
            }
            elseif ($body -match 'param\(\$TargetHost,') {
                & $ScriptBlock @ArgumentList
            }
            else {
                [pscustomobject]@{ Elevated = $true; SystemName = 'TestPC' }
            }
        }
        Mock Remove-PSSession {}
    }

    It 'connects to the bridge and target with their respective credentials' {
        & $checkScript
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter {
            $ComputerName -eq 'INGBTCPIC5DT152.code1.emi.philips.com' -and
            $Credential.UserName -eq 'DOMAIN\bridge' -and $Port -eq 5986 -and $UseSSL
        }
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter {
            $ComputerName -eq 'testpc.example.test' -and
            $Credential.UserName -eq 'DOMAIN\target' -and $Port -eq 5985 -and -not $UseSSL
        }
        Assert-MockCalled Remove-PSSession -Times 2 -Exactly -Scope It
    }

    It 'rejects unapproved targets before contacting the bridge' {
        Mock Get-Content { '[{"name":"TestPC","host":"testpc.example.test","username":"DOMAIN\\target","approved":false}]' }
        { & $checkScript } | Should Throw
        Assert-MockCalled New-PSSession -Times 0 -Scope It
    }

    It 'rejects insecure bridge authentication before networking' {
        $env:BRIDGE_WINRM_TRANSPORT = 'http'
        { & $checkScript } | Should Throw
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }

    It 'rejects insecure target authentication before networking' {
        $env:SIDEPC_WINRM_AUTHENTICATION = 'Negotiate'
        { & $checkScript } | Should Throw
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }

    It 'stops when the bridge network is unreachable' {
        Mock Test-NetConnection { $false }
        { & $checkScript } | Should Throw
        Assert-MockCalled New-PSSession -Times 0 -Scope It
    }

    It 'does not contact the target if the bridge identity is wrong' {
        Mock Invoke-Command { 'WRONG-BRIDGE' }
        { & $checkScript } | Should Throw
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
    }

    It 'closes the bridge session if target authentication fails' {
        Mock New-PSSession {
            if ($ComputerName -eq 'testpc.example.test') { throw 'Target authentication failed' }
            [System.Runtime.Serialization.FormatterServices]::GetUninitializedObject(
                [System.Management.Automation.Runspaces.PSSession])
        }
        { & $checkScript } | Should Throw
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
    }

    It 'rejects a mismatched target identity and closes both sessions' {
        Mock Invoke-Command {
            $body = $ScriptBlock.ToString()
            if ($body -match '^\s*\$env:COMPUTERNAME\s*$') { 'INGBTCPIC5DT152' }
            elseif ($body -match 'param\(\$TargetHost,') { & $ScriptBlock @ArgumentList }
            else { [pscustomobject]@{ Elevated = $true; SystemName = 'WrongPC' } }
        }
        { & $checkScript } | Should Throw
        Assert-MockCalled Remove-PSSession -Times 2 -Exactly -Scope It
    }

    It 'rejects a non-elevated target and closes both sessions' {
        Mock Invoke-Command {
            $body = $ScriptBlock.ToString()
            if ($body -match '^\s*\$env:COMPUTERNAME\s*$') { 'INGBTCPIC5DT152' }
            elseif ($body -match 'param\(\$TargetHost,') { & $ScriptBlock @ArgumentList }
            else { [pscustomobject]@{ Elevated = $false; SystemName = 'TestPC' } }
        }
        { & $checkScript } | Should Throw
        Assert-MockCalled Remove-PSSession -Times 2 -Exactly -Scope It
    }
}
