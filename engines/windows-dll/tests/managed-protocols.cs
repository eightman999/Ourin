// The same IL-only assembly is installed in three different, isolated roles.
// This source is compiled as data for the guest, never loaded by the host CLR.
public static class Protocols
{
    public static string Request(string packet)
    {
        if (packet.Contains("PLUGIN/2.0")) {
            if (packet.Contains("ID: OnMenuExec\r\n"))
                return "PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nScript: \\0追加メニュー\\e\r\n\r\n";
            return "PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nValue: Ourin Managed Test\r\n\r\n";
        }
        if (packet.StartsWith("GET Version SAORI/"))
            return "SAORI/1.0 200 OK\r\nCharset: UTF-8\r\n\r\n";
        if (packet.StartsWith("EXECUTE SAORI/") && packet.Contains("Argument0: 確認\r\n"))
            return "SAORI/1.0 200 OK\r\nCharset: UTF-8\r\nResult: 読み取り成功\r\nValue0: 42\r\n\r\n";
        if (packet.Contains("ID: OnFirstBoot\r\n") || packet.Contains("ID: OnBoot\r\n"))
            return "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: \\0\\s[0]桜鈴の起動テストです。\\e\r\n\r\n";
        if (packet.Contains("ID: version\r\n"))
            return "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: Ourin test\r\n\r\n";
        return "SHIORI/3.0 204 No Content\r\nCharset: UTF-8\r\n\r\n";
    }
}
