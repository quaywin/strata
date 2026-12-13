defmodule Strata.UI.Components.DataGrid do
  @moduledoc """
  Tabular Data Grid component supporting Browsing mode (clean line scrolling)
  and Select mode (cell cursor, highlighting, copy, and cell inspection), matching Caudata's UX design.
  """

  alias Strata.UI.Components.DataGrid.{Clipboard, Navigation, Staging, Store}
  alias Strata.UI.Handlers.{FilterBar, Grid, Inspector}
  alias Strata.UI.StateHelpers

  @type cell :: {non_neg_integer(), non_neg_integer()}
  @type mode :: :browsing | :selecting

  defstruct columns: [],
            rows: [],
            rows_tuple: nil,
            ets_tab_id: nil,
            ets_row_count: 0,
            cached_static_widths: [],
            selected_cell: {0, 0},
            total_rows: 0,
            total_db_rows: nil,
            mode: :browsing,
            view_mode: :data,
            scroll_offset: 0,
            col_offset: 0,
            has_more: true,
            loading_more: false,
            batch_size: 100,
            sort_by: nil,
            primary_keys: [],
            foreign_keys: %{},
            pending_edits: %{},
            pending_inserts: [],
            pending_deletes: MapSet.new(),
            diff_cells: MapSet.new(),
            editing_cell: nil,
            version: 0

  @type t :: %__MODULE__{
          columns: [String.t()],
          rows: [list()],
          rows_tuple: tuple() | nil,
          ets_tab_id: String.t() | nil,
          ets_row_count: non_neg_integer(),
          cached_static_widths: [pos_integer()],
          selected_cell: cell(),
          total_rows: non_neg_integer(),
          total_db_rows: non_neg_integer() | nil,
          mode: mode(),
          view_mode: :data | :structure,
          scroll_offset: non_neg_integer(),
          col_offset: non_neg_integer(),
          has_more: boolean(),
          loading_more: boolean(),
          batch_size: pos_integer(),
          sort_by: {String.t(), :asc | :desc} | nil,
          primary_keys: [String.t()],
          foreign_keys: map(),
          pending_edits: map(),
          pending_inserts: [list()],
          pending_deletes: MapSet.t(),
          diff_cells: MapSet.t(),
          editing_cell: cell() | nil,
          version: non_neg_integer()
        }

  @doc """
  Initializes a new DataGrid struct.
  """
  @spec new([String.t()], [list()], keyword()) :: t()
  def new(columns \\ [], rows \\ [], opts \\ []) do
    selected_cell = Keyword.get(opts, :selected_cell, {0, 0})
    mode = Keyword.get(opts, :mode, :browsing)
    scroll_offset = Keyword.get(opts, :scroll_offset, 0)
    col_offset = Keyword.get(opts, :col_offset, 0)
    has_more = Keyword.get(opts, :has_more, true)
    loading_more = Keyword.get(opts, :loading_more, false)
    batch_size = Keyword.get(opts, :batch_size, 100)
    total_db_rows = Keyword.get(opts, :total_db_rows)
    sort_by = Keyword.get(opts, :sort_by)
    view_mode = Keyword.get(opts, :view_mode, :data)
    primary_keys = Keyword.get(opts, :primary_keys, [])
    foreign_keys = Keyword.get(opts, :foreign_keys, %{})
    ets_tab_id = Keyword.get(opts, :ets_tab_id)
    ets_row_count = Keyword.get(opts, :ets_row_count, length(rows))
    diff_cells = Keyword.get(opts, :diff_cells, MapSet.new())

    static_w = static_widths(columns, rows)
    rows_tuple = if is_nil(ets_tab_id), do: List.to_tuple(rows), else: nil
    total_rows = if is_nil(ets_tab_id), do: length(rows), else: ets_row_count

    %__MODULE__{
      columns: columns,
      rows: rows,
      rows_tuple: rows_tuple,
      ets_tab_id: ets_tab_id,
      ets_row_count: ets_row_count,
      cached_static_widths: static_w,
      selected_cell: selected_cell,
      total_rows: total_rows,
      total_db_rows: total_db_rows,
      mode: mode,
      view_mode: view_mode,
      scroll_offset: scroll_offset,
      col_offset: col_offset,
      has_more: has_more,
      loading_more: loading_more,
      batch_size: batch_size,
      sort_by: sort_by,
      primary_keys: primary_keys,
      foreign_keys: foreign_keys,
      diff_cells: diff_cells
    }
  end

  defdelegate compute_diff_cells(old_rows, new_rows, pk_indices \\ []), to: Staging
  defdelegate dirty_count(grid), to: Staging
  defdelegate cycle_sort(grid, col), to: Staging
  defdelegate sort_rows_in_memory(grid), to: Staging
  defdelegate stage_cell_edit(grid, r_idx, c_idx, new_value), to: Staging
  defdelegate insert_blank_row(grid), to: Staging
  defdelegate toggle_delete_row(grid, r_idx), to: Staging
  defdelegate revert_staged_changes(grid), to: Staging

  defdelegate effective_rows(grid), to: Store
  defdelegate base_row_count(grid), to: Store
  defdelegate effective_row_count(grid), to: Store
  defdelegate effective_row_at(grid, abs_r), to: Store
  defdelegate effective_rows_slice(grid, start_idx, count), to: Store
  defdelegate base_rows(grid), to: Store
  defdelegate base_row_at(grid, r_idx), to: Store
  defdelegate maybe_promote_to_ets(grid, tab_id, threshold \\ 200), to: Store
  defdelegate append_rows(grid, new_rows, has_more, opts \\ []), to: Store
  defdelegate near_bottom?(grid, viewport_h, threshold \\ 25), to: Store
  defdelegate visible_rows(grid, viewport_h \\ 20), to: Store
  defdelegate static_widths(grid_or_columns), to: Store
  defdelegate static_widths(columns, rows), to: Store
  defdelegate viewport_dims(area), to: Store
  defdelegate last_visible_col_width(active_col_widths, max_width), to: Store
  defdelegate col_at_x(grid, rel_x, max_width), to: Store
  defdelegate max_col_offset(all_w, max_width), to: Store
  defdelegate max_col_offset(columns, rows, max_width), to: Store

  defdelegate column_widths(all_w_or_columns, max_width_or_rows, col_offset_or_max_width),
    to: Store

  defdelegate column_widths(columns, rows, max_width, col_offset), to: Store
  defdelegate column_widths(columns, rows), to: Store
  defdelegate column_widths_from_all_w(all_w, max_width, col_offset), to: Store

  defdelegate move_selection(grid, direction, viewport_h \\ 20, opts \\ []), to: Navigation
  defdelegate scroll_viewport(grid, direction, viewport_h \\ 20, opts \\ []), to: Navigation
  defdelegate format_cell_for_copy(val), to: Clipboard

  @doc """
  Handles key events for DataGrid depending on mode (:browsing vs :selecting).
  Accepts optional `opts` keyword list (e.g. `viewport_h: 30`).
  """
  def handle_key(app, grid, key, opts \\ [])

  def handle_key(app, %__MODULE__{mode: :browsing} = grid, key, opts) do
    case key do
      k when k in ["v", :enter, :space, " "] ->
        updated_grid = %{grid | mode: :selecting}

        app =
          Map.put(
            app,
            :status_message,
            "SELECT MODE: ↑/↓/←/→ move · [e] edit · [i] insert · [d] delete · [c] copy · [y] row · [esc] exit"
          )

        {app, updated_grid}

      "o" ->
        new_app = FilterBar.open_sort_picker(app)
        {new_app, new_app.datagrid_state || grid}

      k when k in ["e", "i", "d", :delete] ->
        updated_grid = %{grid | mode: :selecting}

        app =
          Map.put(
            app,
            :status_message,
            "SELECT MODE: ↑/↓/←/→ move · [e] edit · [i] insert · [d] delete · [c] copy · [y] row · [esc] exit"
          )

        {app, updated_grid}

      :esc ->
        new_app = Inspector.dismiss_grid_overlays(app)
        {new_app, new_app.datagrid_state || grid}

      _ ->
        handle_shared_grid_key(app, grid, key, opts)
    end
  end

  def handle_key(app, %__MODULE__{mode: :selecting} = grid, key, opts) do
    case key do
      :esc ->
        if get_in(app, [:inspector, :open]) == true do
          next_app =
            app
            |> StateHelpers.put_active_inspector(%{app.inspector | open: false})
            |> Map.put(:status_message, "Inspector closed — press [esc] again to exit Select")

          {next_app, grid}
        else
          exit_selecting_mode(app, grid)
        end

      "v" ->
        exit_selecting_mode(app, grid)

      "o" ->
        {_r, c} = grid.selected_cell
        new_app = Grid.sort_active_table_by_col(app, c)
        {new_app, new_app.datagrid_state || grid}

      k when k in [:enter, :space, " "] ->
        new_app = Inspector.open_inspector(app)
        {new_app, new_app.datagrid_state || grid}

      _ ->
        handle_shared_grid_key(app, grid, key, opts)
    end
  end

  def handle_key(app, grid, _key, _opts), do: {app, grid}

  defp handle_shared_grid_key(app, grid, key, opts) do
    vh = Keyword.get(opts, :viewport_h, 20)

    case key do
      "s" ->
        new_app = Grid.toggle_structure_view(app)
        {new_app, new_app.datagrid_state || grid}

      "e" ->
        handle_edit_cell_key(app, grid)

      "i" ->
        if grid.view_mode == :data and grid.columns != [] do
          {app, insert_blank_row(grid)}
        else
          {app, grid}
        end

      k when k in ["d", :delete] ->
        handle_delete_row_key(app, grid)

      "-" ->
        handle_clear_sort_key(app, grid)

      {:ctrl, "z"} ->
        reverted = revert_staged_changes(grid)

        next_app =
          if dirty_count(grid) > 0,
            do: Map.put(app, :status_message, "Reverted all staged changes"),
            else: app

        {next_app, reverted}

      {:ctrl, "s"} ->
        new_app = Grid.commit_staged_changes(app)
        {new_app, new_app.datagrid_state || grid}

      dir when dir in [:up, :down, :left, :right, :home, :end, :page_up, :page_down] ->
        {app, move_selection(grid, dir, vh, opts)}

      k when k in ["h", "j", "k", "l"] ->
        dir =
          case k do
            "h" -> :left
            "l" -> :right
            "k" -> :up
            "j" -> :down
          end

        {app, move_selection(grid, dir, vh, opts)}

      "g" ->
        new_app = Strata.UI.Handlers.SchemaGraph.open_schema_graph(app)
        {new_app, new_app.datagrid_state || grid}

      k when k in ["=", {:ctrl, "f"}] ->
        new_app = FilterBar.filter_by_selected_cell(app)
        {new_app, new_app.datagrid_state || grid}

      "t" ->
        new_app = Grid.jump_to_foreign_key(app)
        {new_app, new_app.datagrid_state || grid}

      "b" ->
        new_app = Grid.jump_back_from_fk(app)
        {new_app, new_app.datagrid_state || grid}

      k when k in ["f", "/"] ->
        mode_opts = if k == "/", do: [all_columns: true], else: []
        new_app = FilterBar.open_filter_bar(app, mode_opts)
        {new_app, new_app.datagrid_state || grid}

      {:ctrl, "l"} ->
        new_app = FilterBar.clear_table_filter(app, &Grid.refresh_active_table/2)
        {new_app, new_app.datagrid_state || grid}

      "p" ->
        new_app = Inspector.toggle_inspector(app)
        {new_app, new_app.datagrid_state || grid}

      k when k in ["[", "]", ",", "."] ->
        {handle_inspector_scroll_key(app, k), grid}

      "m" ->
        if get_in(app, [:inspector, :open]) == true do
          {Inspector.cycle_inspector_format(app), grid}
        else
          {app, grid}
        end

      {:ctrl, "e"} ->
        app = StateHelpers.push_modal(app, Strata.UI.Components.ExportModal.new())
        {app, grid}

      "r" ->
        new_app =
          if StateHelpers.active_tab_kind(app) == :query do
            if Map.get(app, :terminal, false),
              do: Grid.execute_sql_query_async(app),
              else: Grid.execute_sql_query(app)
          else
            Grid.refresh_active_table(app)
          end

        {new_app, new_app.datagrid_state || grid}

      "c" ->
        Clipboard.copy_selected_cell(app, grid)

      "y" ->
        Clipboard.copy_selected_row(app, grid)

      _ ->
        {app, grid}
    end
  end

  defp handle_edit_cell_key(app, %__MODULE__{view_mode: :data, columns: cols} = grid)
       when cols != [] do
    new_app = Grid.start_inline_edit(app)
    {new_app, new_app.datagrid_state || grid}
  end

  defp handle_edit_cell_key(app, grid), do: {app, grid}

  defp handle_delete_row_key(app, %__MODULE__{view_mode: :data} = grid) do
    if effective_row_count(grid) > 0 do
      {r, _c} = grid.selected_cell
      {app, toggle_delete_row(grid, r)}
    else
      {app, grid}
    end
  end

  defp handle_delete_row_key(app, grid), do: {app, grid}

  defp handle_clear_sort_key(app, %__MODULE__{sort_by: nil} = grid), do: {app, grid}

  defp handle_clear_sort_key(app, grid) do
    new_app = Grid.clear_active_sort(app)
    {new_app, new_app.datagrid_state || grid}
  end

  defp handle_inspector_scroll_key(%{inspector: %{open: true}} = app, key) do
    case key do
      "[" -> Inspector.scroll_inspector(app, :value, -2)
      "]" -> Inspector.scroll_inspector(app, :value, 2)
      "," -> Inspector.scroll_inspector(app, :summary, -2)
      "." -> Inspector.scroll_inspector(app, :summary, 2)
      _ -> app
    end
  end

  defp handle_inspector_scroll_key(app, _key), do: app

  defp exit_selecting_mode(app, grid) do
    app =
      Map.put(
        app,
        :status_message,
        "BROWSING MODE: Press [v] or click cell for Select Mode · [?] actions"
      )

    {app, %{grid | mode: :browsing}}
  end
end
