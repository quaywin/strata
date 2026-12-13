defmodule Strata.UI.Modal do
  @moduledoc """
  Unified contract and shared helpers for modal overlays, sizing, list-modal scrolling,
  click hit-testing, and form dispatch.
  """

  @callback modal_dims(modal :: struct(), window_size :: {pos_integer(), pos_integer()}) ::
              {pos_integer(), pos_integer()}
  @callback list_spec(modal :: struct()) :: map()
  @callback render(modal :: struct(), area :: map()) :: map()
  @callback dropdown_options(modal :: struct(), field :: atom()) :: [map()]
  @callback apply_dropdown_selection(modal :: struct(), field :: atom(), value :: term()) ::
              struct()

  @optional_callbacks modal_dims: 2,
                      list_spec: 1,
                      render: 2,
                      dropdown_options: 2,
                      apply_dropdown_selection: 3

  @doc "Computes dynamic modal `{width, height}` growing vertically for wrapped status lines."
  @spec dynamic_dims(
          pos_integer(),
          pos_integer(),
          non_neg_integer(),
          String.t() | nil,
          pos_integer()
        ) :: {pos_integer(), pos_integer()}
  def dynamic_dims(w, base_h, input_count, status_message, max_wh) do
    status_count = length(wrapped_status_lines(status_message, status_width(w)))
    needed_h = if status_count > 0, do: input_count + 5 + status_count, else: base_h
    {w, max(base_h, min(max_wh, min(30, needed_h)))}
  end

  @doc "Resolves `{width, height}` dimensions for any modal struct or legacy map."
  @spec dims_for(term(), {pos_integer(), pos_integer()}) :: {pos_integer(), pos_integer()}
  def dims_for(top, window_size) when is_struct(top) do
    mod = top.__struct__

    if Code.ensure_loaded?(mod) and function_exported?(mod, :modal_dims, 2) do
      mod.modal_dims(top, window_size)
    else
      {64, 18}
    end
  end

  def dims_for(%{type: :confirm_delete_connection}, _window_size), do: {54, 9}
  def dims_for(_top, _window_size), do: {64, 18}

  @doc "Returns list rendering spec for a list modal struct, or `nil` for non-list modals."
  @spec list_spec(term()) :: map() | nil
  def list_spec(top) when is_struct(top) do
    mod = top.__struct__

    if Code.ensure_loaded?(mod) and function_exported?(mod, :list_spec, 1) do
      mod.list_spec(top)
    else
      nil
    end
  end

  def list_spec(_top), do: nil

  @doc "Scrolls any list modal implementing `list_spec/1` on mouse wheel up/down."
  @spec scroll_list(term(), atom()) :: {:ok, struct()} | :ignored
  def scroll_list(top, dir) when is_struct(top) do
    case list_spec(top) do
      %{items: items, selected_index: cur_idx} ->
        max_idx = max(0, length(items) - 1)

        next =
          if dir in [:up, :scroll_up],
            do: max(0, cur_idx - 1),
            else: min(max_idx, cur_idx + 1)

        {:ok, %{top | selected_index: next}}

      _ ->
        :ignored
    end
  end

  def scroll_list(_top, _dir), do: :ignored

  @doc "Computes the absolute item index clicked inside a scrollable list modal, or `nil`."
  @spec clicked_list_index(non_neg_integer(), integer(), map()) :: non_neg_integer() | nil
  def clicked_list_index(selected_index, rel_y, modal_area) when rel_y >= 0 do
    inner_h = max(1, modal_area.height - 2)

    if rel_y < inner_h do
      scroll_top = max(0, selected_index - inner_h + 1)
      scroll_top + rel_y
    else
      nil
    end
  end

  def clicked_list_index(_selected_index, _rel_y, _modal_area), do: nil

  @doc "Returns `true` if `top` is a form/action struct modal implementing `render/2`."
  @spec form_modal?(term()) :: boolean()
  def form_modal?(top) when is_struct(top) do
    mod = top.__struct__
    Code.ensure_loaded?(mod) and function_exported?(mod, :render, 2)
  end

  def form_modal?(_top), do: false

  @doc "Returns wrapped status lines bounded for modal interior width."
  @spec wrapped_status_lines(String.t() | nil, pos_integer()) :: [String.t()]
  def wrapped_status_lines(nil, _max_w), do: []
  def wrapped_status_lines("", _max_w), do: []

  def wrapped_status_lines(msg, max_w) when is_binary(msg) do
    Strata.Formatter.wrap_words(msg, max_w)
  end

  @doc "Returns max inner text width reserved for modal status lines."
  @spec status_width(pos_integer()) :: pos_integer()
  def status_width(modal_w), do: max(12, modal_w - 7)
end
