using System.Drawing;
using System.ServiceProcess;

namespace MyrMyrHost;

/// The window you see when you run MyrMyrHost.exe: install, change the password, see the
/// addresses the Mac needs, or uninstall. Built in code to keep the project dependency-free.
sealed class SetupForm : Form
{
    private readonly TextBox _name = new() { Width = 300 };
    private readonly TextBox _password = new() { Width = 300, UseSystemPasswordChar = true };
    private readonly TextBox _confirm = new() { Width = 300, UseSystemPasswordChar = true };
    private readonly CheckBox _neverSleep = new() { Text = "Never sleep when plugged in (recommended for a server)", AutoSize = true, Checked = true };
    private readonly CheckBox _noFastStartup = new() { Text = "Turn off Fast Startup (lets the Mac wake the PC from shut down)", AutoSize = true, Checked = true };
    private readonly Button _install = new() { AutoSize = true };
    private readonly Button _changePassword = new() { Text = "Change password only", AutoSize = true };
    private readonly Button _uninstall = new() { Text = "Uninstall", AutoSize = true };
    private readonly Label _status = new() { AutoSize = true, MaximumSize = new Size(520, 0) };
    private readonly TextBox _info = new() { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Width = 520, Height = 170, Font = new Font(FontFamily.GenericMonospace, 9) };

    public SetupForm()
    {
        Text = "MyrMyr Host";
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        Padding = new Padding(16);
        Font = new Font("Segoe UI", 10);

        var layout = new TableLayoutPanel { ColumnCount = 2, AutoSize = true, Dock = DockStyle.Fill };
        void Row(string label, Control control)
        {
            layout.Controls.Add(new Label { Text = label, AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, 8, 12, 0) });
            layout.Controls.Add(control);
        }
        void Full(Control control)
        {
            layout.Controls.Add(control);
            layout.SetColumnSpan(control, 2);
        }

        Full(new Label { Text = "MyrMyr Host", Font = new Font("Segoe UI", 16, FontStyle.Bold), AutoSize = true });
        Full(new Label
        {
            Text = "Lets MyrMyr on your Mac see and control this PC, on your home network or over your VPN. " +
                   "Pick a strong access password: any Mac that knows it can connect.",
            AutoSize = true, MaximumSize = new Size(520, 0), Margin = new Padding(0, 4, 0, 12),
        });
        Row("PC name", _name);
        Row("Access password", _password);
        Row("Confirm password", _confirm);
        Full(_neverSleep);
        Full(_noFastStartup);
        var buttons = new FlowLayoutPanel { AutoSize = true, Margin = new Padding(0, 12, 0, 8) };
        buttons.Controls.AddRange([_install, _changePassword, _uninstall]);
        Full(buttons);
        Full(_status);
        Full(_info);
        Controls.Add(layout);

        _install.Click += async (_, _) => await InstallClicked();
        _changePassword.Click += (_, _) => ChangePasswordClicked();
        _uninstall.Click += async (_, _) => await UninstallClicked();

        var existing = HostConfig.Load();
        _name.Text = existing?.Name ?? Environment.MachineName;
        Refresh(null);
    }

    private void Refresh(string? message)
    {
        var installed = Installer.IsInstalled;
        _install.Text = installed ? "Update and restart" : "Install";
        _changePassword.Visible = installed;
        _uninstall.Visible = installed;
        _status.Text = message ?? (installed ? $"Installed. Service: {Installer.ServiceStatus()}." : "Not installed yet.");

        var lines = new List<string>();
        foreach (var n in NetInfo.Interfaces())
            lines.Add($"{(n.Wired ? "Wired" : "Wireless")}: address {n.Ip}   MAC {n.Mac}");
        lines.Add("");
        lines.Add("On the Mac: MyrMyr → Windows PCs. On your home network this PC shows up by itself;");
        lines.Add("over the VPN, add it by the address above. Port 7381.");
        lines.Add("");
        lines.Add("To wake this PC from the Mac, Wake-on-LAN must also be on in the BIOS/UEFI");
        lines.Add("(often called \"Wake on LAN\", \"Power On By PCI-E\" or \"Resume by LAN\").");
        var categories = Installer.NetworkCategories();
        if (categories.Contains("Public", StringComparison.OrdinalIgnoreCase))
        {
            lines.Add("");
            lines.Add($"WARNING: a network is set to Public ({categories}). The firewall only");
            lines.Add("allows MyrMyr on Private networks: Settings → Network & internet → Ethernet →");
            lines.Add("Network profile type → Private.");
        }
        _info.Text = string.Join(Environment.NewLine, lines);
    }

    private bool PasswordOk(bool required)
    {
        if (!required && _password.Text.Length == 0) return true;
        if (_password.Text.Length < 8) { Fail("Use at least 8 characters for the password."); return false; }
        if (_password.Text != _confirm.Text) { Fail("The two passwords don't match."); return false; }
        return true;
    }

    private void Fail(string message) => MessageBox.Show(this, message, "MyrMyr Host", MessageBoxButtons.OK, MessageBoxIcon.Warning);

    private async Task InstallClicked()
    {
        var existing = HostConfig.Load();
        var needsPassword = existing is null || !existing.HasPassword;
        if (!PasswordOk(needsPassword)) return;

        var config = existing ?? new HostConfig();
        config.Name = string.IsNullOrWhiteSpace(_name.Text) ? Environment.MachineName : _name.Text.Trim();
        if (_password.Text.Length > 0) config.SetPassword(_password.Text);

        var neverSleep = _neverSleep.Checked;
        var noFast = _noFastStartup.Checked;
        Enabled = false;
        try
        {
            await Task.Run(() => Installer.Install(config, neverSleep, noFast, s => Invoke(() => _status.Text = s)));
            _password.Clear();
            _confirm.Clear();
            Refresh("Installed and running. Your Mac can connect now.");
        }
        catch (Exception e) { Fail($"Installing failed: {e.Message}"); Refresh(null); }
        finally { Enabled = true; }
    }

    private void ChangePasswordClicked()
    {
        if (!PasswordOk(true)) return;
        var config = HostConfig.Load() ?? new HostConfig();
        config.SetPassword(_password.Text);
        config.Save();
        _password.Clear();
        _confirm.Clear();
        Refresh("Password changed. Macs need the new password next time they connect.");
    }

    private async Task UninstallClicked()
    {
        if (MessageBox.Show(this, "Remove MyrMyr Host from this PC? Macs won't be able to connect any more.",
                "MyrMyr Host", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) return;
        Enabled = false;
        try
        {
            await Task.Run(() => Installer.Uninstall(s => Invoke(() => _status.Text = s)));
            Refresh($"Uninstalled. The program and its settings are still in {Paths.InstallDir} and {Paths.DataDir}; delete them if you like.");
        }
        finally { Enabled = true; }
    }
}
