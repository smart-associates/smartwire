# Live #1072: Kerberos login through the helper program, on each host of
# SMARTWIRE_TEST_KRB_HOSTS. A host must be the name that the service
# principal of the server has (Kerberos needs the name, never an address).
# The test needs a Kerberos ticket of SMARTWIRE_TEST_KRB_USER (kinit first;
# KRB5CCNAME names the ticket cache) and the built helper program.
#   cc -O2 -o /tmp/smartwire-gss-helper c_src/smartwire_gss_helper.c -ldl
#   SMARTWIRE_GSS_HELPER=/tmp/smartwire-gss-helper KRB5CCNAME=FILE:/path \
#   SMARTWIRE_TEST_KRB_HOSTS="hostA,hostB" SMARTWIRE_TEST_KRB_USER=.. SMARTWIRE_TEST_KRB_DB=.. \
#   elixir test/kerberos_1072_live.exs
# Optional: SMARTWIRE_TEST_USER (a user with a password login): with
# kerberos: true the driver must refuse its login and send no password.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)

hosts = (System.get_env("SMARTWIRE_TEST_KRB_HOSTS") || "") |> String.split(",", trim: true)
user = System.get_env("SMARTWIRE_TEST_KRB_USER")
db = System.get_env("SMARTWIRE_TEST_KRB_DB")

if hosts == [] or user in [nil, ""] or db in [nil, ""] or System.get_env("SMARTWIRE_GSS_HELPER") in [nil, ""] do
  IO.puts("set SMARTWIRE_TEST_KRB_HOSTS, SMARTWIRE_TEST_KRB_USER, SMARTWIRE_TEST_KRB_DB and SMARTWIRE_GSS_HELPER")
  System.halt(2)
end

Logger.configure(level: :error)

fails =
  hosts
  |> Enum.with_index(1)
  |> Enum.map(fn {h, i} ->
    check = fn name, ok?, detail ->
      IO.puts("#{if ok?, do: "ok  ", else: "FAIL"} host#{i} #{name}#{if ok?, do: "", else: " " <> detail}")
      if ok?, do: 0, else: 1
    end

    plain = SmartWire.connect(host: h, database: db, user: user, kerberos: true)

    f1 =
      case plain do
        {:ok, c} ->
          r = SmartWire.query(c, "SELECT CURRENT_USER")
          SmartWire.close(c)
          who = case r do {:ok, %{rows: [[w]]}} -> String.trim(w); _ -> nil end
          check.("Kerberos login, cleartext session: CURRENT_USER is the Kerberos user",
                 is_binary(who) and String.upcase(who) |> String.starts_with?(String.upcase(user)), inspect(r))

        {:error, m} ->
          check.("Kerberos login, cleartext session", false, m)
      end

    f2 =
      case SmartWire.connect(host: h, database: db, user: user, kerberos: true, security_level: 3) do
        {:ok, c} ->
          ok = c.transport == :ssl and match?({:ok, %{rows: [["1"]]}}, SmartWire.query(c, "SELECT 1"))
          SmartWire.close(c)
          check.("Kerberos login over TLS (security_level 3)", ok, "transport #{inspect(c.transport)}")

        {:error, m} ->
          check.("Kerberos login over TLS (security_level 3)", false, m)
      end

    # No ticket: the helper says so, and the driver sends no login data.
    cc = System.get_env("KRB5CCNAME")
    System.put_env("KRB5CCNAME", "FILE:/nonexistent/smartwire-no-ticket")
    r = SmartWire.connect(host: h, database: db, user: user, kerberos: true)
    if cc, do: System.put_env("KRB5CCNAME", cc), else: System.delete_env("KRB5CCNAME")
    f3 = check.("no ticket: a clear error, no login", match?({:error, "Kerberos: no Kerberos ticket" <> _}, r), inspect(r))

    f4 =
      case System.get_env("SMARTWIRE_TEST_USER") do
        v when v in [nil, ""] ->
          0

        pw_user ->
          r = SmartWire.connect(host: h, database: db, user: pw_user, kerberos: true)
          check.("a password user with kerberos: true is refused, with no password fallback",
                 match?({:error, "kerberos: true was given, but the server asks for a password login" <> _}, r), inspect(r))
      end

    f1 + f2 + f3 + f4
  end)
  |> Enum.sum()

if fails > 0 do
  IO.puts("LIVE #1072 FAILED: #{fails}")
  System.halt(1)
end

IO.puts("LIVE #1072 OK")
