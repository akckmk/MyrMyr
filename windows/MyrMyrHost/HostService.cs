using System.Diagnostics;
using System.ServiceProcess;
using static MyrMyrHost.Native;

namespace MyrMyrHost;

/// Windows service (runs as SYSTEM from boot). Services live in session 0 and can't see the
/// screen, so this keeps one agent running in the console session — the one shown on the
/// monitor, including the login screen — and restarts it if it exits or the session changes.
sealed class HostService : ServiceBase
{
    public const string Name = "MyrMyrHost";
    private readonly AutoResetEvent _wake = new(false);
    private volatile bool _stopping;
    private Thread? _thread;
    private Process? _agent;
    private uint _agentSession = NO_SESSION;

    public HostService()
    {
        ServiceName = Name;
        CanHandleSessionChangeEvent = true;
        CanShutdown = true;
    }

    protected override void OnStart(string[] args)
    {
        Log.Write("Service starting");
        _thread = new Thread(Supervise) { IsBackground = true, Name = "supervisor" };
        _thread.Start();
    }

    protected override void OnStop() => Shutdown();
    protected override void OnShutdown() => Shutdown();
    protected override void OnSessionChange(SessionChangeDescription change) => _wake.Set();

    private void Shutdown()
    {
        _stopping = true;
        _wake.Set();
        KillAgent();
        Log.Write("Service stopped");
    }

    private void Supervise()
    {
        while (!_stopping)
        {
            try
            {
                var session = WTSGetActiveConsoleSessionId();
                if (session != NO_SESSION && (_agent is null || _agent.HasExited || session != _agentSession))
                {
                    KillAgent();
                    _agent = LaunchAgent(session);
                    _agentSession = session;
                }
            }
            catch (Exception e) { Log.Write($"Supervisor: {e.Message}"); }
            _wake.WaitOne(TimeSpan.FromSeconds(3));
        }
    }

    private void KillAgent()
    {
        try { if (_agent is { HasExited: false }) _agent.Kill(); } catch { }
        _agent = null;
    }

    /// Starts `MyrMyrHost.exe --agent` as SYSTEM inside the given session.
    private static Process? LaunchAgent(uint session)
    {
        var exe = Environment.ProcessPath!;
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ALL_ACCESS, out var token)) return null;
        try
        {
            if (!DuplicateTokenEx(token, MAXIMUM_ALLOWED, IntPtr.Zero, SecurityImpersonation, TokenPrimary, out var dup)) return null;
            try
            {
                if (!SetTokenInformation(dup, TokenSessionId, ref session, sizeof(uint)))
                {
                    Log.Write($"SetTokenInformation failed ({System.Runtime.InteropServices.Marshal.GetLastWin32Error()})");
                    return null;
                }
                var si = new STARTUPINFO { cb = System.Runtime.InteropServices.Marshal.SizeOf<STARTUPINFO>(), lpDesktop = @"winsta0\default" };
                if (!CreateProcessAsUser(dup, null, $"\"{exe}\" --agent", IntPtr.Zero, IntPtr.Zero, false,
                        CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT, IntPtr.Zero, Path.GetDirectoryName(exe), ref si, out var pi))
                {
                    Log.Write($"Starting the agent failed ({System.Runtime.InteropServices.Marshal.GetLastWin32Error()})");
                    return null;
                }
                CloseHandle(pi.hThread);
                CloseHandle(pi.hProcess);
                Log.Write($"Agent {pi.dwProcessId} started in session {session}");
                return Process.GetProcessById(pi.dwProcessId);
            }
            finally { CloseHandle(dup); }
        }
        finally { CloseHandle(token); }
    }
}
