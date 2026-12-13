using System.Reflection;

#if VERSION
[assembly: AssemblyVersion("1.2.3.5")]
#else
[assembly: AssemblyVersion("1.2.3.4")]
#endif

#if NAMESPACE
namespace Other.Talk
#else
namespace Guest.Talk
#endif
{
#if INTERNAL_TYPE
    internal static class Answers
#elif CLASS
    public static class OtherAnswers
#else
    public static class Answers
#endif
    {
#if CCTOR
        static Answers() { }
#elif FIELD
        public static int Counter;
#endif

        private static string Decorate(string text)
        {
            return string.Concat("こんにちは、", text, "！");
        }

#if ARGUMENT
        public static string Reply(int packet) { return "wrong argument"; }
#elif RETURN
        public static int Reply(string packet) { return 42; }
#else
#if PRIVATE
        private
#else
        public
#endif
        static string Reply(string packet)
        {
            return string.Concat("SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: ",
                                 Decorate(packet), "\r\n\r\n");
        }
#endif
    }
}
