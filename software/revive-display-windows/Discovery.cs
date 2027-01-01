using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;

namespace ReviveDisplay;

/// One Revive Display iMac found on one link.
sealed record Found(string Name, IPAddress Address, string Link, int Rank);

/// Finds Revive Display iMacs with Bonjour (mDNS, RFC 6762): asks for _revivecontrol._tcp on every network the PC
/// has (one-shot "legacy unicast" queries, so no port 5353 of our own is needed and Windows' own mDNS can stay).
/// The best link comes first: Thunderbolt / USB4 networking and Ethernet cable before Wi-Fi.
static class Discovery
{
    // the second name: iMacs that haven't had the 0.68 update yet (docs/rename-migration.md)
    static readonly string[] Services = { "_revivecontrol._tcp.local", "_wolfcontrol._tcp.local" };

    public static List<Found> Browse(int waitMs = 1500)
    {
        var found = new List<Found>();
        var sockets = new List<(Socket s, string link, int rank)>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up || nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            if (!nic.SupportsMulticast) continue;
            var (link, rank) = Describe(nic);
            foreach (var ua in nic.GetIPProperties().UnicastAddresses)
            {
                if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                try
                {
                    var s = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
                    s.Bind(new IPEndPoint(ua.Address, 0));
                    s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastInterface, ua.Address.GetAddressBytes());
                    s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastTimeToLive, 255);
                    foreach (var service in Services) s.SendTo(Query(service), new IPEndPoint(IPAddress.Parse("224.0.0.251"), 5353));
                    sockets.Add((s, link, rank));
                }
                catch (Exception e) { Log.Write($"mDNS on {nic.Name} ({ua.Address}): {e.Message}"); }
            }
        }
        var until = DateTime.UtcNow.AddMilliseconds(waitMs);
        var buf = new byte[9000];
        while (DateTime.UtcNow < until && sockets.Count > 0)
        {
            var read = sockets.Select(x => x.s).ToList();
            Socket.Select(read, null, null, 100_000);
            foreach (var s in read)
            {
                var (_, link, rank) = sockets.First(x => x.s == s);
                EndPoint from = new IPEndPoint(IPAddress.Any, 0);
                int n;
                try { n = s.ReceiveFrom(buf, ref from); } catch { continue; }
                foreach (var f in Parse(buf.AsSpan(0, n).ToArray(), ((IPEndPoint)from).Address, link, rank))
                    if (!found.Any(x => x.Address.Equals(f.Address))) found.Add(f);
            }
        }
        foreach (var x in sockets) x.s.Dispose();
        return found.OrderBy(f => f.Rank).ToList();
    }

    /// The kind of link, and its rank (lower = better), from the adapter's name and type.
    public static (string, int) Describe(NetworkInterface nic)
    {
        var d = (nic.Description + " " + nic.Name).ToLowerInvariant();
        if (d.Contains("thunderbolt") || d.Contains("usb4")) return ("Thunderbolt", 0);
        if (nic.NetworkInterfaceType == NetworkInterfaceType.Wireless80211) return ("Wi-Fi", 2);
        return ("Ethernet", 1);
    }

    static byte[] Query(string name)
    {
        var q = new List<byte> { 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 };   // id 0, flags 0, 1 question
        foreach (var label in name.Split('.')) { q.Add((byte)label.Length); q.AddRange(Encoding.ASCII.GetBytes(label)); }
        q.Add(0);
        q.AddRange(new byte[] { 0, 12, 0x80, 1 });    // PTR, class IN with "unicast response" bit
        return q.ToArray();
    }

    /// The iMac's name (from the PTR instance) and its IPv4 address (A record, else the sender of the answer).
    static IEnumerable<Found> Parse(byte[] p, IPAddress from, string link, int rank)
    {
        if (p.Length < 12) yield break;
        int qd = p[4] << 8 | p[5], an = p[6] << 8 | p[7], ns = p[8] << 8 | p[9], ar = p[10] << 8 | p[11];
        int i = 12;
        string instance = null;
        IPAddress a = null;
        try
        {
            for (int k = 0; k < qd; k++) { ReadName(p, ref i); i += 4; }
            for (int k = 0; k < an + ns + ar; k++)
            {
                var owner = ReadName(p, ref i);
                int type = p[i] << 8 | p[i + 1];
                int len = p[i + 8] << 8 | p[i + 9];
                int data = i + 10;
                if (type == 12 && Services.Contains(owner, StringComparer.OrdinalIgnoreCase))
                {
                    int j = data;
                    instance = ReadName(p, ref j);
                }
                else if (type == 1 && len == 4) a ??= new IPAddress(p.AsSpan(data, 4));
                i = data + len;
            }
        }
        catch { }
        if (instance == null) yield break;
        var name = instance;
        foreach (var service in Services)
            if (name.EndsWith("." + service, StringComparison.OrdinalIgnoreCase)) name = name[..^(service.Length + 1)];
        yield return new Found(name.Replace("\\032", " "), a ?? from, link, rank);
    }

    static string ReadName(byte[] p, ref int i)
    {
        var parts = new List<string>();
        int jumps = 0, end = -1;
        while (true)
        {
            int len = p[i];
            if (len == 0) { i++; break; }
            if ((len & 0xC0) == 0xC0)
            {
                int ptr = (len & 0x3F) << 8 | p[i + 1];
                if (end < 0) end = i + 2;
                i = ptr;
                if (++jumps > 20) throw new InvalidDataException();
                continue;
            }
            parts.Add(Encoding.UTF8.GetString(p, i + 1, len));
            i += len + 1;
        }
        if (end >= 0) i = end;
        return string.Join(".", parts);
    }
}
