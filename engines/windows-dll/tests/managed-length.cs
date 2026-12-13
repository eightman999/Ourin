// Standalone fixture for the pointer-to-length form of the UKADOC request ABI.
// This image is interpreted by Ourin only. No DllExport, P/Invoke or CLR execution.
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class LengthFixture
{
    private static IntPtr stale;

    public static bool load(IntPtr path, int length)
    {
        Marshal.FreeHGlobal(path);
        return length > 0;
    }

    private static int ReadLength(IntPtr cell)
    {
        return Marshal.ReadInt32(cell);
    }

    public static IntPtr request(IntPtr packet, IntPtr length)
    {
        if (length == IntPtr.Zero || length == packet) return IntPtr.Zero;
        int count = ReadLength(length);
        string command = Marshal.PtrToStringAnsi(packet, count);
        if (command == "read-packet") Marshal.ReadInt32(packet);
        if (command == "write-packet") Marshal.WriteInt32(packet, 1);
        Marshal.FreeHGlobal(packet);
        if (command == "free") Marshal.FreeHGlobal(length);
        if (command == "persist") { stale = length; return stale; }
        if (command == "return") return length;
        if (command == "copy") Marshal.Copy(length, new byte[4], 0, 4);
        if (command == "offset") Marshal.WriteInt32(length, 0, 1);
        if (command == "negative") Marshal.WriteInt32(length, -1);
        if (command == "oversize") Marshal.WriteInt32(length, 1048577);
        if (command == "empty")
        {
            Marshal.WriteInt32(length, 0);
            return IntPtr.Zero;
        }
        string reply = command;
        if (command.StartsWith("GET Version SAORI/1.0"))
            reply = "SAORI/1.0 200 OK\r\nCharset: Shift_JIS\r\n\r\n";
        if (command.StartsWith("EXECUTE SAORI/1.0"))
            reply = command.Contains("Argument0: 伺か\r\n")
                ? "SAORI/1.0 200 OK\r\nCharset: Shift_JIS\r\nResult: 表ソ\r\n\r\n"
                : "SAORI/1.0 400 Bad Request\r\nCharset: Shift_JIS\r\n\r\n";
        int bytes = Encoding.GetEncoding(932).GetByteCount(reply);
        Marshal.WriteInt32(length, bytes);
        if (ReadLength(length) != bytes) return IntPtr.Zero;
        IntPtr response = Marshal.StringToHGlobalAnsi(reply);
        if (command == "overrun") Marshal.WriteInt32(length, bytes + 2);
        if (command == "freed") Marshal.FreeHGlobal(response);
        return response;
    }

    public static bool unload() { return true; }
}
