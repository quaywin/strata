defmodule Strata.UI.Handlers.GridEditing do
  @moduledoc """
  Inline cell editing, staged change transaction commits, and CSV/JSON/SQL export
  handlers for `Strata.UI.Handlers.Grid`.
  """

  alias Strata.Core.SafeMode
  alias Strata.UI.Components.{ConfirmModal, DataGrid, ExportModal, Sidebar}
  alias Strata.UI.{Renderer, StateHelpers}

  @doc "Starts inline editing of the currently selected cell."
  def start_inline_edit(%{datagrid_state: %DataGrid{columns: cols} = grid} = app)
      when cols != [] do
    {r, c} = grid.selected_cell
    total_rows = DataGrid.effective_row_count(grid)

    if r >= 0 and r < total_rows and c >= 0 and c < length(cols) do
      row = DataGrid.effective_row_at(grid, r) || []
      raw_val = Enum.at(row, c, nil)

      initial_text =
        cond do
          is_nil(raw_val) -> ""
          is_binary(raw_val) -> raw_val
          true -> Strata.Formatter.sanitize_cell(raw_val)
        end

      if is_binary(raw_val) and String.contains?(raw_val, ["\n", "\r"]) do
        %{
          app
          | status_message:
              "⚠️ Cell contains newlines — press [p]/[enter] to inspect (inline edit is single-line)"
        }
      else
        ref = ExRatatui.text_input_new()
        ExRatatui.text_input_set_value(ref, initial_text)
        col_name = Enum.at(cols, c, "Cell")
        pk_warn = if grid.primary_keys == [], do: " · ⚠️ No PK", else: ""

        app
        |> StateHelpers.put_active_grid(%{grid | mode: :selecting, editing_cell: {r, c}})
        |> Map.merge(%{
          inline_input_ref: ref,
          status_message:
            "Editing #{col_name} (row #{r + 1})#{pk_warn} · enter stage · ctrl+n NULL · esc cancel"
        })
      end
    else
      app
    end
  end

  def start_inline_edit(app), do: app

  @doc "Handles keystrokes while inline cell editing (`grid.editing_cell`) is active."
  def handle_inline_edit_key(
        %{datagrid_state: %DataGrid{editing_cell: {r, c}} = grid} = app,
        key,
        paste_fn
      ) do
    case key do
      :esc ->
        app
        |> StateHelpers.put_active_grid(%{grid | editing_cell: nil})
        |> Map.merge(%{inline_input_ref: nil, status_message: "Cancelled cell edit"})

      {:ctrl, "n"} ->
        updated_grid = DataGrid.stage_cell_edit(grid, r, c, nil)

        app
        |> StateHelpers.put_active_grid(updated_grid)
        |> Map.merge(%{
          inline_input_ref: nil,
          status_message:
            "Staged NULL (#{DataGrid.dirty_count(updated_grid)} pending · ctrl+s commit)"
        })

      {:ctrl, "v"} ->
        case Strata.Clipboard.paste() do
          {:ok, ""} -> app
          {:ok, text} -> paste_fn.(app, text)
          {:error, _} -> %{app | status_message: "📋 Paste failed (no OS clipboard tool)"}
        end

      :enter ->
        raw_input =
          if app.inline_input_ref do
            ExRatatui.text_input_get_value(app.inline_input_ref)
          else
            ""
          end

        orig_val = (DataGrid.base_row_at(grid, r) || []) |> Enum.at(c, nil)
        col_name = Enum.at(grid.columns, c)
        tab = StateHelpers.active_tab(app)
        profile = StateHelpers.resolve_tab_profile(app, tab)
        schema = (tab && Map.get(tab, :schema)) || app.selected_schema
        driver = (profile && profile.driver) || :postgres

        col_type =
          if profile && is_binary(app.selected_table) && is_binary(col_name) do
            Strata.QueryBuilder.column_type_map(profile.id, schema, app.selected_table)
            |> Map.get(col_name)
          end

        coerced =
          Strata.QueryBuilder.coerce_value(raw_input, orig_val, col_type, driver: driver)

        updated_grid = DataGrid.stage_cell_edit(grid, r, c, coerced)
        pk_warn = if grid.primary_keys == [], do: " · ⚠️ No PK (WHERE matches all cols)", else: ""

        app
        |> StateHelpers.put_active_grid(updated_grid)
        |> Map.merge(%{
          inline_input_ref: nil,
          status_message:
            "Staged change (#{DataGrid.dirty_count(updated_grid)} pending · ctrl+s commit · ctrl+z revert)#{pk_warn}"
        })

      other_key ->
        if app.inline_input_ref do
          if nif_key = StateHelpers.map_key_to_text_input(other_key) do
            ExRatatui.text_input_handle_key(app.inline_input_ref, nif_key)
          end
        end

        app
    end
  end

  def handle_inline_edit_key(app, _key, _paste_fn), do: app

  @doc "Compiles and asynchronously commits all staged edits/inserts/deletes in a transaction."
  def commit_staged_changes(app, opts \\ [])

  def commit_staged_changes(%{datagrid_state: %DataGrid{} = grid} = app, opts) do
    dirty = DataGrid.dirty_count(grid)
    tab = StateHelpers.active_tab(app)
    profile = StateHelpers.resolve_tab_profile(app, tab)
    schema = (tab && Map.get(tab, :schema)) || app.selected_schema
    tbl = app.selected_table
    skip_safe_mode? = Keyword.get(opts, :skip_safe_mode, false)

    cond do
      dirty == 0 ->
        %{app | status_message: "No pending changes to commit"}

      is_nil(profile) or not is_binary(tbl) or tbl == "" ->
        %{app | status_message: "❌ Cannot commit: no active database table selected"}

      true ->
        case SafeMode.check_mutation(profile, confirmed: skip_safe_mode?) do
          {:error, {:safe_mode_blocked, msg}} ->
            %{app | status_message: "🔒 #{msg}"}

          {:confirm, reason} ->
            modal =
              ConfirmModal.new(
                kind: :confirm_safe_commit,
                tab_id: app.active_tab_id,
                tab_name: tbl,
                dirty_count: dirty,
                payload: %{reason: reason},
                focused_field: :cancel_button
              )

            StateHelpers.push_modal(app, modal)

          :ok ->
            do_commit_staged_changes(app, grid, profile, schema, tbl)
        end
    end
  end

  def commit_staged_changes(app, _opts), do: app

  defp do_commit_staged_changes(app, grid, profile, schema, tbl) do
    qualified = Sidebar.qualify_table(profile.driver, tbl, schema)

    pks =
      if grid.primary_keys != [] do
        grid.primary_keys
      else
        case Strata.DataStore.get_schema_cache(profile.id, schema, tbl) do
          {:ok, %{primary_keys: cached}} -> cached
          _ -> []
        end
      end

    case Strata.QueryBuilder.build_batch(
           profile.driver,
           qualified,
           grid.columns,
           DataGrid.base_rows(grid),
           pending_edits: grid.pending_edits,
           pending_inserts: grid.pending_inserts,
           pending_deletes: grid.pending_deletes,
           primary_keys: pks
         ) do
      {:ok, statements} ->
        req_id = System.unique_integer([:positive])
        caller = self()

        Strata.TaskRunner.start(fn ->
          res = Strata.ConnectionWorker.execute_transaction_for_profile(profile, statements)
          send(caller, {:commit_finished, req_id, profile.id, schema, tbl, res})
        end)

        %{
          app
          | status_message: "⏳ Committing #{length(statements)} statement(s) to '#{tbl}'..."
        }

      {:error, reason} ->
        %{
          app
          | status_message: "❌ Cannot build commit SQL: #{Strata.Formatter.format_error(reason)}"
        }
    end
  end

  @doc "Exports current grid rows to CSV/JSON/SQL (async via TaskRunner in terminal mode)."
  def export_grid_data(app, modal, format, file_path, scope) do
    grid = app.datagrid_state || DataGrid.new()
    tab = StateHelpers.active_tab(app)
    profile = StateHelpers.resolve_tab_profile(app, tab)
    schema = (tab && Map.get(tab, :schema)) || app.selected_schema
    driver = (profile && profile.driver) || :postgres
    table_name = app.selected_table || "export_table"
    export_schema = if(driver == :postgres, do: schema, else: nil)

    visible_rows =
      if scope == :visible do
        layout = Renderer.layout(app.window_size, app.active_view)
        %{grid_area: grid_area} = Renderer.datagrid_areas(layout.datagrid, app)
        vh = max(1, grid_area.height - 3)
        DataGrid.visible_rows(grid, vh)
      else
        nil
      end

    partial_note =
      if scope == :all and grid.has_more,
        do: " (loaded rows only — more rows exist in DB)",
        else: ""

    export_opts = [
      table_name: table_name,
      schema: export_schema,
      driver: driver
    ]

    if Map.get(app, :terminal, false) == true do
      caller = self()

      est_count =
        if scope == :visible, do: length(visible_rows), else: DataGrid.effective_row_count(grid)

      Strata.TaskRunner.start(fn ->
        res = run_export(modal, grid, visible_rows, file_path, export_opts, partial_note)
        send(caller, {:export_completed, format, file_path, res})
      end)

      %{
        app
        | status_message: "⏳ Exporting #{est_count} rows (#{format}) to #{file_path}..."
      }
    else
      res = run_export(modal, grid, visible_rows, file_path, export_opts, partial_note)
      apply_export_result(app, format, file_path, res)
    end
  end

  @doc "Applies the result of a completed export onto app status message."
  def apply_export_result(app, format, file_path, {:ok, row_count, partial_note}) do
    %{
      app
      | status_message: "📤 Exported #{row_count} rows (#{format}) to #{file_path}#{partial_note}"
    }
  end

  def apply_export_result(app, _format, _file_path, {:error, reason}) do
    %{app | status_message: "❌ Export failed: #{Strata.Formatter.format_error(reason)}"}
  end

  defp run_export(modal, grid, visible_rows, file_path, export_opts, partial_note) do
    rows = visible_rows || DataGrid.effective_rows(grid)
    formatted = ExportModal.format_export(modal, grid.columns, rows, export_opts)

    case File.write(file_path, formatted) do
      :ok -> {:ok, length(rows), partial_note}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end
end
