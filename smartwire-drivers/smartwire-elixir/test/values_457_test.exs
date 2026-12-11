# Regression test (#457): the Elixir driver returned wrong values and raised
# on a bad parameter.
#   DATE/TIMESTAMP before year 1 print as "0044-03-15 BC"
#   INTERVAL keeps the sign of the time part ("-1 day -02:00:00")
#   NCHAR(n) pads to n characters (the descriptor size is n, not 4 * n)
#   REAL prints as a single ("0.1"), not the widened double
#   a tuple, map, list or atom parameter returns {:error, reason} (it raised
#   Protocol.UndefinedError, or an atom was sent as text); bytes that are not
#   UTF-8 go as x'..' hex.
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

check = fn what, got, want ->
  if got == want do
    IO.puts("ok #{what}")
  else
    IO.puts("FAILED: #{what}: got #{inspect(got)}, want #{inspect(want)}")
    System.halt(1)
  end
end

one = fn type, size, payload, fixed ->
  d = struct!(SmartWire.Dbos, nulls_allowed: 0, fixed_fields_size: 0, num_fields: 1,
        fields: [%{type: type, size: size, offset: 0, phys: 0, fixed: fixed}])
  [v] = SmartWire.Dbos.decode_tuple(d, <<byte_size(payload)::signed-32, payload::binary>>, 1)
  v
end

varying = fn b -> <<(byte_size(b) + 2)::little-16, b::binary>> end
day = 86_400_000_000
hr = 3_600_000_000
iv = fn us, months -> one.(10, 12, <<us::little-signed-64, months::little-signed-32>>, true) end
j2000 = 2_451_545
# date2j(y, m, d) as the driver computes it (PostgreSQL date2j)
date2j = fn y, m, d ->
  m12 = div(m - 14, 12)
  div(1461 * (y + 4800 + m12), 4) + div(367 * (m - 2 - 12 * m12), 12) -
    div(3 * div(y + 4900 + m12, 100), 4) + d - 32075
end
date = fn y, m, d -> one.(6, 4, <<(date2j.(y, m, d) - j2000)::little-signed-32>>, true) end
ts = fn y, m, d, us -> one.(9, 8, <<((date2j.(y, m, d) - j2000) * day + us)::little-signed-64>>, true) end

check.("date_ad", date.(2024, 2, 29), "2024-02-29")
check.("date_bc", date.(-43, 3, 15), "0044-03-15 BC")
check.("date_year_one_bc", date.(0, 12, 31), "0001-12-31 BC")
check.("date_year_one", date.(1, 1, 1), "0001-01-01")
check.("timestamp_bc", ts.(-43, 3, 15, 12 * hr), "0044-03-15 12:00:00 BC")
check.("timestamp_ad", ts.(2024, 2, 29, 1_500_000), "2024-02-29 00:00:01.5")

check.("interval_negative_time_keeps_sign", iv.(-(day + 2 * hr), 0), "-1 day -02:00:00")
check.("interval_negative_fraction_only", iv.(-500_000, 0), "-00:00:00.5")
check.("interval_positive", iv.(day + 2 * hr, 0), "1 day 02:00:00")
check.("interval_days_plural", iv.(3 * day, 0), "3 days")
check.("interval_months", iv.(0, 14), "1 year 2 mons")
check.("interval_negative_months", iv.(0, -14), "-1 year -2 mons")
check.("interval_zero", iv.(0, 0), "00:00:00")

check.("nchar_padded_to_n_chars", one.(25, 6, varying.("abc"), false), "abc   ")
check.("nchar_counts_code_points", one.(25, 6, varying.("é€"), false), "é€    ")
check.("nchar_full", one.(25, 3, varying.("abc"), false), "abc")
check.("nvarchar_not_padded", one.(26, 6, varying.("abc"), false), "abc")

real = fn x -> one.(4, 4, <<x::little-float-32>>, true) end
check.("real_single_precision", real.(0.1), "0.1")
check.("real_exact", real.(1.5), "1.5")
check.("real_whole", real.(16_777_216.0), "16777216")
check.("real_negative", real.(-0.3), "-0.3")
check.("double_17_digits", one.(2, 8, <<1.0000000000000002::little-float-64>>, true), "1.0000000000000002")

# Parameters
check.("param_bytes_hex", SmartWire.literal(<<0, 255, 16>>), "x'00ff10'")
check.("param_string", SmartWire.literal("O'B"), "'O''B'")
check.("param_utf8_text", SmartWire.literal("é€"), "'é€'")
check.("param_date", SmartWire.literal(~D[2024-02-29]), "'2024-02-29'")
for bad <- [{1, 2}, %{a: 1}, [1, 2], :atom, self(), <<1::3>>] do
  r = SmartWire.query_params(nil, "select ?", [bad])
  check.("param_#{inspect(bad)}_returns_error", match?({:error, _}, r), true)
end
IO.puts("[OK] values_457_test")
