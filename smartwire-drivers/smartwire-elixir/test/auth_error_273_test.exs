# Test for #273: the reason of a refused login. Live NPS 7.2 and 11.2 send
# the handshake 'E' in two forms (evidence on #238):
#   bad password:   'E' + bare NUL-terminated text
#   wrong database: 'E' + 4-byte zero marker + int32 length + text
# The driver read both as bare text, stopped at the first zero byte of the
# marker, and reported "authentication failed: " with no reason.
#
# The reader must accept the bare, the framed and the length-only form,
# never read past a frame, and never block (one deadline).
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule Auth273Test do
  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #273 #{name}")
    else
      IO.puts("FAIL #273 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  @db_text "FATAL 1:  Database \"NOSUCH\" does not exist.\n" <> <<0>>
  @pw_text "Password authentication failed for user 'u'" <> <<0>>

  def login(opts, timeout \\ 1_000) do
    {port, _st} = ScriptedNps.start(fn _ -> {:send, ""} end, opts)
    t0 = System.monotonic_time(:millisecond)
    r = ScriptedNps.connect(port, timeout: timeout)
    {r, System.monotonic_time(:millisecond) - t0}
  end

  def run do
    framed = "E" <> <<0::32, byte_size(@db_text)::32>> <> @db_text
    {r, _} = login(auth: framed)
    check("framed 'E' (zero marker): the reason is kept", inspect(r) =~ ~s(Database \\"NOSUCH\\" does not exist.), inspect(r))

    {r, _} = login(auth: "E" <> <<-1::signed-32, byte_size(@db_text)::32>> <> @db_text)
    check("framed 'E' (0xFFFFFFFF marker): the reason is kept", inspect(r) =~ "does not exist", inspect(r))

    {r, _} = login(auth: "E" <> <<byte_size(@db_text)::32>> <> @db_text)
    check("length-only 'E': the reason is kept", inspect(r) =~ "does not exist", inspect(r))

    {r, _} = login(auth: "E" <> @pw_text)
    check("bare 'E': the reason is kept", inspect(r) =~ "Password authentication failed", inspect(r))

    # never read past a frame: bytes after the frame are not part of the reason
    {r, _} = login(auth: framed <> "GARBAGE" <> <<0>>)
    check("the reader stops at the end of the frame", inspect(r) =~ "does not exist" and not (inspect(r) =~ "GARBAGE"), inspect(r))

    # never block: a bare text with no NUL, and the server keeps the link open
    {r, ms} = login([auth: "E" <> "no terminator", hold: 5_000], 500)
    check("a bare text with no NUL on an open link does not block", ms < 2_500, "#{ms} ms")
    check("... and keeps the text", inspect(r) =~ "no terminator", inspect(r))

    # never block: a frame whose length is more than the server sends
    {r, ms} = login([auth: "E" <> <<0::32, 500::32>> <> "short", hold: 5_000], 500)
    check("a short frame on an open link does not block", ms < 2_500, "#{ms} ms")
    check("... and keeps what came", inspect(r) =~ "short", inspect(r))

    # a length that cannot be right: no huge read, a clear error
    {r, _} = login(auth: "E" <> <<0::32, 0x7FFFFFFF::32>> <> "x")
    check("a length out of range gives an error", match?({:error, _}, r) and inspect(r) =~ "length", inspect(r))

    # an 'E' with no text at all
    {r, _} = login(auth: "E")
    check("an 'E' with no text says that the server gave no reason", inspect(r) =~ "no reason", inspect(r))

    # an 'E' in answer to the database step of the handshake
    {r, _} = login(refuse_op: 2, refuse_bytes: framed)
    check("a framed 'E' at the database step keeps the reason", inspect(r) =~ "does not exist", inspect(r))

    IO.puts("ALL #273 TESTS PASSED")
  end
end

Auth273Test.run()
