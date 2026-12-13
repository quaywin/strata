defmodule Strata.UI.Components.SaveBookmarkModal do
  @moduledoc """
  Compact modal dialog for naming and bookmarking the current SQL editor query (`Ctrl+B`).
  """

  @behaviour Strata.UI.Modal

  defstruct title: "",
            sql: "",
            profile_id: nil,
            profile_name: "Query",
            focused_field: :title,
            status: :idle,
            status_message: nil

  @type t :: %__MODULE__{
          title: String.t(),
          sql: String.t(),
          profile_id: String.t() | nil,
          profile_name: String.t(),
          focused_field: :title | :save_button | :cancel_button,
          status: :idle | :error,
          status_message: String.t() | nil
        }

  @fields [:title, :save_button, :cancel_button]

  @doc "Initializes a `SaveBookmarkModal` prefilled with the current SQL and default title."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    struct(__MODULE__, opts)
  end

  @doc "Handles keyboard events inside `SaveBookmarkModal`."
  @spec handle_key(t(), term()) :: t() | {:save, t()} | {:cancel, t()}
  def handle_key(%__MODULE__{} = modal, :esc), do: {:cancel, modal}

  def handle_key(%__MODULE__{} = modal, {:ctrl, "s"}) do
    submit_or_error(modal)
  end

  def handle_key(%__MODULE__{} = modal, key) when key in [:tab, :down] do
    %{modal | focused_field: cycle_field(modal.focused_field, 1)}
  end

  def handle_key(%__MODULE__{} = modal, key) when key in [:shift_tab, :up] do
    %{modal | focused_field: cycle_field(modal.focused_field, -1)}
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, :right)
      when field in [:save_button, :cancel_button] do
    %{modal | focused_field: cycle_field(field, 1)}
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, :left)
      when field in [:save_button, :cancel_button] do
    %{modal | focused_field: cycle_field(field, -1)}
  end

  def handle_key(%__MODULE__{focused_field: :cancel_button} = modal, key)
      when key in [:enter, :space, " "] do
    {:cancel, modal}
  end

  def handle_key(%__MODULE__{focused_field: :save_button} = modal, key)
      when key in [:enter, :space, " "] do
    submit_or_error(modal)
  end

  def handle_key(%__MODULE__{focused_field: :title} = modal, :enter) do
    submit_or_error(modal)
  end

  def handle_key(%__MODULE__{focused_field: :title, title: title} = modal, :backspace) do
    next =
      if byte_size(title) > 0 do
        String.slice(title, 0, max(0, String.length(title) - 1))
      else
        ""
      end

    %{modal | title: next, status: :idle, status_message: nil}
  end

  def handle_key(%__MODULE__{focused_field: :title, title: title} = modal, key)
      when is_binary(key) do
    if String.printable?(key) do
      clean = String.replace(key, ~r/[\r\n]+/, " ")
      %{modal | title: title <> clean, status: :idle, status_message: nil}
    else
      modal
    end
  end

  def handle_key(modal, _key), do: modal

  @doc "Renders structured map representation of `SaveBookmarkModal` for `Renderer.Modals`."
  @impl Strata.UI.Modal
  @spec render(t(), map()) :: map()
  def render(%__MODULE__{} = modal, area) do
    sql_preview =
      modal.sql
      |> to_string()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()
      |> String.slice(0, 52)

    %{
      title: "SAVE SQL BOOKMARK",
      area: area,
      focused_field: modal.focused_field,
      fields: [
        %{
          label: "Bookmark Name",
          key: :title,
          value: if(modal.title == "", do: "(Enter bookmark name...)", else: modal.title),
          type: :text
        },
        %{
          label: "Connection",
          key: :conn_info,
          value: modal.profile_name || "Query",
          type: :info
        },
        %{label: "SQL Preview", key: :sql_info, value: sql_preview, type: :info},
        %{label: "[ ★ Save Bookmark ]", key: :save_button, type: :button},
        %{label: "[ Cancel (esc) ]", key: :cancel_button, type: :button}
      ],
      status: modal.status,
      status_message: modal.status_message || "Name this SQL snippet for quick access via ctrl+h"
    }
  end

  defp submit_or_error(%__MODULE__{title: title} = modal) do
    trimmed = String.trim(title || "")

    if trimmed == "" do
      %{modal | status: :error, status_message: "❌ Bookmark name cannot be empty"}
    else
      {:save, %{modal | title: trimmed}}
    end
  end

  defp cycle_field(current, delta) do
    idx = Enum.find_index(@fields, &(&1 == current)) || 0
    cnt = length(@fields)
    Enum.at(@fields, rem(idx + delta + cnt, cnt))
  end

  @impl Strata.UI.Modal
  def modal_dims(%__MODULE__{status_message: status_message}, {_w, h}) do
    Strata.UI.Modal.dynamic_dims(74, 12, 3, status_message, h)
  end
end
