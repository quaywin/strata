defmodule Strata.UI.Components.FanoutPickerModal do
  @moduledoc """
  Multi-select checklist modal allowing users to pick exact target database connections
  before dispatching a concurrent read-only Fan-out query.
  """

  alias Strata.Core.SafeMode

  @behaviour Strata.UI.Modal

  defstruct profiles: [],
            selected_ids: MapSet.new(),
            connected_ids: MapSet.new(),
            selected_index: 0,
            sql: "",
            tab_id: nil

  @type t :: %__MODULE__{
          profiles: [Strata.ConnectionProfile.t()],
          selected_ids: MapSet.t(),
          connected_ids: MapSet.t(),
          selected_index: non_neg_integer(),
          sql: String.t(),
          tab_id: String.t() | nil
        }

  @doc """
  Initializes a `FanoutPickerModal` pre-selecting currently connected profiles
  (or all profiles when none are marked `:connected`).
  """
  @spec new([Strata.ConnectionProfile.t()], keyword()) :: t()
  def new(profiles, opts \\ []) when is_list(profiles) do
    statuses = Keyword.get(opts, :connection_statuses, %{})

    connected_ids =
      profiles
      |> Enum.filter(&(Map.get(statuses, &1.id) == :connected))
      |> Enum.map(& &1.id)
      |> MapSet.new()

    default_selected =
      if MapSet.size(connected_ids) > 0 do
        connected_ids
      else
        MapSet.new(Enum.map(profiles, & &1.id))
      end

    %__MODULE__{
      profiles: profiles,
      selected_ids: default_selected,
      connected_ids: connected_ids,
      selected_index: 0,
      sql: Keyword.get(opts, :sql, ""),
      tab_id: Keyword.get(opts, :tab_id)
    }
  end

  @doc "Returns formatted checklist lines for rendering."
  @spec visible_items(t()) :: [map()]
  def visible_items(%__MODULE__{
        profiles: profiles,
        selected_ids: sel_ids,
        connected_ids: conn_ids
      }) do
    Enum.map(profiles, fn prof ->
      checked? = MapSet.member?(sel_ids, prof.id)
      online? = MapSet.member?(conn_ids, prof.id)
      box = if checked?, do: "[x]", else: "[ ]"
      dot = if online?, do: "●", else: "○"
      drv = prof.driver |> Strata.Adapter.normalize_driver() |> driver_icon()

      safe_badge =
        case SafeMode.mode(prof) do
          :read_only -> " 🔒"
          :confirm_writes -> " 🛡️"
          _ -> ""
        end

      %{
        id: prof.id,
        profile: prof,
        checked?: checked?,
        label: "#{box} #{dot} #{drv} #{prof.name} (#{prof.database})#{safe_badge}"
      }
    end)
  end

  @doc "Returns currently checked `%ConnectionProfile{}` structs in display order."
  @spec selected_profiles(t()) :: [Strata.ConnectionProfile.t()]
  def selected_profiles(%__MODULE__{profiles: profiles, selected_ids: sel_ids}) do
    Enum.filter(profiles, &MapSet.member?(sel_ids, &1.id))
  end

  @doc "Handles keyboard navigation, toggling, select-all, and execution."
  @spec handle_key(t(), term()) ::
          t() | {:run, [Strata.ConnectionProfile.t()], t()} | {:cancel, t()}
  def handle_key(%__MODULE__{} = modal, :esc), do: {:cancel, modal}

  def handle_key(%__MODULE__{profiles: []}, _key), do: {:cancel, %__MODULE__{}}

  def handle_key(%__MODULE__{profiles: profiles} = modal, key) when key in [:up, "k"] do
    cnt = length(profiles)
    idx = if modal.selected_index <= 0, do: cnt - 1, else: modal.selected_index - 1
    %{modal | selected_index: idx}
  end

  def handle_key(%__MODULE__{profiles: profiles} = modal, key) when key in [:down, "j"] do
    cnt = length(profiles)
    %{modal | selected_index: rem(modal.selected_index + 1, cnt)}
  end

  def handle_key(%__MODULE__{} = modal, key) when key in [:space, " "] do
    case Enum.at(modal.profiles, modal.selected_index) do
      %{id: id} ->
        next_ids =
          if MapSet.member?(modal.selected_ids, id),
            do: MapSet.delete(modal.selected_ids, id),
            else: MapSet.put(modal.selected_ids, id)

        %{modal | selected_ids: next_ids}

      nil ->
        modal
    end
  end

  def handle_key(%__MODULE__{profiles: profiles, selected_ids: sel_ids} = modal, "a") do
    all_ids = MapSet.new(Enum.map(profiles, & &1.id))
    next_ids = if MapSet.size(sel_ids) == MapSet.size(all_ids), do: MapSet.new(), else: all_ids
    %{modal | selected_ids: next_ids}
  end

  def handle_key(%__MODULE__{} = modal, :enter) do
    chosen = selected_profiles(modal)
    if chosen == [], do: modal, else: {:run, chosen, modal}
  end

  def handle_key(modal, _key), do: modal

  defp driver_icon(:postgres), do: "🐘"
  defp driver_icon(:mysql), do: "🐬"
  defp driver_icon(:sqlite), do: "🪶"
  defp driver_icon(_), do: "🗄️"

  @impl Strata.UI.Modal
  def modal_dims(%__MODULE__{} = modal, _window_size) do
    item_cnt = length(visible_items(modal))
    {80, max(10, min(22, item_cnt + 4))}
  end

  @impl Strata.UI.Modal
  def list_spec(%__MODULE__{selected_ids: sel_ids, selected_index: sel_idx} = modal) do
    items = visible_items(modal)
    sel_cnt = MapSet.size(sel_ids)

    %{
      title:
        " 🌐 Fan-out Targets (#{sel_cnt}/#{length(items)} · space toggle · a all · enter run · esc) ",
      items: items,
      labels: Enum.map(items, & &1.label),
      selected_index: sel_idx
    }
  end
end
