using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendWave.Core;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace SendWave.App;

public sealed partial class MainWindow : Window
{
    private PortalAnimMode _requestedMode = PortalAnimMode.AuroraIsland;

    public MainWindow()
    {
        InitializeComponent();
        IdentityBanner.Text = $"Device: {App.Mesh.Identity.Name} · ID: {App.Mesh.Identity.DeviceId}";

        App.Mdns.PeerDiscovered += (id, name, pf, host, ws, http, fp) =>
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                App.Mesh.Peers[id] = new TrustedPeer(id, name, pf, host, ws, http, fp, string.Empty, Status: PortalPeerStatus.Online);
                RefreshLists();
            });
        };
        App.Mesh.FileReceivedNotification += (sender, file, path) =>
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                StatusFooter.Text = $"Received {file} from {sender} -> {path}";
                RefreshLists();
            });
        };
        RefreshLists();
    }

    private void RefreshLists()
    {
        PeerListView.ItemsSource = App.Mesh.Peers.Values
            .Select(p => $"{p.Name} [{p.Platform}] · {p.Status} ({p.Host}:{p.HttpPort})")
            .ToList();
        HistoryListView.ItemsSource = App.Mesh.Ledger.Events
            .Select(e => $"{e.Direction.ToUpperInvariant()} · {e.FileSummary} ({e.Status})")
            .ToList();
    }

    private void OnModeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (ModeSelector.SelectedItem is ComboBoxItem item && item.Tag is string tag)
        {
            _requestedMode = tag switch
            {
                "liquid_merge" or "liquid_glass_merge" => PortalAnimMode.LiquidGlassMerge,
                _ => PortalAnimMode.AuroraIsland
            };
        }
    }

    private void OnStartupToggled(object sender, RoutedEventArgs e)
    {
        App.SetRunAtStartup(StartupToggle.IsOn);
    }

    private void OnPreviewOverlay(object sender, RoutedEventArgs e)
    {
        var eff = CapabilityPolicy.EffectiveMode(_requestedMode, true, false, false, App.Mesh.BudgetMonitor.AutoDowngradedToBloom);
        StatusFooter.Text = $"Portal animation mode active: {eff}";
    }

    private async void OnPickAndSendFiles(object sender, RoutedEventArgs e)
    {
        var picker = new FileOpenPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        var files = await picker.PickMultipleFilesAsync();
        if (files == null || files.Count == 0) return;

        var targets = App.Mesh.Peers.Keys.ToList();
        if (targets.Count == 0)
        {
            StatusFooter.Text = "No trusted peers discovered yet.";
            return;
        }
        var batch = await App.Mesh.SendFilesFanOutAsync(files.Select(f => f.Path).ToList(), targets);
        StatusFooter.Text = $"Sent {batch.Summary} to {batch.Targets.Count} peer(s).";
        RefreshLists();
    }
}
