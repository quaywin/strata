defmodule Strata.QueryBuilder do
  @moduledoc """
  Generates parameterized UPDATE, INSERT, and DELETE SQL statements from staged
  DataGrid changes for PostgreSQL (`$1`, `$2`), MySQL (`?`), and SQLite (`?`).
  """

  alias Strata.Adapter

  @type statement :: {String.t(), [term()]}

  @doc """
  Coerces an edited inline input string back toward the original cell's type or
  explicit SQL column type (`col_type`), leaving strings and explicit `nil` unchanged.
  """
  @spec coerce_value(term(), term()) :: term()
  def coerce_value(val, orig), do: coerce_value(val, orig, nil, [])

  @spec coerce_value(term(), term(), String.t() | nil, keyword()) :: term()
  def coerce_value(val, orig, col_type, opts \\ [])

  def coerce_value(nil, _orig, _col_type, _opts), do: nil

  def coerce_value(val, orig, col_type, opts) when is_binary(val) do
    driver = opts |> Keyword.get(:driver, :postgres) |> Adapter.normalize_driver()

    type_down =
      if is_binary(col_type), do: col_type |> String.trim() |> String.downcase(), else: nil

    case coerce_by_sql_type(val, type_down, driver) do
      {:ok, coerced} -> coerced
      :fallback -> coerce_by_sample_value(val, orig)
    end
  end

  def coerce_value(val, _orig, _col_type, _opts), do: val

  @doc """
  Extracts a `%{col_name => sql_type}` lookup map from `DataStore.get_schema_cache/3` info.
  """
  @spec column_type_map(String.t() | nil, String.t() | nil, String.t() | nil) :: %{
          String.t() => String.t()
        }
  def column_type_map(profile_id, schema, table_name)
      when is_binary(profile_id) and is_binary(table_name) do
    case Strata.DataStore.get_schema_cache(profile_id, schema, table_name) do
      {:ok, %{rows: rows}} when is_list(rows) ->
        Map.new(rows, fn
          [col, dtype | _] -> {to_string(col), to_string(dtype || "")}
          _ -> {"", ""}
        end)
        |> Map.delete("")

      _ ->
        %{}
    end
  end

  def column_type_map(_profile_id, _schema, _table_name), do: %{}

  defp coerce_by_sql_type(_val, nil, _driver), do: :fallback
  defp coerce_by_sql_type(_val, "", _driver), do: :fallback

  defp coerce_by_sql_type(val, type_down, driver) do
    trimmed = String.trim(val)

    cond do
      trimmed == "" ->
        :fallback

      type_down == "uuid" and driver == :postgres ->
        case parse_uuid_binary(trimmed) do
          {:ok, bin} -> {:ok, bin}
          :error -> :fallback
        end

      String.contains?(type_down, ["int", "serial"]) and
          not String.contains?(type_down, ["point", "interval"]) ->
        case Integer.parse(trimmed) do
          {int, ""} -> {:ok, int}
          _ -> :fallback
        end

      String.contains?(type_down, ["float", "double", "real"]) ->
        case Float.parse(trimmed) do
          {flt, ""} -> {:ok, flt}
          _ -> :fallback
        end

      String.contains?(type_down, ["numeric", "decimal"]) and driver in [:postgres, :mysql] ->
        if Code.ensure_loaded?(Decimal) do
          case Decimal.parse(trimmed) do
            {dec, ""} -> {:ok, dec}
            _ -> :fallback
          end
        else
          :fallback
        end

      String.contains?(type_down, "bool") ->
        case String.downcase(trimmed) do
          v when v in ["true", "1", "t", "yes"] -> {:ok, true}
          v when v in ["false", "0", "f", "no"] -> {:ok, false}
          _ -> :fallback
        end

      type_down == "date" and driver in [:postgres, :mysql] ->
        case Date.from_iso8601(trimmed) do
          {:ok, d} -> {:ok, d}
          _ -> :fallback
        end

      String.starts_with?(type_down, "time") and not String.starts_with?(type_down, "timestamp") and
          driver in [:postgres, :mysql] ->
        case Time.from_iso8601(trimmed) do
          {:ok, t} -> {:ok, t}
          _ -> :fallback
        end

      String.contains?(type_down, ["timestamp", "datetime"]) and driver in [:postgres, :mysql] ->
        iso = String.replace(trimmed, " ", "T")

        case DateTime.from_iso8601(iso) do
          {:ok, dt, _offset} ->
            {:ok, dt}

          _ ->
            case NaiveDateTime.from_iso8601(iso) do
              {:ok, ndt} -> {:ok, ndt}
              _ -> :fallback
            end
        end

      type_down in ["json", "jsonb"] and driver == :postgres ->
        case Jason.decode(trimmed) do
          {:ok, decoded} -> {:ok, decoded}
          _ -> :fallback
        end

      true ->
        :fallback
    end
  end

  defp coerce_by_sample_value(val, orig) do
    cond do
      is_integer(orig) ->
        case Integer.parse(String.trim(val)) do
          {int, ""} -> int
          _ -> val
        end

      is_float(orig) ->
        case Float.parse(String.trim(val)) do
          {flt, ""} -> flt
          _ -> val
        end

      is_boolean(orig) ->
        case String.downcase(String.trim(val)) do
          "true" -> true
          "1" -> true
          "false" -> false
          "0" -> false
          _ -> val
        end

      true ->
        val
    end
  end

  defp parse_uuid_binary(str) do
    hex = String.replace(str, "-", "")

    if byte_size(hex) == 32 do
      case Base.decode16(hex, case: :mixed) do
        {:ok, <<_::128>> = bin} -> {:ok, bin}
        _ -> :error
      end
    else
      :error
    end
  end

  @doc """
  Builds a parameterized `UPDATE` statement for a single modified row.
  """
  @spec build_update(
          atom() | String.t(),
          String.t(),
          [String.t()],
          [term()],
          %{non_neg_integer() => term()},
          [String.t()]
        ) :: {:ok, statement()} | {:error, term()}
  def build_update(_driver, _table, _columns, _orig_row, col_edits, _pk_cols)
      when map_size(col_edits) == 0 do
    {:error, :no_edits}
  end

  def build_update(driver, qualified_table, columns, orig_row, col_edits, pk_cols) do
    sorted_edits = col_edits |> Enum.sort_by(fn {c_idx, _val} -> c_idx end)

    {set_clauses, set_params, next_idx} =
      Enum.reduce(sorted_edits, {[], [], 1}, fn {c_idx, new_val}, {clauses, params, idx} ->
        col_name = Enum.at(columns, c_idx)
        q_col = Adapter.quote_identifier(driver, col_name)
        {clauses ++ ["#{q_col} = #{placeholder(driver, idx)}"], params ++ [new_val], idx + 1}
      end)

    case build_where(driver, columns, orig_row, pk_cols, next_idx) do
      {:ok, where_sql, where_params} ->
        sql =
          "UPDATE #{qualified_table} SET #{Enum.join(set_clauses, ", ")} WHERE #{where_sql};"

        {:ok, {sql, set_params ++ where_params}}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Builds a parameterized `INSERT` statement for a newly staged row.
  Omits `nil` columns so auto-increment / DEFAULT values apply cleanly; falls back
  to `DEFAULT VALUES` (or `() VALUES ()` on MySQL) if all cells are `nil`.
  """
  @spec build_insert(atom() | String.t(), String.t(), [String.t()], [term()]) ::
          {:ok, statement()} | {:error, term()}
  def build_insert(_driver, _table, [], _new_row), do: {:error, :no_columns}

  def build_insert(driver, qualified_table, columns, new_row) do
    non_nil_pairs =
      columns
      |> Enum.zip(new_row)
      |> Enum.reject(fn {_col, val} -> is_nil(val) end)

    if non_nil_pairs == [] do
      sql =
        if Adapter.normalize_driver(driver) == :mysql do
          "INSERT INTO #{qualified_table} () VALUES ();"
        else
          "INSERT INTO #{qualified_table} DEFAULT VALUES;"
        end

      {:ok, {sql, []}}
    else
      {cols_sql, placeholders, params} =
        non_nil_pairs
        |> Enum.with_index(1)
        |> Enum.reduce({[], [], []}, fn {{col, val}, idx}, {c_acc, p_acc, v_acc} ->
          q_col = Adapter.quote_identifier(driver, col)
          {c_acc ++ [q_col], p_acc ++ [placeholder(driver, idx)], v_acc ++ [val]}
        end)

      sql =
        "INSERT INTO #{qualified_table} (#{Enum.join(cols_sql, ", ")}) VALUES (#{Enum.join(placeholders, ", ")});"

      {:ok, {sql, params}}
    end
  end

  @doc """
  Builds a parameterized `DELETE` statement for a row marked for deletion.
  Uses `pk_cols` when available, otherwise matches all columns of the original row.
  """
  @spec build_delete(atom() | String.t(), String.t(), [String.t()], [term()], [String.t()]) ::
          {:ok, statement()} | {:error, term()}
  def build_delete(driver, qualified_table, columns, orig_row, pk_cols) do
    case build_where(driver, columns, orig_row, pk_cols, 1) do
      {:ok, where_sql, where_params} ->
        {:ok, {"DELETE FROM #{qualified_table} WHERE #{where_sql};", where_params}}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Compiles all staged edits, inserts, and deletes into an ordered list of
  parameterized `{sql, params}` statements suitable for transaction execution.
  Rows marked for deletion skip any staged cell edits on that same row.
  """
  @spec build_batch(atom() | String.t(), String.t(), [String.t()], [[term()]], keyword()) ::
          {:ok, [statement()]} | {:error, term()}
  def build_batch(driver, qualified_table, columns, rows, opts \\ []) do
    pending_edits = Keyword.get(opts, :pending_edits, %{})
    pending_inserts = Keyword.get(opts, :pending_inserts, [])
    pending_deletes = Keyword.get(opts, :pending_deletes, MapSet.new())
    pk_cols = Keyword.get(opts, :primary_keys, [])

    edits_by_row =
      pending_edits
      |> Enum.reject(fn {{r_idx, _c_idx}, _edit} -> MapSet.member?(pending_deletes, r_idx) end)
      |> Enum.group_by(
        fn {{r_idx, _c_idx}, _edit} -> r_idx end,
        fn {{_r_idx, c_idx}, edit} -> {c_idx, edit.new} end
      )
      |> Enum.sort_by(fn {r_idx, _} -> r_idx end)

    update_results =
      Enum.map(edits_by_row, fn {r_idx, col_pairs} ->
        orig_row = Enum.at(rows, r_idx, [])
        build_update(driver, qualified_table, columns, orig_row, Map.new(col_pairs), pk_cols)
      end)

    insert_results =
      Enum.map(pending_inserts, fn new_row ->
        build_insert(driver, qualified_table, columns, new_row)
      end)

    delete_results =
      pending_deletes
      |> Enum.sort()
      |> Enum.map(fn r_idx ->
        orig_row = Enum.at(rows, r_idx, [])
        build_delete(driver, qualified_table, columns, orig_row, pk_cols)
      end)

    all = update_results ++ insert_results ++ delete_results

    case Enum.find(all, &match?({:error, _}, &1)) do
      {:error, reason} -> {:error, reason}
      nil -> {:ok, Enum.map(all, fn {:ok, stmt} -> stmt end)}
    end
  end

  @filter_ops [:contains, :starts_with, :=, :!=, :>, :<, :>=, :<=, :is_null, :is_not_null]

  @doc """
  Returns the ordered list of structured filter operators supported by the Filter Bar.
  """
  @spec filter_operators() :: [atom()]
  def filter_operators, do: @filter_ops

  @doc """
  Returns the human-readable UI label for a filter operator atom.
  """
  @spec operator_label(atom()) :: String.t()
  def operator_label(:contains), do: "contains"
  def operator_label(:starts_with), do: "starts with"
  def operator_label(:=), do: "="
  def operator_label(:!=), do: "!="
  def operator_label(:>), do: ">"
  def operator_label(:<), do: "<"
  def operator_label(:>=), do: ">="
  def operator_label(:<=), do: "<="
  def operator_label(:is_null), do: "IS NULL"
  def operator_label(:is_not_null), do: "IS NOT NULL"
  def operator_label(other), do: to_string(other)

  @doc """
  Builds a parameterized `SELECT * FROM ... WHERE ...` query from either a visual
  builder filter (`%{mode: :builder, column: ..., op: ..., value: ...}`) or a raw
  SQL WHERE expression (`%{mode: :raw, raw_where: ...}`).

  Supports `* All` cross-column search using driver-safe text casting and `ESCAPE '!'`.
  """
  @spec build_filter_select(atom() | String.t(), String.t(), [String.t()], map(), keyword()) ::
          {:ok, statement()} | {:error, term()}
  def build_filter_select(driver, qualified_table, columns, filter_spec, opts \\ []) do
    order_by = Keyword.get(opts, :order_by)
    limit = Keyword.get(opts, :limit, 200)
    offset = Keyword.get(opts, :offset, 0)
    sample_row = Keyword.get(opts, :sample_row, [])
    column_types = Keyword.get(opts, :column_types, %{})

    order_sql =
      case order_by do
        {col, dir} when is_binary(col) and dir in [:asc, :desc] ->
          " ORDER BY #{Adapter.quote_identifier(driver, col)} #{if dir == :asc, do: "ASC", else: "DESC"}"

        _ ->
          ""
      end

    limit_sql = if is_integer(limit) and limit > 0, do: " LIMIT #{limit}", else: ""
    offset_sql = if is_integer(offset) and offset > 0, do: " OFFSET #{offset}", else: ""

    case build_filter_where(driver, columns, filter_spec, sample_row, column_types) do
      {:ok, "", []} ->
        {:ok, {"SELECT * FROM #{qualified_table}#{order_sql}#{limit_sql}#{offset_sql};", []}}

      {:ok, where_sql, params} ->
        {:ok,
         {"SELECT * FROM #{qualified_table} WHERE #{where_sql}#{order_sql}#{limit_sql}#{offset_sql};",
          params}}

      {:error, _} = err ->
        err
    end
  end

  defp build_filter_where(_driver, _columns, %{mode: :raw, raw_where: raw}, _sample_row, _types) do
    trimmed = String.trim(to_string(raw || ""))
    {:ok, trimmed, []}
  end

  defp build_filter_where(
         driver,
         columns,
         %{mode: :builder, column: col, op: op, value: val},
         sample_row,
         column_types
       ) do
    norm_driver = Adapter.normalize_driver(driver)
    val_str = to_string(val || "")

    cond do
      op == :is_null and col not in ["* All", nil, ""] ->
        {:ok, "#{Adapter.quote_identifier(driver, col)} IS NULL", []}

      op == :is_not_null and col not in ["* All", nil, ""] ->
        {:ok, "#{Adapter.quote_identifier(driver, col)} IS NOT NULL", []}

      col in ["* All", nil, ""] ->
        build_all_columns_where(driver, norm_driver, columns, op, val_str)

      true ->
        build_single_column_where(
          driver,
          norm_driver,
          columns,
          col,
          op,
          val,
          sample_row,
          column_types
        )
    end
  end

  defp build_all_columns_where(_driver, _norm_driver, [], _op, _val_str),
    do: {:error, :no_columns}

  defp build_all_columns_where(driver, norm_driver, columns, op, val_str) do
    if String.trim(val_str) == "" and op not in [:is_null, :is_not_null] do
      {:ok, "", []}
    else
      case op do
        :is_null ->
          clauses = Enum.map(columns, &"#{Adapter.quote_identifier(driver, &1)} IS NULL")
          {:ok, "(" <> Enum.join(clauses, " OR ") <> ")", []}

        :is_not_null ->
          clauses = Enum.map(columns, &"#{Adapter.quote_identifier(driver, &1)} IS NOT NULL")
          {:ok, "(" <> Enum.join(clauses, " OR ") <> ")", []}

        _ ->
          {pattern, like_mode?} =
            case op do
              :starts_with -> {escape_like(val_str) <> "%", true}
              := -> {val_str, false}
              _ -> {"%" <> escape_like(val_str) <> "%", true}
            end

          clauses =
            Enum.map(columns, fn col_name ->
              casted = cast_as_text(norm_driver, Adapter.quote_identifier(driver, col_name))
              ph = placeholder(driver, 1)

              if like_mode? do
                "#{casted} #{like_keyword(norm_driver)} #{ph} ESCAPE '!'"
              else
                "#{casted} = #{ph}"
              end
            end)

          params =
            if norm_driver == :postgres,
              do: [pattern],
              else: List.duplicate(pattern, length(columns))

          {:ok, "(" <> Enum.join(clauses, " OR ") <> ")", params}
      end
    end
  end

  defp build_single_column_where(
         driver,
         norm_driver,
         columns,
         col,
         op,
         val,
         sample_row,
         column_types
       ) do
    q_col = Adapter.quote_identifier(driver, col)
    ph = placeholder(driver, 1)

    case op do
      :contains ->
        val_str = to_string(val || "")

        if val_str == "" do
          {:ok, "", []}
        else
          casted = cast_as_text(norm_driver, q_col)

          {:ok, "#{casted} #{like_keyword(norm_driver)} #{ph} ESCAPE '!'",
           ["%" <> escape_like(val_str) <> "%"]}
        end

      :starts_with ->
        val_str = to_string(val || "")

        if val_str == "" do
          {:ok, "", []}
        else
          casted = cast_as_text(norm_driver, q_col)

          {:ok, "#{casted} #{like_keyword(norm_driver)} #{ph} ESCAPE '!'",
           [escape_like(val_str) <> "%"]}
        end

      op when op in [:=, :!=, :>, :<, :>=, :<=] ->
        if is_nil(val) and op == := do
          {:ok, "#{q_col} IS NULL", []}
        else
          col_idx = Enum.find_index(columns, &(to_string(&1) == col))
          sample_val = if col_idx, do: Enum.at(sample_row, col_idx), else: nil
          col_type = Map.get(column_types || %{}, col)
          coerced = coerce_value(val, sample_val, col_type, driver: norm_driver)
          sql_op = Atom.to_string(op)
          {:ok, "#{q_col} #{sql_op} #{ph}", [coerced]}
        end

      _ ->
        {:error, :unsupported_operator}
    end
  end

  defp cast_as_text(:mysql, q_col), do: "CAST(#{q_col} AS CHAR)"
  defp cast_as_text(_driver, q_col), do: "CAST(#{q_col} AS TEXT)"

  defp like_keyword(:postgres), do: "ILIKE"
  defp like_keyword(_driver), do: "LIKE"

  defp escape_like(str) do
    str
    |> String.replace("!", "!!")
    |> String.replace("%", "!%")
    |> String.replace("_", "!_")
  end

  defp build_where(driver, columns, orig_row, pk_cols, start_idx) do
    target_pairs =
      if is_list(pk_cols) and pk_cols != [] do
        columns
        |> Enum.zip(orig_row)
        |> Enum.filter(fn {col, _val} -> col in pk_cols end)
      else
        Enum.zip(columns, orig_row)
      end

    if target_pairs == [] do
      {:error, :missing_where_columns}
    else
      {clauses, params, _next_idx} =
        Enum.reduce(target_pairs, {[], [], start_idx}, fn {col, val}, {c_acc, v_acc, idx} ->
          q_col = Adapter.quote_identifier(driver, col)

          if is_nil(val) do
            {c_acc ++ ["#{q_col} IS NULL"], v_acc, idx}
          else
            {c_acc ++ ["#{q_col} = #{placeholder(driver, idx)}"], v_acc ++ [val], idx + 1}
          end
        end)

      {:ok, Enum.join(clauses, " AND "), params}
    end
  end

  defp placeholder(driver, idx) do
    if Adapter.normalize_driver(driver) == :postgres, do: "$#{idx}", else: "?"
  end

  @doc """
  Wraps a single `SELECT` / `WITH ... SELECT` statement lacking a top-level `LIMIT`
  (or `FETCH FIRST/NEXT` / `FOR UPDATE`) into a paginated derived-table query requesting
  `limit + 1` rows so callers can detect `has_more` without running `COUNT(*)`.

  Returns `{:paginated, wrapped_sql, limit}` or `:passthrough`.
  """
  @spec paginate_select_query(String.t(), pos_integer(), non_neg_integer()) ::
          {:paginated, String.t(), pos_integer()} | :passthrough
  def paginate_select_query(sql, limit \\ 100, offset \\ 0)
      when is_binary(sql) and is_integer(limit) and limit > 0 and is_integer(offset) and
             offset >= 0 do
    case analyze_single_statement(sql) do
      nil ->
        :passthrough

      {body, top_level_text} ->
        stripped = strip_leading_sql_comments(body)

        if Regex.match?(~r/^(?:SELECT|WITH)\b/i, stripped) and
             not has_top_level_limit_or_lock_text?(top_level_text) and
             Strata.Core.SafeMode.classify_sql(body).read_only? do
          wrapped = "SELECT * FROM (#{body}) AS _strata_page LIMIT #{limit + 1} OFFSET #{offset}"
          {:paginated, wrapped, limit}
        else
          :passthrough
        end
    end
  end

  defp analyze_single_statement(sql) do
    trimmed = String.trim(sql)

    if trimmed == "" do
      nil
    else
      {semis, top_level_text} = scan_sql_single_pass(sql)

      cond do
        semis == [] ->
          {trimmed, top_level_text}

        length(semis) == 1 ->
          pos = hd(semis)
          after_semi = sql |> binary_part(pos + 1, byte_size(sql) - pos - 1) |> String.trim()

          if after_semi == "" do
            body = sql |> binary_part(0, pos) |> String.trim()
            if body == "", do: nil, else: {body, top_level_text}
          else
            nil
          end

        true ->
          nil
      end
    end
  end

  defp has_top_level_limit_or_lock_text?(top_level_text) do
    Regex.match?(
      ~r/\b(?:LIMIT\s+\d+|LIMIT\s+ALL|FETCH\s+(?:FIRST|NEXT)\b|INTO\s+OUTFILE\b|FOR\s+(?:UPDATE|SHARE)\b)/i,
      top_level_text
    )
  end

  defp strip_leading_sql_comments(sql) do
    sql
    |> String.trim_leading()
    |> do_strip_leading_comments()
  end

  defp do_strip_leading_comments(sql) do
    cond do
      String.starts_with?(sql, "--") ->
        case String.split(sql, "\n", parts: 2) do
          [_line, rest] -> rest |> String.trim_leading() |> do_strip_leading_comments()
          [_line] -> ""
        end

      String.starts_with?(sql, "/*") ->
        case String.split(sql, "*/", parts: 2) do
          [_comment, rest] -> rest |> String.trim_leading() |> do_strip_leading_comments()
          [_unclosed] -> ""
        end

      true ->
        sql
    end
  end

  defp scan_sql_single_pass(sql) do
    do_scan_bin(sql, 0, [], [], 0, :top)
  end

  defp do_scan_bin("", _pos, semis, top_acc, _depth, _mode) do
    {Enum.reverse(semis), top_acc |> Enum.reverse() |> IO.iodata_to_binary()}
  end

  defp do_scan_bin(<<?\n, rest::binary>>, pos, semis, top_acc, depth, :line_comment) do
    next_top = if depth == 0, do: [?\n | top_acc], else: top_acc
    do_scan_bin(rest, pos + 1, semis, next_top, depth, :top)
  end

  defp do_scan_bin(<<_, rest::binary>>, pos, semis, top_acc, depth, :line_comment) do
    do_scan_bin(rest, pos + 1, semis, top_acc, depth, :line_comment)
  end

  defp do_scan_bin(<<"*/", rest::binary>>, pos, semis, top_acc, depth, :block_comment) do
    next_top = if depth == 0, do: [?\s | top_acc], else: top_acc
    do_scan_bin(rest, pos + 2, semis, next_top, depth, :top)
  end

  defp do_scan_bin(<<_, rest::binary>>, pos, semis, top_acc, depth, :block_comment) do
    do_scan_bin(rest, pos + 1, semis, top_acc, depth, :block_comment)
  end

  defp do_scan_bin(<<"''", rest::binary>>, pos, semis, top_acc, depth, :single_quote) do
    do_scan_bin(rest, pos + 2, semis, top_acc, depth, :single_quote)
  end

  defp do_scan_bin(<<?', rest::binary>>, pos, semis, top_acc, depth, :single_quote) do
    next_top = if depth == 0, do: [?\s | top_acc], else: top_acc
    do_scan_bin(rest, pos + 1, semis, next_top, depth, :top)
  end

  defp do_scan_bin(<<_, rest::binary>>, pos, semis, top_acc, depth, :single_quote) do
    do_scan_bin(rest, pos + 1, semis, top_acc, depth, :single_quote)
  end

  defp do_scan_bin(<<"\"\"", rest::binary>>, pos, semis, top_acc, depth, :double_quote) do
    do_scan_bin(rest, pos + 2, semis, top_acc, depth, :double_quote)
  end

  defp do_scan_bin(<<?", rest::binary>>, pos, semis, top_acc, depth, :double_quote) do
    next_top = if depth == 0, do: [?\s | top_acc], else: top_acc
    do_scan_bin(rest, pos + 1, semis, next_top, depth, :top)
  end

  defp do_scan_bin(<<_, rest::binary>>, pos, semis, top_acc, depth, :double_quote) do
    do_scan_bin(rest, pos + 1, semis, top_acc, depth, :double_quote)
  end

  defp do_scan_bin(<<"``", rest::binary>>, pos, semis, top_acc, depth, :backtick) do
    do_scan_bin(rest, pos + 2, semis, top_acc, depth, :backtick)
  end

  defp do_scan_bin(<<?`, rest::binary>>, pos, semis, top_acc, depth, :backtick) do
    next_top = if depth == 0, do: [?\s | top_acc], else: top_acc
    do_scan_bin(rest, pos + 1, semis, next_top, depth, :top)
  end

  defp do_scan_bin(<<_, rest::binary>>, pos, semis, top_acc, depth, :backtick) do
    do_scan_bin(rest, pos + 1, semis, top_acc, depth, :backtick)
  end

  defp do_scan_bin(<<"--", rest::binary>>, pos, semis, top_acc, depth, :top) do
    do_scan_bin(rest, pos + 2, semis, top_acc, depth, :line_comment)
  end

  defp do_scan_bin(<<"/*", rest::binary>>, pos, semis, top_acc, depth, :top) do
    do_scan_bin(rest, pos + 2, semis, top_acc, depth, :block_comment)
  end

  defp do_scan_bin(<<?', rest::binary>>, pos, semis, top_acc, depth, :top) do
    do_scan_bin(rest, pos + 1, semis, top_acc, depth, :single_quote)
  end

  defp do_scan_bin(<<?", rest::binary>>, pos, semis, top_acc, depth, :top) do
    do_scan_bin(rest, pos + 1, semis, top_acc, depth, :double_quote)
  end

  defp do_scan_bin(<<?`, rest::binary>>, pos, semis, top_acc, depth, :top) do
    do_scan_bin(rest, pos + 1, semis, top_acc, depth, :backtick)
  end

  defp do_scan_bin(<<?(, rest::binary>>, pos, semis, top_acc, depth, :top) do
    do_scan_bin(rest, pos + 1, semis, top_acc, depth + 1, :top)
  end

  defp do_scan_bin(<<?), rest::binary>>, pos, semis, top_acc, depth, :top) do
    do_scan_bin(rest, pos + 1, semis, top_acc, max(0, depth - 1), :top)
  end

  defp do_scan_bin(<<?;, rest::binary>>, pos, semis, top_acc, depth, :top) do
    do_scan_bin(rest, pos + 1, [pos | semis], top_acc, depth, :top)
  end

  defp do_scan_bin(<<byte, rest::binary>>, pos, semis, top_acc, depth, :top) do
    next_top = if depth == 0, do: [byte | top_acc], else: top_acc
    do_scan_bin(rest, pos + 1, semis, next_top, depth, :top)
  end
end
