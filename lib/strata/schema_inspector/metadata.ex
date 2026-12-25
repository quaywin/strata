defmodule Strata.SchemaInspector.Metadata do
  @moduledoc """
  Detailed table structure inspection (`fetch_table_schema`), ERD schema graph extraction
  (`fetch_schema_graph`), and bulk column prefetching (`fetch_all_columns`) across
  PostgreSQL, MySQL, and SQLite.
  """

  alias Strata.{ConnectionProfile, ConnectionWorker}

  @doc """
  Inspects detailed table schema (columns, types, nullability, defaults, PK/FK keys)
  for `table_name` via the isolated `:control` worker or an explicit worker PID.
  """
  @spec fetch_table_schema(ConnectionProfile.t() | pid() | atom(), String.t(), keyword()) ::
          {:ok,
           %{
             columns: [String.t()],
             rows: [list()],
             primary_keys: [String.t()],
             foreign_keys: map()
           }}
          | {:error, term()}
  def fetch_table_schema(profile_or_worker, table_name, opts \\ [])

  def fetch_table_schema(%ConnectionProfile{} = profile, table_name, opts) do
    schema = Keyword.get(opts, :schema)

    case ConnectionWorker.with_control_worker(profile, fn worker ->
           fetch_table_schema_with_worker(worker, profile.driver, table_name, schema)
         end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  def fetch_table_schema(worker, table_name, opts) do
    driver = Keyword.get_lazy(opts, :driver, fn -> ConnectionWorker.get_driver(worker) end)
    schema = Keyword.get(opts, :schema)
    fetch_table_schema_with_worker(worker, driver, table_name, schema)
  end

  defp fetch_table_schema_with_worker(worker, driver, table_name, schema) do
    headers = ["Column", "Type", "Nullable", "Default", "Key", "Extra"]

    case Strata.Adapter.normalize_driver(driver) do
      :sqlite ->
        q_table = Strata.Adapter.quote_identifier(:sqlite, table_name)

        with {:ok, %{rows: info_rows}} <-
               ConnectionWorker.execute_query(worker, "PRAGMA table_info(#{q_table});") do
          fk_map = sqlite_foreign_keys(worker, q_table)

          primary_keys =
            info_rows
            |> Enum.filter(fn row ->
              pk = Enum.at(row, 5, 0)
              is_integer(pk) and pk > 0
            end)
            |> Enum.sort_by(fn row -> Enum.at(row, 5, 0) end)
            |> Enum.map(fn row -> to_string(Enum.at(row, 1)) end)

          rows =
            Enum.map(info_rows, fn [_cid, name, type, notnull, dflt, pk | _] ->
              name_str = to_string(name)
              type_str = to_string(type || "")
              nullable = if notnull == 1, do: "NO", else: "YES"
              dflt_str = if is_nil(dflt), do: nil, else: to_string(dflt)
              fk_target = Map.get(fk_map, name_str)

              key_badge =
                cond do
                  is_integer(pk) and pk > 0 -> "PRI"
                  fk_target != nil -> "FK"
                  true -> ""
                end

              extra = format_fk_note(fk_target, nil)
              [name_str, type_str, nullable, dflt_str, key_badge, extra]
            end)

          {:ok, %{columns: headers, rows: rows, primary_keys: primary_keys, foreign_keys: fk_map}}
        end

      :postgres ->
        pg_schema = if is_binary(schema) and schema != "", do: schema, else: "public"

        col_sql = """
        SELECT a.attname AS column_name,
               pg_catalog.format_type(a.atttypid, a.atttypmod) AS data_type,
               CASE WHEN a.attnotnull THEN 'NO' ELSE 'YES' END AS is_nullable,
               pg_catalog.pg_get_expr(ad.adbin, ad.adrelid) AS column_default,
               COALESCE(
                 (SELECT CASE c.contype
                           WHEN 'p' THEN 'PRI'
                           WHEN 'f' THEN 'FK'
                           WHEN 'u' THEN 'UNI'
                           ELSE ''
                         END
                  FROM pg_catalog.pg_constraint c
                  WHERE c.conrelid = cl.oid
                    AND a.attnum = ANY(c.conkey)
                    AND c.contype IN ('p', 'f', 'u')
                  ORDER BY CASE c.contype
                             WHEN 'p' THEN 1
                             WHEN 'f' THEN 2
                             ELSE 3
                           END
                  LIMIT 1),
                 ''
               ) AS key_type
        FROM pg_catalog.pg_class cl
        JOIN pg_catalog.pg_namespace ns ON ns.oid = cl.relnamespace
        JOIN pg_catalog.pg_attribute a ON a.attrelid = cl.oid
        LEFT JOIN pg_catalog.pg_attrdef ad ON ad.adrelid = cl.oid AND ad.adnum = a.attnum
        WHERE ns.nspname = $1
          AND cl.relname = $2
          AND cl.relkind IN ('r', 'p', 'v', 'm')
          AND a.attnum > 0
          AND NOT a.attisdropped
        ORDER BY a.attnum;
        """

        fk_sql = """
        SELECT a.attname AS column_name,
               ref_ns.nspname AS ref_schema,
               ref_cl.relname AS ref_table,
               ref_a.attname AS ref_column
        FROM pg_catalog.pg_constraint c
        JOIN pg_catalog.pg_class cl ON cl.oid = c.conrelid
        JOIN pg_catalog.pg_namespace ns ON ns.oid = cl.relnamespace
        JOIN pg_catalog.pg_class ref_cl ON ref_cl.oid = c.confrelid
        JOIN pg_catalog.pg_namespace ref_ns ON ref_ns.oid = ref_cl.relnamespace
        JOIN LATERAL unnest(c.conkey) WITH ORDINALITY AS src(attnum, ord) ON true
        JOIN LATERAL unnest(c.confkey) WITH ORDINALITY AS tgt(attnum, ord) ON tgt.ord = src.ord
        JOIN pg_catalog.pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = src.attnum
        JOIN pg_catalog.pg_attribute ref_a ON ref_a.attrelid = c.confrelid AND ref_a.attnum = tgt.attnum
        WHERE c.contype = 'f'
          AND ns.nspname = $1
          AND cl.relname = $2
        ORDER BY c.conname, src.ord;
        """

        case ConnectionWorker.execute_query(worker, col_sql, [pg_schema, table_name]) do
          {:ok, %{rows: pg_rows}} ->
            fk_map =
              case ConnectionWorker.execute_query(worker, fk_sql, [pg_schema, table_name]) do
                {:ok, %{rows: fk_rows}} ->
                  Map.new(fk_rows, fn [col, ref_s, ref_t, ref_c] ->
                    {to_string(col),
                     %{
                       schema: to_string(ref_s),
                       table: to_string(ref_t),
                       column: to_string(ref_c)
                     }}
                  end)

                _ ->
                  %{}
              end

            rows =
              Enum.map(pg_rows, fn [name, dtype, nullable, dflt, key_type] ->
                name_str = to_string(name)
                fk_target = Map.get(fk_map, name_str)

                [
                  name_str,
                  to_string(dtype || ""),
                  to_string(nullable || "YES"),
                  if(is_nil(dflt), do: nil, else: to_string(dflt)),
                  to_string(key_type || ""),
                  format_fk_note(fk_target, pg_schema)
                ]
              end)

            primary_keys =
              rows
              |> Enum.filter(fn [_, _, _, _, key_type, _] -> key_type == "PRI" end)
              |> Enum.map(&hd/1)

            {:ok,
             %{columns: headers, rows: rows, primary_keys: primary_keys, foreign_keys: fk_map}}

          {:error, reason} ->
            {:error, reason}
        end

      :mysql ->
        target_schema = if is_binary(schema) and schema != "", do: schema, else: ""

        col_sql = """
        SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, COLUMN_KEY, EXTRA
        FROM information_schema.columns
        WHERE TABLE_SCHEMA = COALESCE(NULLIF(?, ''), DATABASE()) AND TABLE_NAME = ?
        ORDER BY ORDINAL_POSITION;
        """

        fk_sql = """
        SELECT COLUMN_NAME, REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME
        FROM information_schema.KEY_COLUMN_USAGE
        WHERE TABLE_SCHEMA = COALESCE(NULLIF(?, ''), DATABASE())
          AND TABLE_NAME = ?
          AND REFERENCED_TABLE_NAME IS NOT NULL
        ORDER BY ORDINAL_POSITION;
        """

        case ConnectionWorker.execute_query(worker, col_sql, [target_schema, table_name]) do
          {:ok, %{rows: my_rows}} ->
            fk_map =
              case ConnectionWorker.execute_query(worker, fk_sql, [target_schema, table_name]) do
                {:ok, %{rows: fk_rows}} ->
                  Map.new(fk_rows, fn [col, ref_s, ref_t, ref_c] ->
                    {to_string(col),
                     %{
                       schema: if(is_nil(ref_s), do: nil, else: to_string(ref_s)),
                       table: to_string(ref_t),
                       column: to_string(ref_c)
                     }}
                  end)

                _ ->
                  %{}
              end

            rows =
              Enum.map(my_rows, fn [name, dtype, nullable, dflt, key_type, extra] ->
                name_str = to_string(name)
                fk_note = format_fk_note(Map.get(fk_map, name_str), target_schema)
                base_extra = to_string(extra || "")

                combined_extra =
                  cond do
                    fk_note == "" -> base_extra
                    base_extra == "" -> fk_note
                    true -> "#{base_extra} · #{fk_note}"
                  end

                [
                  name_str,
                  to_string(dtype || ""),
                  to_string(nullable || "YES"),
                  if(is_nil(dflt), do: nil, else: to_string(dflt)),
                  to_string(key_type || ""),
                  combined_extra
                ]
              end)

            primary_keys =
              rows
              |> Enum.filter(fn [_, _, _, _, key_type, _] -> key_type == "PRI" end)
              |> Enum.map(&hd/1)

            {:ok,
             %{columns: headers, rows: rows, primary_keys: primary_keys, foreign_keys: fk_map}}

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:error, :unsupported_driver}
    end
  end

  defp sqlite_foreign_keys(worker, q_table) do
    case sqlite_foreign_key_entries(worker, q_table) do
      {:ok, entries} -> Map.new(entries)
      {:error, _} -> %{}
    end
  end

  defp sqlite_foreign_key_entries(worker, q_table) do
    case ConnectionWorker.execute_query(worker, "PRAGMA foreign_key_list(#{q_table});") do
      {:ok, %{rows: fk_rows}} ->
        entries =
          Enum.map(fk_rows, fn fk ->
            from_col = to_string(Enum.at(fk, 3, ""))
            ref_tbl = to_string(Enum.at(fk, 2, ""))
            raw_ref_col = Enum.at(fk, 4)
            seq = Enum.at(fk, 1, 0)

            ref_col =
              if is_nil(raw_ref_col) or to_string(raw_ref_col) == "" do
                resolve_sqlite_pk_col(worker, ref_tbl, seq)
              else
                to_string(raw_ref_col)
              end

            {from_col, %{schema: nil, table: ref_tbl, column: ref_col}}
          end)

        {:ok, entries}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_sqlite_pk_col(worker, table_name, seq)
       when is_binary(table_name) and table_name != "" do
    q_ref = Strata.Adapter.quote_identifier(:sqlite, table_name)

    case ConnectionWorker.execute_query(worker, "PRAGMA table_info(#{q_ref});") do
      {:ok, %{rows: info_rows}} ->
        pk_cols =
          info_rows
          |> Enum.filter(fn row ->
            pk = Enum.at(row, 5, 0)
            is_integer(pk) and pk > 0
          end)
          |> Enum.sort_by(&Enum.at(&1, 5, 0))

        idx = if is_integer(seq) and seq >= 0, do: seq, else: 0

        case Enum.at(pk_cols, idx) || List.first(pk_cols) do
          nil -> "id"
          row -> to_string(Enum.at(row, 1, "id"))
        end

      _ ->
        "id"
    end
  end

  defp resolve_sqlite_pk_col(_worker, _table_name, _seq), do: "id"

  defp format_fk_note(nil, _src_schema), do: ""

  defp format_fk_note(%{schema: ref_s, table: ref_t, column: ref_c}, src_schema)
       when is_binary(ref_s) and ref_s != "" and ref_s != src_schema do
    "-> #{ref_s}.#{ref_t}(#{ref_c})"
  end

  defp format_fk_note(%{table: ref_t, column: ref_c}, _src_schema) do
    "-> #{ref_t}(#{ref_c})"
  end

  @doc """
  Inspects tables, columns (with PK/FK indicators), and foreign-key edges across a connection
  for Schema Graph / ERD visualization.
  """
  @spec fetch_schema_graph(ConnectionProfile.t() | pid() | atom(), keyword()) ::
          {:ok, %{nodes: [map()], edges: [map()]}} | {:error, term()}
  def fetch_schema_graph(profile_or_worker, opts \\ [])

  def fetch_schema_graph(%ConnectionProfile{} = profile, opts) do
    case ConnectionWorker.with_control_worker(profile, fn worker ->
           fetch_schema_graph_with_worker(worker, profile.driver, opts)
         end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  def fetch_schema_graph(worker, opts) do
    driver = Keyword.get_lazy(opts, :driver, fn -> ConnectionWorker.get_driver(worker) end)
    fetch_schema_graph_with_worker(worker, driver, opts)
  end

  defp fetch_schema_graph_with_worker(worker, driver, opts) do
    schema_filter = Keyword.get(opts, :schema)
    raw_max = Keyword.get(opts, :max_tables, 60)
    max_tables = if is_integer(raw_max) and raw_max > 0, do: raw_max, else: 60

    case Strata.Adapter.normalize_driver(driver) do
      :sqlite ->
        tbl_sql =
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name LIMIT #{max_tables};"

        case ConnectionWorker.execute_query(worker, tbl_sql) do
          {:ok, %{rows: tbl_rows}} ->
            Enum.reduce_while(tbl_rows, {:ok, {[], []}}, fn [tbl],
                                                            {:ok, {acc_nodes, acc_edges}} ->
              t_name = to_string(tbl)
              q_tbl = Strata.Adapter.quote_identifier(:sqlite, t_name)

              with {:ok, fk_entries} <- sqlite_foreign_key_entries(worker, q_tbl),
                   {:ok, %{rows: info_rows}} <-
                     ConnectionWorker.execute_query(worker, "PRAGMA table_info(#{q_tbl});") do
                fk_map = Map.new(fk_entries)

                cols =
                  Enum.map(info_rows, fn [_cid, col_name, col_type, _notnull, _dflt, pk | _] ->
                    c_str = to_string(col_name)

                    %{
                      name: c_str,
                      type: to_string(col_type || ""),
                      pk: is_integer(pk) and pk > 0,
                      fk: Map.get(fk_map, c_str)
                    }
                  end)

                node_id = "main.#{t_name}"

                node = %{
                  id: node_id,
                  schema: "main",
                  table: t_name,
                  columns: cols
                }

                tbl_edges =
                  Enum.map(fk_entries, fn {from_col, %{table: ref_t, column: ref_c}} ->
                    %{
                      from: node_id,
                      to: "main.#{ref_t}",
                      from_schema: "main",
                      from_table: t_name,
                      from_col: from_col,
                      to_schema: "main",
                      to_table: ref_t,
                      to_col: ref_c
                    }
                  end)

                {:cont, {:ok, {[node | acc_nodes], tbl_edges ++ acc_edges}}}
              else
                {:error, reason} -> {:halt, {:error, reason}}
              end
            end)
            |> case do
              {:ok, {rev_nodes, rev_edges}} ->
                nodes = Enum.reverse(rev_nodes)
                kept_ids = MapSet.new(nodes, & &1.id)

                kept_edges =
                  rev_edges
                  |> Enum.reverse()
                  |> Enum.filter(
                    &(MapSet.member?(kept_ids, &1.from) and MapSet.member?(kept_ids, &1.to))
                  )

                {:ok, %{nodes: nodes, edges: kept_edges}}

              {:error, reason} ->
                {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end

      :postgres ->
        {pg_ns_clause, params} =
          if is_binary(schema_filter) and schema_filter != "" do
            {"ns.nspname = $1", [schema_filter]}
          else
            {"ns.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast') AND ns.nspname NOT LIKE 'pg_temp%' AND ns.nspname NOT LIKE 'pg_toast_temp%'",
             []}
          end

        col_sql = """
        WITH target_tables AS (
          SELECT cl.oid, ns.nspname, cl.relname
          FROM pg_catalog.pg_class cl
          JOIN pg_catalog.pg_namespace ns ON ns.oid = cl.relnamespace
          WHERE cl.relkind IN ('r', 'p')
            AND #{pg_ns_clause}
          ORDER BY ns.nspname, cl.relname
          LIMIT #{max_tables}
        )
        SELECT t.nspname, t.relname, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod)
        FROM target_tables t
        JOIN pg_catalog.pg_attribute a ON a.attrelid = t.oid
        WHERE a.attnum > 0 AND NOT a.attisdropped
        ORDER BY t.nspname, t.relname, a.attnum;
        """

        pk_sql = """
        SELECT ns.nspname, cl.relname, a.attname
        FROM pg_catalog.pg_constraint c
        JOIN pg_catalog.pg_class cl ON cl.oid = c.conrelid
        JOIN pg_catalog.pg_namespace ns ON ns.oid = cl.relnamespace
        JOIN LATERAL unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord) ON true
        JOIN pg_catalog.pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.attnum
        WHERE c.contype = 'p'
          AND #{pg_ns_clause}
        ORDER BY ns.nspname, cl.relname, k.ord;
        """

        fk_sql = """
        SELECT ns.nspname, cl.relname, a.attname,
               ref_ns.nspname, ref_cl.relname, ref_a.attname
        FROM pg_catalog.pg_constraint c
        JOIN pg_catalog.pg_class cl ON cl.oid = c.conrelid
        JOIN pg_catalog.pg_namespace ns ON ns.oid = cl.relnamespace
        JOIN pg_catalog.pg_class ref_cl ON ref_cl.oid = c.confrelid
        JOIN pg_catalog.pg_namespace ref_ns ON ref_ns.oid = ref_cl.relnamespace
        JOIN LATERAL unnest(c.conkey) WITH ORDINALITY AS src(attnum, ord) ON true
        JOIN LATERAL unnest(c.confkey) WITH ORDINALITY AS tgt(attnum, ord) ON tgt.ord = src.ord
        JOIN pg_catalog.pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = src.attnum
        JOIN pg_catalog.pg_attribute ref_a ON ref_a.attrelid = c.confrelid AND ref_a.attnum = tgt.attnum
        WHERE c.contype = 'f'
          AND #{pg_ns_clause}
        ORDER BY ns.nspname, cl.relname, c.conname, src.ord;
        """

        with {:ok, %{rows: col_rows}} <- ConnectionWorker.execute_query(worker, col_sql, params),
             {:ok, %{rows: pks}} <- ConnectionWorker.execute_query(worker, pk_sql, params),
             {:ok, %{rows: fks}} <- ConnectionWorker.execute_query(worker, fk_sql, params) do
          pk_set = MapSet.new(pks, fn [s, t, c] -> {to_string(s), to_string(t), to_string(c)} end)
          {fk_lookup, edges} = collect_fk_edges(fks, false)
          build_grouped_graph(col_rows, pk_set, fk_lookup, Enum.reverse(edges), max_tables)
        end

      :mysql ->
        {my_col_where, my_col_params, my_fk_where, my_fk_params} =
          if is_binary(schema_filter) and schema_filter != "" do
            {"c.TABLE_SCHEMA = ? AND t.TABLE_SCHEMA = ?", [schema_filter, schema_filter],
             "TABLE_SCHEMA = ?", [schema_filter]}
          else
            {"c.TABLE_SCHEMA = DATABASE() AND t.TABLE_SCHEMA = DATABASE()", [],
             "TABLE_SCHEMA = DATABASE()", []}
          end

        col_sql = """
        SELECT c.TABLE_SCHEMA, c.TABLE_NAME, c.COLUMN_NAME, c.COLUMN_TYPE, c.COLUMN_KEY
        FROM information_schema.columns c
        JOIN information_schema.tables t
          ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME
        WHERE #{my_col_where} AND t.TABLE_TYPE = 'BASE TABLE'
        ORDER BY c.TABLE_NAME, c.ORDINAL_POSITION;
        """

        fk_sql = """
        SELECT TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME,
               REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME
        FROM information_schema.KEY_COLUMN_USAGE
        WHERE #{my_fk_where}
          AND REFERENCED_TABLE_NAME IS NOT NULL;
        """

        with {:ok, %{rows: col_rows}} <-
               ConnectionWorker.execute_query(worker, col_sql, my_col_params),
             {:ok, %{rows: fks}} <-
               ConnectionWorker.execute_query(worker, fk_sql, my_fk_params) do
          {fk_lookup, edges} = collect_fk_edges(fks, true)

          normalized_cols =
            Enum.map(col_rows, fn [s, t, c, dt, _k] -> [s, t, c, dt] end)

          pk_set =
            col_rows
            |> Enum.filter(fn [_s, _t, _c, _dt, k] -> to_string(k) == "PRI" end)
            |> MapSet.new(fn [s, t, c, _dt, _k] ->
              {to_string(s), to_string(t), to_string(c)}
            end)

          build_grouped_graph(normalized_cols, pk_set, fk_lookup, Enum.reverse(edges), max_tables)
        end

      _ ->
        {:error, :unsupported_driver}
    end
  end

  defp collect_fk_edges(fks, fallback_to_from_schema?) do
    Enum.reduce(fks, {%{}, []}, fn [fs, ft, fc, ts, tt, tc], {lkp, edg} ->
      fs_str = to_string(fs)
      ts_str = if fallback_to_from_schema?, do: to_string(ts || fs), else: to_string(ts)

      {ft_str, fc_str, tt_str, tc_str} =
        {to_string(ft), to_string(fc), to_string(tt), to_string(tc)}

      target = %{schema: ts_str, table: tt_str, column: tc_str}

      edge = %{
        from: "#{fs_str}.#{ft_str}",
        to: "#{ts_str}.#{tt_str}",
        from_schema: fs_str,
        from_table: ft_str,
        from_col: fc_str,
        to_schema: ts_str,
        to_table: tt_str,
        to_col: tc_str
      }

      {Map.put(lkp, {fs_str, ft_str, fc_str}, target), [edge | edg]}
    end)
  end

  defp build_grouped_graph(col_rows, pk_set, fk_lookup, edges, max_tables) do
    grouped =
      Enum.group_by(col_rows, fn [s, t | _] -> {to_string(s), to_string(t)} end)

    nodes =
      grouped
      |> Map.keys()
      |> Enum.sort()
      |> Enum.take(max_tables)
      |> Enum.map(fn {s, t} ->
        cols =
          Map.get(grouped, {s, t}, [])
          |> Enum.map(fn [_s, _t, c, dt] ->
            c_str = to_string(c)

            %{
              name: c_str,
              type: to_string(dt || ""),
              pk: MapSet.member?(pk_set, {s, t, c_str}),
              fk: Map.get(fk_lookup, {s, t, c_str})
            }
          end)

        %{id: "#{s}.#{t}", schema: s, table: t, columns: cols}
      end)

    kept_ids = MapSet.new(nodes, & &1.id)

    kept_edges =
      Enum.filter(edges, &(MapSet.member?(kept_ids, &1.from) and MapSet.member?(kept_ids, &1.to)))

    {:ok, %{nodes: nodes, edges: kept_edges}}
  end

  @doc """
  Prefetches `{schema, table_name, [col_names]}` for all tables/views in `profile`.
  """
  @spec fetch_all_columns(ConnectionProfile.t()) ::
          {:ok, [{String.t() | nil, String.t(), [String.t()]}]} | {:error, term()}
  def fetch_all_columns(%ConnectionProfile{} = profile) do
    case ConnectionWorker.with_control_worker(profile, fn worker ->
           fetch_all_columns_with_worker(worker, profile.driver)
         end) do
      {:ok, res} -> res
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  defp fetch_all_columns_with_worker(worker, driver) do
    case Strata.Adapter.normalize_driver(driver) do
      :postgres ->
        sql = """
        SELECT ns.nspname, cl.relname, a.attname
        FROM pg_catalog.pg_class cl
        JOIN pg_catalog.pg_namespace ns ON ns.oid = cl.relnamespace
        JOIN pg_catalog.pg_attribute a ON a.attrelid = cl.oid
        WHERE cl.relkind IN ('r', 'p', 'v', 'm')
          AND a.attnum > 0
          AND NOT a.attisdropped
          AND ns.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
          AND ns.nspname NOT LIKE 'pg_temp%'
          AND ns.nspname NOT LIKE 'pg_toast_temp%'
        ORDER BY ns.nspname, cl.relname, a.attnum;
        """

        case ConnectionWorker.execute_query(worker, sql) do
          {:ok, %{rows: rows}} -> {:ok, group_columns_by_table(rows)}
          {:error, reason} -> {:error, reason}
        end

      :mysql ->
        sql = """
        SELECT TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME
        FROM information_schema.columns
        WHERE TABLE_SCHEMA = DATABASE()
        ORDER BY TABLE_NAME, ORDINAL_POSITION;
        """

        case ConnectionWorker.execute_query(worker, sql) do
          {:ok, %{rows: rows}} -> {:ok, group_columns_by_table(rows)}
          {:error, reason} -> {:error, reason}
        end

      :sqlite ->
        tbl_sql =
          "SELECT name FROM sqlite_master WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%' ORDER BY name LIMIT 100;"

        case ConnectionWorker.execute_query(worker, tbl_sql) do
          {:ok, %{rows: tbl_rows}} ->
            entries =
              Enum.flat_map(tbl_rows, fn [tbl] ->
                t_name = to_string(tbl)
                q_tbl = Strata.Adapter.quote_identifier(:sqlite, t_name)

                case ConnectionWorker.execute_query(worker, "PRAGMA table_info(#{q_tbl});") do
                  {:ok, %{rows: info_rows}} ->
                    cols =
                      Enum.map(info_rows, &to_string(Enum.at(&1, 1, "")))
                      |> Enum.reject(&(&1 == ""))

                    if cols != [], do: [{"main", t_name, cols}], else: []

                  _ ->
                    []
                end
              end)

            {:ok, entries}

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:error, :unsupported_driver}
    end
  end

  defp group_columns_by_table(rows) do
    rows
    |> Enum.group_by(fn [s, t, _c] -> {to_string(s), to_string(t)} end, fn [_s, _t, c] ->
      to_string(c)
    end)
    |> Enum.map(fn {{s, t}, cols} -> {s, t, cols} end)
  end
end
