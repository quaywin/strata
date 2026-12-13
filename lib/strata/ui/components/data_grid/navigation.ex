defmodule Strata.UI.Components.DataGrid.Navigation do
  @moduledoc """
  Cursor selection movement and mouse-wheel viewport scrolling calculations
  for `Strata.UI.Components.DataGrid`.
  """

  alias Strata.UI.Components.DataGrid
  alias Strata.UI.Components.DataGrid.Store

  @doc """
  Moves cell selection cursor or browsing scroll position according to direction, viewport height, and optional max_width.
  """
  @spec move_selection(DataGrid.t(), atom(), pos_integer(), keyword()) :: DataGrid.t()
  def move_selection(%DataGrid{} = grid, direction, viewport_h \\ 20, opts \\ []) do
    max_width = Keyword.get(opts, :max_width, 999_999)
    row_count = Store.effective_row_count(grid)
    col_count = length(grid.columns)

    max_top = max(0, row_count - max(1, viewport_h))
    max_row = max(0, row_count - 1)

    {r, c} = grid.selected_cell
    curr_scroll = grid.scroll_offset || 0
    curr_col_scroll = grid.col_offset || 0

    step = Keyword.get(opts, :step, 1)
    page_step = max(1, viewport_h - 1)

    {new_r, new_scroll} =
      case direction do
        :up ->
          step_row(grid.mode, r, -step, curr_scroll, viewport_h, max_top, max_row)

        :down ->
          step_row(grid.mode, r, step, curr_scroll, viewport_h, max_top, max_row)

        :home ->
          {0, 0}

        :end ->
          if grid.mode == :browsing, do: {max_top, max_top}, else: {max_row, max_top}

        :page_up ->
          ns = max(0, curr_scroll - page_step)

          nr =
            if grid.mode == :browsing,
              do: clamp_row_to_viewport(ns, ns, viewport_h, max_row),
              else: max(0, r - page_step)

          {nr, ns}

        :page_down ->
          ns = min(max_top, curr_scroll + page_step)

          nr =
            if grid.mode == :browsing,
              do: clamp_row_to_viewport(ns, ns, viewport_h, max_row),
              else: min(max_row, r + page_step)

          {nr, ns}

        _other ->
          {r, curr_scroll}
      end

    all_w = Store.static_widths(grid)
    max_col_off = Store.max_col_offset(all_w, max_width)
    max_col = max(0, col_count - 1)

    {new_col_scroll, new_c} =
      case direction do
        :left ->
          if grid.mode == :browsing do
            ns = max(0, curr_col_scroll - 1)
            nc = clamp_col_to_viewport(c - 1, all_w, max_width, ns, max_col)
            {ns, nc}
          else
            nc = max(0, c - 1)
            ns = if nc < curr_col_scroll, do: nc, else: curr_col_scroll
            {ns, nc}
          end

        :right ->
          if grid.mode == :browsing do
            ns = next_right_col_offset(all_w, max_width, curr_col_scroll, max_col_off)
            nc = clamp_col_to_viewport(c + 1, all_w, max_width, ns, max_col)
            {ns, nc}
          else
            nc = min(max_col, c + 1)
            visible_count = length(Store.column_widths(all_w, max_width, curr_col_scroll))

            ns =
              if nc >= curr_col_scroll + visible_count and curr_col_scroll < max_col_off do
                find_col_offset_until(
                  all_w,
                  max_width,
                  curr_col_scroll,
                  max_col_off,
                  max_col_off,
                  fn test_off, test_count ->
                    nc < test_off + test_count
                  end
                )
              else
                curr_col_scroll
              end

            {ns, nc}
          end

        :col_home ->
          {0, 0}

        :col_end ->
          {max_col_off, max_col}

        _other ->
          {curr_col_scroll, c}
      end

    %{grid | selected_cell: {new_r, new_c}, scroll_offset: new_scroll, col_offset: new_col_scroll}
  end

  @doc """
  Scrolls the DataGrid viewport directly (for mouse wheel / trackpad scrolling),
  ensuring the table scrolls immediately in both `:browsing` and `:selecting` modes.
  In `:selecting` mode, `selected_cell` stays clamped within the visible viewport.
  """
  @spec scroll_viewport(DataGrid.t(), atom(), pos_integer(), keyword()) :: DataGrid.t()
  def scroll_viewport(%DataGrid{} = grid, direction, viewport_h \\ 20, opts \\ []) do
    max_width = Keyword.get(opts, :max_width, 999_999)
    step = Keyword.get(opts, :step, 3)
    h_step = Keyword.get(opts, :h_step, 1)
    row_count = Store.effective_row_count(grid)
    col_count = length(grid.columns)

    max_top = max(0, row_count - max(1, viewport_h))
    max_row = max(0, row_count - 1)
    {r, c} = grid.selected_cell
    curr_scroll = grid.scroll_offset || 0
    curr_col_scroll = grid.col_offset || 0

    all_w = Store.static_widths(grid)
    max_col_off = Store.max_col_offset(all_w, max_width)
    max_col = max(0, col_count - 1)

    {new_scroll, new_r} =
      case direction do
        :up ->
          ns = max(0, curr_scroll - step)
          target_r = if grid.mode == :selecting, do: r, else: r - step
          {ns, clamp_row_to_viewport(target_r, ns, viewport_h, max_row)}

        :down ->
          ns = min(max_top, curr_scroll + step)
          target_r = if grid.mode == :selecting, do: r, else: r + step
          {ns, clamp_row_to_viewport(target_r, ns, viewport_h, max_row)}

        _ ->
          {curr_scroll, r}
      end

    {new_col_scroll, new_c} =
      case direction do
        :left ->
          ns = max(0, curr_col_scroll - max(1, h_step))
          nc = clamp_col_to_viewport(c, all_w, max_width, ns, max_col)
          {ns, nc}

        :right ->
          ns =
            Enum.reduce(1..max(1, h_step), curr_col_scroll, fn _i, acc_off ->
              next_right_col_offset(all_w, max_width, acc_off, max_col_off)
            end)

          nc = clamp_col_to_viewport(c, all_w, max_width, ns, max_col)
          {ns, nc}

        _ ->
          {curr_col_scroll, c}
      end

    %{grid | selected_cell: {new_r, new_c}, scroll_offset: new_scroll, col_offset: new_col_scroll}
  end

  defp step_row(:browsing, r, delta, curr_scroll, viewport_h, max_top, max_row) do
    ns = (curr_scroll + delta) |> max(0) |> min(max_top)
    nr = clamp_row_to_viewport(r + delta, ns, viewport_h, max_row)
    {nr, ns}
  end

  defp step_row(_selecting, r, delta, curr_scroll, viewport_h, max_top, max_row) do
    nr = (r + delta) |> max(0) |> min(max_row)

    ns =
      cond do
        nr < curr_scroll -> nr
        nr >= curr_scroll + viewport_h -> min(max_top, nr - viewport_h + 1)
        true -> curr_scroll
      end

    {nr, ns}
  end

  defp next_right_col_offset(_all_w, _max_width, curr_col_scroll, max_col_off)
       when curr_col_scroll >= max_col_off,
       do: curr_col_scroll

  defp next_right_col_offset(all_w, max_width, curr_col_scroll, max_col_off) do
    current_widths = Store.column_widths(all_w, max_width, curr_col_scroll)
    current_last_visible = curr_col_scroll + length(current_widths) - 1
    last_col_idx = length(all_w) - 1

    if current_last_visible >= last_col_idx do
      curr_col_scroll
    else
      find_col_offset_until(
        all_w,
        max_width,
        curr_col_scroll,
        max_col_off,
        curr_col_scroll,
        fn test_off, test_count ->
          test_off + test_count - 1 > current_last_visible
        end
      )
    end
  end

  defp find_col_offset_until(all_w, max_width, curr_off, max_col_off, fallback, stop?) do
    Enum.reduce_while((curr_off + 1)..max_col_off, fallback, fn test_off, _acc ->
      test_count = length(Store.column_widths(all_w, max_width, test_off))
      if stop?.(test_off, test_count), do: {:halt, test_off}, else: {:cont, fallback}
    end)
  end

  defp clamp_row_to_viewport(_target_r, _scroll_top, _viewport_h, 0), do: 0

  defp clamp_row_to_viewport(target_r, scroll_top, viewport_h, max_row) do
    min_vis = scroll_top
    max_vis = min(max_row, scroll_top + max(1, viewport_h) - 1)
    target_r |> max(min_vis) |> min(max_vis)
  end

  defp clamp_col_to_viewport(target_c, all_w, max_width, col_offset, max_col) do
    vis_count = max(1, length(Store.column_widths(all_w, max_width, col_offset)))
    max_vis = min(max_col, col_offset + vis_count - 1)
    target_c |> max(col_offset) |> min(max_vis)
  end
end
