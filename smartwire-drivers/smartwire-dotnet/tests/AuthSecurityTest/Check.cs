// Tiny shared check helper for the offline security regression tests.
// Plain console programs, no test framework (see tests/ErrorFrameTest).
internal static class T
{
    public static int Failures;
    public static int Checks;

    public static void Check(bool cond, string msg)
    {
        Checks++;
        if (!cond)
        {
            Failures++;
            Console.Error.WriteLine($"FAILED: {msg}");
        }
    }
}
