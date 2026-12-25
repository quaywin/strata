defmodule Strata.UI.Handlers.FilterQuery do
  @moduledoc """
  Async SQL filter execution, result hydration, clearing, and per-table filter history
  for `Strata.UI.Handlers.FilterBar`.
  """

  alias Strata.UI.Components.{DataGrid, Sidebar}
  alias Strata.UI.State.FilterBarState
  alias Strata.UI.StateHelpers

  @doc "Applies the current filter bar spec against the DB or query state."
  def apply_smart_filter(app) do
    grid = app.datagrid_state || DataGrid.new()

    if app.active_view == :table_view and is_binary(app.selected_table) and
         StateHelpers.dirty_grid?(grid) do
      app
      |> StateHelpers.put_active_filter_bar(%{app.filter_bar | focused: false})
      |> Map.put(:status_message, "⚠️ Commit (ctrl+s) or Revert (ctrl+z) changes before filtering")
    else
      do_apply_smart_filter(app, grid)
    end
  end

  @doc "Applies `:filter_query_finished` async result onto the target tab."
  def apply_filter_query_result(state, tab_id, where_clause, order_by_clause, result) do
    state = StateHelpers.cancel_throbber_timer(state)
    target_tab = Enum.find(state.tabs, &(&1.id == tab_id))
    old_grid = (target_tab && target_tab.datagrid_state) || state.datagrid_state

    case result do
      {:ok, %{columns: cols, rows: rows} = res_map} ->
        has_more? = Map.get(res_map, :has_more, false)
        existing_total = old_grid && old_grid.total_db_rows

        {existing_pks, existing_fks} =
          resolve_schema_keys(state, target_tab, old_grid)

        existing_sort = old_grid && old_grid.sort_by
        {_old_r, old_c} = (old_grid && old_grid.selected_cell) || {0, 0}
        old_col_offset = (old_grid && old_grid.col_offset) || 0
        old_mode = (old_grid && old_grid.mode) || :browsing
        max_c = max(0, length(cols) - 1)

        grid =
          DataGrid.new(cols, rows,
            batch_size: 100,
            has_more: has_more?,
            loading_more: false,
            total_db_rows: existing_total,
            primary_keys: existing_pks,
            foreign_keys: existing_fks,
            sort_by: existing_sort,
            selected_cell: {0, min(old_c, max_c)},
            col_offset: min(old_col_offset, max_c),
            mode: old_mode
          )
          |> DataGrid.maybe_promote_to_ets(tab_id)

        if is_nil(grid.ets_tab_id), do: Strata.DataStore.delete_tab_grid(tab_id)

        more_suffix = if has_more?, do: "+", else: ""

        state
        |> StateHelpers.update_tab_by_id(tab_id, fn tab -> %{tab | datagrid_state: grid} end)
        |> Map.put(
          :status_message,
          "Filter applied (#{length(rows)}#{more_suffix} rows): #{where_clause} #{order_by_clause}"
        )

      {:error, reason} ->
        msg = Strata.Formatter.format_error(reason)

        next_state =
          if target_tab do
            StateHelpers.update_tab_by_id(state, tab_id, fn tab ->
              case tab.datagrid_state do
                %DataGrid{columns: ["Status"]} ->
                  Strata.DataStore.delete_tab_grid(tab_id)

                  %{
                    tab
                    | datagrid_state:
                        DataGrid.new(["error"], [[msg]], has_more: false, loading_more: false)
                  }

                %DataGrid{} = g ->
                  %{tab | datagrid_state: %{g | loading_more: false}}

                nil ->
                  tab
              end
            end)
          else
            state
          end

        %{next_state | status_message: "❌ Filter SQL error: #{msg}"}
    end
  end

  @doc "Clears any active table filter and closes the inline filter bar."
  def clear_table_filter(%{filter_bar: fb} = app, refresh_table_fn)
      when is_function(refresh_table_fn, 2) do
    had_active_filter? = not is_nil(app.active_filter)

    if had_active_filter? and app.active_view == :table_view and is_binary(app.selected_table) and
         StateHelpers.dirty_grid?(app.datagrid_state) do
      app
      |> StateHelpers.put_active_filter_bar(%{fb | focused: false})
      |> Map.put(
        :status_message,
        "⚠️ Commit (ctrl+s) or Revert (ctrl+z) changes before clearing filter"
      )
    else
      if fb.ref, do: ExRatatui.text_input_set_value(fb.ref, "")

      base =
        StateHelpers.put_active_tab_fields(app, %{
          active_filter: nil,
          filter_bar: %FilterBarState{ref: fb.ref, history: fb.history}
        })

      if had_active_filter? and app.active_view == :table_view and is_binary(app.selected_table) do
        base
        |> refresh_table_fn.(force: true)
        |> Map.put(:status_message, "Filter cleared — showing full table")
      else
        %{base | status_message: "Filter bar closed"}
      end
    end
  end

  @doc """
  Executes a single paginated filtered `SELECT` using `QueryBuilder.build_filter_select/5`
  and `limit + 1` overfetch so `has_more` is accurate regardless of whether `params` is empty
  (e.g. `IS NULL` / `IS NOT NULL` filters).
  """
  @spec execute_filter_page(
          Strata.ConnectionProfile.t(),
          String.t() | nil,
          String.t(),
          [String.t()],
          map(),
          keyword()
        ) ::
          {:ok, %{columns: [String.t()], rows: [list()], has_more: boolean()}} | {:error, term()}
  def execute_filter_page(profile, schema, table_name, columns, filter_spec, opts \\ []) do
    batch_size = Keyword.get(opts, :batch_size, 100)
    offset = Keyword.get(opts, :offset, 0)
    order_by = Keyword.get(opts, :order_by)
    sample_row = Keyword.get(opts, :sample_row, [])
    qualified = Sidebar.qualify_table(profile.driver, table_name, schema)
    col_types = Strata.QueryBuilder.column_type_map(profile.id, schema, table_name)

    with {:ok, {sql, params}} <-
           Strata.QueryBuilder.build_filter_select(
             profile.driver,
             qualified,
             columns,
             filter_spec,
             order_by: order_by,
             limit: batch_size + 1,
             offset: offset,
             sample_row: sample_row,
             column_types: col_types
           ),
         {:ok, %{columns: cols, rows: rows}} <-
           Strata.ConnectionWorker.execute_query_for_profile(profile, sql, params) do
      has_more? = length(rows) > batch_size
      {:ok, %{columns: cols, rows: Enum.take(rows, batch_size), has_more: has_more?}}
    end
  end

  @doc "Executes a filtered SELECT asynchronously for `tab_id` and `filter_spec`."
  def run_filter_query(
        app,
        profile,
        tab_id,
        schema,
        table_name,
        columns,
        sample_row,
        sort_by,
        filter_spec
      ) do
    caller = self()

    Strata.TaskRunner.start(fn ->
      res =
        execute_filter_page(profile, schema, table_name, columns, filter_spec,
          batch_size: 100,
          offset: 0,
          order_by: sort_by,
          sample_row: sample_row
        )

      send(caller, {:filter_query_finished, tab_id, filter_spec.summary, "", res})
    end)

    %{app | status_message: "⏳ Filtering: #{filter_spec.summary}..."}
  end

  defp do_apply_smart_filter(%{filter_bar: fb} = app, grid) do
    col = fb.col || "* All"
    op = fb.op || :contains
    val = fb.text || ""
    op_lbl = Strata.QueryBuilder.operator_label(op)

    summary =
      if op in [:is_null, :is_not_null],
        do: "#{col} #{op_lbl}",
        else: "#{col} #{op_lbl} #{val}"

    filter_spec = %{mode: :builder, column: col, op: op, value: val, summary: summary}

    tab = StateHelpers.active_tab(app)
    tab_id = tab && tab.id
    table_name = app.selected_table
    profile = StateHelpers.resolve_tab_profile(app, tab)
    schema = (tab && Map.get(tab, :schema)) || app.selected_schema

    app =
      app
      |> StateHelpers.put_active_tab_fields(%{active_filter: filter_spec})
      |> push_filter_history(filter_spec)

    if is_binary(table_name) and profile != nil do
      run_filter_query(
        app,
        profile,
        tab_id,
        schema,
        table_name,
        grid.columns,
        List.first(grid.rows) || [],
        grid.sort_by,
        filter_spec
      )
    else
      %{app | status_message: "Filter applied: #{filter_spec.summary}"}
    end
  end

  defp resolve_schema_keys(state, target_tab, old_grid) do
    pks = (old_grid && old_grid.primary_keys) || []
    fks = (old_grid && old_grid.foreign_keys) || %{}
    tbl_name = target_tab && Map.get(target_tab, :table_name)
    schema = target_tab && Map.get(target_tab, :schema)

    if (pks == [] or fks == %{}) and is_binary(tbl_name) do
      profile = StateHelpers.resolve_tab_profile(state, target_tab)
      pid = profile && profile.id

      case is_binary(pid) &&
             Strata.DataStore.get_schema_cache(pid, schema, tbl_name) do
        {:ok, info} ->
          {
            if(pks == [], do: Map.get(info, :primary_keys, []), else: pks),
            if(fks == %{}, do: Map.get(info, :foreign_keys, %{}), else: fks)
          }

        _ ->
          {pks, fks}
      end
    else
      {pks, fks}
    end
  end

  defp push_filter_history(%{filter_bar: fb} = app, filter_spec) do
    text = String.trim(to_string(filter_spec[:value] || ""))
    op = filter_spec[:op] || :contains

    if text == "" and op not in [:is_null, :is_not_null] do
      app
    else
      table_key = app.selected_table || "__query__"
      entry = %{column: filter_spec[:column] || "* All", op: op, text: text}
      existing = Map.get(fb.history || %{}, table_key, [])
      updated = [entry | Enum.reject(existing, &(&1 == entry))] |> Enum.take(10)

      StateHelpers.put_active_filter_bar(app, %{
        fb
        | history: Map.put(fb.history || %{}, table_key, updated),
          history_idx: nil
      })
    end
  end
end
