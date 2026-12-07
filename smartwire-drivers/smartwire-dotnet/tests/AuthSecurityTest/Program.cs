Literal46.Run();
Lexer80.Run();
Tls39.Run();
Kerberos42.Run();
Sendauth107.Run();
RemoteSource107.Run();
Password119.Run();
Malformed52.Run();
Contain51.Run();
Swap122.Run();
Wire155.Run();

Console.WriteLine($"AuthSecurityTest: {T.Checks} checks, {T.Failures} failures");
return T.Failures == 0 ? 0 : 1;
