defmodule Strata.UI.Components.ConnectionModalTest do
  use ExUnit.Case, async: true
  alias Strata.UI.Components.ConnectionModal
  alias Strata.ConnectionProfile

  describe "new/1 & to_profile/1" do
    test "initializes default connection modal state" do
      modal = ConnectionModal.new()
      assert modal.driver == :postgres
      assert modal.host == "localhost"
      assert modal.port == 5432
      assert modal.focused_field == :name
      assert modal.status == :idle
      assert modal.status_message == nil
    end

    test "initializes from existing ConnectionProfile struct" do
      profile = %ConnectionProfile{
        id: "prod_db",
        name: "Prod DB",
        driver: :mysql,
        host: "db.internal",
        port: 3306,
        database: "app_prod",
        username: "admin",
        password: "secretpassword",
        ssh_profile_id: "ssh_bastion"
      }

      modal = ConnectionModal.new(profile: profile)
      assert modal.id == "prod_db"
      assert modal.name == "Prod DB"
      assert modal.driver == :mysql
      assert modal.host == "db.internal"
      assert modal.port == 3306
      assert modal.database == "app_prod"
      assert modal.ssh_profile_id == "ssh_bastion"
    end

    test "to_profile converts modal state to ConnectionProfile" do
      modal =
        ConnectionModal.new(
          name: "Test Postgres",
          driver: :postgres,
          host: "10.0.0.1",
          port: 5432,
          database: "mydb",
          username: "postgres",
          password: "pass",
          ssh_profile_id: "bastion"
        )

      profile = ConnectionModal.to_profile(modal)
      assert profile.name == "Test Postgres"
      assert profile.driver == :postgres
      assert profile.host == "10.0.0.1"
      assert profile.port == 5432
      assert profile.database == "mydb"
      assert profile.username == "postgres"
      assert profile.password == "pass"
      assert profile.ssh_profile_id == "bastion"
    end
  end

  describe "handle_key/2 field navigation and input" do
    test "navigates focused fields with tab and shift_tab / arrows" do
      modal = ConnectionModal.new()
      assert modal.focused_field == :name

      modal = ConnectionModal.handle_key(modal, :tab)
      assert modal.focused_field == :driver

      modal = ConnectionModal.handle_key(modal, :tab)
      assert modal.focused_field == :host

      modal = ConnectionModal.handle_key(modal, :shift_tab)
      assert modal.focused_field == :driver
    end

    test "cycles driver options when driver field is focused" do
      modal = ConnectionModal.new(driver: :postgres)
      modal = %{modal | focused_field: :driver}

      modal = ConnectionModal.handle_key(modal, :right)
      assert modal.driver == :mysql

      modal = ConnectionModal.handle_key(modal, :right)
      assert modal.driver == :sqlite

      modal = ConnectionModal.handle_key(modal, :right)
      assert modal.driver == :postgres
    end

    test "cycles ssl_mode and exposes cacertfile when verifying certificates" do
      modal = ConnectionModal.new(ssl: false)
      assert modal.ssl_mode == :disable
      refute :cacertfile in ConnectionModal.visible_fields(modal)

      m1 = ConnectionModal.handle_key(%{modal | focused_field: :ssl_mode}, :space)
      assert m1.ssl_mode == :require
      assert m1.ssl == true
      refute :cacertfile in ConnectionModal.visible_fields(m1)

      m2 = ConnectionModal.handle_key(m1, :space)
      assert m2.ssl_mode == :verify_ca
      assert :cacertfile in ConnectionModal.visible_fields(m2)

      m3 = ConnectionModal.handle_key(m2, :space)
      assert m3.ssl_mode == :verify_full
      assert :cacertfile in ConnectionModal.visible_fields(m3)

      m4 = ConnectionModal.handle_key(m3, :space)
      assert m4.ssl_mode == :disable
      assert m4.ssl == false
    end

    test "appends characters to focused text field" do
      modal = ConnectionModal.new(name: "DB", focused_field: :name)

      modal = ConnectionModal.handle_key(modal, "1")
      assert modal.name == "DB1"

      modal = ConnectionModal.handle_key(modal, :backspace)
      assert modal.name == "DB"
    end
  end

  describe "test_connection/2" do
    test "updates status to ok on successful test_fn call" do
      modal = ConnectionModal.new(name: "OK DB")

      test_fn = fn _profile -> :ok end
      modal = ConnectionModal.test_connection(modal, test_fn)

      assert modal.status == :ok
      assert modal.status_message =~ "Connection successful"
    end

    test "updates status to error on failed test_fn call" do
      modal = ConnectionModal.new(name: "Bad DB")

      test_fn = fn _profile -> {:error, "Access denied"} end
      modal = ConnectionModal.test_connection(modal, test_fn)

      assert modal.status == :error
      assert modal.status_message =~ "Access denied"
    end

    test "formats DBConnection.ConnectionError, Postgrex.Error, MyXQL.Error, and SSH tunnel errors cleanly" do
      modal = ConnectionModal.new(name: "PG DB")

      db_err = %DBConnection.ConnectionError{
        message: "tcp connect (127.0.0.1:5432): connection refused - :econnrefused"
      }

      pg_modal = ConnectionModal.test_connection(modal, fn _ -> {:error, db_err} end)
      assert pg_modal.status == :error

      assert pg_modal.status_message ==
               "❌ Connection failed: tcp connect (127.0.0.1:5432): connection refused - :econnrefused"

      refute pg_modal.status_message =~ "%DBConnection.ConnectionError"

      pg_auth_err =
        Postgrex.Error.exception(
          postgres: %{
            severity: "FATAL",
            code: "28P01",
            message: "password authentication failed for user \"postgres\""
          }
        )

      auth_modal = ConnectionModal.apply_test_result(modal, {:error, pg_auth_err})
      assert auth_modal.status == :error
      assert auth_modal.status_message =~ "password authentication failed"
      refute auth_modal.status_message =~ "%Postgrex.Error"

      ssh_modal =
        ConnectionModal.apply_test_result(modal, {:error, {:ssh_tunnel_failed, :econnrefused}})

      assert ssh_modal.status == :error

      assert ssh_modal.status_message ==
               "❌ Connection failed: SSH tunnel failed: Connection refused (:econnrefused)"

      sqlite_modal = ConnectionModal.apply_test_result(modal, {:error, :database_open_failed})

      assert sqlite_modal.status_message ==
               "❌ Connection failed: Failed to open SQLite database file"
    end
  end

  describe "render/2" do
    test "returns structured map containing title and fields" do
      modal = ConnectionModal.new(name: "My DB")
      rendered = ConnectionModal.render(modal, %{width: 60, height: 20})

      assert rendered.title =~ "CONNECTION"
      assert is_list(rendered.fields)
      assert rendered.focused_field == :name
    end

    test "hides network/auth fields for sqlite driver and uses DB File Path label" do
      sqlite_modal = ConnectionModal.new(driver: :sqlite, database: "/tmp/app.db")
      fields = ConnectionModal.visible_fields(:sqlite)

      assert fields == [
               :name,
               :driver,
               :database,
               :auto_connect,
               :safety_mode,
               :environment,
               :test_button,
               :save_button,
               :cancel_button
             ]

      rendered = ConnectionModal.render(sqlite_modal, %{width: 72, height: 22})
      labels = Enum.map(rendered.fields, & &1.label)
      assert "DB File Path" in labels
      assert "Auto-Connect" in labels
      refute "Host" in labels
      refute "Password" in labels
    end

    test "toggles auto_connect and persists it to ConnectionProfile" do
      modal = ConnectionModal.new()
      assert modal.auto_connect == false

      toggled = ConnectionModal.handle_key(%{modal | focused_field: :auto_connect}, :space)
      assert toggled.auto_connect == true

      prof = ConnectionModal.to_profile(toggled)
      assert prof.auto_connect == true

      reopened = ConnectionModal.new(profile: prof)
      assert reopened.auto_connect == true
    end
  end

  describe "UX safeguards & URI parsing" do
    test "Enter in text field moves to next field instead of saving prematurely" do
      modal = ConnectionModal.new(focused_field: :host)
      next = ConnectionModal.handle_key(modal, :enter)
      assert %ConnectionModal{focused_field: :port} = next
    end

    test "cycling driver updates default port/database/username intelligently" do
      modal = ConnectionModal.new(driver: :postgres, focused_field: :driver)
      mysql_modal = ConnectionModal.handle_key(modal, :right)
      assert mysql_modal.driver == :mysql
      assert mysql_modal.port == 3306
      assert mysql_modal.username == "root"
      assert mysql_modal.database == ""
    end

    test "ignores free-text typing on :ssh_profile_id selector field" do
      modal = ConnectionModal.new(focused_field: :ssh_profile_id, ssh_profile_id: nil)
      after_type = ConnectionModal.handle_key(modal, "x")
      assert after_type.ssh_profile_id == nil
    end

    test "parse_uri & apply_uri populate Postgres/MySQL URIs and SQLite paths" do
      uri_modal =
        ConnectionModal.new()
        |> ConnectionModal.apply_uri("postgres://admin:s3cret@db.host:5433/prod?sslmode=require")

      assert uri_modal.driver == :postgres
      assert uri_modal.host == "db.host"
      assert uri_modal.port == 5433
      assert uri_modal.username == "admin"
      assert uri_modal.password == "s3cret"
      assert uri_modal.database == "prod"
      assert uri_modal.ssl == true
      assert uri_modal.ssl_mode == :require

      maria_modal =
        ConnectionModal.new()
        |> ConnectionModal.apply_uri(
          "mariadb://app:pw@db.host:3307/shop?ssl-mode=VERIFY_IDENTITY&cacertfile=/etc/ca.pem"
        )

      assert maria_modal.driver == :mysql
      assert maria_modal.port == 3307
      assert maria_modal.ssl_mode == :verify_full
      assert maria_modal.cacertfile == "/etc/ca.pem"

      sq_uri = ConnectionModal.new() |> ConnectionModal.apply_uri("sqlite:///tmp/local.db")
      assert sq_uri.driver == :sqlite
      assert sq_uri.database == "/tmp/local.db"

      sq_mem = ConnectionModal.new() |> ConnectionModal.apply_uri("sqlite://:memory:")
      assert sq_mem.driver == :sqlite
      assert sq_mem.database == ":memory:"

      sqlite_modal = ConnectionModal.new() |> ConnectionModal.apply_uri("/var/data/strata.sqlite")
      assert sqlite_modal.driver == :sqlite
      assert sqlite_modal.database == "/var/data/strata.sqlite"
    end

    test "navigates horizontally across action buttons with left and right arrows" do
      modal = ConnectionModal.new(focused_field: :test_button)
      m2 = ConnectionModal.handle_key(modal, :right)
      assert m2.focused_field == :save_button

      m3 = ConnectionModal.handle_key(m2, :right)
      assert m3.focused_field == :cancel_button

      m4 = ConnectionModal.handle_key(m3, :left)
      assert m4.focused_field == :save_button
    end

    test "supports cycling SSH tunnel between None, ~/.ssh/config profiles, and inline Manual SSH" do
      modal = ConnectionModal.new(focused_field: :ssh_profile_id)
      refute :ssh_host in ConnectionModal.visible_fields(modal)

      # Cycle forward from :none -> :manual (2nd option)
      manual_modal = ConnectionModal.handle_key(modal, :right)
      assert manual_modal.ssh_mode == :manual
      assert :ssh_host in ConnectionModal.visible_fields(manual_modal)
      assert :ssh_identity_file in ConnectionModal.visible_fields(manual_modal)

      # Type manual SSH details
      filled =
        manual_modal
        |> ConnectionModal.handle_key(:tab)
        |> ConnectionModal.handle_key("bastion.io")
        |> ConnectionModal.handle_key(:tab)
        |> ConnectionModal.handle_key(:backspace)
        |> ConnectionModal.handle_key(:backspace)
        |> ConnectionModal.handle_key("2222")
        |> ConnectionModal.handle_key(:tab)
        |> ConnectionModal.handle_key("deploy")
        |> ConnectionModal.handle_key(:tab)
        |> ConnectionModal.handle_key("pw")
        |> ConnectionModal.handle_key(:tab)
        |> ConnectionModal.handle_key("~/.ssh/id_ed25519")
        |> ConnectionModal.handle_key(:tab)
        |> ConnectionModal.handle_key("keypass")
        |> ConnectionModal.handle_key(:tab)
        |> ConnectionModal.handle_key(:space)

      prof = ConnectionModal.to_profile(filled)
      assert prof.ssh_profile_id == nil

      assert prof.ssh == %{
               host: "bastion.io",
               port: 2222,
               username: "deploy",
               password: "pw",
               identity_file: "~/.ssh/id_ed25519",
               passphrase: "keypass",
               strict_host_key: true
             }

      # Re-opening from ConnectionProfile restores manual SSH mode and fields
      reopened = ConnectionModal.new(profile: prof)
      assert reopened.ssh_mode == :manual
      assert reopened.ssh_host == "bastion.io"
      assert reopened.ssh_port == 2222
      assert reopened.ssh_username == "deploy"
      assert reopened.ssh_password == "pw"
      assert reopened.ssh_identity_file == "~/.ssh/id_ed25519"
      assert reopened.ssh_passphrase == "keypass"
      assert reopened.ssh_strict_host_key == true

      # Cycling back to :none hides manual SSH fields cleanly
      none_modal =
        ConnectionModal.handle_key(%{reopened | focused_field: :ssh_profile_id}, :left)

      assert none_modal.ssh_mode == :none
      refute :ssh_host in ConnectionModal.visible_fields(none_modal)
    end

    test "exports dropdown_options and applies dropdown selection for :driver and :ssh_profile_id" do
      modal = ConnectionModal.new()

      driver_opts = ConnectionModal.dropdown_options(modal, :driver)
      assert Enum.map(driver_opts, & &1.value) == [:postgres, :mysql, :sqlite]
      assert Enum.find(driver_opts, & &1.selected?).value == :postgres

      mysql_modal = ConnectionModal.apply_dropdown_selection(modal, :driver, :mysql)
      assert mysql_modal.driver == :mysql
      assert mysql_modal.port == 3306
      assert mysql_modal.username == "root"

      ssh_opts = ConnectionModal.dropdown_options(mysql_modal, :ssh_profile_id)
      assert Enum.at(ssh_opts, 0).value == :none
      assert Enum.at(ssh_opts, 0).selected?
      assert Enum.at(ssh_opts, 1).value == :manual

      manual_modal =
        ConnectionModal.apply_dropdown_selection(mysql_modal, :ssh_profile_id, :manual)

      assert manual_modal.ssh_mode == :manual
      assert :ssh_host in ConnectionModal.visible_fields(manual_modal)
    end
  end

  describe "rich cursor editing, password reveal, URI copy, environment, and rich test results" do
    test "supports cursor movement, mid-string insert, delete, ctrl+a/e/u/k/w, and port editing" do
      modal = ConnectionModal.new(host: "db.local", focused_field: :host)

      # Move cursor left 3 chars (before "cal"), insert "prod." -> "db.prod.local"
      m =
        modal
        |> ConnectionModal.handle_key(:left)
        |> ConnectionModal.handle_key(:left)
        |> ConnectionModal.handle_key(:left)
        |> ConnectionModal.handle_key(:left)
        |> ConnectionModal.handle_key(:left)
        |> ConnectionModal.handle_key("prod.")

      assert m.host == "db.prod.local"
      assert m.cursor_pos == 8

      # :delete removes character at cursor ('l')
      m_del = ConnectionModal.handle_key(m, :delete)
      assert m_del.host == "db.prod.ocal"
      assert m_del.cursor_pos == 8

      # :home / {:ctrl, "a"} jumps to 0, :end / {:ctrl, "e"} jumps to end
      m_home = ConnectionModal.handle_key(m_del, {:ctrl, "a"})
      assert m_home.cursor_pos == 0
      m_end = ConnectionModal.handle_key(m_home, {:ctrl, "e"})
      assert m_end.cursor_pos == String.length("db.prod.ocal")

      # {:ctrl, "w"} deletes previous word (respecting host/path delimiters)
      m_cw =
        ConnectionModal.new(host: "alpha beta", focused_field: :host)
        |> ConnectionModal.handle_key({:ctrl, "w"})

      assert m_cw.host == "alpha "

      m_cw_host =
        ConnectionModal.new(host: "db.prod.local", focused_field: :host)
        |> ConnectionModal.handle_key({:ctrl, "w"})

      assert m_cw_host.host == "db.prod."

      m_cw_path =
        ConnectionModal.new(
          driver: :sqlite,
          database: "/var/data/app.sqlite",
          focused_field: :database
        )
        |> ConnectionModal.handle_key({:ctrl, "w"})

      assert m_cw_path.database == "/var/data/app."

      # {:ctrl, "k"} deletes from cursor to end
      m_ck =
        ConnectionModal.new(host: "hello_world", focused_field: :host, cursor_pos: 5)
        |> ConnectionModal.handle_key({:ctrl, "k"})

      assert m_ck.host == "hello"

      # {:ctrl, "u"} clears entire field including port
      m_cu =
        ConnectionModal.new(port: 5432, focused_field: :port)
        |> ConnectionModal.handle_key({:ctrl, "u"})

      assert m_cu.port == 0
      assert m_cu.cursor_pos == 0

      # Typing digits on cleared port sets new port cleanly
      m_port = ConnectionModal.handle_key(m_cu, "5433")
      assert m_port.port == 5433

      # Tab resets cursor_pos to nil
      m_tab = ConnectionModal.handle_key(m, :tab)
      assert m_tab.cursor_pos == nil
    end

    test "ctrl+r toggles password visibility for password and ssh_password" do
      modal =
        ConnectionModal.new(
          password: "secret",
          ssh_mode: :manual,
          ssh_host: "bastion",
          ssh_password: "sshpw"
        )

      masked = ConnectionModal.render(modal, %{width: 72, height: 26})
      pass_f = Enum.find(masked.fields, &(&1.key == :password))
      ssh_pass_f = Enum.find(masked.fields, &(&1.key == :ssh_password))
      assert pass_f.value == "******"
      assert ssh_pass_f.value == "*****"
      assert pass_f.revealed? == false

      toggled = ConnectionModal.handle_key(modal, {:ctrl, "r"})
      assert toggled.reveal_password? == true

      shown = ConnectionModal.render(toggled, %{width: 72, height: 26})
      pass_f2 = Enum.find(shown.fields, &(&1.key == :password))
      ssh_pass_f2 = Enum.find(shown.fields, &(&1.key == :ssh_password))
      assert pass_f2.value == "secret"
      assert ssh_pass_f2.value == "sshpw"
      assert pass_f2.revealed? == true
    end

    test "ctrl+y copies formatted URI (masked by default, raw when revealed)" do
      Process.delete(:strata_test_clipboard)

      modal =
        ConnectionModal.new(
          driver: :postgres,
          host: "db.prod",
          port: 5432,
          database: "app",
          username: "alice",
          password: "s3cret",
          ssl: true
        )

      m1 = ConnectionModal.handle_key(modal, {:ctrl, "y"})

      assert Process.get(:strata_test_clipboard) ==
               "postgres://alice:***@db.prod:5432/app?sslmode=verify-full"

      assert m1.status == :ok

      m2 =
        m1
        |> ConnectionModal.handle_key({:ctrl, "r"})
        |> ConnectionModal.handle_key({:ctrl, "y"})

      assert Process.get(:strata_test_clipboard) ==
               "postgres://alice:s3cret@db.prod:5432/app?sslmode=verify-full"

      assert m2.status_message =~ "(with password)"

      # SQLite and passwordless Postgres omit "(masked)"
      sq_modal = ConnectionModal.new(driver: :sqlite, database: "/tmp/local.db")
      sq_copied = ConnectionModal.handle_key(sq_modal, {:ctrl, "y"})
      assert Process.get(:strata_test_clipboard) == "/tmp/local.db"
      assert sq_copied.status_message == "📋 Copied DB path: /tmp/local.db"

      no_pass = ConnectionModal.new(driver: :postgres, host: "localhost", password: "")
      no_pass_copied = ConnectionModal.handle_key(no_pass, {:ctrl, "y"})
      assert no_pass_copied.status_message =~ "Copied URI: "
      refute no_pass_copied.status_message =~ "(masked)"
    end

    test "renders long focused host with horizontal scroll window cleanly in CellSession" do
      long_host = "aurora-cluster-01.us-east-1.rds.amazonaws.com.internal.corp.example.net"
      modal = ConnectionModal.new(host: long_host, focused_field: :host)
      app = Strata.UI.App.new(window_size: {90, 28}) |> Strata.UI.App.push_modal(modal)

      session = ExRatatui.CellSession.new(90, 28)
      frame = %ExRatatui.Frame{width: 90, height: 28}
      assert :ok == ExRatatui.CellSession.draw(session, Strata.UI.App.render(app, frame))

      snap = ExRatatui.CellSession.take_cells(session)
      text = Enum.map_join(snap.cells, "", & &1.symbol)
      assert text =~ "‹"
    end

    test "environment cycling & dropdown auto-suggests confirm_writes for :prod when unrestricted" do
      modal = ConnectionModal.new(focused_field: :environment, safety_mode: :unrestricted)

      envs = ConnectionModal.dropdown_options(modal, :environment)
      assert Enum.map(envs, & &1.value) == [:none, :local, :dev, :staging, :prod]

      # Cycle backwards from :none -> :prod
      prod_modal = ConnectionModal.handle_key(modal, :left)
      assert prod_modal.environment == :prod
      assert prod_modal.safety_mode == :confirm_writes
      assert prod_modal.status_message =~ "Confirm Writes"

      prof = ConnectionModal.to_profile(prod_modal)
      assert prof.options[:environment] == :prod

      reopened = ConnectionModal.new(profile: prof)
      assert reopened.environment == :prod

      # Does not override explicit :read_only
      ro_modal = ConnectionModal.new(safety_mode: :read_only)
      ro_prod = ConnectionModal.apply_dropdown_selection(ro_modal, :environment, :prod)
      assert ro_prod.safety_mode == :read_only
    end

    test "preserves advanced ConnectionProfile.options keys across edit and save" do
      profile = %ConnectionProfile{
        id: "adv_pg",
        name: "Advanced PG",
        driver: :postgres,
        host: "db.internal",
        port: 5432,
        database: "app",
        username: "app",
        password: "pw",
        options: %{
          ssl: true,
          ssl_opts: [verify: :verify_none],
          timeout: 45_000,
          connect_timeout: 12_000,
          idle_interval: 30_000,
          pool_size: 4,
          safety_mode: :confirm_writes,
          environment: :staging
        }
      }

      updated =
        ConnectionModal.new(profile: profile)
        |> ConnectionModal.apply_dropdown_selection(:environment, :prod)
        |> ConnectionModal.to_profile()

      assert updated.options.ssl == true
      assert updated.options.ssl_opts == [verify: :verify_none]
      assert updated.options.timeout == 45_000
      assert updated.options.connect_timeout == 12_000
      assert updated.options.idle_interval == 30_000
      assert updated.options.pool_size == 4
      assert updated.options.safety_mode == :confirm_writes
      assert updated.options.environment == :prod

      # Changing ssl_mode clears legacy ssl_opts so :disable actually disables TLS
      disabled =
        ConnectionModal.new(profile: profile)
        |> ConnectionModal.apply_dropdown_selection(:ssl_mode, :disable)
        |> ConnectionModal.to_profile()

      assert Strata.Adapter.resolve_ssl_option(disabled.options) == false

      # Turning off Verify Host Key in manual SSH clears top-level options.strict_host_key
      ssh_prof = %{
        profile
        | ssh: %{host: "bastion.io", port: 22, strict_host_key: true},
          options: %{strict_host_key: true}
      }

      ssh_off =
        ConnectionModal.new(profile: ssh_prof)
        |> Map.put(:ssh_strict_host_key, false)
        |> ConnectionModal.to_profile()

      assert Map.get(ssh_off.ssh, :strict_host_key) == nil
      assert Map.get(ssh_off.options, :strict_host_key) == nil
    end

    test "apply_test_result formats rich server version, ssh hop, and latency" do
      modal = ConnectionModal.new()

      res =
        ConnectionModal.apply_test_result(
          modal,
          {:ok, %{latency_ms: 14, server_version: "PostgreSQL 16.4", ssh?: true}}
        )

      assert res.status == :ok
      assert res.status_message == "⚡ Connected — PostgreSQL 16.4 via SSH (14ms)"
    end
  end
end
