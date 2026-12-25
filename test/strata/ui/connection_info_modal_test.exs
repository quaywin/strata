defmodule Strata.UI.Components.ConnectionInfoModalTest do
  use ExUnit.Case, async: false

  alias Strata.{ConfigStore, ConnectionProfile, ConnectionWorker}
  alias Strata.Core.ConnectionEnv
  alias Strata.UI.App

  alias Strata.UI.Components.{
    ActionsModal,
    ConnectionInfoModal,
    ConnectionModal,
    ConnectionURI,
    Sidebar
  }

  alias Strata.UI.Renderer

  describe "ConnectionEnv & ConfigStore persistence" do
    test "normalizes, labels, badges, and persists :environment in ConfigStore" do
      assert ConnectionEnv.normalize("production") == :prod
      assert ConnectionEnv.normalize("stg") == :staging
      assert ConnectionEnv.normalize("development") == :dev
      assert ConnectionEnv.normalize("local") == :local
      assert ConnectionEnv.normalize("unknown") == :none

      assert ConnectionEnv.badge(:prod) == "[PROD]"
      assert ConnectionEnv.color(:prod) == :red
      assert ConnectionEnv.badge(:none) == nil

      prof = %ConnectionProfile{
        id: "env_test_#{System.unique_integer([:positive])}",
        name: "Prod DB",
        driver: :postgres,
        host: "db.prod",
        port: 5432,
        database: "app",
        username: "app",
        options: %{ssl: true, safety_mode: :read_only, environment: :prod}
      }

      on_exit(fn -> ConfigStore.delete_profile(prof.id) end)
      assert :ok = ConfigStore.put_profile(prof)
      loaded = ConfigStore.get_profile(prof.id)
      assert ConnectionEnv.get(loaded) == :prod
      assert loaded.options[:safety_mode] == :read_only
    end
  end

  describe "ConnectionURI formatting helpers" do
    test "formats URI, CLI command, .env snippet, and SSH forward command" do
      pg = %ConnectionProfile{
        id: "pg1",
        name: "Prod",
        driver: :postgres,
        host: "db.internal",
        port: 5432,
        database: "orders",
        username: "admin",
        password: "p@ss:word",
        options: %{ssl: true},
        ssh: %{
          host: "bastion.example.com",
          port: 2222,
          username: "ops",
          identity_file: "~/.ssh/id_ed25519"
        }
      }

      assert ConnectionURI.format_uri(pg) ==
               "postgres://admin:***@db.internal:5432/orders?sslmode=verify-full"

      assert ConnectionURI.format_uri(pg, include_password?: true) ==
               "postgres://admin:p%40ss%3Aword@db.internal:5432/orders?sslmode=verify-full"

      assert ConnectionURI.format_cli_command(pg) ==
               ~s(psql "postgres://admin@db.internal:5432/orders?sslmode=verify-full")

      assert ConnectionURI.format_cli_command(pg, include_password?: true) ==
               ~s(psql "postgres://admin:p%40ss%3Aword@db.internal:5432/orders?sslmode=verify-full")

      assert ConnectionURI.format_env_snippet(pg) ==
               ~s(DATABASE_URL="postgres://admin:***@db.internal:5432/orders?sslmode=verify-full")

      assert ConnectionURI.format_ssh_command(pg) ==
               "ssh -N -L 15432:db.internal:5432 ops@bastion.example.com -p 2222 -i ~/.ssh/id_ed25519"

      # Preserves ${ENV_VAR} placeholders unencoded
      pg_env = %{pg | password: "${DB_PASSWORD}", ssh: nil}

      assert ConnectionURI.format_uri(pg_env, include_password?: true) ==
               "postgres://admin:${DB_PASSWORD}@db.internal:5432/orders?sslmode=verify-full"

      my = %ConnectionProfile{
        id: "my1",
        name: "MySQL",
        driver: :mysql,
        host: "mysql.local",
        port: 3306,
        database: "shop",
        username: "root",
        password: "pw",
        options: %{ssl: true}
      }

      assert ConnectionURI.format_uri(my) ==
               "mysql://root:***@mysql.local:3306/shop?ssl-mode=VERIFY_IDENTITY"

      assert ConnectionURI.format_cli_command(my) ==
               "mysql -h mysql.local -P 3306 -u root -p shop --ssl-mode=REQUIRED"

      assert ConnectionURI.format_cli_command(my, include_password?: true) ==
               "mysql -h mysql.local -P 3306 -u root -ppw shop --ssl-mode=REQUIRED"

      sq = %ConnectionProfile{
        id: "sq1",
        name: "Local",
        driver: :sqlite,
        database: "/tmp/my app.sqlite"
      }

      assert ConnectionURI.format_uri(sq) == "/tmp/my app.sqlite"
      assert ConnectionURI.format_cli_command(sq) == "sqlite3 '/tmp/my app.sqlite'"
      assert ConnectionURI.format_ssh_command(sq) == nil
    end
  end

  describe "ConnectionInfoModal behavior & rendering" do
    test "supports copying URI, CLI, password, .env, reveal toggle, probe, edit, and renders cleanly" do
      Process.delete(:strata_test_clipboard)

      prof = %ConnectionProfile{
        id: "info_pg",
        name: "Primary",
        driver: :postgres,
        host: "pg.internal",
        port: 5432,
        database: "core",
        username: "deployer",
        password: "topsecret",
        options: %{ssl: true, safety_mode: :confirm_writes, environment: :prod}
      }

      modal = ConnectionInfoModal.new(prof, connection_status: :connected)
      rendered = ConnectionInfoModal.render(modal, %{width: 80, height: 24})
      assert rendered.title == "CONNECTION INFO (POSTGRES)"

      pass_field = Enum.find(rendered.fields, &(&1.key == :info_password))
      assert pass_field.value =~ "*"
      refute pass_field.value =~ "topsecret"

      # Copy masked URI via "u"
      m1 = ConnectionInfoModal.handle_key(modal, "u")

      assert Process.get(:strata_test_clipboard) ==
               "postgres://deployer:***@pg.internal:5432/core?sslmode=verify-full"

      assert m1.status_message =~ "masked"

      # Toggle reveal via "s" and copy URI with password + CLI + password + .env
      m2 = ConnectionInfoModal.handle_key(m1, "s")
      assert m2.reveal_password? == true
      rendered_shown = ConnectionInfoModal.render(m2, %{width: 80, height: 24})
      assert Enum.find(rendered_shown.fields, &(&1.key == :info_password)).value == "topsecret"

      _m3 = ConnectionInfoModal.handle_key(m2, "y")

      assert Process.get(:strata_test_clipboard) ==
               "postgres://deployer:topsecret@pg.internal:5432/core?sslmode=verify-full"

      _m4 = ConnectionInfoModal.handle_key(m2, "c")

      assert Process.get(:strata_test_clipboard) ==
               ~s(psql "postgres://deployer:topsecret@pg.internal:5432/core?sslmode=verify-full")

      _m5 = ConnectionInfoModal.handle_key(m2, "p")
      assert Process.get(:strata_test_clipboard) == "topsecret"

      _m6 = ConnectionInfoModal.handle_key(m2, "v")

      assert Process.get(:strata_test_clipboard) ==
               ~s(DATABASE_URL="postgres://deployer:topsecret@pg.internal:5432/core?sslmode=verify-full")

      # Apply background live diagnostics (status: :idle): updates Status without clobbering default hint
      auto_diag =
        ConnectionInfoModal.apply_probe_result(
          modal,
          {:ok, %{status: :connected, server_version: "PostgreSQL 16.4", latency_ms: 9}}
        )

      assert auto_diag.server_version == "PostgreSQL 16.4"

      # Security row displays explicit SSL mode instead of generic "Enabled"
      req_prof = %{prof | options: %{ssl: true, ssl_mode: :require, safety_mode: :confirm_writes}}

      req_rendered =
        ConnectionInfoModal.render(ConnectionInfoModal.new(req_prof), %{width: 80, height: 24})

      sec_field = Enum.find(req_rendered.fields, &(&1.key == :info_security))
      assert sec_field.value =~ "Require (no CA check)"
      assert auto_diag.latency_ms == 9
      assert auto_diag.status == :idle
      assert auto_diag.status_message == nil

      assert ConnectionInfoModal.render(auto_diag, %{width: 80, height: 24}).status_message =~
               "[p] pass"

      # Apply explicit manual probe (status: :probing): sets ⚡ Live ping OK status_message
      probed =
        ConnectionInfoModal.apply_probe_result(
          %{m2 | status: :probing},
          {:ok, %{status: :connected, server_version: "PostgreSQL 16.4", latency_ms: 9}}
        )

      assert probed.server_version == "PostgreSQL 16.4"
      assert probed.latency_ms == 9
      assert probed.status == :ok
      assert probed.status_message =~ "PostgreSQL 16.4"

      assert {:probe, _} = ConnectionInfoModal.handle_key(probed, "t")
      assert {:edit, _} = ConnectionInfoModal.handle_key(probed, "e")
      assert {:cancel, _} = ConnectionInfoModal.handle_key(probed, :esc)

      # Draws into ExRatatui.CellSession cleanly
      app = App.new(window_size: {100, 32}) |> App.push_modal(probed)
      session = ExRatatui.CellSession.new(100, 32)
      frame = %ExRatatui.Frame{width: 100, height: 32}
      assert :ok == ExRatatui.CellSession.draw(session, App.render(app, frame))
    end

    test "handles SQLite/passwordless messages cleanly and wraps long URI with accurate button clicks" do
      Process.delete(:strata_test_clipboard)

      sq = %ConnectionProfile{
        id: "sq_info",
        name: "Local SQLite",
        driver: :sqlite,
        database: "/tmp/local_app.sqlite"
      }

      sq_modal = ConnectionInfoModal.new(sq)
      sq_copied = ConnectionInfoModal.handle_key(sq_modal, "u")
      assert Process.get(:strata_test_clipboard) == "/tmp/local_app.sqlite"
      assert sq_copied.status_message == "📋 Copied DB path"

      sq_toggled = ConnectionInfoModal.handle_key(sq_copied, "s")
      assert sq_toggled.reveal_password? == false
      assert sq_toggled.status_message == "ℹ️ This connection has no password"

      no_pass_pg = %ConnectionProfile{
        id: "pg_nopass",
        name: "NoPass",
        driver: :postgres,
        host: "rds-extremely-long-endpoint.cluster-abcdef123456.ap-southeast-1.rds.amazonaws.com",
        port: 5432,
        database: "analytics_production_warehouse",
        username: "readonly_service",
        password: "",
        options: %{ssl: true}
      }

      np_modal = ConnectionInfoModal.new(no_pass_pg)
      np_copied = ConnectionInfoModal.handle_key(np_modal, "u")
      assert np_copied.status_message == "📋 Copied URI"
      refute np_copied.status_message =~ "(masked)"

      # Wrapped URI takes > 1 row and button click still hits [ Close ] accurately
      app = App.new(window_size: {100, 34}) |> App.push_modal(np_modal)
      area = Renderer.modal_area_for(app, {100, 34})
      fields = ConnectionInfoModal.render(np_modal, area).fields
      {inputs, buttons} = Enum.split_with(fields, &(&1.type != :button))
      row_map = Renderer.modal_field_row_map(inputs, area.width - 2)
      total_rows = Enum.reduce(row_map, 0, fn {_f, n}, acc -> acc + n end)
      assert total_rows > length(inputs)

      layout = Renderer.modal_button_bar_layout(buttons, area.width - 2)
      close_btn = Enum.find(layout.all, &(&1.key == :close_button))
      btn_y = area.y + 1 + total_rows + 1
      btn_x = area.x + 1 + close_btn.start_x + 2

      after_close = App.handle_mouse(app, {:click, btn_x, btn_y})
      assert after_close.modals == []
    end
  end

  describe "Sidebar shortcuts, duplicate, ActionsModal, and Env badges" do
    test "sidebar i/y/p open info modal, copy URI, and duplicate connection" do
      Process.delete(:strata_test_clipboard)

      prof = %ConnectionProfile{
        id: "sb_prof_#{System.unique_integer([:positive])}",
        name: "Analytics",
        driver: :postgres,
        host: "analytics.db",
        port: 5432,
        database: "warehouse",
        username: "analyst",
        password: "pw",
        options: %{environment: :staging, safety_mode: :read_only}
      }

      on_exit(fn -> ConfigStore.delete_profile(prof.id) end)
      assert :ok = ConfigStore.put_profile(prof)

      node = Sidebar.idle_node(prof)
      assert node.environment == :staging

      app =
        App.new(
          focus: :sidebar,
          sidebar: %Strata.UI.State.SidebarState{nodes: [node], selected_id: prof.id}
        )

      # [y] quick copies masked URI
      copied_app = App.handle_key(app, "y")

      assert Process.get(:strata_test_clipboard) ==
               "postgres://analyst:***@analytics.db:5432/warehouse"

      assert copied_app.status_message =~ "Copied URI"

      # [i] opens ConnectionInfoModal; [e] inside it switches to ConnectionModal
      info_app = App.handle_key(app, "i")
      assert [%ConnectionInfoModal{profile: %{id: id}}] = info_app.modals
      assert id == prof.id

      edit_from_info = App.handle_key(info_app, "e")
      assert [%ConnectionModal{id: edit_id, environment: :staging}] = edit_from_info.modals
      assert edit_id == prof.id

      # [p] duplicates connection with id: nil and (Copy) suffix
      dup_app = App.handle_key(app, "p")

      assert [%ConnectionModal{id: nil, name: "Analytics (Copy)", environment: :staging}] =
               dup_app.modals

      # ActionsModal exposes sidebar_conn_info, sidebar_copy_uri, sidebar_duplicate_conn
      actions =
        ActionsModal.new(Strata.UI.Components.DataGrid.new(), :query_view, focus: :sidebar)

      ids = Enum.map(actions.items, & &1.id)
      assert :sidebar_conn_info in ids
      assert :sidebar_copy_uri in ids
      assert :sidebar_duplicate_conn in ids
    end

    test "renders environment badge on Sidebar & Tab Bar while preserving 1:1 tab close_rect alignment" do
      prof = %ConnectionProfile{
        id: "badge_prof_#{System.unique_integer([:positive])}",
        name: "Billing",
        driver: :postgres,
        host: "prod.db",
        port: 5432,
        database: "billing",
        username: "app",
        options: %{environment: :prod}
      }

      on_exit(fn -> ConfigStore.delete_profile(prof.id) end)
      assert :ok = ConfigStore.put_profile(prof)

      node = Sidebar.idle_node(prof)

      app =
        App.new(
          window_size: {120, 40},
          focus: :sidebar,
          sidebar: %Strata.UI.State.SidebarState{nodes: [node], selected_id: prof.id}
        )
        |> App.open_tab(name: "Query Prod", profile_id: prof.id)

      layout = Renderer.layout(app.window_size, app.active_view)
      tb = Renderer.tab_bar_layout(app, layout.tabs)
      prod_tab = Enum.find(tb.tabs, &(&1.environment == :prod))
      assert prod_tab != nil
      assert prod_tab.label =~ "[PROD]"
      assert prod_tab.label =~ "[×]"

      session = ExRatatui.CellSession.new(120, 40)
      frame = %ExRatatui.Frame{width: 120, height: 40}
      assert :ok == ExRatatui.CellSession.draw(session, App.render(app, frame))

      snap = ExRatatui.CellSession.take_cells(session)

      tab_row =
        snap.cells
        |> Enum.filter(&(&1.row == prod_tab.close_rect.y))
        |> Map.new(&{&1.col, &1.symbol})

      cx = prod_tab.close_rect.x
      assert {tab_row[cx], tab_row[cx + 1], tab_row[cx + 2]} == {"[", "×", "]"}

      # Sidebar cells also contain [PROD]
      sb_text =
        snap.cells
        |> Enum.filter(&(&1.row == 1 and &1.col < layout.sidebar.width))
        |> Enum.sort_by(& &1.col)
        |> Enum.map_join("", & &1.symbol)

      assert sb_text =~ "[PROD]"
    end

    test "renders active :table tab [LOC] badge with black pill contrast and exact [×] alignment" do
      prof = %ConnectionProfile{
        id: "loc_prof_#{System.unique_integer([:positive])}",
        name: "DevSQLite",
        driver: :sqlite,
        database: ":memory:",
        options: %{environment: :local}
      }

      on_exit(fn -> ConfigStore.delete_profile(prof.id) end)
      assert :ok = ConfigStore.put_profile(prof)

      node = Sidebar.idle_node(prof)

      app =
        App.new(
          window_size: {120, 40},
          active_view: :table_view,
          tabs: [
            Strata.UI.StateHelpers.build_table_tab("t_loc", "users",
              profile_id: prof.id,
              table_name: "users"
            )
          ],
          active_tab_id: "t_loc",
          sidebar: %Strata.UI.State.SidebarState{nodes: [node], selected_id: prof.id}
        )

      layout = Renderer.layout(app.window_size, app.active_view)
      tb = Renderer.tab_bar_layout(app, layout.tabs)
      loc_tab = hd(tb.tabs)
      assert loc_tab.label =~ "[LOC]"

      widgets = Renderer.render(app)

      tab_para =
        Enum.find_value(widgets, fn {w, r} ->
          if is_struct(w, ExRatatui.Widgets.Paragraph) and r.y == 0 and r.x == loc_tab.rect.x and
               is_list(w.text),
             do: w
        end)

      [line] = tab_para.text
      loc_span = Enum.find(line.spans, &(&1.content == "[LOC]"))
      assert loc_span != nil
      assert loc_span.style.fg == :cyan
      assert loc_span.style.bg == :black
    end
  end

  describe "ConnectionWorker.probe_connection/1 & live_diagnostics/1" do
    test "returns server version and latency for SQLite" do
      prof = %ConnectionProfile{
        id: "probe_sq_#{System.unique_integer([:positive])}",
        name: "Mem",
        driver: :sqlite,
        database: ":memory:"
      }

      assert {:ok, info} = ConnectionWorker.probe_connection(prof)
      assert is_integer(info.latency_ms)
      assert info.driver == :sqlite
      assert String.starts_with?(info.server_version, "SQLite ")

      assert {:ok, %{status: :idle, latency_ms: nil, server_version: nil}} =
               ConnectionWorker.live_diagnostics(prof)
    end
  end
end
