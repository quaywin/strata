defmodule Strata.UI.Components.ExportModal do
  @moduledoc """
  Modal component for Data Export dialogs.
  Supports formatting and exporting DataGrid results to CSV, JSON, or SQL INSERT statements.
  """

  @export_formats [:csv, :json, :sql]
  @export_scopes [:all, :visible]
  @export_fields [:format, :file_path, :scope, :export_button, :cancel_button]

  @behaviour Strata.UI.Modal

  defstruct format: :csv,
            file_path: "export.csv",
            scope: :all,
            focused_field: :format,
            cursor_pos: 0,
            status: :idle,
            status_message: nil

  @type t :: %__MODULE__{
          format: :csv | :json | :sql,
          file_path: String.t(),
          scope: :all | :visible,
          focused_field: atom(),
          cursor_pos: non_neg_integer(),
          status: :idle | :success | :error,
          status_message: String.t() | nil
        }

  @doc """
  Initializes an Export modal state.
  """
  def new(opts \\ []) do
    format = Keyword.get(opts, :format, :csv)
    file_path = Keyword.get(opts, :file_path, "export." <> Atom.to_string(format))
    scope = Keyword.get(opts, :scope, :all)
    focused = Keyword.get(opts, :focused_field, :format)

    modal = %__MODULE__{
      format: format,
      file_path: file_path,
      scope: scope,
      focused_field: focused
    }

    %{modal | cursor_pos: field_text_length(modal, focused)}
  end

  @doc """
  Handles keyboard events for field navigation, cursor movement, format/scope cycling, and text input.
  """
  def handle_key(%__MODULE__{} = modal, :tab) do
    next_field = get_next_field(@export_fields, modal.focused_field, 1)
    %{modal | focused_field: next_field, cursor_pos: field_text_length(modal, next_field)}
  end

  def handle_key(%__MODULE__{} = modal, :shift_tab) do
    prev_field = get_next_field(@export_fields, modal.focused_field, -1)
    %{modal | focused_field: prev_field, cursor_pos: field_text_length(modal, prev_field)}
  end

  def handle_key(%__MODULE__{} = modal, :down), do: handle_key(modal, :tab)
  def handle_key(%__MODULE__{} = modal, :up), do: handle_key(modal, :shift_tab)

  # Export Format cycling
  def handle_key(%__MODULE__{focused_field: :format} = modal, key)
      when key in [:right, :space, " ", :enter] do
    idx = Enum.find_index(@export_formats, &(&1 == modal.format)) || 0
    next_fmt = Enum.at(@export_formats, rem(idx + 1, length(@export_formats)))
    apply_dropdown_selection(modal, :format, next_fmt)
  end

  def handle_key(%__MODULE__{focused_field: :format} = modal, :left) do
    idx = Enum.find_index(@export_formats, &(&1 == modal.format)) || 0

    prev_fmt =
      Enum.at(@export_formats, rem(idx - 1 + length(@export_formats), length(@export_formats)))

    apply_dropdown_selection(modal, :format, prev_fmt)
  end

  # Export Scope toggle
  def handle_key(%__MODULE__{focused_field: :scope} = modal, key)
      when key in [:space, " ", :enter, :right, :left] do
    next_scope = if modal.scope == :all, do: :visible, else: :all
    apply_dropdown_selection(modal, :scope, next_scope)
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, :right)
      when field in [:export_button, :cancel_button] do
    handle_key(modal, :tab)
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, :left)
      when field in [:export_button, :cancel_button] do
    handle_key(modal, :shift_tab)
  end

  # Action buttons & quick submit
  def handle_key(%__MODULE__{focused_field: :export_button} = modal, key)
      when key in [:enter, :space, " "] do
    {:apply, {:export, modal.format, modal.file_path, modal.scope}, modal}
  end

  def handle_key(%__MODULE__{focused_field: :cancel_button} = modal, key)
      when key in [:enter, :space, " "] do
    {:cancel, modal}
  end

  def handle_key(%__MODULE__{focused_field: :file_path} = modal, :enter) do
    {:apply, {:export, modal.format, modal.file_path, modal.scope}, modal}
  end

  # Cursor navigation in text fields
  def handle_key(%__MODULE__{focused_field: :file_path} = modal, :left) do
    len = field_text_length(modal, :file_path)
    pos = min(modal.cursor_pos || len, len)
    %{modal | cursor_pos: max(0, pos - 1)}
  end

  def handle_key(%__MODULE__{focused_field: :file_path} = modal, :right) do
    len = field_text_length(modal, :file_path)
    pos = min(modal.cursor_pos || len, len)
    %{modal | cursor_pos: min(len, pos + 1)}
  end

  def handle_key(%__MODULE__{focused_field: :file_path} = modal, :home),
    do: %{modal | cursor_pos: 0}

  def handle_key(%__MODULE__{focused_field: :file_path} = modal, :end),
    do: %{modal | cursor_pos: field_text_length(modal, :file_path)}

  # Clear active field (Ctrl+U / Ctrl+K)
  def handle_key(%__MODULE__{focused_field: :file_path} = modal, key)
      when key in [{:ctrl, "u"}, {:ctrl, "k"}] do
    %{modal | file_path: "", cursor_pos: 0}
  end

  # Backspace and Delete handling at cursor position
  def handle_key(%__MODULE__{focused_field: :file_path} = modal, :backspace) do
    val_str = to_string(modal.file_path || "")
    pos = clamp_cursor(modal.cursor_pos, val_str)

    if pos == 0 do
      modal
    else
      {left, right} = String.split_at(val_str, pos)
      new_str = String.slice(left, 0, String.length(left) - 1) <> right
      %{modal | file_path: new_str, cursor_pos: max(0, pos - 1)}
    end
  end

  def handle_key(%__MODULE__{focused_field: :file_path} = modal, :delete) do
    val_str = to_string(modal.file_path || "")
    pos = clamp_cursor(modal.cursor_pos, val_str)

    if pos >= String.length(val_str) do
      modal
    else
      {left, right} = String.split_at(val_str, pos)
      new_str = left <> String.slice(right, 1, String.length(right))
      %{modal | file_path: new_str, cursor_pos: pos}
    end
  end

  # Text entry / paste handling at cursor position
  def handle_key(%__MODULE__{focused_field: :file_path} = modal, key) when is_binary(key) do
    val_str = to_string(modal.file_path || "")
    pos = clamp_cursor(modal.cursor_pos, val_str)
    {left, right} = String.split_at(val_str, pos)
    candidate = left <> key <> right
    %{modal | file_path: candidate, cursor_pos: pos + String.length(key)}
  end

  def handle_key(modal, _key), do: modal

  @doc """
  Formats columns and rows data according to export options (CSV, JSON, or SQL).
  Options:
    - `:table_name` - target table name for SQL INSERT statements (default `"export_table"`)
    - `:schema` - optional schema/database name for SQL identifier qualification
    - `:driver` - database driver for SQL identifier quoting (default `:postgres`)
  """
  def format_export(%__MODULE__{} = modal, columns, rows, opts \\ []) do
    table_name = Keyword.get(opts, :table_name, "export_table")
    schema = Keyword.get(opts, :schema)
    driver = Keyword.get(opts, :driver, :postgres)

    case modal.format do
      :csv ->
        header = Enum.map_join(columns, ",", &format_csv_field/1) <> "\n"

        row_lines =
          Enum.map(rows, fn row ->
            Enum.map_join(row, ",", &format_csv_field/1)
          end)

        header <> Enum.join(row_lines, "\n") <> if(row_lines != [], do: "\n", else: "")

      :json ->
        maps =
          Enum.map(rows, fn row ->
            columns
            |> Enum.zip(Enum.map(row, &format_json_value/1))
            |> Enum.into(%{})
          end)

        Jason.encode!(maps, pretty: true)

      :sql ->
        qualified =
          if is_binary(schema) and schema != "" do
            Strata.Adapter.quote_identifier(driver, schema) <>
              "." <> Strata.Adapter.quote_identifier(driver, table_name)
          else
            Strata.Adapter.quote_identifier(driver, table_name)
          end

        cols_str =
          Enum.map_join(columns, ", ", &Strata.Adapter.quote_identifier(driver, to_string(&1)))

        statements =
          Enum.map(rows, fn row ->
            vals_str = Enum.map_join(row, ", ", &format_sql_value/1)
            "INSERT INTO #{qualified} (#{cols_str}) VALUES (#{vals_str});"
          end)

        Enum.join(statements, "\n") <> if(statements != [], do: "\n", else: "")
    end
  end

  @doc """
  Renders structured map representation of the export modal for TUI rendering.
  """
  @impl Strata.UI.Modal
  def render(%__MODULE__{} = modal, area) do
    path_display =
      display_with_cursor(
        modal.file_path,
        modal.focused_field == :file_path,
        modal.cursor_pos,
        "export.csv"
      )

    fields = [
      %{
        label: "Format",
        key: :format,
        value: Atom.to_string(modal.format),
        type: :select,
        options: Enum.map(@export_formats, &Atom.to_string/1)
      },
      %{label: "File Path", key: :file_path, value: path_display, type: :text},
      %{
        label: "Scope",
        key: :scope,
        value: Atom.to_string(modal.scope),
        type: :select,
        options: Enum.map(@export_scopes, &Atom.to_string/1)
      },
      %{label: "[ Export Data ]", key: :export_button, type: :button},
      %{label: "[ Cancel ]", key: :cancel_button, type: :button}
    ]

    %{
      title: "EXPORT DATA GRID",
      area: area,
      focused_field: modal.focused_field,
      fields: fields,
      status: modal.status,
      status_message:
        modal.status_message || "Tips: enter dropdown · ←/→ cycle · ctrl+v paste · enter export"
    }
  end

  @doc """
  Returns dropdown options `[%{value, label, selected?}]` for a `:select` field.
  """
  @impl Strata.UI.Modal
  @spec dropdown_options(t(), atom()) :: [map()]
  def dropdown_options(%__MODULE__{} = modal, :format) do
    Enum.map(@export_formats, fn fmt ->
      ext = Atom.to_string(fmt)
      %{value: fmt, label: "#{ext} (.#{ext})", selected?: fmt == modal.format}
    end)
  end

  def dropdown_options(%__MODULE__{} = modal, :scope) do
    [
      %{value: :all, label: "loaded (All loaded rows)", selected?: modal.scope == :all},
      %{value: :visible, label: "visible (Current page/view)", selected?: modal.scope == :visible}
    ]
  end

  def dropdown_options(_modal, _field), do: []

  @doc """
  Applies a chosen dropdown value to a `:select` field.
  """
  @impl Strata.UI.Modal
  @spec apply_dropdown_selection(t(), atom(), term()) :: t()
  def apply_dropdown_selection(%__MODULE__{} = modal, :format, fmt)
      when fmt in @export_formats do
    %{modal | format: fmt, file_path: replace_extension(modal.file_path, fmt)}
  end

  def apply_dropdown_selection(%__MODULE__{} = modal, :scope, scope)
      when scope in @export_scopes do
    %{modal | scope: scope}
  end

  def apply_dropdown_selection(modal, _field, _value), do: modal

  defp replace_extension(file_path, format) do
    ext = Atom.to_string(format)

    if String.contains?(file_path, ".") do
      Path.rootname(file_path) <> "." <> ext
    else
      file_path <> "." <> ext
    end
  end

  defp field_text_length(modal, :file_path), do: String.length(to_string(modal.file_path || ""))
  defp field_text_length(_modal, _field), do: 0

  defp clamp_cursor(pos, str) do
    len = String.length(str)
    pos = pos || len
    max(0, min(len, pos))
  end

  defp display_with_cursor(val, true, cursor_pos, placeholder) do
    str = to_string(val || "")
    pos = clamp_cursor(cursor_pos, str)
    {left, right} = String.split_at(str, pos)

    if str == "" do
      "▏ (" <> placeholder <> ")"
    else
      left <> "▏" <> right
    end
  end

  defp display_with_cursor(val, false, _cursor_pos, placeholder) do
    str = to_string(val || "")
    if str == "", do: "(#{placeholder})", else: str
  end

  defp get_next_field(fields, current, delta) do
    idx = Enum.find_index(fields, &(&1 == current)) || 0
    cnt = length(fields)
    Enum.at(fields, rem(idx + delta + cnt, cnt))
  end

  defp format_csv_field(nil), do: ""

  defp format_csv_field(val) do
    str = export_string(val)

    if String.contains?(str, [",", "\"", "\n", "\r"]) do
      "\"" <> String.replace(str, "\"", "\"\"") <> "\""
    else
      str
    end
  end

  defp format_json_value(nil), do: nil
  defp format_json_value(val) when is_boolean(val) or is_number(val), do: val

  defp format_json_value(val) when is_binary(val) do
    if String.printable?(val), do: val, else: Strata.Formatter.sanitize_cell(val)
  end

  defp format_json_value(%_{} = struct), do: struct

  defp format_json_value(val) when is_map(val) do
    Map.new(val, fn {k, v} -> {k, format_json_value(v)} end)
  end

  defp format_json_value(val) when is_list(val) do
    Enum.map(val, &format_json_value/1)
  end

  defp format_json_value(val), do: export_string(val)

  defp format_sql_value(nil), do: "NULL"
  defp format_sql_value(val) when is_integer(val) or is_float(val), do: to_string(val)
  defp format_sql_value(val) when is_boolean(val), do: if(val, do: "TRUE", else: "FALSE")

  defp format_sql_value(val) do
    str = export_string(val)
    "'" <> String.replace(str, "'", "''") <> "'"
  end

  defp export_string(val) when is_binary(val) do
    if String.printable?(val), do: val, else: Strata.Formatter.sanitize_cell(val)
  end

  defp export_string(val) when is_map(val) or is_list(val) or is_tuple(val) do
    Strata.Formatter.sanitize_cell(val)
  end

  defp export_string(val), do: to_string(val)

  @impl Strata.UI.Modal
  def modal_dims(%__MODULE__{status_message: status_message}, {_w, h}) do
    Strata.UI.Modal.dynamic_dims(74, 18, 3, status_message, h)
  end
end
