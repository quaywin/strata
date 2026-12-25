defmodule Strata.ConnectionWorkerTest do
  use ExUnit.Case
  alias Strata.{ConnectionWorker, ConnectionProfile, SSHTunnel, SSHProfile}

  test "connects to local sqlite database and executes query" do
    profile = %ConnectionProfile{
      id: "sqlite_test",
      name: "Test SQLite",
      driver: :sqlite,
      database: ":memory:"
    }

    {:ok, pid} = ConnectionWorker.start_link(profile)

    assert {:ok, %{columns: ["val"], rows: [[1]]}} =
             ConnectionWorker.execute_query(pid, "SELECT 1 as val")
  end

  test "executes query with multiple columns and rows on SQLite" do
    profile = %ConnectionProfile{
      id: "sqlite_test_multi",
      name: "Test SQLite Multi",
      driver: :sqlite,
      database: ":memory:"
    }

    {:ok, pid} = ConnectionWorker.start_link(profile)

    assert {:ok, _} =
             ConnectionWorker.execute_query(pid, "CREATE TABLE users (id INTEGER, name TEXT)")

    assert {:ok, _} =
             ConnectionWorker.execute_query(
               pid,
               "INSERT INTO users VALUES (1, 'Alice'), (2, 'Bob')"
             )

    assert {:ok, %{columns: ["id", "name"], rows: [[1, "Alice"], [2, "Bob"]]}} =
             ConnectionWorker.execute_query(pid, "SELECT id, name FROM users ORDER BY id")
  end

  test "test_connection/1 with valid profile returns :ok" do
    profile = %ConnectionProfile{
      id: "sqlite_test_2",
      name: "Test SQLite 2",
      driver: :sqlite,
      database: ":memory:"
    }

    assert :ok = ConnectionWorker.test_connection(profile)
  end

  test "test_connection/1 with running worker pid returns :ok" do
    profile = %ConnectionProfile{
      id: "sqlite_test_3",
      name: "Test SQLite 3",
      driver: :sqlite,
      database: ":memory:"
    }

    {:ok, pid} = ConnectionWorker.start_link(profile)
    assert :ok = ConnectionWorker.test_connection(pid)
  end

  test "execute_query returns error on invalid SQL" do
    profile = %ConnectionProfile{
      id: "sqlite_test_4",
      name: "Test SQLite 4",
      driver: :sqlite,
      database: ":memory:"
    }

    {:ok, pid} = ConnectionWorker.start_link(profile)

    assert {:error, _reason} =
             ConnectionWorker.execute_query(pid, "SELECT * FROM non_existent_table")
  end

  test "SSHTunnel returns error when connecting to unreachable host" do
    ssh_profile = %SSHProfile{
      id: "unreachable",
      name: "Unreachable",
      host: "127.0.0.1",
      port: 65530
    }

    assert {:error, _reason} = SSHTunnel.connect(ssh_profile, "127.0.0.1", 5432)
  end

  test "SQLite adapter binds positional parameters safely" do
    profile = %ConnectionProfile{
      id: "sqlite_params",
      name: "Params SQLite",
      driver: :sqlite,
      database: ":memory:"
    }

    {:ok, pid} = ConnectionWorker.start_link(profile)

    assert {:ok, %{rows: [[5]]}} = ConnectionWorker.execute_query(pid, "SELECT ? + ?", [2, 3])
  end

  test "ConnectionSupervisor reuses persistent ConnectionWorker across execute_query_for_profile calls" do
    profile = %ConnectionProfile{
      id: "persistent_sqlite_#{System.unique_integer([:positive])}",
      name: "Persistent SQLite",
      driver: :sqlite,
      database: ":memory:"
    }

    assert {:ok, _} =
             ConnectionWorker.execute_query_for_profile(
               profile,
               "CREATE TABLE items (id INTEGER, label TEXT)"
             )

    assert {:ok, _} =
             ConnectionWorker.execute_query_for_profile(
               profile,
               "INSERT INTO items VALUES (1, 'hello')"
             )

    assert {:ok, pid1} = Strata.ConnectionSupervisor.lookup_worker(profile.id)

    assert {:ok, %{rows: [[1, "hello"]]}} =
             ConnectionWorker.execute_query_for_profile(profile, "SELECT id, label FROM items")

    assert {:ok, ^pid1} = Strata.ConnectionSupervisor.lookup_worker(profile.id)

    assert :ok = Strata.ConnectionSupervisor.stop_worker(profile.id)
    assert {:error, :not_found} = Strata.ConnectionSupervisor.lookup_worker(profile.id)
  end

  test "execute_transaction commits multi-statement batch and rolls back on failure" do
    profile = %ConnectionProfile{
      id: "tx_sqlite",
      name: "TX SQLite",
      driver: :sqlite,
      database: ":memory:"
    }

    {:ok, pid} = ConnectionWorker.start_link(profile)
    on_exit(fn -> ConnectionWorker.stop(pid) end)

    assert {:ok, _} =
             ConnectionWorker.execute_query(
               pid,
               "CREATE TABLE ledger (id INTEGER PRIMARY KEY, val TEXT)"
             )

    # Successful transaction batch
    assert {:ok, 2} =
             ConnectionWorker.execute_transaction(pid, [
               {"INSERT INTO ledger (id, val) VALUES (?, ?)", [1, "first"]},
               {"UPDATE ledger SET val = ? WHERE id = ?", ["updated", 1]}
             ])

    assert {:ok, %{rows: [[1, "updated"]]}} =
             ConnectionWorker.execute_query(pid, "SELECT id, val FROM ledger")

    # Failing second statement rolls back first statement inside same batch
    assert {:error, _reason} =
             ConnectionWorker.execute_transaction(pid, [
               {"INSERT INTO ledger (id, val) VALUES (?, ?)", [2, "second"]},
               {"INSERT INTO ledger (id, val) VALUES (?, ?)", [1, "duplicate_pk"]}
             ])

    assert {:ok, %{rows: [[1, "updated"]]}} =
             ConnectionWorker.execute_query(pid, "SELECT id, val FROM ledger")
  end

  test "returns {:ssh_tunnel_failed, _} instead of falling back when SSH profile is missing or unreachable" do
    missing_ssh = %ConnectionProfile{
      id: "missing_ssh_#{System.unique_integer([:positive])}",
      name: "Missing SSH",
      driver: :sqlite,
      database: ":memory:",
      ssh_profile_id: "nonexistent_ssh_id"
    }

    assert {:error, {:ssh_tunnel_failed, _}} = ConnectionWorker.test_connection(missing_ssh)
  end

  test "test_connection/1 returns immediate DBConnection.ConnectionError for unreachable Postgres/MySQL" do
    pg_profile = %ConnectionProfile{
      id: "pg_unreachable_#{System.unique_integer([:positive])}",
      name: "PG Unreachable",
      driver: :postgres,
      host: "127.0.0.1",
      port: 59_997,
      database: "postgres",
      username: "postgres",
      password: ""
    }

    assert {:error, %DBConnection.ConnectionError{reason: :error, message: pg_msg}} =
             ConnectionWorker.test_connection(pg_profile)

    assert pg_msg =~ "connection refused"

    my_profile = %ConnectionProfile{
      id: "my_unreachable_#{System.unique_integer([:positive])}",
      name: "MySQL Unreachable",
      driver: :mysql,
      host: "127.0.0.1",
      port: 59_996,
      database: "test",
      username: "root",
      password: ""
    }

    assert {:error, %DBConnection.ConnectionError{reason: :error, message: my_msg}} =
             ConnectionWorker.test_connection(my_profile)

    assert my_msg =~ "connection refused"
  end

  test "returns {:ssh_tunnel_failed, _} when inline manual SSH host is unreachable" do
    manual_ssh_prof = %ConnectionProfile{
      id: "manual_ssh_unreachable_#{System.unique_integer([:positive])}",
      name: "Manual SSH Unreachable",
      driver: :postgres,
      host: "127.0.0.1",
      port: 5432,
      database: "postgres",
      username: "postgres",
      ssh: %{
        host: "127.0.0.1",
        port: 59_995,
        username: "ops",
        password: "",
        identity_file: ""
      }
    }

    assert {:error, {:ssh_tunnel_failed, _}} = ConnectionWorker.test_connection(manual_ssh_prof)
  end

  test "ConnectionSupervisor.get_or_start_worker/1 with SSH does not deadlock" do
    ssh_prof = %ConnectionProfile{
      id: "sup_ssh_no_deadlock_#{System.unique_integer([:positive])}",
      name: "Supervised SSH No Deadlock",
      driver: :postgres,
      host: "127.0.0.1",
      port: 5432,
      database: "postgres",
      username: "postgres",
      ssh: %{
        host: "127.0.0.1",
        port: 59_994,
        username: "ops",
        password: "",
        identity_file: ""
      }
    }

    sqlite_prof = %ConnectionProfile{
      id: "sup_after_ssh_fail_#{System.unique_integer([:positive])}",
      name: "Post-SSH SQLite",
      driver: :sqlite,
      database: ":memory:"
    }

    on_exit(fn ->
      Strata.ConnectionSupervisor.stop_worker(ssh_prof.id)
      Strata.ConnectionSupervisor.stop_worker(sqlite_prof.id)
    end)

    task = Task.async(fn -> Strata.ConnectionSupervisor.get_or_start_worker(ssh_prof) end)

    result = Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)

    if result == nil do
      flunk("get_or_start_worker/1 deadlocked on SSH profile")
    end

    assert {:ok, {:error, {:ssh_tunnel_failed, _}}} = result

    # Ensure ConnectionSupervisor itself remains responsive after failed SSH worker startup
    assert {:ok, %{rows: [[1]]}} =
             ConnectionWorker.execute_query_for_profile(sqlite_prof, "SELECT 1")
  end

  test "SSHTunnel.stop/1 is crash-safe on already-dead pids and get_port/1 returns error" do
    dead_pid = spawn(fn -> :ok end)
    ref = Process.monitor(dead_pid)
    assert_receive {:DOWN, ^ref, :process, ^dead_pid, _}

    assert :ok = SSHTunnel.stop(dead_pid)
    assert :ok = SSHTunnel.stop(nil)
    assert {:error, _} = SSHTunnel.get_port(dead_pid)
  end

  test "Adapter.run_isolated/2 returns {:error, :timeout} and kills hung process" do
    assert {:error, :timeout} =
             Strata.Adapter.run_isolated(
               fn ->
                 Process.sleep(5_000)
                 :ok
               end,
               30
             )
  end

  test "connection_error?/1 and retryable_query?/1 classify transient errors and read-only SQL accurately" do
    assert ConnectionWorker.connection_error?(%DBConnection.ConnectionError{message: "closed"})
    assert ConnectionWorker.connection_error?(%Postgrex.Error{postgres: %{code: :admin_shutdown}})
    assert ConnectionWorker.connection_error?(%MyXQL.Error{mysql: %{code: 2006}})
    assert ConnectionWorker.connection_error?(:closed)
    assert ConnectionWorker.connection_error?(:econnreset)
    assert ConnectionWorker.connection_error?({:ssh_tunnel_failed, :timeout})

    refute ConnectionWorker.connection_error?(%Postgrex.Error{postgres: %{code: :syntax_error}})
    refute ConnectionWorker.connection_error?(%MyXQL.Error{mysql: %{code: 1064}})
    refute ConnectionWorker.connection_error?(:invalid_sql)

    assert ConnectionWorker.retryable_query?("SELECT * FROM users LIMIT 10")
    assert ConnectionWorker.retryable_query?("WITH c AS (SELECT 1) SELECT * FROM c")
    refute ConnectionWorker.retryable_query?("INSERT INTO users VALUES (1)")
    refute ConnectionWorker.retryable_query?("UPDATE users SET name = 'a' WHERE id = 1")
    refute ConnectionWorker.retryable_query?("DELETE FROM users WHERE id = 1")
    refute ConnectionWorker.retryable_query?("WITH d AS (DELETE FROM users) SELECT * FROM d")
  end

  test "Postgres.pg_opts/4 applies keepalive/timeout defaults and respects profile overrides" do
    base_profile = %ConnectionProfile{
      id: "pg_opts_test",
      name: "PG Opts",
      driver: :postgres,
      host: "db.example.com",
      port: 5432,
      database: "app",
      username: "app"
    }

    defaults = Strata.Adapter.Postgres.pg_opts(base_profile, "db.example.com", 5432)
    assert defaults[:pool_size] == 2
    assert defaults[:connect_timeout] == 5_000
    assert defaults[:idle_interval] == 15_000
    assert defaults[:socket_options] == [keepalive: true]

    control_opts =
      Strata.Adapter.Postgres.pg_opts(base_profile, "db.example.com", 5432, pool_size: 1)

    assert control_opts[:pool_size] == 1

    custom = %{
      base_profile
      | options: %{
          pool_size: 5,
          connect_timeout: 12_000,
          idle_interval: 30_000,
          socket_options: [nodelay: true]
        }
    }

    opts = Strata.Adapter.Postgres.pg_opts(custom, "db.example.com", 5432)
    assert opts[:pool_size] == 5
    assert opts[:connect_timeout] == 12_000
    assert opts[:idle_interval] == 30_000
    assert opts[:socket_options][:nodelay] == true
    assert opts[:socket_options][:keepalive] == true

    no_ka = %{base_profile | options: %{socket_options: [keepalive: false, nodelay: true]}}

    assert Strata.Adapter.Postgres.pg_opts(no_ka, "db.example.com", 5432)[:socket_options][
             :keepalive
           ] == false

    my_profile = %{base_profile | driver: :mysql, options: %{socket_options: [nodelay: true]}}
    my_opts = Strata.Adapter.MySQL.mysql_opts(my_profile, "db.example.com", 3306)
    assert my_opts[:socket_options][:nodelay] == true
    assert my_opts[:socket_options][:keepalive] == true

    # SSL mode resolution and query_timeout_ms
    assert Strata.Adapter.resolve_ssl_option(%{}) == false
    assert Strata.Adapter.resolve_ssl_option(%{ssl_mode: :require}) == [verify: :verify_none]

    ca_opts =
      Strata.Adapter.resolve_ssl_option(%{ssl_mode: :verify_ca, cacertfile: "/tmp/ca.pem"})

    assert ca_opts[:verify] == :verify_peer
    assert ca_opts[:cacertfile] == ~c"/tmp/ca.pem"

    full_opts = Strata.Adapter.resolve_ssl_option(%{ssl: true})
    assert full_opts[:verify] == :verify_peer
    assert Keyword.has_key?(full_opts, :customize_hostname_check)

    assert ConnectionWorker.query_timeout_ms(base_profile) == 30_000

    assert ConnectionWorker.query_timeout_ms(%{base_profile | options: %{query_timeout: 90_000}}) ==
             90_000

    # SSH strict_host_key option
    default_ssh_opts = SSHTunnel.build_ssh_opts(%SSHProfile{id: "s1", name: "s1", host: "h"})
    assert default_ssh_opts[:silently_accept_hosts] == true

    strict_ssh_opts =
      SSHTunnel.build_ssh_opts(%SSHProfile{
        id: "s2",
        name: "s2",
        host: "h",
        strict_host_key: true
      })

    assert strict_ssh_opts[:silently_accept_hosts] == false
  end

  test "DataStore tracks pooled backend PIDs atomically and clears all on delete_backend_pid/1" do
    pid_key = "pool_pids_#{System.unique_integer([:positive])}"

    1..16
    |> Enum.map(fn i ->
      Task.async(fn -> Strata.DataStore.add_backend_pid(pid_key, 2000 + i) end)
    end)
    |> Task.await_many(5_000)

    assert length(Strata.DataStore.get_backend_pids(pid_key)) == 16

    Enum.each(1..18, fn i -> Strata.DataStore.add_backend_pid(pid_key, 1000 + i) end)

    assert Strata.DataStore.get_backend_pid(pid_key) == 1018
    pids = Strata.DataStore.get_backend_pids(pid_key)
    assert length(pids) == 16
    assert 1018 in pids
    refute 1001 in pids

    Strata.DataStore.delete_backend_pid(pid_key)
    assert Strata.DataStore.get_backend_pid(pid_key) == nil
    assert Strata.DataStore.get_backend_pids(pid_key) == []
  end

  test "ConnectionWorker answers get_status/get_driver immediately while SQLite query waits on lock" do
    db_path =
      Path.join(
        System.tmp_dir!(),
        "strata_nonblock_#{System.unique_integer([:positive])}.sqlite3"
      )

    on_exit(fn ->
      File.rm(db_path)
      File.rm(db_path <> "-wal")
      File.rm(db_path <> "-shm")
    end)

    profile = %ConnectionProfile{
      id: "sqlite_nb_#{System.unique_integer([:positive])}",
      name: "Non-blocking SQLite",
      driver: :sqlite,
      database: db_path
    }

    assert {:ok, _} =
             ConnectionWorker.execute_query_for_profile(profile, "CREATE TABLE nb (id INTEGER)")

    assert {:ok, _} = ConnectionWorker.execute_query_for_profile(profile, "BEGIN EXCLUSIVE")

    assert {:ok, ctrl_pid} =
             Strata.ConnectionSupervisor.get_or_start_worker(profile, channel: :control)

    blocked_insert =
      Task.async(fn ->
        ConnectionWorker.execute_query(ctrl_pid, "INSERT INTO nb VALUES (1)", [], 5_000)
      end)

    # Give the spawned SQLite task a moment to enter busy_timeout wait
    Process.sleep(30)

    {status_us, status} = :timer.tc(fn -> ConnectionWorker.get_status(ctrl_pid) end)
    {driver_us, driver} = :timer.tc(fn -> ConnectionWorker.get_driver(ctrl_pid) end)
    assert status == :connected
    assert driver == :sqlite
    assert status_us < 50_000
    assert driver_us < 50_000

    assert {:ok, _} = ConnectionWorker.execute_query_for_profile(profile, "COMMIT")
    assert {:ok, _} = Task.await(blocked_insert)

    # Concurrent queued queries complete cleanly in FIFO order without interleaving
    concurrent =
      Enum.map(2..6, fn i ->
        Task.async(fn ->
          ConnectionWorker.execute_query(ctrl_pid, "INSERT INTO nb VALUES (?)", [i])
        end)
      end)

    assert Enum.all?(Task.await_many(concurrent, 5_000), &match?({:ok, _}, &1))

    assert {:ok, %{rows: rows}} =
             ConnectionWorker.execute_query(ctrl_pid, "SELECT id FROM nb ORDER BY id")

    assert rows == Enum.map(1..6, &[&1])
    assert :ok = Strata.ConnectionSupervisor.stop_worker(profile.id)
  end

  test "file-backed SQLite :query and :control channels coexist with busy_timeout and stop_worker clears ETS" do
    db_path =
      Path.join(System.tmp_dir!(), "strata_busy_#{System.unique_integer([:positive])}.sqlite3")

    on_exit(fn ->
      File.rm(db_path)
      File.rm(db_path <> "-wal")
      File.rm(db_path <> "-shm")
    end)

    profile = %ConnectionProfile{
      id: "sqlite_dual_#{System.unique_integer([:positive])}",
      name: "Dual SQLite",
      driver: :sqlite,
      database: db_path
    }

    assert {:ok, _} =
             ConnectionWorker.execute_query_for_profile(
               profile,
               "CREATE TABLE t (id INTEGER PRIMARY KEY, val TEXT)"
             )

    assert {:ok, _} =
             ConnectionWorker.execute_query_for_profile(profile, "INSERT INTO t VALUES (1, 'ok')")

    assert {:ok, %{rows: [[1, "ok"]]}} =
             ConnectionWorker.execute_control_query_for_profile(profile, "SELECT id, val FROM t")

    # Verify set_busy_timeout actually waits for a brief write lock instead of failing immediately
    assert {:ok, _} = ConnectionWorker.execute_query_for_profile(profile, "BEGIN EXCLUSIVE")

    releaser =
      Task.async(fn ->
        Process.sleep(80)
        ConnectionWorker.execute_query_for_profile(profile, "COMMIT")
      end)

    assert {:ok, _} =
             ConnectionWorker.execute_control_query_for_profile(
               profile,
               "INSERT INTO t VALUES (2, 'after_wait')"
             )

    assert {:ok, _} = Task.await(releaser)

    assert {:ok, %{rows: [[1, "ok"], [2, "after_wait"]]}} =
             ConnectionWorker.execute_control_query_for_profile(
               profile,
               "SELECT id, val FROM t ORDER BY id"
             )

    fake_tunnel =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    Strata.DataStore.put_tunnel_endpoint(profile.id, "127.0.0.1", 55_555, fake_tunnel)
    Strata.DataStore.put_backend_pid(profile.id, 4242)

    assert :ok = Strata.ConnectionSupervisor.stop_worker(profile.id)
    assert :miss = Strata.DataStore.get_tunnel_endpoint(profile.id)
    assert nil == Strata.DataStore.get_backend_pid(profile.id)
    send(fake_tunnel, :stop)
  end

  test "Watch backoff progression and cancel_active_query status handling" do
    alias Strata.UI.Handlers.{QueryExec, Watch}

    assert Watch.next_backoff_ms(1_000) == 2_000
    assert Watch.next_backoff_ms(2_000) == 5_000
    assert Watch.next_backoff_ms(5_000) == 10_000
    assert Watch.next_backoff_ms(10_000) == 10_000

    base = %{status_message: ""}
    assert QueryExec.handle_cancel_finished(base, "t1", :ok).status_message =~ "Cancelled"

    assert QueryExec.handle_cancel_finished(base, "t1", {:error, :cancel_not_supported}).status_message =~
             "not supported"

    assert QueryExec.handle_cancel_finished(base, "t1", {:error, :closed}).status_message =~
             "failed"
  end
end
