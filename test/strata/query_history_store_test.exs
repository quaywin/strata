defmodule Strata.QueryHistoryStoreTest do
  use ExUnit.Case, async: true

  alias Strata.QueryHistoryStore

  test "records, deduplicates, bookmarks, filters, deletes, and reloads query history from JSON" do
    path = Path.join(System.tmp_dir!(), "strata_hist_#{System.unique_integer([:positive])}.json")
    store_name = :"qh_test_#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm(path) end)

    {:ok, pid} =
      GenServer.start_link(QueryHistoryStore, [name: store_name, history_path: path],
        name: store_name
      )

    :ok =
      QueryHistoryStore.record(
        %{
          sql: "SELECT 1",
          profile_id: "p1",
          profile_name: "Local",
          elapsed_ms: 4,
          status: :ok,
          row_count: 1
        },
        pid
      )

    :ok =
      QueryHistoryStore.record(
        %{
          sql: "SELECT 1",
          profile_id: "p1",
          profile_name: "Local",
          elapsed_ms: 8,
          status: :ok,
          row_count: 1
        },
        pid
      )

    :ok =
      QueryHistoryStore.record(
        %{
          sql: "SELECT * FROM orders",
          profile_id: "p1",
          profile_name: "Local",
          elapsed_ms: 15,
          status: :ok,
          row_count: 5
        },
        pid
      )

    entries = QueryHistoryStore.list_history([], pid)
    assert length(entries) == 2
    assert hd(entries).sql == "SELECT * FROM orders"

    {:ok, saved} =
      QueryHistoryStore.save_query(
        %{
          sql: "SELECT count(*) FROM orders",
          title: "Order Count",
          profile_id: "p1",
          profile_name: "Local"
        },
        pid
      )

    assert saved.saved?
    assert saved.title == "Order Count"

    saved_only = QueryHistoryStore.list_history([saved_only?: true], pid)
    assert length(saved_only) == 1
    assert hd(saved_only).id == saved.id

    filtered = QueryHistoryStore.list_history([filter: "count"], pid)
    assert length(filtered) == 1

    {:ok, untoggled} = QueryHistoryStore.toggle_saved(saved.id, pid)
    refute untoggled.saved?

    {:ok, retoggled} = QueryHistoryStore.toggle_saved(saved.id, pid)
    assert retoggled.saved?

    :ok = QueryHistoryStore.delete_entry(hd(entries).id, pid)
    assert length(QueryHistoryStore.list_history([], pid)) == 2

    GenServer.stop(pid)

    # Reload persisted JSON into a new instance
    store_name_2 = :"qh_reload_#{System.unique_integer([:positive])}"

    {:ok, pid2} =
      GenServer.start_link(QueryHistoryStore, [name: store_name_2, history_path: path],
        name: store_name_2
      )

    reloaded = QueryHistoryStore.list_history([saved_only?: true], pid2)
    assert length(reloaded) == 1
    assert hd(reloaded).title == "Order Count"
    GenServer.stop(pid2)
  end
end
