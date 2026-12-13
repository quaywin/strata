defmodule Strata.UI.Components.DataGrid.Staging do
  @moduledoc """
  Inline edit staging, sort state cycling/in-memory sorting, and watch diff
  computation for `Strata.UI.Components.DataGrid`.
  """

  alias Strata.UI.Components.DataGrid
  alias Strata.UI.Components.DataGrid.Store

  @doc """
  Computes a `MapSet` of `{row_idx, col_idx}` cells whose values changed between `old_rows` and `new_rows`
  (matching by primary keys when `pk_indices` is non-empty, otherwise by row index).
  """
  @spec compute_diff_cells([list()], [list()], [non_neg_integer()]) :: MapSet.t()
  def compute_diff_cells(old_rows, new_rows, pk_indices \\ [])
      when is_list(old_rows) and is_list(new_rows) do
    old_map =
      if pk_indices != [] do
        Map.new(old_rows, fn row ->
          key = Enum.map(pk_indices, &Enum.at(row, &1))
          {key, row}
        end)
      else
        nil
      end

    new_rows
    |> Enum.with_index()
    |> Enum.reduce(MapSet.new(), fn {new_row, r_idx}, acc ->
      old_row =
        if old_map do
          key = Enum.map(pk_indices, &Enum.at(new_row, &1))
          Map.get(old_map, key)
        else
          Enum.at(old_rows, r_idx)
        end

      if is_list(old_row) do
        new_row
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {new_val, c_idx}, row_acc ->
          if Enum.at(old_row, c_idx) != new_val do
            MapSet.put(row_acc, {r_idx, c_idx})
          else
            row_acc
          end
        end)
      else
        acc
      end
    end)
  end

  @doc """
  Returns total count of staged changes (cell edits + inserts + deletes).
  """
  @spec dirty_count(DataGrid.t()) :: non_neg_integer()
  def dirty_count(%DataGrid{} = grid) do
    map_size(grid.pending_edits) + length(grid.pending_inserts) +
      MapSet.size(grid.pending_deletes)
  end

  @doc """
  Cycles sort state for column at `col_idx` or named `col_name`:
  `nil -> {col, :asc} -> {col, :desc} -> nil`.
  """
  @spec cycle_sort(DataGrid.t(), non_neg_integer() | String.t()) :: DataGrid.t()
  def cycle_sort(%DataGrid{columns: cols} = grid, col_name) when is_binary(col_name) do
    case Enum.find_index(cols, &(to_string(&1) == col_name)) do
      nil -> grid
      idx -> cycle_sort(grid, idx)
    end
  end

  def cycle_sort(%DataGrid{columns: cols} = grid, col_idx) when is_integer(col_idx) do
    case Enum.at(cols, col_idx) do
      nil ->
        grid

      col_name ->
        next_sort =
          case grid.sort_by do
            {^col_name, :asc} -> {col_name, :desc}
            {^col_name, :desc} -> nil
            _ -> {col_name, :asc}
          end

        %{grid | sort_by: next_sort, version: grid.version + 1}
    end
  end

  @doc """
  Sorts `grid.rows` in-memory according to `grid.sort_by`.
  """
  @spec sort_rows_in_memory(DataGrid.t()) :: DataGrid.t()
  def sort_rows_in_memory(%DataGrid{sort_by: nil} = grid), do: grid

  def sort_rows_in_memory(%DataGrid{sort_by: {col_name, dir}, columns: cols} = grid) do
    case Enum.find_index(cols, &(&1 == col_name)) do
      nil ->
        grid

      col_idx ->
        source_rows =
          if is_binary(grid.ets_tab_id) do
            case Strata.DataStore.get_tab_grid_rows(grid.ets_tab_id) do
              {:ok, stored} -> stored
              :miss -> grid.rows
            end
          else
            grid.rows
          end

        sorted =
          Enum.sort_by(
            source_rows,
            fn row ->
              val = Enum.at(row, col_idx)
              if is_nil(val), do: {1, ""}, else: {0, sortable_value(val)}
            end,
            if(dir == :asc, do: :asc, else: :desc)
          )

        if is_binary(grid.ets_tab_id) do
          count = Strata.DataStore.put_tab_grid(grid.ets_tab_id, cols, sorted)

          %{
            grid
            | rows: Enum.take(sorted, 50),
              ets_row_count: count,
              scroll_offset: 0,
              selected_cell: {0, elem(grid.selected_cell, 1)},
              version: grid.version + 1
          }
        else
          %{
            grid
            | rows: sorted,
              rows_tuple: List.to_tuple(sorted),
              scroll_offset: 0,
              selected_cell: {0, elem(grid.selected_cell, 1)},
              version: grid.version + 1
          }
        end
    end
  end

  defp sortable_value(v) when is_number(v), do: v
  defp sortable_value(v) when is_binary(v), do: String.downcase(v)
  defp sortable_value(v), do: Strata.Formatter.sanitize_cell(v)

  @doc """
  Stages an edited cell value into `pending_edits` or updates a staged insert row.
  """
  @spec stage_cell_edit(DataGrid.t(), non_neg_integer(), non_neg_integer(), term()) ::
          DataGrid.t()
  def stage_cell_edit(%DataGrid{} = grid, r_idx, c_idx, new_value) do
    base_len = Store.base_row_count(grid)

    if r_idx >= base_len do
      ins_idx = r_idx - base_len

      updated_inserts =
        List.update_at(grid.pending_inserts, ins_idx, fn row ->
          List.replace_at(row, c_idx, new_value)
        end)

      %{grid | pending_inserts: updated_inserts, editing_cell: nil, version: grid.version + 1}
    else
      orig_row =
        cond do
          is_binary(grid.ets_tab_id) ->
            Strata.DataStore.get_tab_grid_row(grid.ets_tab_id, r_idx) || []

          Store.rows_tuple_valid?(grid) ->
            elem(grid.rows_tuple, r_idx)

          true ->
            Enum.at(grid.rows, r_idx, [])
        end

      orig_value = Enum.at(orig_row, c_idx)

      pending_edits =
        if new_value == orig_value do
          Map.delete(grid.pending_edits, {r_idx, c_idx})
        else
          Map.put(grid.pending_edits, {r_idx, c_idx}, %{orig: orig_value, new: new_value})
        end

      %{grid | pending_edits: pending_edits, editing_cell: nil, version: grid.version + 1}
    end
  end

  @doc """
  Appends a blank staged insert row and moves selection to its first cell.
  """
  @spec insert_blank_row(DataGrid.t()) :: DataGrid.t()
  def insert_blank_row(%DataGrid{columns: cols, pending_inserts: inserts} = grid) do
    base_len = Store.base_row_count(grid)
    blank_row = List.duplicate(nil, max(1, length(cols)))
    new_r_idx = base_len + length(inserts)

    %{
      grid
      | pending_inserts: inserts ++ [blank_row],
        total_rows: new_r_idx + 1,
        mode: :selecting,
        selected_cell: {new_r_idx, 0},
        version: grid.version + 1
    }
  end

  @doc """
  Toggles deletion mark on `r_idx` (or discards an unsaved inserted row).
  """
  @spec toggle_delete_row(DataGrid.t(), non_neg_integer()) :: DataGrid.t()
  def toggle_delete_row(%DataGrid{} = grid, r_idx) do
    base_len = Store.base_row_count(grid)

    if r_idx >= base_len do
      ins_idx = r_idx - base_len
      updated_inserts = List.delete_at(grid.pending_inserts, ins_idx)
      new_total = base_len + length(updated_inserts)
      new_r = min(max(0, new_total - 1), r_idx)

      %{
        grid
        | pending_inserts: updated_inserts,
          total_rows: new_total,
          selected_cell: {new_r, elem(grid.selected_cell, 1)},
          version: grid.version + 1
      }
    else
      deletes =
        if MapSet.member?(grid.pending_deletes, r_idx) do
          MapSet.delete(grid.pending_deletes, r_idx)
        else
          MapSet.put(grid.pending_deletes, r_idx)
        end

      %{grid | pending_deletes: deletes, version: grid.version + 1}
    end
  end

  @doc """
  Discards all staged edits, inserts, and deletes.
  """
  @spec revert_staged_changes(DataGrid.t()) :: DataGrid.t()
  def revert_staged_changes(%DataGrid{} = grid) do
    base_len = Store.base_row_count(grid)

    %{
      grid
      | pending_edits: %{},
        pending_inserts: [],
        pending_deletes: MapSet.new(),
        editing_cell: nil,
        total_rows: base_len,
        selected_cell:
          {min(max(0, base_len - 1), elem(grid.selected_cell, 0)), elem(grid.selected_cell, 1)},
        version: grid.version + 1
    }
  end
end
