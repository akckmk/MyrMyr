using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;

namespace MyrMyrHost;

static class Paths
{
    public static string InstallDir => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "MyrMyr Host");
    public static string InstalledExe => Path.Combine(InstallDir, "MyrMyrHost.exe");
    /// Settings, password verifier and certificate. Locked to SYSTEM and Administrators at install.
    public static string DataDir => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "MyrMyr Host");
    public static string ConfigFile => Path.Combine(DataDir, "config.json");
    public static string CertFile => Path.Combine(DataDir, "host.pfx");
    public static string LogFile => Path.Combine(DataDir, "host.log");
}

/// Host settings. The password itself is never stored: only a PBKDF2 verifier
/// (the key the Mac also derives), which the host uses to check the Mac's proof.
sealed class HostConfig
{
    public string Name { get; set; } = Environment.MachineName;
    public int Port { get; set; } = 7381;
    public int DiscoveryPort { get; set; } = 7382;
    public string Salt { get; set; } = "";
    public int Iterations { get; set; } = 210_000;
    public string Verifier { get; set; } = "";

    public bool HasPassword => Verifier.Length > 0 && Salt.Length > 0;

    public void SetPassword(string password)
    {
        var salt = RandomNumberGenerator.GetBytes(16);
        Salt = Convert.ToBase64String(salt);
        Verifier = Convert.ToBase64String(DeriveKey(password, salt, Iterations));
    }

    public static byte[] DeriveKey(string password, byte[] salt, int iterations) =>
        Rfc2898DeriveBytes.Pbkdf2(password, salt, iterations, HashAlgorithmName.SHA256, 32);

    public static HostConfig? Load()
    {
        try { return File.Exists(Paths.ConfigFile) ? JsonSerializer.Deserialize<HostConfig>(File.ReadAllText(Paths.ConfigFile)) : null; }
        catch (Exception e) { Log.Write($"Config unreadable: {e.Message}"); return null; }
    }

    public void Save()
    {
        Directory.CreateDirectory(Paths.DataDir);
        File.WriteAllText(Paths.ConfigFile, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
    }
}

/// The host's TLS certificate: self-signed, made once at install, kept in the locked data folder.
static class Certs
{
    public static X509Certificate2 LoadOrCreate()
    {
        if (!File.Exists(Paths.CertFile))
        {
            using var rsa = RSA.Create(2048);
            var request = new CertificateRequest($"CN=MyrMyr Host {Environment.MachineName}", rsa, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
            using var cert = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddYears(30));
            Directory.CreateDirectory(Paths.DataDir);
            File.WriteAllBytes(Paths.CertFile, cert.Export(X509ContentType.Pfx));
        }
        return X509CertificateLoader.LoadPkcs12(File.ReadAllBytes(Paths.CertFile), null,
            X509KeyStorageFlags.MachineKeySet | X509KeyStorageFlags.PersistKeySet);
    }

    public static byte[] Fingerprint(X509Certificate2 cert) => SHA256.HashData(cert.RawData);
}

/// This PC's network identity, for the Mac's Wake-on-LAN and discovery.
static class NetInfo
{
    public sealed record Iface(string Ip, string Broadcast, string Mac, bool Wired);

    public static List<Iface> Interfaces()
    {
        var list = new List<Iface>();
        foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (ni.OperationalStatus != OperationalStatus.Up) continue;
            if (ni.NetworkInterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel) continue;
            var props = ni.GetIPProperties();
            if (props.GatewayAddresses.Count == 0) continue;
            foreach (var ua in props.UnicastAddresses)
            {
                if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                var ip = ua.Address.GetAddressBytes();
                var mask = ua.IPv4Mask.GetAddressBytes();
                var bc = new byte[4];
                for (var i = 0; i < 4; i++) bc[i] = (byte)(ip[i] | ~mask[i]);
                var mac = string.Join(":", ni.GetPhysicalAddress().GetAddressBytes().Select(b => b.ToString("X2")));
                list.Add(new Iface(ua.Address.ToString(), new IPAddress(bc).ToString(), mac,
                    ni.NetworkInterfaceType is NetworkInterfaceType.Ethernet or NetworkInterfaceType.GigabitEthernet));
            }
        }
        // Wired first: that's the one Wake-on-LAN works through.
        return list.OrderByDescending(i => i.Wired).ToList();
    }
}

static class Log
{
    private static readonly object Gate = new();

    public static void Write(string message)
    {
        try
        {
            lock (Gate)
            {
                Directory.CreateDirectory(Paths.DataDir);
                var info = new FileInfo(Paths.LogFile);
                if (info.Exists && info.Length > 1_000_000) File.Move(Paths.LogFile, Paths.LogFile + ".old", true);
                File.AppendAllText(Paths.LogFile, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} [{Environment.ProcessId}] {message}{Environment.NewLine}");
            }
        }
        catch { /* logging must never break the host */ }
    }
}
