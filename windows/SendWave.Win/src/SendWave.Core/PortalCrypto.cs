using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;
using Org.BouncyCastle.Crypto.Agreement;
using Org.BouncyCastle.Crypto.Generators;
using Org.BouncyCastle.Crypto.Parameters;
using Org.BouncyCastle.Crypto.Signers;
using Org.BouncyCastle.Security;

namespace SendWave.Core;

public sealed record LocalMeshIdentity(
    string DeviceId,
    string Name,
    string Ed25519PrivateB64,
    string Ed25519PublicB64,
    string X25519PrivateB64,
    string X25519PublicB64
);

public static class PortalIdentityCrypto
{
    public static LocalMeshIdentity GenerateIdentity(string name)
    {
        var rng = new SecureRandom();
        var edGen = new Ed25519KeyPairGenerator();
        edGen.Init(new Ed25519KeyGenerationParameters(rng));
        var edKp = edGen.GenerateKeyPair();
        var edPriv = ((Ed25519PrivateKeyParameters)edKp.Private).GetEncoded();
        var edPub = ((Ed25519PublicKeyParameters)edKp.Public).GetEncoded();

        var xGen = new X25519KeyPairGenerator();
        xGen.Init(new X25519KeyGenerationParameters(rng));
        var xKp = xGen.GenerateKeyPair();
        var xPriv = ((X25519PrivateKeyParameters)xKp.Private).GetEncoded();
        var xPub = ((X25519PublicKeyParameters)xKp.Public).GetEncoded();

        return new LocalMeshIdentity(
            DeviceId: Guid.NewGuid().ToString(),
            Name: string.IsNullOrWhiteSpace(name) ? Environment.MachineName : name.Trim(),
            Ed25519PrivateB64: Convert.ToBase64String(edPriv),
            Ed25519PublicB64: Convert.ToBase64String(edPub),
            X25519PrivateB64: Convert.ToBase64String(xPriv),
            X25519PublicB64: Convert.ToBase64String(xPub)
        );
    }

    public static byte[] ComputeSharedSecret(string localX25519PrivB64, string peerX25519PubB64)
    {
        var priv = new X25519PrivateKeyParameters(Convert.FromBase64String(localX25519PrivB64), 0);
        var pub = new X25519PublicKeyParameters(Convert.FromBase64String(peerX25519PubB64), 0);
        var agree = new X25519Agreement();
        agree.Init(priv);
        var secret = new byte[agree.AgreementSize];
        agree.CalculateAgreement(pub, secret, 0);
        return secret;
    }

    public static string Derive6DigitSAS(
        byte[] sharedSecret,
        string idA,
        string idB,
        byte[] pubA,
        byte[] pubB,
        string code)
    {
        var (firstId, firstPub, secondId, secondPub) = string.CompareOrdinal(idA, idB) <= 0
            ? (idA, pubA, idB, pubB)
            : (idB, pubB, idA, pubA);

        using var ms = new MemoryStream();
        ms.Write(Encoding.UTF8.GetBytes("SendWave-SAS-v2"));
        ms.Write(Encoding.UTF8.GetBytes(firstId));
        ms.Write(Encoding.UTF8.GetBytes(secondId));
        ms.Write(firstPub);
        ms.Write(secondPub);
        ms.Write(Encoding.UTF8.GetBytes(code));

        var salt = Encoding.UTF8.GetBytes("SendWave-Pairing-Salt-v2");
        var out4 = HKDF.DeriveKey(HashAlgorithmName.SHA256, sharedSecret, 4, salt, ms.ToArray());
        uint raw = BinaryPrimitives.ReadUInt32BigEndian(out4);
        uint digits = raw % 1_000_000u;
        return $"{digits / 1000:D3}-{digits % 1000:D3}";
    }

    public static string SignChallenge(string edPrivB64, string nonce, string senderId, string peerId)
    {
        var priv = new Ed25519PrivateKeyParameters(Convert.FromBase64String(edPrivB64), 0);
        var msg = Encoding.UTF8.GetBytes($"SendWave-Auth-v2|{nonce}|{senderId}|{peerId}");
        var signer = new Ed25519Signer();
        signer.Init(true, priv);
        signer.BlockUpdate(msg, 0, msg.Length);
        return Convert.ToBase64String(signer.GenerateSignature());
    }

    public static bool VerifyChallenge(string edPubB64, string sigB64, string nonce, string senderId, string peerId)
    {
        try
        {
            var pub = new Ed25519PublicKeyParameters(Convert.FromBase64String(edPubB64), 0);
            var sig = Convert.FromBase64String(sigB64);
            var msg = Encoding.UTF8.GetBytes($"SendWave-Auth-v2|{nonce}|{senderId}|{peerId}");
            var verifier = new Ed25519Signer();
            verifier.Init(false, pub);
            verifier.BlockUpdate(msg, 0, msg.Length);
            return verifier.VerifySignature(sig);
        }
        catch
        {
            return false;
        }
    }
}

/// <summary>
/// Matches Swift `PortalChunkEnvelope` and Android `PortalChunkEnvelope` byte-for-byte ("SWC2" framing).
/// </summary>
public static class PortalChunkEnvelope
{
    public const int ChunkSize = 256 * 1024;
    private static readonly byte[] Magic = "SWC2"u8.ToArray();

    public static byte[] DeriveTransferKey(byte[] sharedSecret, string transferId, string nonceA, string nonceB)
    {
        var salt = Encoding.UTF8.GetBytes("SendWave-Data-Salt-v2");
        var info = Encoding.UTF8.GetBytes($"SendWave-Chunk-v2|{transferId}|{nonceA}|{nonceB}");
        return HKDF.DeriveKey(HashAlgorithmName.SHA256, sharedSecret, 32, salt, info);
    }

    public static byte[] BuildAad(string transferId, string fileId, ulong offset)
    {
        var prefix = Encoding.UTF8.GetBytes($"{transferId}|{fileId}|");
        var aad = new byte[prefix.Length + 8];
        Buffer.BlockCopy(prefix, 0, aad, 0, prefix.Length);
        BinaryPrimitives.WriteUInt64BigEndian(aad.AsSpan(prefix.Length, 8), offset);
        return aad;
    }

    public static byte[] SealChunk(ReadOnlySpan<byte> plaintext, byte[] key, string transferId, string fileId, ulong offset)
    {
        var nonce = RandomNumberGenerator.GetBytes(12);
        var ciphertext = new byte[plaintext.Length];
        var tag = new byte[16];
        using var gcm = new AesGcm(key, 16);
        gcm.Encrypt(nonce, plaintext, ciphertext, tag, BuildAad(transferId, fileId, offset));

        int payloadLen = ciphertext.Length + tag.Length;
        var frame = new byte[28 + payloadLen];
        Buffer.BlockCopy(Magic, 0, frame, 0, 4);
        BinaryPrimitives.WriteUInt64BigEndian(frame.AsSpan(4, 8), offset);
        BinaryPrimitives.WriteUInt32BigEndian(frame.AsSpan(12, 4), (uint)payloadLen);
        Buffer.BlockCopy(nonce, 0, frame, 16, 12);
        Buffer.BlockCopy(ciphertext, 0, frame, 28, ciphertext.Length);
        Buffer.BlockCopy(tag, 0, frame, 28 + ciphertext.Length, 16);
        return frame;
    }

    public static (ulong Offset, byte[] Plaintext) OpenChunk(ReadOnlySpan<byte> frame, byte[] key, string transferId, string fileId)
    {
        if (frame.Length < 28) throw new CryptographicException("truncated_frame");
        if (!frame[..4].SequenceEqual(Magic)) throw new CryptographicException("invalid_magic");
        ulong offset = BinaryPrimitives.ReadUInt64BigEndian(frame[4..12]);
        int len = (int)BinaryPrimitives.ReadUInt32BigEndian(frame[12..16]);
        if (len < 16 || frame.Length < 28 + len) throw new CryptographicException("truncated_frame");

        var nonce = frame[16..28];
        var ciphertext = frame.Slice(28, len - 16);
        var tag = frame.Slice(28 + len - 16, 16);
        var plaintext = new byte[len - 16];
        using var gcm = new AesGcm(key, 16);
        gcm.Decrypt(nonce, ciphertext, tag, plaintext, BuildAad(transferId, fileId, offset));
        return (offset, plaintext);
    }
}

