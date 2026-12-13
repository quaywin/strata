defmodule Strata.UI.Components.DataGrid.Clipboard do
  @moduledoc """
  Cell and row clipboard formatting & copy helpers for `Strata.UI.Components.DataGrid`.
  """

  alias Strata.UI.Components.DataGrid.Store

  @doc "Copies the currently selected cell value to the OS clipboard / OSC 52."
  def copy_selected_cell(app, grid) do
    {r, c} = grid.selected_cell

    case Store.effective_row_at(grid, r) do
      nil ->
        if Store.effective_row_count(grid) == 0 do
          {Map.put(app, :status_message, "📋 No data to copy"), grid}
        else
          {app, grid}
        end

      row_vals ->
        raw_cell = Enum.at(row_vals, c, nil)
        col_name = Enum.at(grid.columns, c, "Cell")
        copy_str = format_cell_for_copy(raw_cell)
        preview_str = Strata.Formatter.sanitize_cell(raw_cell)

        status =
          case Strata.Clipboard.copy(copy_str) do
            :ok ->
              preview =
                if String.length(preview_str) > 36,
                  do: String.slice(preview_str, 0, 33) <> "...",
                  else: preview_str

              "📋 Copied #{col_name}: #{preview}"

            {:error, _reason} ->
              "📋 Copy failed (no OS clipboard tool) — press Enter to inspect"
          end

        {Map.put(app, :status_message, status), grid}
    end
  end

  @doc "Copies the entire selected row as tab-separated values to the clipboard."
  def copy_selected_row(app, grid) do
    {r, _c} = grid.selected_cell

    case Store.effective_row_at(grid, r) do
      nil ->
        {Map.put(app, :status_message, "📋 No row to copy"), grid}

      row_vals ->
        row_str = Enum.map_join(row_vals, "\t", &format_cell_for_copy/1)

        status =
          case Strata.Clipboard.copy(row_str) do
            :ok -> "📋 Copied row #{r + 1} (#{length(row_vals)} cols) to clipboard"
            {:error, _reason} -> "📋 Copy row failed (no OS clipboard tool)"
          end

        {Map.put(app, :status_message, status), grid}
    end
  end

  @doc """
  Formats a grid cell value for clipboard copy, preserving valid newlines while
  sanitizing binary/non-printable data.
  """
  def format_cell_for_copy(val) when is_binary(val) do
    if String.printable?(val), do: val, else: Strata.Formatter.sanitize_cell(val)
  end

  def format_cell_for_copy(val), do: Strata.Formatter.sanitize_cell(val)
end
