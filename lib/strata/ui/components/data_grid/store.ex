defmodule Strata.UI.Components.DataGrid.Store do
  @moduledoc """
  Row storage, ETS offload promotion, viewport slicing, and column-width
  layout calculations for `Strata.UI.Components.DataGrid`.
  """

  alias Strata.UI.Components.DataGrid

  @doc """
  Returns all display rows combining loaded `rows`, overlaid `pending_edits`, and
  staged `pending_inserts`.
  """
  @spec effective_rows(DataGrid.t()) :: [list()]
  def effective_rows(%DataGrid{
        ets_tab_id: ets_tab_id,
        rows: fallback_rows,
        pending_edits: edits,
        pending_inserts: inserts
      }) do
    rows =
      if is_binary(ets_tab_id) do
        case Strata.DataStore.get_tab_grid_rows(ets_tab_id) do
          {:ok, stored} -> stored
          :miss -> fallback_rows
        end
      else
        fallback_rows
      end

    base_rows =
      if map_size(edits) == 0 do
        rows
      else
        edits_by_row =
          Enum.group_by(
            edits,
            fn {{r_idx, _c_idx}, _val} -> r_idx end,
            fn {{_r_idx, c_idx}, val} -> {c_idx, val.new} end
          )

        rows
        |> Enum.with_index()
        |> Enum.map(fn {row, r_idx} ->
          case Map.get(edits_by_row, r_idx) do
            nil ->
              row

            col_updates ->
              Enum.reduce(col_updates, row, fn {c_idx, new_val}, acc ->
                List.replace_at(acc, c_idx, new_val)
              end)
          end
        end)
      end

    if inserts == [], do: base_rows, else: base_rows ++ inserts
  end

  @doc """
  Returns base row count (excluding `pending_inserts`) in O(1) when `rows_tuple` or `ets_tab_id` is set.
  """
  @spec base_row_count(DataGrid.t()) :: non_neg_integer()
  def base_row_count(%DataGrid{ets_tab_id: ets_tab_id, ets_row_count: n})
      when is_binary(ets_tab_id) do
    n
  end

  def base_row_count(%DataGrid{rows_tuple: rt} = grid) do
    if rows_tuple_valid?(grid), do: tuple_size(rt), else: length(grid.rows)
  end

  @doc """
  Returns total effective row count (`base_row_count + length(pending_inserts)`).
  """
  @spec effective_row_count(DataGrid.t()) :: non_neg_integer()
  def effective_row_count(%DataGrid{pending_inserts: inserts} = grid) do
    base_row_count(grid) + length(inserts)
  end

  @doc """
  Returns the single effective row at 0-based `abs_r` in O(1) (with pending edits overlaid),
  or `nil` if out of bounds.
  """
  @spec effective_row_at(DataGrid.t(), integer()) :: list() | nil
  def effective_row_at(%DataGrid{} = grid, abs_r) when is_integer(abs_r) and abs_r >= 0 do
    base_len = base_row_count(grid)

    if abs_r < base_len do
      row =
        cond do
          is_binary(grid.ets_tab_id) ->
            Strata.DataStore.get_tab_grid_row(grid.ets_tab_id, abs_r)

          rows_tuple_valid?(grid) ->
            elem(grid.rows_tuple, abs_r)

          true ->
            Enum.at(grid.rows, abs_r)
        end

      if row, do: apply_row_edits(row, abs_r, grid.pending_edits), else: nil
    else
      Enum.at(grid.pending_inserts, abs_r - base_len)
    end
  end

  def effective_row_at(_grid, _abs_r), do: nil

  @doc """
  Returns only the visible `count` effective rows starting at `start_idx`, avoiding
  O(N) traversal and list copying on large datasets.
  """
  @spec effective_rows_slice(DataGrid.t(), non_neg_integer(), integer()) :: [list()]
  def effective_rows_slice(%DataGrid{} = _grid, _start_idx, count) when count <= 0, do: []

  def effective_rows_slice(%DataGrid{} = grid, start_idx, count) do
    start_idx = max(0, start_idx)
    base_len = base_row_count(grid)
    inserts = grid.pending_inserts
    total_len = base_len + length(inserts)

    if start_idx >= total_len do
      []
    else
      end_idx = min(total_len - 1, start_idx + count - 1)
      base_end = min(base_len - 1, end_idx)

      base_slice =
        if start_idx <= base_end do
          raw_slice =
            cond do
              is_binary(grid.ets_tab_id) ->
                Strata.DataStore.get_tab_grid_slice(
                  grid.ets_tab_id,
                  start_idx,
                  base_end - start_idx + 1
                )

              rows_tuple_valid?(grid) ->
                rt = grid.rows_tuple
                for i <- start_idx..base_end, do: elem(rt, i)

              true ->
                Enum.slice(grid.rows, start_idx, base_end - start_idx + 1)
            end

          if map_size(grid.pending_edits) == 0 do
            raw_slice
          else
            edits_by_row =
              Enum.reduce(grid.pending_edits, %{}, fn
                {{r_idx, c_idx}, %{new: new_val}}, acc
                when r_idx >= start_idx and r_idx <= base_end ->
                  Map.update(acc, r_idx, [{c_idx, new_val}], &[{c_idx, new_val} | &1])

                _, acc ->
                  acc
              end)

            if map_size(edits_by_row) == 0 do
              raw_slice
            else
              raw_slice
              |> Enum.with_index(start_idx)
              |> Enum.map(fn {row, r_idx} ->
                case Map.get(edits_by_row, r_idx) do
                  nil ->
                    row

                  col_updates ->
                    Enum.reduce(col_updates, row, fn {c_idx, new_val}, acc ->
                      List.replace_at(acc, c_idx, new_val)
                    end)
                end
              end)
            end
          end
        else
          []
        end

      needed_inserts = end_idx - max(start_idx, base_len) + 1

      insert_slice =
        if end_idx >= base_len and needed_inserts > 0 and inserts != [] do
          ins_start = max(0, start_idx - base_len)
          Enum.slice(inserts, ins_start, needed_inserts)
        else
          []
        end

      if insert_slice == [], do: base_slice, else: base_slice ++ insert_slice
    end
  end

  @doc false
  def rows_tuple_valid?(%DataGrid{
        rows: rows,
        rows_tuple: rows_tuple,
        total_rows: total_rows,
        pending_inserts: inserts
      })
      when is_tuple(rows_tuple) do
    t_size = tuple_size(rows_tuple)

    cond do
      rows == [] and t_size == 0 ->
        true

      rows != [] and t_size > 0 and hd(rows) == elem(rows_tuple, 0) ->
        total_rows == 0 or total_rows == t_size + length(inserts)

      true ->
        false
    end
  end

  def rows_tuple_valid?(_grid), do: false

  defp apply_row_edits(row, _abs_r, edits) when map_size(edits) == 0, do: row

  defp apply_row_edits(row, abs_r, edits) do
    Enum.reduce(edits, row, fn
      {{^abs_r, c_idx}, %{new: new_val}}, acc -> List.replace_at(acc, c_idx, new_val)
      _, acc -> acc
    end)
  end

  @doc """
  Returns the underlying base rows (from ETS if offloaded via `ets_tab_id`, otherwise `grid.rows`).
  """
  @spec base_rows(DataGrid.t()) :: [list()]
  def base_rows(%DataGrid{ets_tab_id: ets_tab_id, rows: fallback_rows})
      when is_binary(ets_tab_id) do
    case Strata.DataStore.get_tab_grid_rows(ets_tab_id) do
      {:ok, stored} -> stored
      :miss -> fallback_rows
    end
  end

  def base_rows(%DataGrid{rows: rows}), do: rows

  @doc """
  Returns the underlying base row at 0-based `r_idx` (from ETS if offloaded via `ets_tab_id`,
  otherwise from `rows_tuple` or `rows`). Returns `nil` when out of bounds.
  """
  @spec base_row_at(DataGrid.t(), non_neg_integer()) :: list() | nil
  def base_row_at(%DataGrid{ets_tab_id: ets_tab_id}, r_idx)
      when is_binary(ets_tab_id) and is_integer(r_idx) and r_idx >= 0 do
    Strata.DataStore.get_tab_grid_row(ets_tab_id, r_idx)
  end

  def base_row_at(%DataGrid{} = grid, r_idx) when is_integer(r_idx) and r_idx >= 0 do
    cond do
      rows_tuple_valid?(grid) ->
        if r_idx < tuple_size(grid.rows_tuple), do: elem(grid.rows_tuple, r_idx), else: nil

      true ->
        Enum.at(grid.rows, r_idx)
    end
  end

  def base_row_at(_grid, _r_idx), do: nil

  @doc """
  Promotes an in-memory `DataGrid` into ETS chunked storage when its row count exceeds
  `threshold` (default 200), keeping only 50 preview rows on the caller's heap.
  """
  @spec maybe_promote_to_ets(DataGrid.t(), String.t() | nil, pos_integer()) :: DataGrid.t()
  def maybe_promote_to_ets(grid, tab_id, threshold \\ 200)

  def maybe_promote_to_ets(%DataGrid{ets_tab_id: nil} = grid, tab_id, threshold)
      when is_binary(tab_id) and is_integer(threshold) and threshold >= 0 do
    if length(grid.rows) > threshold and Strata.DataStore.available?() do
      total = Strata.DataStore.put_tab_grid(tab_id, grid.columns, grid.rows)

      %{
        grid
        | rows: Enum.take(grid.rows, 50),
          rows_tuple: nil,
          ets_tab_id: tab_id,
          ets_row_count: total,
          total_rows: total + length(grid.pending_inserts),
          version: grid.version + 1
      }
    else
      grid
    end
  end

  def maybe_promote_to_ets(%DataGrid{} = grid, _tab_id, _threshold), do: grid

  @doc """
  Appends new rows to grid (optionally deduplicating against existing rows, default `dedup: true`).
  Resets `loading_more: false` and updates `has_more`, `total_rows`, and `cached_static_widths`.
  """
  @spec append_rows(DataGrid.t(), [list()], boolean(), keyword()) :: DataGrid.t()
  def append_rows(grid, new_rows, has_more, opts \\ [])

  def append_rows(%DataGrid{ets_tab_id: ets_tab_id} = grid, new_rows, has_more, opts)
      when is_binary(ets_tab_id) and is_list(new_rows) do
    prev_base = base_row_count(grid)
    dedup? = Keyword.get(opts, :dedup, true)

    new_base_count =
      case Strata.DataStore.append_tab_grid(ets_tab_id, new_rows, opts) do
        {:ok, total} ->
          total

        :miss ->
          to_append = if dedup?, do: dedup_against_list(grid.rows, new_rows), else: new_rows
          all = grid.rows ++ to_append
          Strata.DataStore.put_tab_grid(ets_tab_id, grid.columns, all)
      end

    static_w =
      if new_base_count > prev_base do
        merge_static_widths(grid.cached_static_widths, grid.columns, new_rows)
      else
        grid.cached_static_widths
      end

    %{
      grid
      | cached_static_widths: static_w,
        ets_row_count: new_base_count,
        total_rows: new_base_count + length(grid.pending_inserts),
        has_more: has_more,
        loading_more: false,
        version: grid.version + 1
    }
  end

  def append_rows(%DataGrid{} = grid, new_rows, has_more, opts) when is_list(new_rows) do
    to_append =
      if Keyword.get(opts, :dedup, true),
        do: dedup_against_list(grid.rows, new_rows),
        else: new_rows

    updated_rows = grid.rows ++ to_append
    static_w = merge_static_widths(grid.cached_static_widths, grid.columns, to_append)

    %{
      grid
      | rows: updated_rows,
        rows_tuple: List.to_tuple(updated_rows),
        cached_static_widths: static_w,
        total_rows: length(updated_rows) + length(grid.pending_inserts),
        has_more: has_more,
        loading_more: false,
        version: grid.version + 1
    }
  end

  defp dedup_against_list(existing_rows, new_rows) do
    existing_set = MapSet.new(existing_rows)
    Enum.reject(new_rows, &MapSet.member?(existing_set, &1))
  end

  @doc """
  Checks if current scroll offset or selection cursor is near the end of loaded rows (default threshold: 25 rows).
  """
  @spec near_bottom?(DataGrid.t(), pos_integer(), non_neg_integer()) :: boolean()
  def near_bottom?(
        %DataGrid{total_rows: total, scroll_offset: offset, selected_cell: {r, _}} = grid,
        viewport_h,
        threshold \\ 25
      ) do
    row_count = if total > 0, do: total, else: base_row_count(grid)

    if row_count == 0 do
      false
    else
      max_top = max(0, row_count - max(1, viewport_h))
      offset >= max(0, max_top - threshold) or r >= max(0, row_count - 1 - threshold)
    end
  end

  @doc """
  Returns the slice of rows currently visible in the viewport from `scroll_offset`.
  """
  @spec visible_rows(DataGrid.t(), pos_integer()) :: [list()]
  def visible_rows(%DataGrid{scroll_offset: offset} = grid, viewport_h \\ 20) do
    effective_rows_slice(grid, max(0, offset || 0), max(1, viewport_h))
  end

  @doc """
  Computes or returns cached static width for every column.
  """
  def static_widths(%DataGrid{cached_static_widths: widths})
      when is_list(widths) and widths != [] do
    widths
  end

  def static_widths(%DataGrid{columns: columns, rows: rows}) do
    static_widths(columns, rows)
  end

  def static_widths(columns, rows) do
    if columns == [] do
      []
    else
      sample_rows = Enum.take(rows, 50)

      Enum.map(Enum.with_index(columns), fn {col_name, col_i} ->
        h_len = String.length(to_string(col_name))

        max_cell_len =
          if sample_rows == [] do
            h_len
          else
            sample_rows
            |> Enum.map(fn row ->
              str = Strata.Formatter.sanitize_cell(Enum.at(row, col_i, ""))
              String.length(str)
            end)
            |> Enum.max(fn -> 0 end)
          end

        # Cap column width between 4 and 36 for clean TUI rendering and full UUID display (36 chars)
        max(4, min(36, max(h_len, max_cell_len)))
      end)
    end
  end

  defp merge_static_widths([], columns, rows), do: static_widths(columns, rows)
  defp merge_static_widths(existing_widths, _columns, []), do: existing_widths

  defp merge_static_widths(existing_widths, columns, new_rows) do
    if length(existing_widths) == length(columns) do
      new_w = static_widths(columns, new_rows)
      Enum.zip_with(existing_widths, new_w, &max/2)
    else
      static_widths(columns, new_rows)
    end
  end

  @doc """
  Returns `{viewport_h, max_width}` usable inside a bordered DataGrid `area`.
  """
  @spec viewport_dims(map()) :: {pos_integer(), pos_integer()}
  def viewport_dims(area) do
    {max(1, area.height - 3), max(1, area.width - 3)}
  end

  @doc """
  Computes the rendered width of the last visible column (`{:fill, 1}` expansion)
  given `active_col_widths` and total `max_width`.
  """
  @spec last_visible_col_width([pos_integer()], pos_integer()) :: pos_integer()
  def last_visible_col_width([], max_width), do: max(1, max_width)

  def last_visible_col_width(active_col_widths, max_width) do
    {front, [last_w]} = Enum.split(active_col_widths, -1)
    used_before_last = if front == [], do: 0, else: Enum.sum(front) + length(front)
    max(last_w, max_width - used_before_last)
  end

  @doc """
  Maps a relative horizontal pixel/cell coordinate `rel_x` to `{target_local_col, target_col, col_offset}`.
  """
  def col_at_x(%DataGrid{} = grid, rel_x, max_width) do
    all_w = static_widths(grid)
    max_off = max_col_offset(all_w, max_width)
    col_offset = min(grid.col_offset || 0, max_off)
    active_col_widths = column_widths_from_all_w(all_w, max_width, col_offset)
    visible_col_count = length(active_col_widths)

    target_local_col =
      if visible_col_count > 0 do
        last_idx = visible_col_count - 1
        last_col_w = last_visible_col_width(active_col_widths, max_width)

        Enum.reduce_while(Enum.with_index(active_col_widths), {0, 0}, fn {w, c_idx}, {acc_x, _} ->
          col_w = if c_idx == last_idx, do: last_col_w, else: w
          next_x = acc_x + col_w

          if rel_x < next_x do
            {:halt, {acc_x, c_idx}}
          else
            {:cont, {next_x + 1, min(last_idx, c_idx + 1)}}
          end
        end)
        |> elem(1)
      else
        0
      end

    {target_local_col, col_offset + target_local_col, col_offset}
  end

  @doc """
  Returns the maximum col_offset such that the remaining columns
  from that offset still fill or exceed max_width.
  Accepts either {columns, rows} or precomputed `all_w` static widths list.
  """
  def max_col_offset(all_w, max_width)
      when is_list(all_w) and (all_w == [] or is_integer(hd(all_w))) do
    col_count = length(all_w)

    cond do
      col_count == 0 ->
        0

      max_width >= 999_999 ->
        max(0, col_count - 1)

      true ->
        last_col_idx = col_count - 1
        bsearch_min_offset(all_w, max_width, last_col_idx, 0, last_col_idx, last_col_idx)
    end
  end

  defp bsearch_min_offset(_all_w, _max_width, _last_col_idx, lo, hi, best) when lo > hi, do: best

  defp bsearch_min_offset(all_w, max_width, last_col_idx, lo, hi, best) do
    mid = div(lo + hi, 2)
    widths = column_widths_from_all_w(all_w, max_width, mid)

    if mid + length(widths) - 1 >= last_col_idx do
      bsearch_min_offset(all_w, max_width, last_col_idx, lo, mid - 1, mid)
    else
      bsearch_min_offset(all_w, max_width, last_col_idx, mid + 1, hi, best)
    end
  end

  def max_col_offset(columns, rows, max_width) do
    all_w = static_widths(columns, rows)
    max_col_offset(all_w, max_width)
  end

  @doc """
  Returns the visible column widths for the current viewport.
  Slices the static width array from col_offset and fits within max_width.
  Accepts either precomputed `all_w` integer list or {columns, rows}.
  """
  def column_widths(all_w, max_width, col_offset)
      when is_list(all_w) and (all_w == [] or is_integer(hd(all_w))) do
    column_widths_from_all_w(all_w, max_width, col_offset)
  end

  def column_widths(columns, rows, max_width) do
    column_widths(columns, rows, max_width, 0)
  end

  def column_widths(columns, rows, max_width, col_offset) do
    all_w = static_widths(columns, rows)
    column_widths_from_all_w(all_w, max_width, col_offset)
  end

  def column_widths(columns, rows) do
    column_widths(columns, rows, 999_999, 0)
  end

  @doc """
  Computes visible column widths within `max_width` starting at `col_offset` from `all_w`.
  """
  def column_widths_from_all_w(all_w, max_width, col_offset) do
    if all_w == [] do
      []
    else
      sliced_widths = Enum.slice(all_w, col_offset, length(all_w))

      if max_width >= 999_999 do
        sliced_widths
      else
        # Step 1: Fit columns at natural width
        {natural_fitting, _rem_w} =
          Enum.reduce_while(sliced_widths, {[], max_width}, fn w, {acc, rem_w} ->
            needed = if acc == [], do: w, else: w + 1

            if rem_w >= needed do
              {:cont, {acc ++ [w], rem_w - needed}}
            else
              {:halt, {acc, rem_w}}
            end
          end)

        natural_count = length(natural_fitting)
        next_col = Enum.at(sliced_widths, natural_count)

        cond do
          natural_count == 0 ->
            [max(1, max_width)]

          next_col == nil ->
            natural_fitting

          true ->
            candidate = natural_fitting ++ [next_col]
            n = length(candidate)
            spacing = n - 1
            target = max_width - spacing

            if target >= n * 4 do
              total_natural = Enum.sum(candidate)

              if total_natural <= target do
                candidate
              else
                compressed =
                  Enum.map(candidate, fn w ->
                    max(4, round(w * target / total_natural))
                  end)

                overshoot = Enum.sum(compressed) - target

                if overshoot > 0 do
                  compressed
                  |> Enum.with_index()
                  |> Enum.sort_by(fn {w, _} -> -w end)
                  |> Enum.reduce({%{}, overshoot}, fn {w, idx}, {map, left} ->
                    trim = min(left, max(0, w - 4))
                    {Map.put(map, idx, w - trim), left - trim}
                  end)
                  |> elem(0)
                  |> then(fn map -> Enum.map(0..(n - 1), &Map.get(map, &1)) end)
                else
                  compressed
                end
              end
            else
              natural_fitting
            end
        end
      end
    end
  end
end
