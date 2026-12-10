using System.ServiceProcess;

namespace MyrMyrHost;

/// One exe, three roles:
///   (no arguments)  setup window — install, change password, uninstall
///   --service       the Windows service (started by Windows at boot)
///   --agent         the per-session agent (started by the service)
static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        if (args.Contains("--service"))
        {
            ServiceBase.Run(new HostService());
            return 0;
        }
        if (args.Contains("--agent"))
        {
            try { return Agent.Run(); }
            catch (Exception e) { Log.Write($"Agent crashed: {e}"); return 3; }
        }

        ApplicationConfiguration.Initialize();
        Application.Run(new SetupForm());
        return 0;
    }
}
