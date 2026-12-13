defmodule Strata.UI.Components.QueryHistoryModal do
  @moduledoc """
  Searchable modal for browsing SQL Query History and Saved Queries (`Ctrl+H`),
  filtering by SQL or title, toggling saved bookmarks, deleting entries, or opening into a tab.
  """

  @behaviour Strata.UI.Modal

  defstruct filter: "",
            mode: :all,
            selected_index: 0,
            entries: []

  @type t :: %__MODULE__{
          filter: String.t(),
          mode: :all | :saved,
          selected_index: non_neg_integer(),
          entries: [map()]
        }

  @doc """
  Initializes a `QueryHistoryModal` snapshot loaded from `Strata.QueryHistoryStore`.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    mode = Keyword.get(opts, :mode, :all)
    entries = Keyword.get_lazy(opts, :entries, fn -> fetch_entries() end)
    %__MODULE__{filter: "", mode: mode, selected_index: 0, entries: entries}
  end

  @doc "Returns filtered items matching the current tab mode (`:all` or `:saved`) and query string."
  @spec visible_items(t()) :: [map()]
  def visible_items(%__MODULE__{entries: entries, mode: mode, filter: filter}) do
    q = filter |> to_string() |> String.trim() |> String.downcase()

    entries
    |> maybe_saved_only(mode)
    |> Enum.filter(fn entry ->
      if q == "" do
        true
      else
        String.contains?(String.downcase(entry.sql || ""), q) or
          String.contains?(String.downcase(entry.title || ""), q) or
          String.contains?(String.downcase(entry.profile_name || ""), q)
      end
    end)
    |> Enum.map(fn entry ->
      star = if entry.saved?, do: "★ ", else: "  "
      status_icon = if entry.status == :error, do: "❌", else: "⚡"

      compact_sql =
        entry.sql |> to_string() |> String.replace(~r/\s+/, " ") |> String.slice(0, 44)

      title_prefix = if entry.title && entry.title != "", do: "[#{entry.title}] ", else: ""

      label =
        "#{star}#{status_icon} #{title_prefix}#{compact_sql} (#{entry.elapsed_ms}ms · #{entry.row_count}r · #{entry.profile_name})"

      %{id: entry.id, entry: entry, label: label}
    end)
  end

  @doc "Handles keyboard events in `QueryHistoryModal`."
  @spec handle_key(t(), term()) ::
          t()
          | {:open, map(), t()}
          | {:toggle_saved, String.t(), t()}
          | {:delete, String.t(), t()}
          | {:cancel, t()}
  def handle_key(%__MODULE__{} = modal, :esc), do: {:cancel, modal}

  def handle_key(%__MODULE__{} = modal, :tab) do
    next_mode = if modal.mode == :all, do: :saved, else: :all
    %{modal | mode: next_mode, selected_index: 0}
  end

  def handle_key(%__MODULE__{} = modal, :up) do
    items = visible_items(modal)
    cnt = length(items)

    if cnt == 0 do
      modal
    else
      idx = if modal.selected_index <= 0, do: cnt - 1, else: modal.selected_index - 1
      %{modal | selected_index: idx}
    end
  end

  def handle_key(%__MODULE__{} = modal, :down) do
    items = visible_items(modal)
    cnt = length(items)

    if cnt == 0 do
      modal
    else
      idx = rem(modal.selected_index + 1, cnt)
      %{modal | selected_index: idx}
    end
  end

  def handle_key(%__MODULE__{} = modal, :enter) do
    case Enum.at(visible_items(modal), modal.selected_index) do
      %{entry: entry} -> {:open, entry, modal}
      _ -> {:cancel, modal}
    end
  end

  def handle_key(%__MODULE__{} = modal, {:ctrl, "s"}) do
    case Enum.at(visible_items(modal), modal.selected_index) do
      %{id: id} -> {:toggle_saved, id, modal}
      _ -> modal
    end
  end

  def handle_key(%__MODULE__{} = modal, {:ctrl, "d"}) do
    case Enum.at(visible_items(modal), modal.selected_index) do
      %{id: id} -> {:delete, id, modal}
      _ -> modal
    end
  end

  def handle_key(%__MODULE__{filter: filter} = modal, :backspace) do
    next =
      if byte_size(filter) > 0 do
        String.slice(filter, 0, max(0, String.length(filter) - 1))
      else
        ""
      end

    %{modal | filter: next, selected_index: 0}
  end

  def handle_key(%__MODULE__{filter: filter} = modal, key) when is_binary(key) do
    if String.printable?(key) and String.length(key) == 1 do
      %{modal | filter: filter <> key, selected_index: 0}
    else
      modal
    end
  end

  def handle_key(modal, _key), do: modal

  @doc "Refreshes entries from `Strata.QueryHistoryStore` while preserving current filter and selection bounds."
  @spec reload(t()) :: t()
  def reload(%__MODULE__{} = modal) do
    updated = %{modal | entries: fetch_entries()}
    max_idx = max(0, length(visible_items(updated)) - 1)
    %{updated | selected_index: min(updated.selected_index, max_idx)}
  end

  defp maybe_saved_only(entries, :saved), do: Enum.filter(entries, & &1.saved?)
  defp maybe_saved_only(entries, _), do: entries

  defp fetch_entries do
    if Process.whereis(Strata.QueryHistoryStore) do
      Strata.QueryHistoryStore.list_history(limit: 200)
    else
      []
    end
  end

  @impl Strata.UI.Modal
  def modal_dims(%__MODULE__{} = modal, _window_size) do
    item_cnt = length(visible_items(modal))
    {84, max(12, min(24, item_cnt + 4))}
  end

  @impl Strata.UI.Modal
  def list_spec(%__MODULE__{mode: mode, filter: filter, selected_index: sel_idx} = modal) do
    items = visible_items(modal)

    labels =
      if items == [] do
        ["(No matching query history or saved queries)"]
      else
        Enum.map(items, & &1.label)
      end

    tab_tag = if mode == :saved, do: "Saved ★", else: "All History"

    filter_part =
      if String.trim(filter || "") != "",
        do: " [Filter: #{filter}]",
        else: ""

    %{
      title:
        " 📜 Queries (#{tab_tag})#{filter_part} (tab mode · ctrl+s ★ · ctrl+d del · enter open · esc) ",
      items: items,
      labels: labels,
      selected_index: sel_idx
    }
  end
end
