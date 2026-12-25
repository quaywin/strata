defmodule Strata.AdapterTest do
  use ExUnit.Case, async: true

  alias Strata.Adapter
  alias Strata.Adapter.{MySQL, Postgres, SQLite}

  describe "Adapter Registry and Resolution" do
    test "returns list of supported drivers" do
      assert Adapter.supported_drivers() == [:postgres, :mysql, :sqlite]
    end

    test "resolves driver atom and string to correct Adapter module" do
      assert Adapter.for_driver(:postgres) == Postgres
      assert Adapter.for_driver("postgres") == Postgres
      assert Adapter.for_driver("postgresql") == Postgres

      assert Adapter.for_driver(:mysql) == MySQL
      assert Adapter.for_driver("mysql") == MySQL
      assert Adapter.for_driver("mariadb") == MySQL

      assert Adapter.for_driver(:sqlite) == SQLite
      assert Adapter.for_driver("sqlite3") == SQLite
    end

    test "raises ArgumentError for unsupported drivers" do
      assert_raise ArgumentError, fn ->
        Adapter.for_driver(:oracle)
      end
    end

    test "returns default ports for drivers" do
      assert Adapter.default_port(:postgres) == 5432
      assert Adapter.default_port(:mysql) == 3306
      assert Adapter.default_port(:sqlite) == 0
      assert Adapter.default_port(:unknown) == 0
    end

    test "quotes SQL identifiers safely per driver" do
      assert Adapter.quote_identifier(:postgres, "users") == ~s("users")
      assert Adapter.quote_identifier(:postgres, ~s(my"table)) == ~s("my""table")
      assert Adapter.quote_identifier(:sqlite, ~s(a"b)) == ~s("a""b")
      assert Adapter.quote_identifier(:mysql, "my`table") == "`my``table`"
    end

    test "normalizes nil columns/rows and preserves num_rows for DDL/DML results" do
      pg_res = %Postgrex.Result{command: :update, columns: nil, rows: nil, num_rows: 3}
      assert Postgres.format_result(pg_res) == %{columns: [], rows: [], num_rows: 3}

      pg_sel = %Postgrex.Result{command: :select, columns: ["id"], rows: [[1]], num_rows: 1}
      assert Postgres.format_result(pg_sel) == %{columns: ["id"], rows: [[1]], num_rows: 1}

      my_res = %MyXQL.Result{columns: nil, rows: nil, num_rows: 2}
      assert MySQL.format_result(my_res) == %{columns: [], rows: [], num_rows: 2}

      my_sel = %MyXQL.Result{columns: ["name"], rows: [["a"]], num_rows: 1}
      assert MySQL.format_result(my_sel) == %{columns: ["name"], rows: [["a"]], num_rows: 1}
    end
  end
end
