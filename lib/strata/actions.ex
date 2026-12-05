defmodule Strata.Actions do
  @moduledoc """
  Shared schema-validated Action Registry & Executor backing both MCP tools (`strata mcp`)
  and live TUI IPC actions (`Strata.LiveBridge`).

  Database read/query tools execute headlessly through `Strata.Core.*` (`SafeMode`, `QueryService`,
  `SchemaService`, `QueryHistoryStore`), while TUI interaction tools route to the live TUI process
  via `Strata.LiveBridge` when running.
  """

  alias Strata.{ConfigStore, ConnectionProfile, LiveBridge, QueryHistoryStore}
  alias Strata.Core.{EnvResolver, QueryService, SafeMode, SchemaService}

  @type tool_def :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:inputSchema) => map()
        }

  @doc "Returns MCP JSON Schema tool definitions for all supported Strata actions."
  @spec tools() :: [tool_def()]
  def tools do
    [
      %{
        name: "list_connections",
        description:
          "List all configured Strata database connection profiles (passwords omitted), including driver, host, database, env-var placeholders, and Safe Mode.",
        inputSchema: %{
          type: "object",
          properties: %{},
          additionalProperties: false
        }
      },
      %{
        name: "list_tables",
        description: "List tables and views in a configured database connection.",
        inputSchema: %{
          type: "object",
          properties: %{
            connection: %{
              type: "string",
              description: "Connection profile ID or profile name"
            }
          },
          required: ["connection"]
        }
      },
      %{
        name: "describe_table",
        description: "Inspect columns, data types, and primary keys for a table.",
        inputSchema: %{
          type: "object",
          properties: %{
            connection: %{type: "string", description: "Connection profile ID or name"},
            table: %{type: "string", description: "Table name"},
            schema: %{type: "string", description: "Optional schema name (e.g. public)"}
          },
          required: ["connection", "table"]
        }
      },
      %{
        name: "run_query",
        description:
          "Execute a SQL query against a connection subject to Safe Mode (defaults to read-only unless confirm_writes is explicitly passed and allowed by the profile).",
        inputSchema: %{
          type: "object",
          properties: %{
            connection: %{type: "string", description: "Connection profile ID or name"},
            sql: %{type: "string", description: "SQL query to execute"},
            paginate: %{
              type: "boolean",
              description: "Whether to cap/paginate SELECT queries (default true)"
            },
            batch_size: %{type: "integer", description: "Row limit per page (default 100)"},
            confirm_writes: %{
              type: "boolean",
              description:
                "Set true to explicitly permit non-read-only writes when profile is not read_only (default false -> read-only enforced)"
            }
          },
          required: ["connection", "sql"]
        }
      },
      %{
        name: "explain_query",
        description: "Run EXPLAIN (or EXPLAIN ANALYZE / EXPLAIN QUERY PLAN) on a SQL query.",
        inputSchema: %{
          type: "object",
          properties: %{
            connection: %{type: "string", description: "Connection profile ID or name"},
            sql: %{type: "string", description: "SQL statement to explain"},
            analyze: %{
              type: "boolean",
              description: "Run EXPLAIN ANALYZE for read-only SELECTs (default false)"
            }
          },
          required: ["connection", "sql"]
        }
      },
      %{
        name: "list_query_history",
        description: "Search recent SQL execution history and saved/bookmarked queries.",
        inputSchema: %{
          type: "object",
          properties: %{
            filter: %{type: "string", description: "Optional substring filter"},
            saved_only: %{type: "boolean", description: "Return only saved bookmarks"},
            limit: %{type: "integer", description: "Max entries to return (default 30)"}
          }
        }
      },
      %{
        name: "get_active_context",
        description:
          "Read the active view, connection, selected table, active filter, SQL editor content, and grid summary from a running Strata TUI.",
        inputSchema: %{type: "object", properties: %{}}
      },
      %{
        name: "apply_filter",
        description: "Apply a live column/value filter inside the running Strata TUI Table View.",
        inputSchema: %{
          type: "object",
          properties: %{
            column: %{type: "string", description: "Column name or '* All'"},
            op: %{
              type: "string",
              description:
                "Operator: contains, starts_with, =, !=, >, <, >=, <=, is_null, is_not_null"
            },
            value: %{type: "string", description: "Filter value"},
            table: %{type: "string", description: "Optional table name to load first"}
          }
        }
      },
      %{
        name: "open_sql_tab",
        description: "Open a new SQL Query Tab inside the running Strata TUI.",
        inputSchema: %{
          type: "object",
          properties: %{
            name: %{type: "string", description: "Tab title"},
            sql: %{type: "string", description: "Initial SQL content"},
            connection: %{type: "string", description: "Optional connection ID or name"},
            run: %{type: "boolean", description: "Execute immediately inside the TUI"}
          },
          required: ["sql"]
        }
      },
      %{
        name: "set_active_sql",
        description:
          "Set or append SQL in the running Strata TUI's active query editor tab (optionally running it).",
        inputSchema: %{
          type: "object",
          properties: %{
            sql: %{type: "string", description: "SQL text to place in the editor"},
            append: %{
              type: "boolean",
              description: "Append below existing SQL instead of replacing"
            },
            run: %{type: "boolean", description: "Execute immediately after updating"}
          },
          required: ["sql"]
        }
      },
      %{
        name: "jump_to_cell",
        description:
          "Move cursor selection to a specific {row, column} cell in the live DataGrid.",
        inputSchema: %{
          type: "object",
          properties: %{
            row: %{type: "integer", description: "0-based row index"},
            column: %{type: "string", description: "Column name or 0-based index"},
            socket_path: %{
              type: "string",
              description: "Optional target TUI socket path from list_tui_instances"
            }
          },
          required: ["row"]
        }
      },
      %{
        name: "list_tui_instances",
        description:
          "List all active running Strata TUI windows and their LiveBridge socket paths.",
        inputSchema: %{type: "object", properties: %{}}
      },
      %{
        name: "fanout_query",
        description:
          "Run a read-only SELECT SQL query concurrently across multiple connections for cross-DB comparison.",
        inputSchema: %{
          type: "object",
          properties: %{
            connections: %{
              type: "array",
              items: %{type: "string"},
              description: "List of connection profile IDs or names (defaults to all if omitted)"
            },
            sql: %{type: "string", description: "Read-only SELECT SQL statement"}
          },
          required: ["sql"]
        }
      }
    ]
  end

  @doc """
  Executes action `name` with decoded JSON `args`.
  Options:
    - `:tui_pid` - optional in-process TUI pid (bypasses Unix socket when provided)
    - `:socket_path` - optional LiveBridge Unix socket path override
    - `:allow_writes` - permit explicit write bypass if `confirm_writes: true` (default true)
  """
  @spec execute(String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def execute(name, args \\ %{}, opts \\ []) when is_binary(name) and is_map(args) do
    case name do
      "list_connections" ->
        profiles = list_profiles(opts)

        items =
          Enum.map(profiles, fn p ->
            %{
              "id" => p.id,
              "name" => p.name,
              "driver" => to_string(p.driver),
              "host" => p.host,
              "port" => p.port,
              "database" => p.database,
              "username" => p.username,
              "has_env_placeholders" =>
                Enum.any?(
                  [p.host, p.database, p.username, p.password],
                  &EnvResolver.has_env_placeholder?/1
                ),
              "safety_mode" => Atom.to_string(SafeMode.mode(p)),
              "auto_connect" => p.auto_connect == true
            }
          end)

        {:ok, %{"connections" => items}}

      "list_tables" ->
        with {:ok, profile} <- find_profile(Map.get(args, "connection"), opts),
             {:ok, tables} <- SchemaService.list_tables(profile) do
          serialized =
            Enum.map(tables, fn t ->
              %{
                "schema" => t.schema,
                "table" => t.table,
                "type" => to_string(t.type)
              }
            end)

          {:ok, %{"connection" => profile.name, "tables" => serialized}}
        end

      "describe_table" ->
        table = Map.get(args, "table")

        with true <-
               (is_binary(table) and table != "") || {:error, "Missing required argument 'table'"},
             {:ok, profile} <- find_profile(Map.get(args, "connection"), opts),
             {:ok, info} <-
               SchemaService.describe_table(profile, table, schema: Map.get(args, "schema")) do
          {:ok,
           %{
             "connection" => profile.name,
             "table" => table,
             "primary_keys" => Map.get(info, :primary_keys, []),
             "columns" => Map.get(info, :columns, []),
             "rows" => Map.get(info, :rows, []) |> Strata.Formatter.sanitize_json_rows()
           }}
        end

      "run_query" ->
        sql = Map.get(args, "sql")
        paginate? = Map.get(args, "paginate", true) != false
        batch_size = Map.get(args, "batch_size", 100)
        confirm_writes? = Map.get(args, "confirm_writes", false) == true

        with true <-
               (is_binary(sql) and String.trim(sql) != "") ||
                 {:error, "Missing required argument 'sql'"},
             {:ok, profile} <- find_profile(Map.get(args, "connection"), opts) do
          query_opts = [
            paginate: paginate?,
            batch_size: batch_size,
            force_read_only: not confirm_writes?,
            confirmed: confirm_writes?
          ]

          case QueryService.execute(profile, sql, query_opts) do
            {:ok, res} ->
              {:ok,
               %{
                 "connection" => profile.name,
                 "columns" => res.columns,
                 "rows" => Strata.Formatter.sanitize_json_rows(res.rows),
                 "row_count" => res.row_count,
                 "has_more" => res.has_more,
                 "elapsed_ms" => res.elapsed_ms
               }}

            {:confirm, reason} ->
              {:error,
               "Safe Mode confirmation required: #{reason}. Pass confirm_writes: true to execute."}

            {:error, {:safe_mode_blocked, msg}} ->
              {:error, "Safe Mode blocked: #{msg}"}

            {:error, reason} ->
              {:error, Strata.Formatter.format_error(reason)}
          end
        end

      "explain_query" ->
        sql = Map.get(args, "sql")
        analyze? = Map.get(args, "analyze", false) == true

        with true <-
               (is_binary(sql) and String.trim(sql) != "") ||
                 {:error, "Missing required argument 'sql'"},
             {:ok, profile} <- find_profile(Map.get(args, "connection"), opts),
             {:ok, res} <- QueryService.explain(profile, sql, analyze: analyze?) do
          {:ok,
           %{
             "connection" => profile.name,
             "explain_sql" => res.explain_sql,
             "columns" => res.columns,
             "rows" => Strata.Formatter.sanitize_json_rows(res.rows),
             "elapsed_ms" => res.elapsed_ms
           }}
        else
          {:error, {:safe_mode_blocked, msg}} -> {:error, msg}
          {:error, reason} -> {:error, Strata.Formatter.format_error(reason)}
        end

      "list_query_history" ->
        if Process.whereis(QueryHistoryStore) do
          entries =
            QueryHistoryStore.list_history(
              filter: Map.get(args, "filter", ""),
              saved_only?: Map.get(args, "saved_only", false) == true,
              limit: Map.get(args, "limit", 30)
            )
            |> Enum.map(fn e ->
              %{
                "id" => e.id,
                "sql" => e.sql,
                "title" => e.title,
                "profile_name" => e.profile_name,
                "status" => to_string(e.status),
                "elapsed_ms" => e.elapsed_ms,
                "row_count" => e.row_count,
                "saved" => e.saved?,
                "executed_at" => e.executed_at
              }
            end)

          {:ok, %{"entries" => entries}}
        else
          {:ok, %{"entries" => []}}
        end

      "list_tui_instances" ->
        {:ok, %{"instances" => LiveBridge.list_instances(opts)}}

      "fanout_query" ->
        sql = Map.get(args, "sql")
        conn_names = Map.get(args, "connections")

        with true <-
               (is_binary(sql) and String.trim(sql) != "") ||
                 {:error, "Missing required argument 'sql'"},
             {:ok, target_profiles} <- resolve_fanout_profiles(conn_names, opts),
             {:ok, entries} <- QueryService.fan_out(target_profiles, sql) do
          formatted =
            Enum.map(entries, fn e ->
              %{
                "connection" => e.profile_name,
                "profile_id" => e.profile_id,
                "status" => Atom.to_string(e.status),
                "columns" => e.columns,
                "rows" => Strata.Formatter.sanitize_json_rows(e.rows),
                "row_count" => e.row_count,
                "elapsed_ms" => e.elapsed_ms,
                "error" => e.error
              }
            end)

          {:ok, %{"results" => formatted}}
        else
          {:error, {:safe_mode_blocked, msg}} -> {:error, "Safe Mode blocked: #{msg}"}
          {:error, reason} when is_binary(reason) -> {:error, reason}
          {:error, reason} -> {:error, Strata.Formatter.format_error(reason)}
        end

      live_action
      when live_action in [
             "get_active_context",
             "apply_filter",
             "open_sql_tab",
             "set_active_sql",
             "jump_to_cell"
           ] ->
        dispatch_live(live_action, args, opts)

      _ ->
        {:error, "Unknown action '#{name}'"}
    end
  end

  defp dispatch_live(action, args, opts) do
    opts =
      case Map.get(args, "socket_path") do
        path when is_binary(path) and path != "" -> Keyword.put(opts, :socket_path, path)
        _ -> opts
      end

    cond do
      is_pid(Keyword.get(opts, :tui_pid)) ->
        LiveBridge.call_pid(Keyword.fetch!(opts, :tui_pid), action, args)

      LiveBridge.available?(opts) ->
        LiveBridge.call(action, args, opts)

      true ->
        {:error,
         "No live Strata TUI instance is running. Launch Strata TUI first, or use headless tools (list_connections, list_tables, describe_table, run_query, explain_query)."}
    end
  end

  defp resolve_fanout_profiles(nil, opts), do: resolve_fanout_profiles([], opts)

  defp resolve_fanout_profiles([], opts) do
    case list_profiles(opts) do
      [] -> {:error, "No configured database connections found"}
      list -> {:ok, list}
    end
  end

  defp resolve_fanout_profiles(names, opts) when is_list(names) do
    names
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, acc} ->
      case find_profile(name, opts) do
        {:ok, prof} -> {:cont, {:ok, [prof | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp resolve_fanout_profiles(_, _opts),
    do: {:error, "Invalid 'connections': expected array of strings"}

  defp list_profiles(opts) do
    case Keyword.get(opts, :profiles) do
      list when is_list(list) ->
        list

      _ ->
        if Process.whereis(ConfigStore), do: ConfigStore.list_profiles(), else: []
    end
  end

  defp find_profile(nil, _opts), do: {:error, "Missing required argument 'connection'"}
  defp find_profile("", _opts), do: {:error, "Missing required argument 'connection'"}

  defp find_profile(%ConnectionProfile{} = profile, _opts), do: {:ok, profile}

  defp find_profile(id_or_name, opts) when is_binary(id_or_name) do
    target = String.downcase(String.trim(id_or_name))
    profiles = list_profiles(opts)

    case Enum.find(profiles, fn p ->
           p.id == id_or_name or String.downcase(p.name || "") == target
         end) do
      nil -> {:error, "Connection '#{id_or_name}' not found"}
      profile -> {:ok, profile}
    end
  end
end
