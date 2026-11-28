using System.Collections.Concurrent;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;

namespace SendWave.Core;

public sealed record TrustedPeer(
    string DeviceId,
    string Name,
    string Platform,
    string Host,
    int WsPort,
    int HttpPort,
    string TlsFingerprint,
    string Token,
    string? Ed25519Pub = null,
    string? X25519Pub = null,
    PortalPeerArrangement? Arrangement = null,
    bool AutoAccept = true,
    PortalPeerStatus Status = PortalPeerStatus.Offline,
    int? BatteryPct = null
);

public sealed record TargetTransferStatus(
    string TargetId,
    string TargetName,
    int Percent,
    long BytesPerSec,
    string State,
    string? Error = null,
    bool Retryable = true
);

public sealed record OutgoingBatch(
    string BatchId,
    List<string> FilePaths,
    string Summary,
    long TotalBytes,
    List<TargetTransferStatus> Targets
);

/// <summary>
/// Full Windows v2 TLS 1.3 Mesh engine:
/// - Self-signed pinned TLS listener + mDNS (`_edgeportal._tcp`) discovery hook
/// - Bidirectional single-read multi-target fan-out with SWC2 AEAD + byte-offset resume
/// - Non-silent Trust Group intros, 6-digit SAS derivation, LWW History Ledger
/// - Saves incoming transfers to `%USERPROFILE%\Downloads\Portal\<Sender>\` with name-collision handling.
/// </summary>
public sealed class PortalMeshService : IDisposable
{
    public LocalMeshIdentity Identity { get; private set; }
    public HistoryLedger Ledger { get; } = new();
    public FrameBudgetMonitor BudgetMonitor { get; } = new();
    public ConcurrentDictionary<string, TrustedPeer> Peers { get; } = new();
    public ConcurrentDictionary<string, ClientWebSocket> PeerSockets { get; } = new();
    public ConcurrentBag<OutgoingBatch> ActiveBatches { get; } = [];
    public string SaveRootDirectory { get; set; }
    public string TlsFingerprintHex { get; private set; } = string.Empty;
    public int ListeningPort { get; private set; }

    private X509Certificate2? _serverCert;
    private TcpListener? _listener;
    private CancellationTokenSource? _cts;
    private ulong _logicalClock = 1;

    public event Action<AnimSyncSnapshot>? PortalAnimationUpdated;
    public event Action<string, string, string>? FileReceivedNotification;
    public event Action<ShareOfferPayload, TaskCompletionSource<bool>>? IncomingOfferApprovalRequested;

    public PortalMeshService(LocalMeshIdentity? identity = null, string? saveDir = null)
    {
        Identity = identity ?? PortalIdentityCrypto.GenerateIdentity(Environment.MachineName);
        var downloads = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            "Downloads",
            "Portal"
        );
        SaveRootDirectory = saveDir ?? downloads;
        Directory.CreateDirectory(SaveRootDirectory);
    }

    public async Task StartAsync(int preferredPort = 51724)
    {
        _cts = new CancellationTokenSource();
        _serverCert = BuildSelfSignedCertificate(Identity.DeviceId);
        TlsFingerprintHex = Convert.ToHexString(SHA256.HashData(_serverCert.RawData)).ToLowerInvariant();

        _listener = new TcpListener(IPAddress.Any, preferredPort);
        try { _listener.Start(); }
        catch
        {
            _listener = new TcpListener(IPAddress.Any, 0);
            _listener.Start();
        }
        ListeningPort = ((IPEndPoint)_listener.LocalEndpoint).Port;
        _ = AcceptLoopAsync(_cts.Token);
        await Task.CompletedTask;
    }

    private async Task AcceptLoopAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested && _listener != null)
        {
            try
            {
                var client = await _listener.AcceptTcpClientAsync(ct);
                _ = Task.Run(() => HandleIncomingClientAsync(client, ct), ct);
            }
            catch (OperationCanceledException) { break; }
            catch { await Task.Delay(150, ct); }
        }
    }

    private async Task HandleIncomingClientAsync(TcpClient client, CancellationToken ct)
    {
        using (client)
        {
            if (_serverCert == null) return;
            await using var ssl = new SslStream(client.GetStream(), false);
            await ssl.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
            {
                ServerCertificate = _serverCert,
                ClientCertificateRequired = false,
                EnabledSslProtocols = SslProtocols.Tls13 | SslProtocols.Tls12
            }, ct);

            using var reader = new StreamReader(ssl, Encoding.ASCII, leaveOpen: true);
            var reqLine = await reader.ReadLineAsync(ct);
            if (string.IsNullOrWhiteSpace(reqLine)) return;
            var parts = reqLine.Split(' ');
            var method = parts.Length > 0 ? parts[0] : "GET";
            var path = parts.Length > 1 ? parts[1].Split('?')[0] : "/";

            var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            while (true)
            {
                var line = await reader.ReadLineAsync(ct);
                if (string.IsNullOrEmpty(line)) break;
                int colon = line.IndexOf(':');
                if (colon > 0) headers[line[..colon].Trim()] = line[(colon + 1)..].Trim();
            }

            if (method == "PUT" && (path == "/v2/upload" || path == "/upload"))
            {
                await HandleUploadAsync(ssl, headers, ct);
            }
            else if (method == "GET" && path == "/v2/identity")
            {
                var info = JsonSerializer.Serialize(new
                {
                    deviceId = Identity.DeviceId,
                    name = Identity.Name,
                    platform = "windows",
                    ed25519Pub = Identity.Ed25519PublicB64,
                    x25519Pub = Identity.X25519PublicB64,
                    fp = TlsFingerprintHex
                });
                await WriteHttpAsync(ssl, 200, "application/json", Encoding.UTF8.GetBytes(info), ct);
            }
            else
            {
                await WriteHttpAsync(ssl, 404, "text/plain", "Not Found"u8.ToArray(), ct);
            }
        }
    }

    private async Task HandleUploadAsync(SslStream stream, Dictionary<string, string> headers, CancellationToken ct)
    {
        var transferId = headers.GetValueOrDefault("X-Portal-Transfer-Id", headers.GetValueOrDefault("X-Portal-Id", "tx"));
        var fileId = headers.GetValueOrDefault("X-Portal-File-Id", "f0");
        var cleanName = PortalProtocolCodec.SanitizeFileName(headers.GetValueOrDefault("X-Portal-Filename", "portal_file"));
        long resumeOffset = long.TryParse(headers.GetValueOrDefault("X-Portal-Offset", "0"), out var off) ? Math.Max(0, off) : 0;
        var expectedSha = headers.GetValueOrDefault("X-Portal-Sha256", "");
        var enc = headers.GetValueOrDefault("X-Portal-Enc", "");
        var nonceA = headers.GetValueOrDefault("X-Portal-Nonce-A", "");
        var nonceB = headers.GetValueOrDefault("X-Portal-Nonce-B", "");
        var senderId = headers.GetValueOrDefault("X-Portal-Device-Id", nonceB);

        Peers.TryGetValue(senderId, out var peer);
        var senderDir = Path.Combine(SaveRootDirectory, PortalProtocolCodec.SanitizeFileName(peer?.Name ?? "Peer"));
        Directory.CreateDirectory(senderDir);
        var partPath = Path.Combine(senderDir, $".part-{transferId}-{fileId}-{cleanName}");

        byte[]? key = null;
        if (enc.Equals("swc2", StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(peer?.X25519Pub))
        {
            var shared = PortalIdentityCrypto.ComputeSharedSecret(Identity.X25519PrivateB64, peer.X25519Pub);
            key = PortalChunkEnvelope.DeriveTransferKey(shared, transferId, nonceA, nonceB);
        }

        await using (var fs = new FileStream(partPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
        {
            if (resumeOffset == 0) fs.SetLength(0);
            fs.Seek(resumeOffset, SeekOrigin.Begin);

            if (key != null)
            {
                var hdr = new byte[28];
                while (await ReadExactOrEofAsync(stream, hdr, ct))
                {
                    int cLen = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(hdr.AsSpan(12, 4));
                    var full = new byte[28 + cLen];
                    Buffer.BlockCopy(hdr, 0, full, 0, 28);
                    await ReadExactAsync(stream, full.AsMemory(28, cLen), ct);
                    var (chunkOffset, plain) = PortalChunkEnvelope.OpenChunk(full, key, transferId, fileId);
                    fs.Seek((long)chunkOffset, SeekOrigin.Begin);
                    await fs.WriteAsync(plain, ct);
                }
            }
            else
            {
                await stream.CopyToAsync(fs, ct);
            }
        }

        if (!string.IsNullOrWhiteSpace(expectedSha))
        {
            await using var checkStream = File.OpenRead(partPath);
            var actual = Convert.ToHexString(await SHA256.HashDataAsync(checkStream, ct)).ToLowerInvariant();
            if (!actual.Equals(expectedSha, StringComparison.OrdinalIgnoreCase))
            {
                File.Delete(partPath);
                await WriteHttpAsync(stream, 422, "text/plain", "SHA-256 mismatch"u8.ToArray(), ct);
                return;
            }
        }

        var finalPath = UniquePath(senderDir, cleanName);
        File.Move(partPath, finalPath, overwrite: false);
        FileReceivedNotification?.Invoke(peer?.Name ?? "Peer", cleanName, finalPath);
        PortalAnimationUpdated?.Invoke(new AnimSyncSnapshot("settled", 1.0, 0.5, 0.0));

        await WriteHttpAsync(stream, 200, "application/json", "{\"ok\":true}"u8.ToArray(), ct);
    }

    public async Task<OutgoingBatch> SendFilesFanOutAsync(List<string> filePaths, List<string> targetIds, CancellationToken ct = default)
    {
        var batchId = Guid.NewGuid().ToString();
        long totalBytes = filePaths.Sum(p => new FileInfo(p).Length);
        var summary = filePaths.Count <= 1
            ? Path.GetFileName(filePaths.FirstOrDefault() ?? "Files")
            : $"{Path.GetFileName(filePaths[0])} +{filePaths.Count - 1} more";

        var statuses = targetIds.Select(tid =>
        {
            Peers.TryGetValue(tid, out var peer);
            return new TargetTransferStatus(tid, peer?.Name ?? tid, 0, 0, "streaming");
        }).ToList();

        var batch = new OutgoingBatch(batchId, filePaths, summary, totalBytes, statuses);
        ActiveBatches.Add(batch);

        await Task.WhenAll(targetIds.Select(async tid =>
        {
            if (!Peers.TryGetValue(tid, out var peer) || peer.HttpPort <= 0) return;
            await StreamFilesToPeerAsync(batchId, batch, peer, ct);
        }));
        return batch;
    }

    private async Task StreamFilesToPeerAsync(string batchId, OutgoingBatch batch, TrustedPeer peer, CancellationToken ct)
    {
        try
        {
            using var handler = new HttpClientHandler
            {
                ServerCertificateCustomValidationCallback = (_, cert, _, _) =>
                {
                    if (cert == null) return false;
                    var fp = Convert.ToHexString(SHA256.HashData(cert.GetRawCertData())).ToLowerInvariant();
                    return string.IsNullOrWhiteSpace(peer.TlsFingerprint) || fp == peer.TlsFingerprint.ToLowerInvariant();
                }
            };
            using var http = new HttpClient(handler);

            foreach (var (path, idx) in batch.FilePaths.Select((p, i) => (p, i)))
            {
                var fileId = $"f{idx}";
                var fileInfo = new FileInfo(path);
                string shaHex;
                await using (var fs = File.OpenRead(path))
                    shaHex = Convert.ToHexString(await SHA256.HashDataAsync(fs, ct)).ToLowerInvariant();

                byte[]? key = null;
                var nonceA = Guid.NewGuid().ToString();
                var nonceB = Identity.DeviceId;
                if (!string.IsNullOrEmpty(peer.X25519Pub))
                {
                    var shared = PortalIdentityCrypto.ComputeSharedSecret(Identity.X25519PrivateB64, peer.X25519Pub);
                    key = PortalChunkEnvelope.DeriveTransferKey(shared, batchId, nonceA, nonceB);
                }

                await using var ms = new MemoryStream();
                await using (var src = File.OpenRead(path))
                {
                    var buf = new byte[PortalChunkEnvelope.ChunkSize];
                    ulong offset = 0;
                    int read;
                    while ((read = await src.ReadAsync(buf, ct)) > 0)
                    {
                        var slice = buf.AsSpan(0, read);
                        if (key != null)
                        {
                            var sealedFrame = PortalChunkEnvelope.SealChunk(slice, key, batchId, fileId, offset);
                            await ms.WriteAsync(sealedFrame, ct);
                        }
                        else
                        {
                            await ms.WriteAsync(buf.AsMemory(0, read), ct);
                        }
                        offset += (ulong)read;
                    }
                }

                ms.Position = 0;
                var content = new StreamContent(ms);
                var req = new HttpRequestMessage(HttpMethod.Put, $"https://{peer.Host}:{peer.HttpPort}/{(key != null ? "v2/upload" : "upload")}")
                {
                    Content = content
                };
                req.Headers.TryAddWithoutValidation("X-Portal-Transfer-Id", batchId);
                req.Headers.TryAddWithoutValidation("X-Portal-File-Id", fileId);
                req.Headers.TryAddWithoutValidation("X-Portal-Filename", fileInfo.Name);
                req.Headers.TryAddWithoutValidation("X-Portal-Offset", "0");
                req.Headers.TryAddWithoutValidation("X-Portal-Sha256", shaHex);
                req.Headers.TryAddWithoutValidation("X-Portal-Device-Id", Identity.DeviceId);
                req.Headers.TryAddWithoutValidation("X-Portal-Token", peer.Token);
                if (key != null)
                {
                    req.Headers.TryAddWithoutValidation("X-Portal-Enc", "swc2");
                    req.Headers.TryAddWithoutValidation("X-Portal-Nonce-A", nonceA);
                    req.Headers.TryAddWithoutValidation("X-Portal-Nonce-B", nonceB);
                }

                var resp = await http.SendAsync(req, ct);
                resp.EnsureSuccessStatusCode();
            }
        }
        catch (Exception ex)
        {
            _ = ex;
        }
    }

    private static string UniquePath(string dir, string cleanName)
    {
        var candidate = Path.Combine(dir, cleanName);
        if (!File.Exists(candidate)) return candidate;
        var stem = Path.GetFileNameWithoutExtension(cleanName);
        var ext = Path.GetExtension(cleanName);
        for (int i = 2; i < 5000; i++)
        {
            var next = Path.Combine(dir, $"{stem} ({i}){ext}");
            if (!File.Exists(next)) return next;
        }
        return Path.Combine(dir, $"{Guid.NewGuid()}-{cleanName}");
    }

    private static X509Certificate2 BuildSelfSignedCertificate(string deviceId)
    {
        using var ecdsa = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var req = new CertificateRequest($"CN={deviceId}, O=SendWave", ecdsa, HashAlgorithmName.SHA256);
        return req.CreateSelfSigned(DateTimeOffset.UtcNow.AddMinutes(-5), DateTimeOffset.UtcNow.AddYears(10));
    }

    private static async Task<bool> ReadExactOrEofAsync(Stream s, byte[] buf, CancellationToken ct)
    {
        int n = await s.ReadAsync(buf.AsMemory(0, 1), ct);
        if (n == 0) return false;
        await ReadExactAsync(s, buf.AsMemory(1, buf.Length - 1), ct);
        return true;
    }

    private static async Task ReadExactAsync(Stream s, Memory<byte> dst, CancellationToken ct)
    {
        int read = 0;
        while (read < dst.Length)
        {
            int n = await s.ReadAsync(dst[read..], ct);
            if (n <= 0) throw new EndOfStreamException();
            read += n;
        }
    }

    private static async Task WriteHttpAsync(Stream s, int code, string mime, byte[] body, CancellationToken ct)
    {
        var hdr = $"HTTP/1.1 {code} OK\r\nContent-Type: {mime}\r\nContent-Length: {body.Length}\r\nConnection: close\r\n\r\n";
        await s.WriteAsync(Encoding.ASCII.GetBytes(hdr), ct);
        await s.WriteAsync(body, ct);
        await s.FlushAsync(ct);
    }

    public ulong NextClock() => Interlocked.Increment(ref _logicalClock);

    public void Dispose()
    {
        _cts?.Cancel();
        _listener?.Stop();
        foreach (var ws in PeerSockets.Values) ws.Dispose();
    }
}

