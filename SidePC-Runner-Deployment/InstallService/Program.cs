using System.Diagnostics;
using Microsoft.Extensions.Logging.EventLog;

if (!OperatingSystem.IsWindows())
    throw new PlatformNotSupportedException("This service requires Windows.");

var builder = Host.CreateApplicationBuilder(args);
builder.Services.AddWindowsService(options => options.ServiceName = "SidePcInstallService");
builder.Logging.AddEventLog(options => options.SourceName = "SidePcInstallService");
builder.Logging.AddFilter<EventLogLoggerProvider>(null, LogLevel.Information);
builder.Services.AddHostedService<InstallWorker>();
await builder.Build().RunAsync();

sealed class InstallWorker(ILogger<InstallWorker> logger, IHostApplicationLifetime lifetime) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var executable = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),
            @"WindowsPowerShell\v1.0\powershell.exe");
        var start = new ProcessStartInfo(executable)
        {
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true
        };
        start.ArgumentList.Add("-NoProfile");
        start.ArgumentList.Add("-NonInteractive");
        start.ArgumentList.Add("-File");
        start.ArgumentList.Add(@"C:\ProgramData\SidePcInstallService\SidePC-Runner-Deployment\install-service.ps1");
        start.ArgumentList.Add("-RunService");

        try
        {
            using var process = Process.Start(start) ?? throw new InvalidOperationException("Worker did not start.");
            var stdout = process.StandardOutput.ReadToEndAsync();
            var stderr = process.StandardError.ReadToEndAsync();
            try
            {
                await process.WaitForExitAsync(stoppingToken);
            }
            catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested)
            {
                if (!process.HasExited) process.Kill(entireProcessTree: true);
                throw;
            }
            await Task.WhenAll(stdout, stderr);
            logger.LogError("Install worker exited unexpectedly with code {ExitCode}.", process.ExitCode);
        }
        catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested)
        {
            logger.LogInformation("Install service stopped.");
        }
        catch (Exception ex)
        {
            logger.LogError("Install worker failed to start: {ErrorType}.", ex.GetType().Name);
        }
        finally
        {
            lifetime.StopApplication();
        }
    }
}
