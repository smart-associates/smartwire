# The shape check of an external table DDL text (shared by the offline test
# and the live scripts). An earlier live run printed this DDL with an empty
# column list and an empty USING list while its other checks passed, so the
# check looks at the structure and not only at a few option words.
#
# ExtDdlShape.problems(text) returns the list of problems; [] is a good DDL:
#   - the statement starts with CREATE EXTERNAL TABLE "schema"."name";
#   - the column list holds at least one column (a quoted name and a type);
#   - the USING list holds DATAOBJECT with a path and at least one more option.
defmodule ExtDdlShape do
  def problems(text) when is_binary(text) do
    case Regex.run(~r/\ACREATE EXTERNAL TABLE "(?:[^"]|"")+"\."(?:[^"]|"")+"\n\(\n(.*?)\n\)\nUSING\n\(\n(.*)\n\);\z/s, text) do
      nil ->
        ["not the shape CREATE EXTERNAL TABLE name (columns) USING (options);: #{inspect(String.slice(text, 0, 200))}"]

      [_, cols, opts] ->
        col_lines = String.split(cols, "\n", trim: true)
        opt_lines = String.split(opts, "\n", trim: true)

        List.flatten([
          if(col_lines == [], do: ["the column list is empty"], else: []),
          if(Enum.any?(col_lines, &(not Regex.match?(~r/\A    "(?:[^"]|"")+" \S/, &1))),
            do: ["a column line has no quoted name and type: #{inspect(col_lines)}"], else: []),
          if(opt_lines == [], do: ["the USING list is empty"], else: []),
          if(not Enum.any?(opt_lines, &Regex.match?(~r/\A    DATAOBJECT \('.*'\)\z/, &1)),
            do: ["the USING list has no DATAOBJECT"], else: []),
          if(length(opt_lines) < 2, do: ["the USING list has only one option"], else: [])
        ])
    end
  end

  def problems(other), do: ["not a text: #{inspect(other)}"]
end
