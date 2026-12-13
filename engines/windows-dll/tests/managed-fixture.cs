// Self-authored CIL inputs only. The test driver sends PE bytes to the Ourin
// interpreter, never to a CLR, and never invokes a method on the host.
using System;
using System.Runtime.InteropServices;
using System.Text;
#if DIALOG
using System.Windows.Forms;
#elif WPF
using System.Windows;
#elif VB
using Microsoft.VisualBasic;
#endif

#if WPF_REFERENCE
// Mono on macOS lacks PresentationFramework. This compile-time-only metadata
// supplies MemberRef signatures including two deliberately invalid ones.
// The reference image is never sent to the helper.
namespace System.Windows {
    public enum MessageBoxResult { None, OK, Cancel, Yes = 6, No }
    public enum MessageBoxButton { OK, OKCancel, YesNoCancel = 3, YesNo }
    public enum MessageBoxImage { None, Question = 32, Warning = 48 }
    public static class MessageBox {
        public static MessageBoxResult Show(string t) { throw new Exception(); }
        public static MessageBoxResult Show(string t, string c) { throw new Exception(); }
        public static MessageBoxResult Show(string t, string c, MessageBoxButton b) { throw new Exception(); }
        public static MessageBoxResult Show(string t, string c, MessageBoxButton b, MessageBoxImage i) { throw new Exception(); }
        public static MessageBoxResult Show(string t, string c, MessageBoxButton b, MessageBoxImage i, MessageBoxResult d) { throw new Exception(); }
        public static MessageBoxResult Show(string t, string c, Forms.MessageBoxButtons b) { throw new Exception(); }
        public static MessageBoxResult Show(string t, string c, MessageBoxButton b, MessageBoxImage i, MessageBoxResult d, int unsupported) { throw new Exception(); }
    }
}
#else

public static class Fixture
{
#if WPF || VB
    public static string Request(string packet)
    {
#if WPF
        MessageBoxResult result;
        if (packet == "twice") MessageBox.Show("first");
        if (packet == "one") result = MessageBox.Show("本文");
        else if (packet == "two") result = MessageBox.Show("本文", "確認");
        else if (packet == "three") result = MessageBox.Show("本文", "確認", MessageBoxButton.OKCancel);
        else if (packet == "four") result = MessageBox.Show("本文", "確認", MessageBoxButton.YesNo, MessageBoxImage.Warning);
        else if (packet == "wrong") result = MessageBox.Show("本文", "確認", System.Windows.Forms.MessageBoxButtons.YesNo);
        else if (packet == "six") result = MessageBox.Show("本文", "確認", MessageBoxButton.OK, MessageBoxImage.None, MessageBoxResult.OK, 0);
        else if (packet == "buttons") result = MessageBox.Show("本文", "確認", (MessageBoxButton)2);
        else if (packet == "missing") result = MessageBox.Show("本文", "確認", MessageBoxButton.YesNo, MessageBoxImage.None, MessageBoxResult.Cancel);
        else if (packet == "second") result = MessageBox.Show("本文", "確認", MessageBoxButton.OKCancel, MessageBoxImage.Question, MessageBoxResult.Cancel);
        else if (packet == "no") result = MessageBox.Show("本文", "確認", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No);
        else if (packet == "yes") result = MessageBox.Show("本文", "確認", MessageBoxButton.YesNoCancel, MessageBoxImage.Question, MessageBoxResult.Yes);
        else result = MessageBox.Show("本文", "確認", MessageBoxButton.YesNoCancel, MessageBoxImage.Question, MessageBoxResult.Cancel);
#else
        MsgBoxResult result;
        if (packet == "twice") Interaction.MsgBox("first");
        if (packet == "one") result = Interaction.MsgBox("本文");
        else if (packet == "buttons") result = Interaction.MsgBox("本文", (MsgBoxStyle)6);
        else if (packet == "missing") result = Interaction.MsgBox("本文", MsgBoxStyle.YesNo | MsgBoxStyle.DefaultButton3);
        else if (packet == "modal") result = Interaction.MsgBox("本文", MsgBoxStyle.SystemModal);
        else if (packet == "bytes") result = Interaction.MsgBox(Encoding.UTF8.GetBytes(packet));
        else if (packet == "title") result = Interaction.MsgBox("本文", MsgBoxStyle.OkOnly, Encoding.UTF8.GetBytes(packet));
        else result = Interaction.MsgBox("本文", MsgBoxStyle.AbortRetryIgnore | MsgBoxStyle.Critical | MsgBoxStyle.DefaultButton3, "確認");
#endif
        return new StringBuilder("SHIORI/3.0 200 OK").AppendLine().AppendLine("Charset: UTF-8")
            .Append("Value: ").Append((int)result).AppendLine().AppendLine().ToString();
    }
#elif DIALOG
    public static string Request(string packet)
    {
        if (packet == "oversize")
            MessageBox.Show(packet, "Fixture", (MessageBoxButtons)127);
        if (packet == "twice")
            MessageBox.Show("Test only");
        if (packet.StartsWith("long:"))
            MessageBox.Show(packet);
        DialogResult result = MessageBox.Show("続けますか？", "Ourin CIL Test",
            MessageBoxButtons.YesNo, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2);
        var response = new StringBuilder("SHIORI/3.0 200 OK");
        response.AppendLine().AppendLine("Charset: UTF-8");
        response.Append("Value: ").Append((int)result);
        return response.AppendLine().AppendLine().ToString();
    }
#elif BUILDER
    public static string Request(string packet)
    {
        var result = new StringBuilder("SHIORI/3.0 ", 80);
        var alias = result;
        result.Append(200).AppendLine(" OK").AppendLine("Charset: UTF-8");
        alias.Append("Value: ").Append(packet).Append(' ').Append(packet.Length);
        string response = result.AppendLine().AppendLine().ToString();
        alias.Clear().Append(true);
        if (result.Length != 4) return "alias lost";
        return response;
    }
#elif NAMED
    public static byte[] Request(byte[] packet)
    {
        var legacy = Encoding.GetEncoding("Shift_JIS");
        var modern = Encoding.GetEncoding("utf-8");
        return modern.GetBytes(legacy.GetString(packet));
    }
#elif EASTASIA
    public static byte[] Request(byte[] packet)
    {
        var source = Encoding.GetEncoding("euc-jp");
        var dest = Encoding.GetEncoding(50220);
        return dest.GetBytes(source.GetString(packet));
    }
#elif JIS
    public static byte[] Request(byte[] packet)
    {
        var jis = Encoding.GetEncoding(50220 + packet[0]);
        if (packet[1] == 0)
            return jis.GetBytes(Encoding.UTF8.GetString(packet, 2, packet.Length - 2));
        return Encoding.UTF8.GetBytes(jis.GetString(packet, 2, packet.Length - 2));
    }
#elif BUILD_LIMIT
    public static string Request(string packet) { return new StringBuilder(2147483647).ToString(); }
#elif BUILD_GROW
    public static string Request(string packet)
    {
        var output = new StringBuilder();
        for (int i = 0; i < 10; i++) output.Append(packet);
        return output.ToString();
    }
#elif BUILD_STATIC
    private static StringBuilder state;
    public static string Request(string packet) {
        state = new StringBuilder(packet);
        return state.ToString();
    }
#elif OBJ
    public static string Request(string packet) { return new object().ToString(); }
#elif BYTES
    public static byte[] Request(byte[] packet)
    {
        if (packet.Length > 0 && packet[0] == 0) {
            byte[] echo = new byte[packet.Length];
            for (int i = 0; i < echo.Length; ++i) echo[i] = packet[i];
            return echo;
        }
        string request = Encoding.UTF8.GetString(packet);
        if (request == "cp932") return Encoding.GetEncoding(932).GetBytes("表ソ");
        return Encoding.UTF8.GetBytes(request.Replace("GET", "ANSWER"));
    }
#elif POINTER
    private static IntPtr stale;
    public static bool loadu(IntPtr path, int length)
    {
        string dir = Marshal.PtrToStringAnsi(path, length);
        Marshal.FreeHGlobal(path);
        return dir == @"C:\Ourin\Module\";
    }
    public static IntPtr request(IntPtr packet, ref int length)
    {
        byte[] data = new byte[length];
        Marshal.Copy(packet, data, 0, length);
        Marshal.FreeHGlobal(packet);
        string request = Encoding.UTF8.GetString(data);
        byte[] response = Encoding.UTF8.GetBytes(request.Contains("OnBoot")
            ? "SHIORI/3.0 200 OK\r\nValue: 仮想メモリ\r\n\r\n" : request);
        length = response.Length;
        IntPtr result = Marshal.AllocHGlobal(length);
        Marshal.Copy(response, 0, result, length);
        if (request == "overrun") ++length;
        if (request == "freed") Marshal.FreeHGlobal(result);
        if (request == "persist") { stale = result; return stale; }
        return result;
    }
    public static bool unload() { return true; }
#elif LOOP
    public static string Request(string packet) { while (true) {} }
#elif RECURSE
    public static string Request(string packet) { return Request(packet); }
#elif ALLOCATE
    public static byte[] Request(byte[] packet) { return new byte[2147483647]; }
#elif EXTERNAL
    public static string Request(string packet) { return System.IO.File.ReadAllText(packet); }
#elif NATIVE
    [DllImport("NoSuchLibrary")]
    private static extern int NeverInvoked();
    public static string Request(string packet) { return packet; }
#elif WRONG
    public static int Request(string packet) { return 1; }
#elif REJECT
    public static bool Load(string dir) { return false; }
    public static string Request(string packet) { return packet; }
#else
    private static int count = 4;
    private static bool loaded;
    public static bool Load(string dir)
    {
        loaded = dir == @"C:\Ourin\Module\";
        return loaded;
    }
    private static string Reply(string value)
    {
        return "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: " + value + "\r\n\r\n";
    }
    public static string Request(string packet)
    {
        if (!loaded || !packet.StartsWith("GET SHIORI/3.0\r\n")) return "SHIORI/3.0 204 No Content\r\n\r\n";
        if (packet.Contains("ID: OnBoot\r\n")) {
            ++count;
            return Reply("起動😀" + count.ToString());
        }
        int index = packet.IndexOf("Reference0: ");
        if (index >= 0) return Reply(packet.Substring(index + 12).Trim());
        return Reply("other");
    }
    public static bool Unload() { return loaded; }
#endif
}

#endif
