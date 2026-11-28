using System.Net;
using System.Net.Sockets;
using System.Text;
using Windows.Networking.ServiceDiscovery.Dnssd;
using Windows.Networking.Sockets;

namespace SendWave.App;

/// <summary>
/// Advertises and browses `_edgeportal._tcp` via Windows native DNS-SD API (Windows 10/11),
/// exposing TXT metadata (`id`, `name`, `pf=windows`, `ws`, `httpPort`, `fp`, `v=2`).
/// </summary>
public sealed class MdnsDiscoveryService : IDisposable
{
    private DnssdServiceInstance? _advertiser;
    private DnssdServiceWatcher? _watcher;
    private StreamSocketListener? _dummySocket;

    public event Action<string, string, string, string, int, int, string>? PeerDiscovered;

    public async Task StartAsync(string deviceId, string deviceName, int port, string fpHex)
    {
        try
        {
            _dummySocket = new StreamSocketListener();
            await _dummySocket.BindServiceNameAsync(port.ToString());

            _advertiser = new DnssdServiceInstance(
                $"SendWave-{deviceName.Replace(".", "")}._edgeportal._tcp.local.",
                null,
                (ushort)port
            );
            _advertiser.TextAttributes["id"] = deviceId;
            _advertiser.TextAttributes["name"] = deviceName;
            _advertiser.TextAttributes["pf"] = "windows";
            _advertiser.TextAttributes["ws"] = port.ToString();
            _advertiser.TextAttributes["httpPort"] = port.ToString();
            _advertiser.TextAttributes["fp"] = fpHex;
            _advertiser.TextAttributes["v"] = "2";
            await _advertiser.RegisterStreamSocketListenerAsync(_dummySocket);

            _watcher = _advertiser.CreateWatcher();
            _watcher.Added += (_, args) =>
            {
                try
                {
                    var attrs = args.TextAttributes;
                    if (!attrs.TryGetValue("id", out var pid) || pid == deviceId) return;
                    var host = args.HostName?.CanonicalName ?? string.Empty;
                    var pName = attrs.TryGetValue("name", out var n) ? n : "Peer";
                    var pf = attrs.TryGetValue("pf", out var p) ? p : "mac";
                    int ws = attrs.TryGetValue("ws", out var w) && int.TryParse(w, out var wp) ? wp : args.Port;
                    int http = attrs.TryGetValue("httpPort", out var h) && int.TryParse(h, out var hp) ? hp : ws;
                    var fp = attrs.TryGetValue("fp", out var f) ? f.ToLowerInvariant() : string.Empty;
                    PeerDiscovered?.Invoke(pid, pName, pf, host, ws, http, fp);
                }
                catch { }
            };
            _watcher.Start();
        }
        catch
        {
            // Isolated Wi-Fi or missing WinRT DNS-SD capability falls back cleanly to manual IP/QR pairing.
        }
    }

    public void Dispose()
    {
        try { _watcher?.Stop(); } catch { }
        _dummySocket?.Dispose();
    }
}

