defmodule Strata.LiveBridge do
  @moduledoc """
  Local Unix domain socket IPC bridge between a live Strata TUI instance and external
  agents (`strata mcp`, CLI tools, editor extensions).

  Accepts length-prefixed JSON payloads (`{:packet, 4}` over `:local` TCP/Unix socket),
  dispatches actions into the running `Strata.UI.App` process via `:live_bridge_request`,
  and returns immediate structured state/results so the TUI updates in real time.
  """

  use GenServer
  require Logger

  alias Strata.{Config, ConfigStore}
  alias Strata.UI.Components.DataGrid
  alias Strata.UI.{StateHelpers}
  alias Strata.UI.Handlers.{FilterBar, Grid, Tabs}

  @default_timeout 5_000

  # --- Client API ---

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Stops a running LiveBridge listener and removes its Unix socket file."
  @spec stop(pid() | nil) :: :ok
  def stop(nil), do: :ok

  def stop(pid) when is_pid(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, 1_000)
    :ok
  catch
    _, _ -> :ok
  end

  @doc "Returns true when a live TUI Unix socket is listening and accepting connections."
  @spec available?(keyword()) :: boolean()
  def available?(opts \\ []) do
    resolve_target_socket(opts) != nil
  end

  @doc """
  Lists all active Strata TUI instances with live Unix sockets, cleaning up stale `.sock` files.
  """
  @spec list_instances(keyword()) :: [map()]
  def list_instances(opts \\ []) do
    socket_dir = Keyword.get(opts, :socket_dir, Config.live_sockets_dir())
    default_sock = Keyword.get(opts, :default_socket_path, Config.live_socket_path())

    dir_socks =
      if File.dir?(socket_dir) do
        Path.wildcard(Path.join(socket_dir, "*.sock"))
      else
        []
      end

    default_target =
      case File.read_link(default_sock) do
        {:ok, linked} ->
          [linked]

        _ ->
          if File.exists?(default_sock), do: [default_sock], else: []
      end

    candidates =
      (dir_socks ++ default_target)
      |> Enum.uniq()
      |> Enum.sort(:desc)

    Enum.flat_map(candidates, fn path ->
      if socket_alive?(path) do
        meta =
          case call("get_active_context", %{}, socket_path: path, timeout: 400) do
            {:ok, ctx} ->
              %{
                "active_view" => Map.get(ctx, "active_view"),
                "selected_table" => Map.get(ctx, "selected_table"),
                "active_tab" => get_in(ctx, ["active_tab", "name"])
              }

            _ ->
              %{}
          end

        [Map.put(meta, "socket_path", path)]
      else
        _ = File.rm(path)
        []
      end
    end)
  end

  @doc """
  Sends an action request to the running Strata TUI over the local Unix socket.
  Returns `{:ok, result_map}` or `{:error, reason}`.
  """
  @spec call(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def call(action, args \\ %{}, opts \\ []) when is_binary(action) and is_map(args) do
    case resolve_target_socket(opts) do
      nil ->
        {:error, :no_live_tui}

      path ->
        timeout = Keyword.get(opts, :timeout, @default_timeout)

        case :gen_tcp.connect({:local, path}, 0, [:binary, {:packet, 4}, {:active, false}], 1_000) do
          {:ok, sock} ->
            try do
              payload = Jason.encode!(%{"action" => action, "args" => args})

              with :ok <- :gen_tcp.send(sock, payload),
                   {:ok, raw} <- :gen_tcp.recv(sock, 0, timeout),
                   {:ok, decoded} <- Jason.decode(raw) do
                case decoded do
                  %{"ok" => true, "result" => result} -> {:ok, result}
                  %{"ok" => false, "error" => err} -> {:error, err}
                  other -> {:ok, other}
                end
              else
                {:error, reason} -> {:error, reason}
              end
            after
              :gen_tcp.close(sock)
            end

          {:error, _reason} ->
            {:error, :no_live_tui}
        end
    end
  end

  defp resolve_target_socket(opts) do
    case Keyword.get(opts, :socket_path) do
      explicit when is_binary(explicit) and explicit != "" ->
        if socket_alive?(explicit), do: explicit, else: nil

      _ ->
        default_sock = Keyword.get(opts, :default_socket_path, Config.live_socket_path())

        cond do
          socket_alive?(default_sock) ->
            default_sock

          true ->
            socket_dir = Keyword.get(opts, :socket_dir, Config.live_sockets_dir())

            if File.dir?(socket_dir) do
              socket_dir
              |> Path.join("*.sock")
              |> Path.wildcard()
              |> Enum.sort(:desc)
              |> Enum.find(&socket_alive?/1)
            else
              nil
            end
        end
    end
  end

  defp socket_alive?(path) when is_binary(path) and path != "" do
    if File.exists?(path) do
      case :gen_tcp.connect({:local, path}, 0, [:binary, {:packet, 4}, {:active, false}], 250) do
        {:ok, sock} ->
          :gen_tcp.close(sock)
          true

        _ ->
          false
      end
    else
      false
    end
  end

  defp socket_alive?(_), do: false

  @doc """
  Dispatches a live action directly into an in-process TUI pid (useful for tests or embedded callers).
  """
  @spec call_pid(pid(), String.t(), map(), timeout()) :: {:ok, map()} | {:error, term()}
  def call_pid(tui_pid, action, args \\ %{}, timeout \\ @default_timeout)
      when is_pid(tui_pid) and is_binary(action) do
    ref = make_ref()
    send(tui_pid, {:live_bridge_request, ref, self(), action, args})

    receive do
      {:live_bridge_reply, ^ref, {:ok, result}} -> {:ok, result}
      {:live_bridge_reply, ^ref, {:error, err}} -> {:error, err}
    after
      timeout -> {:error, :timeout}
    end
  end

  # --- Pure State Action Dispatcher (inside App process) ---

  @doc """
  Applies a live agent UI action against `app` state, returning `{reply, updated_app}` where
  `reply` is `{:ok, map()}` or `{:error, String.t()}`.
  """
  @spec apply_ui_action(map(), String.t(), map()) :: {{:ok, map()} | {:error, String.t()}, map()}
  def apply_ui_action(app, "get_active_context", _args) do
    app =
      if app.datagrid_state != nil or Map.get(app, :active_view) == :query_view do
        StateHelpers.persist_active_tab(app)
      else
        app
      end

    tab = StateHelpers.active_tab(app)
    grid = app.datagrid_state || (tab && Map.get(tab, :datagrid_state))

    grid_summary =
      case grid do
        %DataGrid{} = g ->
          row_count = DataGrid.effective_row_count(g)
          {sel_r, sel_c} = g.selected_cell
          sel_row = DataGrid.effective_row_at(g, sel_r)
          sel_val = if is_list(sel_row), do: Enum.at(sel_row, sel_c), else: nil

          %{
            "columns" => g.columns,
            "row_count" => row_count,
            "selected_cell" => [sel_r, sel_c],
            "selected_value" => Strata.Formatter.sanitize_json_value(sel_val),
            "dirty_count" => DataGrid.dirty_count(g),
            "sample_rows" =>
              g |> DataGrid.effective_rows_slice(0, 10) |> Strata.Formatter.sanitize_json_rows()
          }

        _ ->
          nil
      end

    context = %{
      "active_view" => Atom.to_string(app.active_view || :table_view),
      "focus" => Atom.to_string(app.focus || :sidebar),
      "selected_table" => app.selected_table,
      "selected_schema" => app.selected_schema,
      "active_filter" =>
        case app.active_filter do
          nil ->
            nil

          af ->
            %{
              "column" => Map.get(af, :column),
              "op" => to_string(Map.get(af, :op)),
              "value" => Map.get(af, :value)
            }
        end,
      "active_tab" =>
        case tab do
          nil ->
            nil

          t ->
            %{
              "id" => t.id,
              "name" => t.name,
              "kind" => to_string(t.kind),
              "profile_id" => Map.get(t, :profile_id),
              "content" => Map.get(t, :content),
              "executed_sql" => Map.get(t, :executed_sql),
              "last_query_error" => Map.get(t, :last_query_error)
            }
        end,
      "tabs" =>
        Enum.map(app.tabs || [], fn t ->
          %{"id" => t.id, "name" => t.name, "kind" => to_string(t.kind)}
        end),
      "grid" => grid_summary,
      "status_message" => app.status_message
    }

    {{:ok, context}, app}
  end

  def apply_ui_action(app, "apply_filter", args) do
    col = Map.get(args, "column") || Map.get(args, "col") || "* All"
    op_raw = Map.get(args, "op") || Map.get(args, "operator") || "contains"
    op = normalize_filter_op(op_raw)
    text = to_string(Map.get(args, "value") || Map.get(args, "text") || "")
    table_name = Map.get(args, "table")

    app =
      if is_binary(table_name) and table_name != "" and table_name != app.selected_table do
        Grid.load_table_async(app, table_name)
      else
        Tabs.switch_view(app, :table_view)
      end

    cond do
      text == "" and op not in [:is_null, :is_not_null] ->
        {{:error, "Filter value is required for operator #{op}"}, app}

      true ->
        filtered_app =
          app
          |> put_in([Access.key(:filter_bar)], %{
            app.filter_bar
            | open: true,
              focused: false,
              col: col,
              op: op,
              text: text
          })
          |> FilterBar.apply_smart_filter()

        {{:ok,
          %{
            "applied" => true,
            "column" => col,
            "op" => Atom.to_string(op),
            "value" => text,
            "table" => filtered_app.selected_table,
            "status_message" => filtered_app.status_message
          }}, filtered_app}
    end
  end

  def apply_ui_action(app, "open_sql_tab", args) do
    sql = to_string(Map.get(args, "sql") || "")
    name = Map.get(args, "name") || "Agent SQL"
    profile_id = resolve_profile_id(app, args)
    run? = Map.get(args, "run", false) == true

    lines = String.split(sql, "\n")
    cursor = {max(0, length(lines) - 1), String.length(List.last(lines) || "")}

    app =
      app
      |> Tabs.open_tab(
        kind: :query,
        name: name,
        profile_id: profile_id,
        content: sql,
        cursor: cursor
      )
      |> StateHelpers.bump_version(:editor)
      |> Map.put(:focus, :editor)

    active_id = app.active_tab_id

    app =
      app
      |> StateHelpers.update_tab_by_id(active_id, fn t ->
        Map.merge(t, %{
          content: sql,
          cursor: cursor,
          editor_version: Map.get(t, :editor_version, 0) + 1
        })
      end)
      |> then(fn s ->
        reloaded = Enum.find(s.tabs, &(&1.id == active_id))
        if reloaded, do: StateHelpers.hydrate_tab(s, reloaded), else: s
      end)

    app =
      if run? and String.trim(sql) != "" do
        Grid.execute_sql_query_async(app)
      else
        %{app | status_message: "✨ Opened SQL tab '#{name}' via agent"}
      end

    {{:ok,
      %{
        "tab_id" => active_id,
        "name" => name,
        "profile_id" => profile_id,
        "sql" => sql,
        "running" => run? and String.trim(sql) != ""
      }}, app}
  end

  def apply_ui_action(app, "set_active_sql", args) do
    sql_input = to_string(Map.get(args, "sql") || "")
    append? = Map.get(args, "append", false) == true
    run? = Map.get(args, "run", false) == true

    app = StateHelpers.persist_active_tab(app)
    active = StateHelpers.active_tab(app)

    if active != nil and active.kind == :query do
      prev_sql = Map.get(active, :content, "") || ""

      new_sql =
        if append? and String.trim(prev_sql) != "" do
          prev_sql <> "\n" <> sql_input
        else
          sql_input
        end

      prev_cursor = Map.get(active, :cursor, {0, 0}) || {0, 0}
      lines = String.split(new_sql, "\n")
      cursor = {max(0, length(lines) - 1), String.length(List.last(lines) || "")}

      app =
        app
        |> Tabs.switch_view(:query_view)
        |> StateHelpers.update_tab_by_id(active.id, fn t ->
          t
          |> Strata.UI.Components.SQLEditor.push_undo(prev_sql, prev_cursor, new_sql)
          |> Map.merge(%{
            content: new_sql,
            cursor: cursor,
            editor_version: Map.get(t, :editor_version, 0) + 1
          })
        end)
        |> then(fn s ->
          reloaded = Enum.find(s.tabs, &(&1.id == active.id))
          if reloaded, do: StateHelpers.hydrate_tab(s, reloaded), else: s
        end)
        |> StateHelpers.bump_version(:editor)
        |> Map.put(:focus, :editor)

      app =
        if run? and String.trim(new_sql) != "" do
          Grid.execute_sql_query_async(app)
        else
          %{
            app
            | status_message: "✨ Agent updated SQL editor (#{length(lines)} lines · ctrl+z undo)"
          }
        end

      {{:ok,
        %{
          "tab_id" => active.id,
          "previous_sql" => prev_sql,
          "sql" => new_sql,
          "running" => run? and String.trim(new_sql) != ""
        }}, app}
    else
      apply_ui_action(app, "open_sql_tab", Map.put(args, "sql", sql_input))
    end
  end

  def apply_ui_action(app, "jump_to_cell", args) do
    tab = StateHelpers.active_tab(app)
    grid = app.datagrid_state || (tab && Map.get(tab, :datagrid_state))

    case grid do
      %DataGrid{columns: cols} when cols != [] ->
        row_count = DataGrid.effective_row_count(grid)
        target_r = max(0, min(max(0, row_count - 1), parse_int(Map.get(args, "row"), 0)))
        target_c = resolve_col_index(cols, Map.get(args, "col") || Map.get(args, "column"))
        scroll_offset = max(0, target_r - 5)

        updated_grid = %{
          grid
          | mode: :selecting,
            selected_cell: {target_r, target_c},
            scroll_offset: scroll_offset,
            col_offset: max(0, target_c - 2),
            version: grid.version + 1
        }

        app =
          app
          |> Map.put(:focus, :datagrid)
          |> Map.put(:datagrid_state, updated_grid)
          |> Map.put(
            :status_message,
            "🎯 Jumped to cell (#{target_r + 1}, #{Enum.at(cols, target_c)})"
          )

        {{:ok, %{"row" => target_r, "col" => target_c, "column" => Enum.at(cols, target_c)}}, app}

      _ ->
        {{:error, "No active DataGrid with columns loaded"}, app}
    end
  end

  def apply_ui_action(app, unknown, _args) do
    {{:error, "Unknown live UI action '#{unknown}'"}, app}
  end

  # --- GenServer Server Callbacks ---

  @impl true
  def init(opts) do
    app_pid = Keyword.fetch!(opts, :app_pid)
    socket_dir = Keyword.get(opts, :socket_dir, Config.live_sockets_dir())
    default_sock = Keyword.get(opts, :default_socket_path, Config.live_socket_path())
    explicit_socket = Keyword.get(opts, :socket_path)

    {socket_path, manage_default_link?} =
      if is_binary(explicit_socket) and explicit_socket != "" do
        {explicit_socket, false}
      else
        unique = "s_#{System.pid()}_#{System.unique_integer([:positive])}.sock"
        {Path.join(socket_dir, unique), true}
      end

    parent_ref = Process.monitor(app_pid)
    File.mkdir_p!(Path.dirname(socket_path))

    if File.exists?(socket_path) do
      File.rm(socket_path)
    end

    case :gen_tcp.listen(0, [
           :binary,
           {:packet, 4},
           {:active, false},
           {:reuseaddr, true},
           {:ifaddr, {:local, socket_path}}
         ]) do
      {:ok, lsock} ->
        _ = File.chmod(socket_path, 0o600)

        if manage_default_link? do
          point_default_socket(default_sock, socket_path)
        end

        parent = self()

        acceptor =
          spawn_link(fn ->
            accept_loop(lsock, parent, app_pid)
          end)

        {:ok,
         %{
           app_pid: app_pid,
           parent_ref: parent_ref,
           socket_path: socket_path,
           socket_dir: socket_dir,
           default_socket_path: default_sock,
           manage_default_link?: manage_default_link?,
           lsock: lsock,
           acceptor: acceptor
         }}

      {:error, reason} ->
        Logger.debug("LiveBridge failed to listen on #{socket_path}: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{parent_ref: ref} = state) do
    {:stop, :normal, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state[:lsock], do: :gen_tcp.close(state.lsock)
    if state[:socket_path] && File.exists?(state.socket_path), do: File.rm(state.socket_path)

    if state[:manage_default_link?] do
      default_sock = state.default_socket_path

      if File.read_link(default_sock) == {:ok, state.socket_path} do
        _ = File.rm(default_sock)

        surviving =
          state.socket_dir
          |> Path.join("*.sock")
          |> Path.wildcard()
          |> Enum.sort(:desc)
          |> Enum.find(&socket_alive?/1)

        if surviving, do: point_default_socket(default_sock, surviving)
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  defp point_default_socket(default_sock, target_sock) do
    File.mkdir_p!(Path.dirname(default_sock))
    _ = File.rm(default_sock)
    _ = File.ln_s(target_sock, default_sock)
    :ok
  rescue
    _ -> :ok
  end

  # --- Socket Loop & Helpers ---

  defp accept_loop(lsock, bridge_pid, app_pid) do
    case :gen_tcp.accept(lsock) do
      {:ok, client} ->
        spawn(fn -> handle_client(client, app_pid) end)
        accept_loop(lsock, bridge_pid, app_pid)

      {:error, _closed} ->
        :ok
    end
  end

  defp handle_client(client, app_pid) do
    try do
      case :gen_tcp.recv(client, 0, @default_timeout) do
        {:ok, raw} ->
          reply_map =
            with {:ok, %{"action" => action} = msg} <- Jason.decode(raw),
                 args <- Map.get(msg, "args") || %{},
                 true <- is_map(args) do
              case call_pid(app_pid, action, args) do
                {:ok, result} -> %{"ok" => true, "result" => result}
                {:error, err} -> %{"ok" => false, "error" => format_err(err)}
              end
            else
              _ -> %{"ok" => false, "error" => "Invalid LiveBridge payload"}
            end

          _ = :gen_tcp.send(client, Jason.encode!(reply_map))

        {:error, _} ->
          :ok
      end
    after
      :gen_tcp.close(client)
    end
  end

  defp resolve_profile_id(app, args) do
    cond do
      is_binary(Map.get(args, "profile_id")) and Map.get(args, "profile_id") != "" ->
        Map.get(args, "profile_id")

      is_binary(Map.get(args, "connection")) and Map.get(args, "connection") != "" ->
        target = String.downcase(Map.get(args, "connection"))

        ConfigStore.list_profiles()
        |> Enum.find(&(String.downcase(&1.name || "") == target or &1.id == target))
        |> case do
          %{id: id} -> id
          _ -> StateHelpers.current_profile_id(app)
        end

      true ->
        StateHelpers.current_profile_id(app)
    end
  end

  defp normalize_filter_op(op) when is_atom(op), do: op

  defp normalize_filter_op(op) when is_binary(op) do
    case String.downcase(String.trim(op)) do
      v when v in ["=", "eq", "equals"] -> :=
      v when v in ["!=", "<>", "neq", "not_equals"] -> :!=
      v when v in [">", "gt"] -> :>
      v when v in ["<", "lt"] -> :<
      v when v in [">=", "gte"] -> :>=
      v when v in ["<=", "lte"] -> :<=
      "starts_with" -> :starts_with
      "is_null" -> :is_null
      "is_not_null" -> :is_not_null
      _ -> :contains
    end
  end

  defp normalize_filter_op(_), do: :contains

  defp resolve_col_index(cols, idx) when is_integer(idx), do: max(0, min(length(cols) - 1, idx))

  defp resolve_col_index(cols, name) when is_binary(name) do
    case Enum.find_index(cols, &(String.downcase(to_string(&1)) == String.downcase(name))) do
      nil -> 0
      idx -> idx
    end
  end

  defp resolve_col_index(_cols, _), do: 0

  defp parse_int(val, _default) when is_integer(val), do: val

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(val) do
      {n, _} -> n
      :error -> default
    end
  end

  defp parse_int(_, default), do: default

  defp format_err(err) when is_binary(err), do: err
  defp format_err(err), do: inspect(err)
end
