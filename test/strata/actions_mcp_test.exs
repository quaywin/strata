defmodule Strata.ActionsMcpTest do
  use ExUnit.Case, async: false

  alias Strata.{Actions, ConnectionProfile, ConnectionSupervisor, LiveBridge}
  alias Strata.MCP.Server
  alias Strata.UI.App

  defmodule FakeTUI do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      app = Keyword.fetch!(opts, :app)

      {:ok, bridge} =
        LiveBridge.start_link(app_pid: self(), socket_path: Keyword.fetch!(opts, :socket_path))

      {:ok, %{app: app, bridge: bridge}}
    end

    @impl true
    def handle_info({:live_bridge_request, ref, reply_to, action, args}, state) do
      {reply, updated_app} = LiveBridge.apply_ui_action(state.app, action, args)
      send(reply_to, {:live_bridge_reply, ref, reply})
      {:noreply, %{state | app: updated_app}}
    end

    @impl true
    def handle_call(:get_app, _from, state), do: {:reply, state.app, state}

    @impl true
    def terminate(_reason, state) do
      LiveBridge.stop(state.bridge)
      :ok
    end
  end

  setup do
    db_path = Path.join(System.tmp_dir!(), "strata_mcp_#{System.unique_integer([:positive])}.db")

    profile = %ConnectionProfile{
      id: "mcp_db",
      name: "MCP SQLite",
      driver: :sqlite,
      database: db_path,
      password: "secret"
    }

    Strata.ConnectionWorker.execute_query_for_profile(
      profile,
      "CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)"
    )

    Strata.ConnectionWorker.execute_query_for_profile(
      profile,
      "INSERT INTO users (email) VALUES ('a@strata.dev'), ('b@strata.dev')"
    )

    on_exit(fn ->
      _ = ConnectionSupervisor.stop_worker("mcp_db")
      File.rm(db_path)
    end)

    {:ok, profile: profile}
  end

  describe "MCP Server & Headless Actions" do
    test "handles MCP JSON-RPC lifecycle, notifications, tool listing, and Safe Mode enforcement",
         %{profile: prof} do
      init_req =
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => %{}})

      {:reply, init_raw} = Server.handle_line(init_req)
      init_resp = Jason.decode!(init_raw)
      assert init_resp["result"]["serverInfo"]["name"] == "strata"
      assert init_resp["result"]["protocolVersion"] == "2024-11-05"

      notif = Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
      assert :noreply == Server.handle_line(notif)

      list_req = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"})
      {:reply, list_raw} = Server.handle_line(list_req)
      tool_names = Jason.decode!(list_raw)["result"]["tools"] |> Enum.map(& &1["name"])
      assert "run_query" in tool_names
      assert "apply_filter" in tool_names
      assert "open_sql_tab" in tool_names

      # list_connections hides passwords
      {:ok, conns} = Actions.execute("list_connections", %{}, profiles: [prof])
      assert [conn] = conns["connections"]
      refute Map.has_key?(conn, "password")
      assert conn["name"] == "MCP SQLite"

      # run_query enforces read-only by default in MCP
      call_write =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 3,
          "method" => "tools/call",
          "params" => %{
            "name" => "run_query",
            "arguments" => %{"connection" => "MCP SQLite", "sql" => "DELETE FROM users"}
          }
        })

      {:reply, write_raw} = Server.handle_line(call_write, profiles: [prof])
      write_resp = Jason.decode!(write_raw)
      assert write_resp["result"]["isError"] == true

      # SELECT query succeeds via tools/call
      call_select =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 4,
          "method" => "tools/call",
          "params" => %{
            "name" => "run_query",
            "arguments" => %{
              "connection" => "MCP SQLite",
              "sql" => "SELECT id, email FROM users ORDER BY id"
            }
          }
        })

      {:reply, sel_raw} = Server.handle_line(call_select, profiles: [prof])
      sel_resp = Jason.decode!(sel_raw)
      assert sel_resp["result"]["isError"] == false
      text = hd(sel_resp["result"]["content"])["text"] |> Jason.decode!()
      assert text["row_count"] == 2
      assert text["columns"] == ["id", "email"]
    end
  end

  describe "LiveBridge Unix Socket IPC" do
    test "controls live TUI state over real Unix domain socket", %{profile: prof} do
      sock_path =
        Path.join(System.tmp_dir!(), "strata_bridge_#{System.unique_integer([:positive])}.sock")

      on_exit(fn -> File.rm(sock_path) end)

      app =
        App.new(
          tabs: [
            %{
              id: "t1",
              name: "users",
              kind: :table,
              table_name: "users",
              profile_id: prof.id,
              datagrid_state:
                Strata.UI.Components.DataGrid.new(["id", "email"], [
                  [1, "a@strata.dev"],
                  [2, "b@strata.dev"]
                ])
            }
          ],
          active_tab_id: "t1",
          active_view: :table_view,
          selected_table: "users"
        )

      {:ok, tui_pid} = FakeTUI.start_link(app: app, socket_path: sock_path)
      on_exit(fn -> if Process.alive?(tui_pid), do: GenServer.stop(tui_pid) end)

      assert LiveBridge.available?(socket_path: sock_path)

      {:ok, ctx} = Actions.execute("get_active_context", %{}, socket_path: sock_path)
      assert ctx["selected_table"] == "users"
      assert ctx["grid"]["row_count"] == 2

      {:ok, jump} =
        Actions.execute("jump_to_cell", %{"row" => 1, "column" => "email"},
          socket_path: sock_path
        )

      assert jump["row"] == 1
      assert jump["column"] == "email"

      {:ok, opened} =
        Actions.execute(
          "open_sql_tab",
          %{"name" => "Users Audit", "sql" => "SELECT * FROM users"},
          socket_path: sock_path
        )

      assert opened["name"] == "Users Audit"

      {:ok, updated} =
        Actions.execute("set_active_sql", %{"sql" => "WHERE id = 1", "append" => true},
          socket_path: sock_path
        )

      assert updated["previous_sql"] == "SELECT * FROM users"
      assert updated["sql"] == "SELECT * FROM users\nWHERE id = 1"

      final_app = GenServer.call(tui_pid, :get_app)
      assert final_app.active_view == :query_view
      assert length(final_app.tabs) == 2

      # Live agent SQL edits push previous SQL onto undo_stack so Ctrl+Z on TUI reverts it
      undone_app = Strata.UI.Components.SQLEditor.handle_key(final_app, {:ctrl, "z"})
      assert Strata.UI.StateHelpers.active_tab(undone_app).content == "SELECT * FROM users"
    end

    test "runs full E2E JSON-RPC 2.0 loop over StringIO pipe until EOF", %{profile: prof} do
      frames =
        [
          %{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => %{}},
          %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
          %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"},
          %{
            "jsonrpc" => "2.0",
            "id" => 3,
            "method" => "tools/call",
            "params" => %{
              "name" => "run_query",
              "arguments" => %{
                "connection" => "MCP SQLite",
                "sql" => "SELECT count(*) AS cnt FROM users"
              }
            }
          }
        ]
        |> Enum.map_join("\n", &Jason.encode!/1)
        |> Kernel.<>("\n")

      {:ok, in_io} = StringIO.open(frames)
      {:ok, out_io} = StringIO.open("")

      :ok = Server.run(input_device: in_io, output_device: out_io, profiles: [prof])

      {_in_buf, out_buf} = StringIO.contents(out_io)
      lines = out_buf |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

      # Notification produced no reply -> exactly 3 JSON-RPC responses
      assert length(lines) == 3
      assert Enum.at(lines, 0)["id"] == 1
      assert Enum.at(lines, 0)["result"]["serverInfo"]["name"] == "strata"
      assert Enum.at(lines, 1)["id"] == 2
      assert is_list(Enum.at(lines, 1)["result"]["tools"])
      assert Enum.at(lines, 2)["id"] == 3
      call_payload = hd(Enum.at(lines, 2)["result"]["content"])["text"] |> Jason.decode!()
      assert call_payload["rows"] == [[2]]
    end

    test "supports multi-instance LiveBridge socket discovery, stale socket cleanup, and MCP fanout_query",
         %{
           profile: prof
         } do
      sock_dir = Path.join(System.tmp_dir!(), "st_mi_#{System.unique_integer([:positive])}")
      File.mkdir_p!(sock_dir)
      on_exit(fn -> File.rm_rf(sock_dir) end)

      sock_a = Path.join(sock_dir, "win_a.sock")
      sock_b = Path.join(sock_dir, "win_b.sock")
      stale_sock = Path.join(sock_dir, "dead_stale.sock")
      File.write!(stale_sock, "")

      app_a = App.new(selected_table: "orders", active_view: :table_view)
      app_b = App.new(selected_table: "invoices", active_view: :table_view)

      # Spin up two independent FakeTUI servers on separate sockets
      {:ok, tui_a} = FakeTUI.start_link(app: app_a, socket_path: sock_a)
      {:ok, tui_b} = FakeTUI.start_link(app: app_b, socket_path: sock_b)

      on_exit(fn ->
        if Process.alive?(tui_a), do: GenServer.stop(tui_a)
        if Process.alive?(tui_b), do: GenServer.stop(tui_b)
      end)

      {:ok, list_res} = Actions.execute("list_tui_instances", %{}, socket_dir: sock_dir)
      tables = Enum.map(list_res["instances"], & &1["selected_table"]) |> Enum.sort()
      assert tables == ["invoices", "orders"]
      refute File.exists?(stale_sock)

      {:ok, ctx_b} = Actions.execute("get_active_context", %{"socket_path" => sock_b})
      assert ctx_b["selected_table"] == "invoices"

      # Headless MCP fanout_query across named connections + read-only guard
      {:ok, fan_res} =
        Actions.execute(
          "fanout_query",
          %{"connections" => ["MCP SQLite"], "sql" => "SELECT id, email FROM users ORDER BY id"},
          profiles: [prof]
        )

      assert [entry] = fan_res["results"]
      assert entry["connection"] == "MCP SQLite"
      assert entry["row_count"] == 2

      assert {:error, msg} =
               Actions.execute(
                 "fanout_query",
                 %{"connections" => ["MCP SQLite"], "sql" => "DELETE FROM users"},
                 profiles: [prof]
               )

      assert String.contains?(msg, "Safe Mode")
    end
  end
end
