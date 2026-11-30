@echo off
setlocal

rem Usage: update.cmd <RemovalToken> <RegistrationToken>
rem Run from an Administrator command prompt.
rem Keep this script and the installer scripts outside C:\actions-runner.

if "%~2"=="" (
    echo Usage: update.cmd ^<RemovalToken^> ^<RegistrationToken^>
    exit /b 1
)

set "INSTALL_DIR=C:\actions-runner"
set "BACKUP_DIR=C:\actions-runner.previous"
set "REPO_URL=https://github.com/philips-internal/STA-jenkinsToGithubActions"

if not exist "%INSTALL_DIR%\config.cmd" (
    echo No configured runner found in "%INSTALL_DIR%".
    exit /b 1
)

if not exist "%INSTALL_DIR%\_work\" (
    echo No _work folder found. Nothing was changed.
    exit /b 1
)

if exist "%BACKUP_DIR%" (
    echo Backup path "%BACKUP_DIR%" already exists. Nothing was changed.
    exit /b 1
)

rem Read and validate the existing runner name, repository, and work folder.
set "RUNNER_NAME="
for /f "usebackq delims=" %%A in (`powershell -NoProfile -Command "$ErrorActionPreference='Stop'; $json=Get-Content -Raw -LiteralPath 'C:\actions-runner\.runner'; $r=ConvertFrom-Json -InputObject $json; if ($r.GitHubUrl.TrimEnd('/') -ne 'https://github.com/philips-internal/STA-jenkinsToGithubActions') { exit 2 }; if ($r.WorkFolder -ne '_work') { exit 3 }; if ($r.AgentName -notmatch '^[A-Za-z0-9._-]+$') { exit 4 }; $r.AgentName"`) do set "RUNNER_NAME=%%A"

if not defined RUNNER_NAME (
    echo Could not validate runner metadata. Nothing was changed.
    echo Confirm this runner is registered to the internal repo and uses _work.
    exit /b 1
)

echo Runner: %RUNNER_NAME%
echo Ensure no jobs are running or queued during this update.
choice /M "Unregister and update this runner"
if errorlevel 2 exit /b 1

pushd "%~dp0"
if errorlevel 1 exit /b 1

call uninstall.cmd "%~1"
if errorlevel 1 (
    echo Uninstall failed. The old folder was not moved.
    popd
    exit /b 1
)

move "%INSTALL_DIR%" "%BACKUP_DIR%" >nul
if errorlevel 1 (
    echo Could not move the old folder. The runner is unregistered.
    popd
    exit /b 1
)

call install.cmd "%RUNNER_NAME%" "%~2"
if errorlevel 1 (
    echo Installation failed. The old folder remains at "%BACKUP_DIR%".
    popd
    exit /b 1
)

rem The installer starts the service. Stop it before restoring _work.
set "SERVICE_NAME="
for /f "usebackq delims=" %%S in ("%INSTALL_DIR%\.service") do set "SERVICE_NAME=%%S"

if not defined SERVICE_NAME (
    echo Could not read the new runner service name.
    echo Old folder remains at "%BACKUP_DIR%".
    popd
    exit /b 1
)

powershell -NoProfile -Command "$ErrorActionPreference='Stop'; $s=Get-Service -Name $env:SERVICE_NAME -ErrorAction Stop; Stop-Service -InputObject $s -ErrorAction Stop; $s.WaitForStatus('Stopped',[TimeSpan]::FromSeconds(60))"
if errorlevel 1 (
    echo Could not stop the new runner service.
    echo Old folder remains at "%BACKUP_DIR%".
    popd
    exit /b 1
)

rem Remove only the empty _work folder created by the new installation.
if exist "%INSTALL_DIR%\_work\" (
    rmdir "%INSTALL_DIR%\_work"
    if errorlevel 1 (
        echo New _work is not empty or could not be removed.
        echo Runner remains stopped. Old folder remains at "%BACKUP_DIR%".
        popd
        exit /b 1
    )
)

move "%BACKUP_DIR%\_work" "%INSTALL_DIR%\" >nul
if errorlevel 1 (
    echo Could not move _work. Runner remains stopped.
    echo Inspect "%BACKUP_DIR%" and "%INSTALL_DIR%" before retrying.
    popd
    exit /b 1
)

powershell -NoProfile -Command "$ErrorActionPreference='Stop'; $s=Get-Service -Name $env:SERVICE_NAME -ErrorAction Stop; Start-Service -InputObject $s -ErrorAction Stop; $s.WaitForStatus('Running',[TimeSpan]::FromSeconds(60))"
if errorlevel 1 (
    echo Could not start the new runner service.
    echo Restored _work is at "%INSTALL_DIR%\_work".
    echo Old runner files remain at "%BACKUP_DIR%".
    popd
    exit /b 1
)

rem Remove old runner files only after _work has been restored and service started.
rmdir /s /q "%BACKUP_DIR%"
if exist "%BACKUP_DIR%" (
    echo Runner started, but old folder could not be fully removed.
    popd
    exit /b 1
)

popd
echo Update complete. Verify the runner is Idle and run a test workflow.
exit /b 0
