// Compile once against the approved library. Negative cases replace only the
// dependency, so the caller's AssemblyRef, TypeRef and MemberRef stay fixed.
public static class OurinQuery
{
    public static string Request(string packet)
    {
        if (packet.Contains("ID: OnBoot"))
            return Guest.Talk.Answers.Reply("表ソ😀");
        return Guest.Talk.Answers.Reply(packet);
    }
}
