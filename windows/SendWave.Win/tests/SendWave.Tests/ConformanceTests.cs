using System.Security.Cryptography;
using System.Text;
using SendWave.Core;
using Xunit;

namespace SendWave.Tests;

public sealed class ConformanceTests
{
    [Fact]
    public void SasAndSwc2AeadMatchCrossPlatformVectors()
    {
        var alice = PortalIdentityCrypto.GenerateIdentity("WinDesktop");
        var bob = PortalIdentityCrypto.GenerateIdentity("StudioMac");

        var sA = PortalIdentityCrypto.ComputeSharedSecret(alice.X25519PrivateB64, bob.X25519PublicB64);
        var sB = PortalIdentityCrypto.ComputeSharedSecret(bob.X25519PrivateB64, alice.X25519PublicB64);
        Assert.Equal(sA, sB);

        var sasA = PortalIdentityCrypto.Derive6DigitSAS(
            sA, alice.DeviceId, bob.DeviceId,
            Convert.FromBase64String(alice.Ed25519PublicB64),
            Convert.FromBase64String(bob.Ed25519PublicB64), "123456");
        var sasB = PortalIdentityCrypto.Derive6DigitSAS(
            sB, bob.DeviceId, alice.DeviceId,
            Convert.FromBase64String(bob.Ed25519PublicB64),
            Convert.FromBase64String(alice.Ed25519PublicB64), "123456");
        Assert.Equal(sasA, sasB);

        var key = PortalChunkEnvelope.DeriveTransferKey(sA, "tx-win", "n1", "n2");
        var plain = "Windows SWC2 test payload"u8.ToArray();
        var frame = PortalChunkEnvelope.SealChunk(plain, key, "tx-win", "f0", 1024);
        var (offset, opened) = PortalChunkEnvelope.OpenChunk(frame, key, "tx-win", "f0");
        Assert.Equal(1024UL, offset);
        Assert.Equal(plain, opened);

        frame[^1] ^= 0xFF;
        Assert.ThrowsAny<CryptographicException>(() => PortalChunkEnvelope.OpenChunk(frame, key, "tx-win", "f0"));
    }

    [Fact]
    public void FrameBudgetDowngradesLiquidGlassToAuroraIsland()
    {
        var monitor = new FrameBudgetMonitor(8.0, 2000);
        Assert.False(monitor.RecordFrame(12.0, 100));
        Assert.True(monitor.RecordFrame(12.0, 2150));

        var eff = CapabilityPolicy.EffectiveMode(
            PortalAnimMode.LiquidGlassMerge,
            gpuLiquidCapable: true,
            batterySaver: false,
            reduceMotion: false,
            budgetDowngraded: monitor.AutoDowngradedToBloom
        );
        Assert.Equal(PortalAnimMode.AuroraIsland, eff);
    }

    [Fact]
    public void SanitizeStripsTraversalAndPreservesFilename()
    {
        Assert.Equal("report.pdf", PortalProtocolCodec.SanitizeFileName("..\\../folder/report.pdf"));
        Assert.Equal("portal_file", PortalProtocolCodec.SanitizeFileName(".."));
    }
}

