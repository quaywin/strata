defmodule Strata.SchemaInspector do
  @moduledoc """
  Helper module for querying real schemas, tables, views, and columns from Postgres, MySQL, and SQLite databases.
  Reuses persistent workers via `Strata.ConnectionWorker.with_worker/2` and dispatches per-driver queries.
  Detailed table structure, ERD graph extraction, and bulk column prefetching are delegated to
  `Strata.SchemaInspector.Metadata`.
  """

  alias Strata.ConnectionProfile
  alias Strata.ConnectionWorker
  alias Strata.SchemaInspector.Metadata

  @doc """
  Inspects schema structure for a given ConnectionProfile in a single connection pass.
  Returns tree nodes for Sidebar.
  """
  def fetch_tree_nodes(%ConnectionProfile{} = profile, opts \\ []) do
    case ConnectionWorker.with_control_worker(profile, fn worker ->
           build_online_nodes(profile, worker, opts)
         end) do
      {:ok, node} ->
        node

      {:error, reason} ->
        fetch_fallback_nodes(profile, reason, opts)
    end
  rescue
    e -> fetch_fallback_nodes(profile, Exception.message(e), opts)
  end

  defp build_online_nodes(%ConnectionProfile{} = profile, worker, opts) do
    driver = Strata.Adapter.normalize_driver(profile.driver)
    expanded? = Keyword.get(opts, :expanded?, true)
    schema_entries = fetch_schemas_and_tables(worker, driver, profile)
    default_schema = if driver == :mysql, do: blank_to_nil(profile.database), else: nil
    children = build_tree_children(profile.id, schema_entries, default_schema: default_schema)

    %{
      id: profile.id,
      label: connection_label(profile),
      type: :connection,
      environment: Strata.Core.ConnectionEnv.get(profile),
      expanded?: expanded?,
      children: children
    }
  end

  @doc """
  Formats the sidebar connection label with a leading driver icon, profile name,
  and target host (or SSH host with a trailing SSH icon `🔑` when tunneled).
  """
  def connection_label(%ConnectionProfile{} = profile) do
    driver = Strata.Adapter.normalize_driver(profile.driver)
    icon = driver_icon(driver)

    display_name =
      if is_binary(profile.name) and String.trim(profile.name) != "",
        do: String.trim(profile.name),
        else: "Connection"

    {target_host, ssh?} = resolve_display_host(profile, driver, display_name)

    base =
      if target_host != "" do
        "#{icon} #{display_name} - #{target_host}"
      else
        "#{icon} #{display_name}"
      end

    if ssh?, do: "#{base} 🔑", else: base
  end

  @doc """
  Returns the icon representing the given database driver.
  """
  def driver_icon(driver) do
    case Strata.Adapter.normalize_driver(driver) do
      :postgres -> "🐘"
      :mysql -> "🐬"
      :sqlite -> "🪶"
      _ -> "🗄"
    end
  end

  defp resolve_display_host(profile, driver, display_name) do
    manual_ssh_host =
      case Map.get(profile, :ssh) do
        ssh when is_map(ssh) -> ssh |> Map.get(:host) |> to_string() |> String.trim()
        _ -> ""
      end

    ssh_id = profile |> Map.get(:ssh_profile_id) |> to_string() |> String.trim()

    cond do
      manual_ssh_host != "" ->
        {manual_ssh_host, true}

      ssh_id != "" ->
        {lookup_ssh_host(ssh_id), true}

      driver == :sqlite ->
        raw_db = to_string(profile.database || "") |> String.trim()

        db_target =
          cond do
            raw_db == "" -> ""
            raw_db == ":memory:" -> ":memory:"
            true -> Path.basename(raw_db)
          end

        if db_target != "" and String.downcase(db_target) != String.downcase(display_name) do
          {db_target, false}
        else
          {"", false}
        end

      true ->
        host = to_string(profile.host || "") |> String.trim()
        {host, false}
    end
  end

  defp lookup_ssh_host(ssh_id) do
    try do
      case Strata.SSHProfileStore.get_profile(ssh_id) do
        %{host: sh} when is_binary(sh) ->
          trimmed = String.trim(sh)
          if trimmed != "", do: trimmed, else: ssh_id

        _ ->
          ssh_id
      end
    rescue
      _ -> ssh_id
    catch
      :exit, _ -> ssh_id
    end
  end

  @doc """
  Builds Sidebar children for a connection: flattens table/view nodes directly under
  the connection when only one schema exists, and groups into schema folders when
  multiple schemas are present.
  """
  def build_tree_children(profile_id, schema_entries, opts \\ [])

  def build_tree_children(profile_id, [{schema_name, objects}], _opts) do
    case build_table_nodes(profile_id, schema_name, objects) do
      [] ->
        [
          %{
            id: "#{profile_id}_#{schema_name}_empty",
            label: "(No tables in #{schema_name})",
            type: :schema,
            schema: schema_name,
            expanded?: false,
            children: []
          }
        ]

      table_nodes ->
        table_nodes
    end
  end

  def build_tree_children(profile_id, schema_entries, opts) when is_list(schema_entries) do
    default_schema = Keyword.get(opts, :default_schema)

    Enum.map(schema_entries, fn {schema_name, objects} ->
      %{
        id: "#{profile_id}_schema_#{schema_name}",
        label: schema_name,
        type: :schema,
        schema: schema_name,
        expanded?:
          schema_name in ["public", "main"] or
            (default_schema != nil and schema_name == default_schema),
        children: build_table_nodes(profile_id, schema_name, objects)
      }
    end)
  end

  defp blank_to_nil(s) when is_binary(s) do
    trimmed = String.trim(s)
    if trimmed == "", do: nil, else: trimmed
  end

  defp blank_to_nil(_), do: nil

  defp build_table_nodes(profile_id, schema_name, objects) do
    objects
    |> Enum.sort_by(fn {tbl, obj_type} ->
      {if(obj_type == :view, do: 1, else: 0), String.downcase(tbl)}
    end)
    |> Enum.map(fn {tbl, obj_type} ->
      %{
        id: "#{profile_id}_#{schema_name}_tbl_#{tbl}",
        label: tbl,
        type: obj_type,
        profile_id: profile_id,
        schema: schema_name,
        children: []
      }
    end)
  end

  @doc """
  Returns a compact display badge for database drivers in the sidebar tree.
  """
  def short_driver_label(driver) do
    case Strata.Adapter.normalize_driver(driver) do
      :postgres -> "PG"
      :mysql -> "MySQL"
      :sqlite -> "SQLite"
      other -> String.upcase(to_string(other))
    end
  end

  @doc """
  Returns true if `schema_name` is a PostgreSQL internal/temporary system schema that should be hidden.
  """
  def system_schema?(schema_name) when is_binary(schema_name) do
    schema_name in ["pg_catalog", "information_schema", "pg_toast"] or
      String.starts_with?(schema_name, "pg_temp") or
      String.starts_with?(schema_name, "pg_toast_temp")
  end

  def system_schema?(_), do: false

  defp fetch_schemas_and_tables(worker, :postgres, _profile) do
    sql = """
    SELECT ns.nspname AS schema_name,
           cl.relname AS table_name,
           CASE cl.relkind
             WHEN 'v' THEN 'VIEW'
             WHEN 'm' THEN 'VIEW'
             ELSE 'BASE TABLE'
           END AS table_type
    FROM pg_catalog.pg_namespace ns
    LEFT JOIN pg_catalog.pg_class cl
      ON cl.relnamespace = ns.oid
     AND cl.relkind IN ('r', 'p', 'v', 'm')
    WHERE ns.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
      AND ns.nspname NOT LIKE 'pg_temp%'
      AND ns.nspname NOT LIKE 'pg_toast_temp%'
    ORDER BY ns.nspname, cl.relname;
    """

    case ConnectionWorker.execute_query(worker, sql) do
      {:ok, %{rows: rows}} when rows != [] ->
        rows
        |> Enum.reject(fn [s | _] -> system_schema?(to_string(s)) end)
        |> Enum.group_by(fn [s | _] -> to_string(s) end)
        |> Enum.sort_by(fn {schema_name, _} -> schema_name end)
        |> Enum.map(fn {schema_name, schema_rows} ->
          objs =
            schema_rows
            |> Enum.reject(fn [_s, tbl, _type] -> is_nil(tbl) end)
            |> Enum.map(fn [_s, tbl, ttype] ->
              {to_string(tbl), normalize_object_type(ttype)}
            end)

          {schema_name, objs}
        end)

      _ ->
        schemas = list_postgres_schemas(worker)

        Enum.map(schemas, fn s ->
          {s, Enum.map(list_tables_in_schema(worker, :postgres, s), &{&1, :table})}
        end)
    end
  end

  defp fetch_schemas_and_tables(worker, :mysql, profile) do
    sql = """
    SELECT s.schema_name, t.table_name, t.table_type
    FROM information_schema.schemata s
    LEFT JOIN information_schema.tables t
      ON t.table_schema = s.schema_name
     AND t.table_type IN ('BASE TABLE', 'VIEW')
    WHERE s.schema_name NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')
    ORDER BY s.schema_name, t.table_name;
    """

    case ConnectionWorker.execute_query(worker, sql) do
      {:ok, %{rows: rows}} when rows != [] ->
        rows
        |> Enum.group_by(fn [s | _] -> to_string(s) end)
        |> Enum.sort_by(fn {schema_name, _} -> schema_name end)
        |> Enum.map(fn {schema_name, schema_rows} ->
          objs =
            schema_rows
            |> Enum.reject(fn [_s, tbl, _type] -> is_nil(tbl) end)
            |> Enum.map(fn [_s, tbl, ttype] ->
              {to_string(tbl), normalize_object_type(ttype)}
            end)

          {schema_name, objs}
        end)

      _ ->
        [schema_name | _] = list_schemas_for_driver(worker, :mysql, profile)
        [{schema_name, []}]
    end
  end

  defp fetch_schemas_and_tables(worker, :sqlite, _profile) do
    sql = """
    SELECT name, type
    FROM sqlite_master
    WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%'
    ORDER BY name;
    """

    objs =
      case ConnectionWorker.execute_query(worker, sql) do
        {:ok, %{rows: rows}} ->
          Enum.map(rows, fn [tbl, ttype] -> {to_string(tbl), normalize_object_type(ttype)} end)

        _ ->
          []
      end

    [{"main", objs}]
  end

  defp fetch_schemas_and_tables(worker, driver, _profile) do
    [{"public", Enum.map(list_tables_in_schema(worker, driver, "public"), &{&1, :table})}]
  end

  defp normalize_object_type(ttype) do
    if String.upcase(to_string(ttype || "")) == "VIEW", do: :view, else: :table
  end

  def fetch_fallback_nodes(%ConnectionProfile{} = profile, reason \\ nil, opts \\ []) do
    expanded? = Keyword.get(opts, :expanded?, true)

    err_msg =
      case reason do
        nil -> "(Offline)"
        :econnrefused -> "(Offline: Connection refused on #{profile.host}:#{profile.port})"
        :timeout -> "(Offline: Connection timeout)"
        msg when is_binary(msg) -> "(Offline: #{msg})"
        other -> "(Offline: #{Strata.Formatter.format_error(other)})"
      end

    %{
      id: profile.id,
      label: connection_label(profile),
      type: :connection,
      environment: Strata.Core.ConnectionEnv.get(profile),
      expanded?: expanded?,
      children: [
        %{
          id: "#{profile.id}_status",
          label: err_msg,
          type: :schema,
          expanded?: false,
          children: []
        }
      ]
    }
  end

  def list_schemas_for_driver(worker, :postgres, _profile) do
    list_postgres_schemas(worker)
  end

  def list_schemas_for_driver(_worker, :sqlite, _profile), do: ["main"]

  def list_schemas_for_driver(worker, :mysql, profile) do
    case ConnectionWorker.execute_query(worker, "SELECT DATABASE()") do
      {:ok, %{rows: [[db]]}} when is_binary(db) and db != "" -> [db]
      _ -> [profile.database || "public"]
    end
  end

  def list_schemas_for_driver(_worker, _driver, _profile), do: ["public"]

  def list_postgres_schemas(worker) do
    sql = """
    SELECT schema_name
    FROM information_schema.schemata
    WHERE schema_name NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
      AND schema_name NOT LIKE 'pg_temp%'
      AND schema_name NOT LIKE 'pg_toast_temp%'
    ORDER BY schema_name;
    """

    case ConnectionWorker.execute_query(worker, sql) do
      {:ok, %{rows: rows}} ->
        schemas = Enum.map(rows, fn [s] -> to_string(s) end)
        if schemas != [], do: schemas, else: ["public"]

      _ ->
        ["public"]
    end
  end

  def list_tables_in_schema(worker, driver, schema_name) do
    case Strata.Adapter.normalize_driver(driver) do
      :postgres ->
        sql = """
        SELECT table_name
        FROM information_schema.tables
        WHERE table_schema = $1 AND table_type IN ('BASE TABLE', 'VIEW')
        ORDER BY table_name;
        """

        case ConnectionWorker.execute_query(worker, sql, [schema_name]) do
          {:ok, %{rows: rows}} -> Enum.map(rows, fn [tbl] -> to_string(tbl) end)
          _ -> []
        end

      normalized ->
        list_tables(worker, normalized)
    end
  end

  def list_tables(worker, driver) do
    case Strata.Adapter.normalize_driver(driver) do
      :postgres ->
        list_tables_in_schema(worker, :postgres, "public")

      :mysql ->
        sql = """
        SELECT table_name
        FROM information_schema.tables
        WHERE table_schema = DATABASE() AND table_type IN ('BASE TABLE', 'VIEW')
        ORDER BY table_name;
        """

        case ConnectionWorker.execute_query(worker, sql) do
          {:ok, %{rows: rows}} -> Enum.map(rows, fn [tbl] -> to_string(tbl) end)
          _ -> []
        end

      :sqlite ->
        sql = """
        SELECT name
        FROM sqlite_master
        WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%'
        ORDER BY name;
        """

        case ConnectionWorker.execute_query(worker, sql) do
          {:ok, %{rows: rows}} -> Enum.map(rows, fn [tbl] -> to_string(tbl) end)
          _ -> []
        end

      _ ->
        []
    end
  end

  defdelegate fetch_table_schema(profile_or_worker, table_name, opts \\ []), to: Metadata
  defdelegate fetch_schema_graph(profile_or_worker, opts \\ []), to: Metadata
  defdelegate fetch_all_columns(profile), to: Metadata
end
