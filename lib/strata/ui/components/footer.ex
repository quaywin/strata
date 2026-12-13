defmodule Strata.UI.Components.Footer do
  @moduledoc """
  Footer component rendering bottom keybindings and mouse action bar
  dynamically from `Strata.UI.KeyRegistry`.
  """

  alias Strata.UI.KeyRegistry

  @doc """
  Renders footer bar containing relevant shortcuts for current focus state.
  """
  def render(app, area) do
    specs = KeyRegistry.get_shortcut_specs(app)
    bindings = Enum.map(specs, fn %{key: k, label: l} -> {k, l} end)
    shortcuts_text = Enum.map_join(bindings, "  ", fn {key, label} -> "[#{key}] #{label}" end)
    status = Map.get(app, :status_message)

    text =
      if is_binary(status) and status != "" and status != "Ready" do
        "#{shortcuts_text}  │  #{status}"
      else
        shortcuts_text
      end

    %{
      area: area,
      text: text,
      shortcuts_text: shortcuts_text,
      status_message: status,
      keybindings: bindings
    }
  end

  @doc """
  Calculates clickable area coordinates for mouse interaction on footer buttons.
  """
  def clickable_actions(app, %{x: x_start, y: y_start, height: _h} = area) do
    specs = KeyRegistry.get_shortcut_specs(app)
    avail_shortcuts = available_shortcuts_width(app, area)

    if avail_shortcuts != nil and avail_shortcuts < 12 do
      []
    else
      max_x = if avail_shortcuts, do: x_start + avail_shortcuts, else: nil

      # Renderer prepends 1 leading space before rendering shortcuts_text
      {actions, _offset} =
        Enum.reduce(specs, {[], x_start + 1}, fn %{
                                                   id: id,
                                                   key: key_name,
                                                   label: label,
                                                   action: act
                                                 },
                                                 {acc, x_acc} ->
          str = "[#{key_name}] #{label}"
          len = String.length(str)

          if max_x && x_acc >= max_x do
            {acc, x_acc + len + 2}
          else
            visible_w = if max_x, do: min(len, max_x - x_acc), else: len

            if visible_w > 0 do
              btn_area = %{
                x: x_acc,
                y: y_start,
                width: visible_w,
                height: 1
              }

              action = %{
                id: id,
                key: parse_key_symbol(key_name),
                dispatch: act,
                label: str,
                area: btn_area
              }

              # spacing of 2 spaces between buttons
              {acc ++ [action], x_acc + len + 2}
            else
              {acc, x_acc + len + 2}
            end
          end
        end)

      actions
    end
  end

  defp available_shortcuts_width(app, area) do
    status = Map.get(app, :status_message)
    width = Map.get(area, :width)

    if is_integer(width) and is_binary(status) and status != "" and status != "Ready" do
      total_w = max(20, width)
      status_badge = " #{status} "
      max_status_w = max(16, total_w - 4)
      clipped_len = min(String.length(status_badge), max_status_w)
      total_w - clipped_len - 1
    else
      nil
    end
  end

  defp parse_key_symbol(other) do
    other |> String.downcase() |> String.to_atom()
  end
end
