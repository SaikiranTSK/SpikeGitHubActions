function Get-SidePcDiagnosticCommands {
    return {
        function Capture-Command([scriptblock] $command) {
            try {
                $ErrorActionPreference = 'Stop'
                $output = @(& $command)
                return [pscustomobject]@{ success = $true; output = $output; error = $null }
            } catch {
                return [pscustomobject]@{ success = $false; output = @(); error = $_.Exception.Message }
            }
        }

        function Capture-Native([string] $name, [scriptblock] $command) {
            try {
                # Windows PowerShell may wrap native stderr in an error record.
                $ErrorActionPreference = 'Continue'
                $output = @(& $command 2>&1 | ForEach-Object { $_.ToString() })
                $exitCode = $LASTEXITCODE
                if ($exitCode -ne 0) {
                    return [pscustomobject]@{
                        success = $false; output = $output; error = "$name exited with code $exitCode"
                    }
                }
                return [pscustomobject]@{ success = $true; output = $output; error = $null }
            } catch {
                return [pscustomobject]@{ success = $false; output = @(); error = $_.Exception.Message }
            }
        }

        $identity = Capture-Native 'hostname' { hostname }
        $interfaces = Capture-Command {
            Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
                Select-Object InterfaceAlias, IPAddress
        }
        $winrmListeners = Capture-Native 'winrm' { winrm enumerate winrm/config/listener }
        $winrmAuth = Capture-Native 'winrm' { winrm get winrm/config/service/auth }
        $winrmService = Capture-Native 'winrm' { winrm get winrm/config/service }
        $listeningProcesses = Capture-Command {
            Get-NetTCPConnection -State Listen -ErrorAction Stop |
                Where-Object { $_.LocalPort -in 5985, 5986, 22 } |
                Select-Object LocalAddress, LocalPort, OwningProcess
        }
        [pscustomobject]@{
            hostname = $identity
            ipv4_interfaces = $interfaces
            winrm_listeners = $winrmListeners
            winrm_auth = $winrmAuth
            winrm_service = $winrmService
            listening_processes = $listeningProcesses
        }
    }
}
