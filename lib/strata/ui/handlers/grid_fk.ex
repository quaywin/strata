defmodule Strata.UI.Handlers.GridFK do
  @moduledoc """
  Foreign key drill-down (`jump_to_foreign_key/1`) and history return (`jump_back_from_fk/1`)
  handlers for `Strata.UI.Handlers.Grid`.
  """

  alias Strata.UI.Components.{DataGrid, Sidebar}
  alias Strata.UI.Handlers.{Grid, Tabs}
  alias Strata.UI.StateHelpers

  @doc "Jumps from a selected FK cell in DataGrid to its referenced table filtered by the cell value."
  def jump_to_foreign_key(
        %{active_view: :table_view, datagrid_state: %DataGrid{view_mode: :data} = grid} = app
      )
      when grid.columns != [] do
    tab = StateHelpers.active_tab(app)

    profile =
      StateHelpers.resolve_tab_profile(app, tab) ||
        elem(Sidebar.resolve_selection_context(app), 0)

    schema = (tab && Map.get(tab, :schema)) || app.selected_schema
    table_name = app.selected_table
    {r_idx, c_idx} = grid.selected_cell
    col_name = Enum.at(grid.columns, c_idx)

    fks =
      if map_size(grid.foreign_keys || %{}) > 0 do
        grid.foreign_keys
      else
        case is_map(profile) && is_binary(table_name) &&
               Strata.DataStore.get_schema_cache(profile.id, schema, table_name) do
          {:ok, info} -> Map.get(info, :foreign_keys, %{})
          _ -> %{}
        end
      end

    case {col_name, Map.get(fks, col_name)} do
      {nil, _} ->
        %{app | status_message: "No cell selected for FK jump"}

      {col, nil} ->
        %{app | status_message: "Column '#{col}' has no foreign key"}

      {col, %{table: ref_table, column: ref_col} = fk} ->
        row_vals = DataGrid.effective_row_at(grid, r_idx) || []
        val = Enum.at(row_vals, c_idx)

        cond do
          is_nil(val) ->
            %{app | status_message: "⚠️ Cannot jump on NULL value for FK '#{col}'"}

          is_nil(profile) ->
            %{app | status_message: "⚠️ No database connection configured for FK jump"}

          true ->
            target_schema = Map.get(fk, :schema) || schema
            same_table? = ref_table == table_name and target_schema == schema

            entry = %{
              tab_id: tab && tab.id,
              profile_id: profile.id,
              table_name: table_name,
              schema: schema,
              selected_cell: {r_idx, c_idx}
            }

            app =
              %{app | jump_history: [entry | Enum.take(app.jump_history || [], 14)]}

            display_val = Strata.Formatter.sanitize_cell(val)

            loaded =
              Grid.load_table_async(app, ref_table,
                schema: target_schema,
                profile: profile,
                refresh: true,
                new_tab: same_table?,
                initial_filter: %{column: ref_col, op: :=, value: val}
              )

            if String.starts_with?(loaded.status_message || "", ["❌", "⚠️"]) do
              loaded
            else
              Map.put(
                loaded,
                :status_message,
                "🔗 FK Jump → #{ref_table}(#{ref_col} = #{display_val}) · [b] Back"
              )
            end
        end
    end
  end

  def jump_to_foreign_key(app) do
    %{app | status_message: "Switch to Table Data View to follow a foreign key"}
  end

  @doc "Returns to the previous table/tab visited before an FK drill-down (`b`)."
  def jump_back_from_fk(%{jump_history: [entry | rest]} = app) do
    app = %{app | jump_history: rest}

    case Enum.find(app.tabs, &(&1.id == entry.tab_id)) do
      %{datagrid_state: %DataGrid{} = _g} = target_tab ->
        app
        |> StateHelpers.persist_active_tab()
        |> StateHelpers.hydrate_tab(target_tab)
        |> Tabs.set_focus(:datagrid)
        |> then(fn s ->
          case s.datagrid_state do
            %DataGrid{} = g ->
              {er, ec} = entry.selected_cell || {0, 0}
              max_r = max(0, DataGrid.effective_row_count(g) - 1)
              max_c = max(0, length(g.columns) - 1)
              clamped = {max(0, min(er, max_r)), max(0, min(ec, max_c))}
              StateHelpers.put_active_grid(s, %{g | selected_cell: clamped})

            _ ->
              s
          end
        end)
        |> Map.put(:status_message, "↩ Returned to '#{entry.table_name}'")

      _ ->
        origin_profile =
          entry[:profile_id] && StateHelpers.resolve_profile_by_id(entry.profile_id)

        if is_binary(entry.table_name) do
          app
          |> Grid.load_table_async(entry.table_name,
            schema: entry.schema,
            profile: origin_profile
          )
          |> Map.put(:status_message, "↩ Returned to '#{entry.table_name}'")
        else
          %{app | status_message: "No previous FK jump to return to"}
        end
    end
  end

  def jump_back_from_fk(app) do
    %{app | status_message: "No previous FK jump to return to"}
  end
end
