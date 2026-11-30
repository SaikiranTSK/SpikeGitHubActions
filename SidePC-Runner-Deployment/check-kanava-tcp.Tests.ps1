. (Join-Path $PSScriptRoot 'check-kanava-tcp.ps1')

Describe 'Kanava TCP survey safeguards' {
    BeforeEach {
        $inventory = @(
            '{"name":"TestPC","host":"testpc.example.test","approved":false,"kanavaTcpCheck":{"hostname":"testpc.example.test","addresses":["10.1.2.3","10.1.2.4"],"ports":[5985,22]}}' | ConvertFrom-Json
            '{"name":"OtherPC","host":"other.example.test","approved":true}' | ConvertFrom-Json
        )
        Mock Resolve-DnsName {
            [pscustomobject]@{ Type = 'A'; IPAddress = '10.1.2.3' }
            [pscustomobject]@{ Type = 'A'; IPAddress = '10.1.2.4' }
            [pscustomobject]@{ Type = 'A'; IPAddress = '10.1.2.5' }
        }
        Mock Test-SurveyPort { 'reachable' }
    }

    It 'checks each authorized DNS address and port and reports unauthorized skips' {
        $results = @(Invoke-KanavaSurvey $inventory 'ALL')
        @($results | Where-Object status -eq 'reachable').Count | Should Be 4
        @($results | Where-Object status -eq 'skipped_not_authorized').Count | Should Be 3
        @($results | Where-Object status -eq 'skipped_port_not_authorized').Count | Should Be 1
        @($results | Where-Object status -eq 'skipped_address_not_authorized').Count | Should Be 1
        Assert-MockCalled Test-SurveyPort -Times 4 -Exactly -Scope It
        Assert-MockCalled Test-SurveyPort -Times 0 -Scope It -ParameterFilter { $Address -eq '10.1.2.5' -or $Port -eq 5986 }
    }

    It 'does not treat install approval as survey authorization' {
        $results = @(Invoke-KanavaSurvey $inventory 'OtherPC')
        $results[0].status | Should Be 'skipped_not_authorized'
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
        Assert-MockCalled Test-SurveyPort -Times 0 -Scope It
    }

    It 'does not test authorized addresses absent from DNS' {
        Mock Resolve-DnsName { [pscustomobject]@{ Type = 'A'; IPAddress = '10.1.2.3' } }
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        @($results | Where-Object status -eq 'address_not_in_dns').Count | Should Be 2
        Assert-MockCalled Test-SurveyPort -Times 2 -Exactly -Scope It
        Assert-MockCalled Test-SurveyPort -Times 0 -Scope It -ParameterFilter { $Address -eq '10.1.2.4' }
    }

    It 'reports DNS failures separately for each authorized endpoint' {
        Mock Resolve-DnsName { throw 'DNS failed' }
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        @($results | Where-Object status -eq 'dns_error').Count | Should Be 4
        Assert-MockCalled Test-SurveyPort -Times 0 -Scope It
    }

    It 'rejects malformed or out-of-scope authorization without DNS or TCP' {
        $inventory[0].kanavaTcpCheck.addresses = @('127.0.0.1')
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        $results[0].status | Should Be 'invalid_authorization'
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
        Assert-MockCalled Test-SurveyPort -Times 0 -Scope It
    }

    It 'checks a separately authorized non-RFC1918 address only when DNS matches' {
        $inventory[0].kanavaTcpCheck.addresses = @('130.143.245.7')
        Mock Resolve-DnsName { [pscustomobject]@{ Type = 'A'; IPAddress = '130.143.245.7' } }
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        @($results | Where-Object status -eq 'reachable').Count | Should Be 2
        Assert-MockCalled Test-SurveyPort -Times 2 -Exactly -Scope It -ParameterFilter { $Address -eq '130.143.245.7' }
        Mock Resolve-DnsName { [pscustomobject]@{ Type = 'A'; IPAddress = '130.143.245.8' } }
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        @($results | Where-Object status -eq 'address_not_in_dns').Count | Should Be 2
        Assert-MockCalled Test-SurveyPort -Times 0 -Scope It -ParameterFilter { $Address -eq '130.143.245.8' }
    }

    It 'rejects special-purpose, multicast, and non-canonical addresses' {
        foreach ($address in @('0.1.2.3', '100.64.0.1', '127.0.0.1', '169.254.1.2', '192.0.0.9', '192.0.2.1',
            '192.31.196.1', '192.52.193.1', '192.88.99.2', '192.175.48.1', '198.18.0.1',
            '198.51.100.1', '203.0.113.1', '224.0.0.1', '240.0.0.1', '255.255.255.255', '010.1.2.3')) {
            $inventory[0].kanavaTcpCheck.addresses = @($address)
            @(Invoke-KanavaSurvey $inventory 'TestPC')[0].status | Should Be 'invalid_authorization'
        }
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
        Assert-MockCalled Test-SurveyPort -Times 0 -Scope It
    }

    It 'continues to permit RFC1918 addresses' {
        foreach ($address in @('10.1.2.3', '172.16.0.1', '172.31.255.254', '192.168.1.2')) {
            Test-SurveyIPv4 $address | Should Be $true
        }
    }

    It 'checks all DNS answers only for explicitly configured DNS mode' {
        $inventory[0].kanavaTcpCheck = '{"hostname":"testpc.example.test","addressMode":"dns","ports":[5985,5986,22]}' | ConvertFrom-Json
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        @($results | Where-Object status -eq 'reachable').Count | Should Be 9
        Assert-MockCalled Test-SurveyPort -Times 9 -Exactly -Scope It
    }

    It 'rejects all DNS answers if any is special-purpose or the answer set is too large' {
        $inventory[0].kanavaTcpCheck = '{"hostname":"testpc.example.test","addressMode":"dns","ports":[22]}' | ConvertFrom-Json
        Mock Resolve-DnsName {
            [pscustomobject]@{ Type = 'A'; IPAddress = '10.1.2.3' }
            [pscustomobject]@{ Type = 'A'; IPAddress = '127.0.0.1' }
        }
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        @($results | Where-Object status -eq 'dns_answers_rejected').Count | Should Be 2
        Mock Resolve-DnsName { 1..9 | ForEach-Object { [pscustomobject]@{ Type = 'A'; IPAddress = "10.1.2.$_" } } }
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        @($results | Where-Object status -eq 'dns_answers_rejected').Count | Should Be 9
        Assert-MockCalled Test-SurveyPort -Times 0 -Scope It
    }

    It 'reports empty answers and DNS errors in DNS mode without probing' {
        $inventory[0].kanavaTcpCheck = '{"hostname":"testpc.example.test","addressMode":"dns","ports":[22]}' | ConvertFrom-Json
        Mock Resolve-DnsName { }
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        @($results | Where-Object status -eq 'dns_answers_rejected').Count | Should Be 1
        Mock Resolve-DnsName { throw 'DNS failed' }
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        @($results | Where-Object status -eq 'dns_error').Count | Should Be 1
        Assert-MockCalled Test-SurveyPort -Times 0 -Scope It
    }

    It 'rejects ambiguous DNS and exact-IP configuration' {
        $inventory[0].kanavaTcpCheck | Add-Member -NotePropertyName addressMode -NotePropertyValue dns
        @(Invoke-KanavaSurvey $inventory 'TestPC')[0].status | Should Be 'invalid_authorization'
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }

    It 'reports unconfigured entries with the mapping skip reason' {
        $inventory[1] | Add-Member -NotePropertyName kanavaTcpSkipReason -NotePropertyValue 'Conflicting dashboard hostname'
        $results = @(Invoke-KanavaSurvey $inventory 'OtherPC')
        $results.Count | Should Be 3
        $results[0].reason | Should Be 'Conflicting dashboard hostname'
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }

    It 'rejects a hostname that differs from the authorized hostname' {
        $inventory[0].host = 'other.example.test'
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        $results[0].status | Should Be 'invalid_authorization'
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }

    It 'rejects a port outside the requested fixed set' {
        $inventory[0].kanavaTcpCheck.ports = @(443)
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        $results[0].status | Should Be 'invalid_authorization'
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }

    It 'rejects unknown and duplicate target names' {
        { Invoke-KanavaSurvey $inventory 'Unknown' } | Should Throw
        { Invoke-KanavaSurvey @($inventory[0], $inventory[0]) 'TestPC' } | Should Throw
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }

    It 'reports failed TCP checks without stopping subsequent checks' {
        Mock Test-SurveyPort { if ($Port -eq 22) { 'timeout' } else { 'unreachable' } }
        $results = @(Invoke-KanavaSurvey $inventory 'TestPC')
        @($results | Where-Object status -eq 'timeout').Count | Should Be 2
        @($results | Where-Object status -eq 'unreachable').Count | Should Be 2
        Assert-MockCalled Test-SurveyPort -Times 4 -Exactly -Scope It
    }

    It 'writes a report and fails explicitly when no target is authorized' {
        $inventoryFile = Join-Path $TestDrive 'inventory.json'
        $reportFile = Join-Path $TestDrive 'report.json'
        '[{"name":"OtherPC","host":"other.example.test","approved":true}]' | Set-Content -LiteralPath $inventoryFile
        $env:RUNNER_NAME = 'Kanava_BLR'
        $env:COMPUTERNAME = 'test-runner'
        { & (Join-Path $PSScriptRoot 'check-kanava-tcp.ps1') -InventoryPath $inventoryFile -ReportPath $reportFile -Target 'ALL' } | Should Throw
        $report = Get-Content -LiteralPath $reportFile -Raw | ConvertFrom-Json
        $report.source_runner | Should Be 'Kanava_BLR'
        @($report.results).Count | Should Be 3
        @($report.results | Where-Object status -eq 'skipped_not_authorized').Count | Should Be 3
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }
}
