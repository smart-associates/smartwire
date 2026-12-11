# Regression test (#793): a DOUBLE or REAL Infinity, NaN, or a REAL near its
# maximum made the whole result fail with "malformed server message". Erlang
# cannot match an IEEE Infinity or NaN as a float, and a short REAL candidate
# above the float32 maximum raised when it was built.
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

one = fn type, size, payload ->
  d = struct!(SmartWire.Dbos, nulls_allowed: 0, fixed_fields_size: 0, num_fields: 1,
        fields: [%{type: type, size: size, offset: 0, phys: 0, fixed: true}])
  [v] = SmartWire.Dbos.decode_tuple(d, <<byte_size(payload)::signed-32, payload::binary>>, 1)
  v
end

dbl = fn bits -> one.(2, 8, <<bits::little-unsigned-64>>) end
sgl = fn bits -> one.(4, 4, <<bits::little-unsigned-32>>) end

check.("double_inf", dbl.(0x7FF0000000000000), "Infinity")
check.("double_neg_inf", dbl.(0xFFF0000000000000), "-Infinity")
check.("double_nan", dbl.(0x7FF8000000000000), "NaN")
check.("real_inf", sgl.(0x7F800000), "Infinity")
check.("real_neg_inf", sgl.(0xFF800000), "-Infinity")
check.("real_nan", sgl.(0x7FC00000), "NaN")
# 3.4028e38 as float32: the candidate 3.403e38 is above the float32 maximum
check.("real_near_max", sgl.(0x7F7FFF8B), "3.4028e38")
check.("real_max", sgl.(0x7F7FFFFF), "3.4028235e38")
check.("real_neg_max", sgl.(0xFF7FFFFF), "-3.4028235e38")
# normal values are unchanged
check.("double_normal", one.(2, 8, <<1.5::little-float-64>>), "1.5")
check.("double_whole", one.(2, 8, <<100.0::little-float-64>>), "100")
check.("real_normal", one.(4, 4, <<0.1::little-float-32>>), "0.1")
check.("real_whole", one.(4, 4, <<16_777_216.0::little-float-32>>), "16777216")
IO.puts("all ok")
