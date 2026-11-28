using System.Diagnostics;
using System.Security.Principal;

namespace SendWave.App;

/// <summary>
/// Checks whether an inbound Firewall rule exists for SendWave's LAN listener and elevates cleanly
/// once on user consent via netsh advfirewall.
/// </summary>
public static class FirewallHelper
{
    private const string RuleName = "SendWave LAN Mesh Portal";

    public static bool EnsureFirewallPromptIfNeeded(string executablePath, int port)
    {
        try
        {
            var check = Process.Start(new ProcessStartInfo
            {
                FileName = "netsh",
                Arguments = $"advfirewall firewall show rule name=\"{RuleName}\"",
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true
            });
            check?.WaitForExit(2500);
            if (check?.ExitCode == 0) return true;

            var identity = WindowsIdentity.GetCurrent();
            bool isAdmin = new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
            var psi = new ProcessStartInfo
            {
                FileName = "netsh",
                Arguments = $"advfirewall firewall add rule name=\"{RuleName}\" dir=in action=allow program=\"{executablePath}\" protocol=TCP localport={port},51724,51725 profile=private",
                UseShellExecute = true,
                Verb = isAdmin ? string.Empty : "runas"
            };
            Process.Start(psi);
            return true;
        }
        catch
        {
            return false;
        }
    }
}

