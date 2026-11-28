using Microsoft.UI.Xaml;
using Microsoft.Win32;
using SendWave.Core;

namespace SendWave.App;

public partial class App : Application
{
    private Window? _window;
    public static PortalMeshService Mesh { get; } = new();
    public static MdnsDiscoveryService Mdns { get; } = new();

    public App()
    {
        InitializeComponent();
    }

    protected override async void OnLaunched(LaunchActivatedEventArgs args)
    {
        _window = new MainWindow();
        _window.Activate();

        await Mesh.StartAsync();
        await Mdns.StartAsync(Mesh.Identity.DeviceId, Mesh.Identity.Name, Mesh.ListeningPort, Mesh.TlsFingerprintHex);

        var exePath = Environment.ProcessPath ?? string.Empty;
        if (!string.IsNullOrEmpty(exePath))
        {
            FirewallHelper.EnsureFirewallPromptIfNeeded(exePath, Mesh.ListeningPort);
        }
    }

    public static void SetRunAtStartup(bool enabled)
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run", writable: true);
            if (key == null) return;
            if (enabled)
            {
                var exe = Environment.ProcessPath ?? string.Empty;
                if (!string.IsNullOrEmpty(exe)) key.SetValue("SendWave", $"\"{exe}\" --tray");
            }
            else
            {
                key.DeleteValue("SendWave", throwOnMissingValue: false);
            }
        }
        catch { }
    }
}

