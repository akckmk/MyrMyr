using System.Diagnostics;
using System.Net.NetworkInformation;
using System.Security.AccessControl;
using System.Security.Principal;
using System.ServiceProcess;

namespace MyrMyrHost;

/// Installs MyrMyr Host as a Windows service and prepares the PC to be a remote-controlled server.
static class Installer
{
    private const string TcpRule = "MyrMyr Host (TCP 7381)";
    private const string UdpRule = "MyrMyr Host discovery (UDP 7382)";

    public static bool ServiceExists() => ServiceController.GetServices().Any(s => s.ServiceName == HostService.Name);
    public static bool IsInstalled => File.Exists(Paths.InstalledExe) && ServiceExists();

    public static string ServiceStatus()
    {
        try { using var sc = new ServiceController(HostService.Name); return sc.Status.ToString(); }
        catch { return "Not installed"; }
    }

    public static void Install(HostConfig config, bool neverSleep, bool noFastStartup, Action<string> progress)
    {
        progress("Stopping any running copy…");
        StopService();
        KillOtherCopies();

        progress("Copying MyrMyr Host to Program Files…");
        Directory.CreateDirectory(Paths.InstallDir);
        var self = Environment.ProcessPath!;
        if (!string.Equals(Path.GetFullPath(self), Path.GetFullPath(Paths.InstalledExe), StringComparison.OrdinalIgnoreCase))
            File.Copy(self, Paths.InstalledExe, true);

        progress("Saving settings (only SYSTEM and administrators can read them)…");
        SecureDataDir();
        config.Save();
        Certs.LoadOrCreate();

        progress("Installing the Windows service…");
        var binPath = "binPath= \"\\\"" + Paths.InstalledExe + "\\\" --service\"";
        if (ServiceExists()) Run("sc.exe", $"config {HostService.Name} {binPath} start= auto");
        else Run("sc.exe", $"create {HostService.Name} {binPath} start= auto DisplayName= \"MyrMyr Host\"");
        Run("sc.exe", $"description {HostService.Name} \"Lets MyrMyr on your Mac see and control this PC.\"");
        Run("sc.exe", $"failure {HostService.Name} reset= 86400 actions= restart/5000/restart/5000/restart/30000");

        progress("Opening the firewall for your home network…");
        foreach (var rule in new[] { TcpRule, UdpRule })
            Run("netsh", $"advfirewall firewall delete rule name=\"{rule}\"");
        Run("netsh", $"advfirewall firewall add rule name=\"{TcpRule}\" dir=in action=allow protocol=TCP localport={config.Port} program=\"{Paths.InstalledExe}\" profile=private,domain");
        Run("netsh", $"advfirewall firewall add rule name=\"{UdpRule}\" dir=in action=allow protocol=UDP localport={config.DiscoveryPort} program=\"{Paths.InstalledExe}\" profile=private,domain");

        progress("Setting up power and Wake-on-LAN…");
        if (neverSleep)
        {
            Run("powercfg", "/change standby-timeout-ac 0");
            Run("powercfg", "/change hibernate-timeout-ac 0");
        }
        if (noFastStartup)
            Run("reg", @"add ""HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Power"" /v HiberbootEnabled /t REG_DWORD /d 0 /f");
        EnableWakeOnWiredAdapters();

        // Allows the service's agent to send Ctrl+Alt+Del (1 = services may generate it).
        Run("reg", @"add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System /v SoftwareSASGeneration /t REG_DWORD /d 1 /f");

        progress("Starting MyrMyr Host…");
        Run("sc.exe", $"start {HostService.Name}");
        Log.Write("Installed");
    }

    public static void Uninstall(Action<string> progress)
    {
        progress("Stopping MyrMyr Host…");
        StopService();
        KillOtherCopies();
        progress("Removing the service and firewall rules…");
        Run("sc.exe", $"delete {HostService.Name}");
        foreach (var rule in new[] { TcpRule, UdpRule })
            Run("netsh", $"advfirewall firewall delete rule name=\"{rule}\"");
        Log.Write("Uninstalled");
    }

    /// "Private", "Public" or "DomainAuthenticated" for each connected network.
    public static string NetworkCategories() =>
        Run("powershell", "-NoProfile -Command \"(Get-NetConnectionProfile | ForEach-Object { $_.Name + ': ' + $_.NetworkCategory }) -join '; '\"").Trim();

    private static void StopService()
    {
        if (!ServiceExists()) return;
        try
        {
            using var sc = new ServiceController(HostService.Name);
            if (sc.Status != ServiceControllerStatus.Stopped)
            {
                sc.Stop();
                sc.WaitForStatus(ServiceControllerStatus.Stopped, TimeSpan.FromSeconds(20));
            }
        }
        catch (Exception e) { Log.Write($"Stopping the service: {e.Message}"); }
    }

    private static void KillOtherCopies()
    {
        foreach (var p in Process.GetProcessesByName("MyrMyrHost"))
            if (p.Id != Environment.ProcessId) try { p.Kill(); } catch { }
    }

    private static void SecureDataDir()
    {
        var dir = new DirectoryInfo(Paths.DataDir);
        dir.Create();
        var security = new DirectorySecurity();
        security.SetAccessRuleProtection(true, false); // don't inherit "Users can read" from ProgramData
        const InheritanceFlags inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
        foreach (var sid in new[] { WellKnownSidType.LocalSystemSid, WellKnownSidType.BuiltinAdministratorsSid })
            security.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(sid, null), FileSystemRights.FullControl,
                inherit, PropagationFlags.None, AccessControlType.Allow));
        dir.SetAccessControl(security);
    }

    /// Lets wired network adapters wake the PC ("Allow this device to wake the computer").
    private static void EnableWakeOnWiredAdapters()
    {
        var wired = NetworkInterface.GetAllNetworkInterfaces()
            .Where(n => n.NetworkInterfaceType is NetworkInterfaceType.Ethernet or NetworkInterfaceType.GigabitEthernet)
            .Select(n => n.Description).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var devices = Run("powercfg", "/devicequery wake_programmable")
            .Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        foreach (var device in devices.Where(wired.Contains))
            Run("powercfg", $"/deviceenablewake \"{device}\"");
    }

    public static string Run(string file, string args)
    {
        try
        {
            var psi = new ProcessStartInfo(file, args)
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
            };
            using var p = Process.Start(psi)!;
            var output = p.StandardOutput.ReadToEnd() + p.StandardError.ReadToEnd();
            p.WaitForExit(60_000);
            if (p.ExitCode != 0) Log.Write($"{file} {args} -> exit {p.ExitCode}: {output.Trim()}");
            return output;
        }
        catch (Exception e)
        {
            Log.Write($"{file} {args} failed: {e.Message}");
            return "";
        }
    }
}
