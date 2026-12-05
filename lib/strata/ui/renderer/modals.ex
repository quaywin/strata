defmodule Strata.UI.Renderer.Modals do
  @moduledoc """
  Rendering, sizing, dropdown overlay, and button-bar layout helpers for active modal dialogs.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias Strata.UI.Renderer.Layout

  @doc """
  Computes the modal rect for the top active modal based on its type.
  """
  def modal_area_for(%{modals: [top | _]}, window_size) do
    dims =
      cond do
        match?(%Strata.UI.Components.ActionsModal{}, top) ->
          {64, max(10, min(22, length(top.items) + 4))}

        match?(%Strata.UI.Components.SQLTabPickerModal{}, top) ->
          item_cnt = length(Strata.UI.Components.SQLTabPickerModal.visible_items(top))
          {80, max(10, min(22, item_cnt + 4))}

        match?(%Strata.UI.Components.QueryHistoryModal{}, top) ->
          item_cnt = length(Strata.UI.Components.QueryHistoryModal.visible_items(top))
          {84, max(12, min(24, item_cnt + 4))}

        match?(%Strata.UI.Components.FanoutPickerModal{}, top) ->
          item_cnt = length(Strata.UI.Components.FanoutPickerModal.visible_items(top))
          {80, max(10, min(22, item_cnt + 4))}

        match?(%Strata.UI.Components.SaveBookmarkModal{}, top) ->
          dynamic_modal_dims(74, 12, 3, top.status_message, elem(window_size, 1))

        match?(%Strata.UI.Components.ExportModal{}, top) ->
          dynamic_modal_dims(74, 18, 3, top.status_message, elem(window_size, 1))

        match?(%Strata.UI.Components.ConnectionModal{}, top) ->
          input_count =
            Enum.count(
              Strata.UI.Components.ConnectionModal.visible_fields(top),
              &(&1 not in [:test_button, :save_button, :cancel_button])
            )

          base_h =
            if top.ssh_mode == :manual and top.driver != :sqlite,
              do: max(22, input_count + 4),
              else: 22

          dynamic_modal_dims(72, base_h, input_count, top.status_message, elem(window_size, 1))

        match?(%Strata.UI.Components.AISettingsModal{}, top) ->
          dynamic_modal_dims(74, 18, 4, top.status_message, elem(window_size, 1))

        match?(%Strata.UI.Components.UpdateModal{}, top) ->
          dynamic_modal_dims(76, 18, 5, top.status_message, elem(window_size, 1))

        match?(%Strata.UI.Components.ConfirmModal{}, top) ->
          dynamic_modal_dims(72, 12, 2, top.status_message, elem(window_size, 1))

        match?(%{type: :confirm_delete_connection}, top) ->
          {54, 9}

        true ->
          {64, 18}
      end

    Layout.modal_layout(window_size, dims)
  end

  def modal_area_for(_app, window_size), do: Layout.modal_layout(window_size, {64, 18})

  @doc """
  Renders the top modal overlay and any open dropdown along with soft-wrap regions.
  """
  def render_with_meta(app, window_size) do
    case app.modals do
      [%Strata.UI.Components.ActionsModal{} = actions_modal | _] ->
        modal_area = modal_area_for(app, window_size)
        m_rect = Layout.to_rect(modal_area)
        clear_widget = %ExRatatui.Widgets.Clear{}

        list_items =
          Enum.map(actions_modal.items, fn item ->
            "#{String.pad_trailing(item.label, 42)} [#{item.shortcut}]"
          end)

        list_widget = %ExRatatui.Widgets.List{
          items: list_items,
          selected: actions_modal.selected_index,
          highlight_symbol: "▸ ",
          highlight_style: %Style{fg: :black, bg: :yellow, modifiers: [:bold]},
          block: %ExRatatui.Widgets.Block{
            title: " ⚡ Actions Menu (↑/↓ · Enter run · Esc close) ",
            borders: [:all],
            border_type: :rounded,
            border_style: %Style{fg: :cyan}
          }
        }

        {[{clear_widget, m_rect}, {list_widget, m_rect}], []}

      [%Strata.UI.Components.SQLTabPickerModal{} = picker | _] ->
        modal_area = modal_area_for(app, window_size)
        m_rect = Layout.to_rect(modal_area)
        clear_widget = %ExRatatui.Widgets.Clear{}
        items = Strata.UI.Components.SQLTabPickerModal.visible_items(picker)
        list_items = Enum.map(items, & &1.label)
        sel_idx = min(picker.selected_index, max(0, length(list_items) - 1))

        filter_part =
          if String.trim(picker.filter || "") != "",
            do: " [Filter: #{picker.filter}]",
            else: ""

        title =
          " ✨ SQL Tabs#{filter_part} (↑/↓ · Enter Open · Ctrl+D Remove · Type Search · Esc) "

        list_widget = %ExRatatui.Widgets.List{
          items: list_items,
          selected: sel_idx,
          highlight_symbol: "▸ ",
          highlight_style: %Style{fg: :black, bg: :yellow, modifiers: [:bold]},
          block: %ExRatatui.Widgets.Block{
            title: title,
            borders: [:all],
            border_type: :rounded,
            border_style: %Style{fg: :cyan}
          }
        }

        {[{clear_widget, m_rect}, {list_widget, m_rect}], []}

      [%Strata.UI.Components.QueryHistoryModal{} = history | _] ->
        modal_area = modal_area_for(app, window_size)
        m_rect = Layout.to_rect(modal_area)
        clear_widget = %ExRatatui.Widgets.Clear{}
        items = Strata.UI.Components.QueryHistoryModal.visible_items(history)

        list_items =
          if items == [] do
            ["(No matching query history or saved queries)"]
          else
            Enum.map(items, & &1.label)
          end

        sel_idx = min(history.selected_index, max(0, length(list_items) - 1))
        tab_tag = if history.mode == :saved, do: "Saved ★", else: "All History"

        filter_part =
          if String.trim(history.filter || "") != "",
            do: " [Filter: #{history.filter}]",
            else: ""

        title =
          " 📜 Queries (#{tab_tag})#{filter_part} (Tab mode · Ctrl+S ★ · Ctrl+D Del · Enter Open · Esc) "

        list_widget = %ExRatatui.Widgets.List{
          items: list_items,
          selected: sel_idx,
          highlight_symbol: "▸ ",
          highlight_style: %Style{fg: :black, bg: :yellow, modifiers: [:bold]},
          block: %ExRatatui.Widgets.Block{
            title: title,
            borders: [:all],
            border_type: :rounded,
            border_style: %Style{fg: :cyan}
          }
        }

        {[{clear_widget, m_rect}, {list_widget, m_rect}], []}

      [%Strata.UI.Components.FanoutPickerModal{} = fanout | _] ->
        modal_area = modal_area_for(app, window_size)
        m_rect = Layout.to_rect(modal_area)
        clear_widget = %ExRatatui.Widgets.Clear{}
        items = Strata.UI.Components.FanoutPickerModal.visible_items(fanout)
        list_items = Enum.map(items, & &1.label)
        sel_idx = min(fanout.selected_index, max(0, length(list_items) - 1))
        sel_cnt = MapSet.size(fanout.selected_ids)

        title =
          " 🌐 Fan-out Targets (#{sel_cnt}/#{length(items)} · Space toggle · a all · Enter Run · Esc) "

        list_widget = %ExRatatui.Widgets.List{
          items: list_items,
          selected: sel_idx,
          highlight_symbol: "▸ ",
          highlight_style: %Style{fg: :black, bg: :yellow, modifiers: [:bold]},
          block: %ExRatatui.Widgets.Block{
            title: title,
            borders: [:all],
            border_type: :rounded,
            border_style: %Style{fg: :cyan}
          }
        }

        {[{clear_widget, m_rect}, {list_widget, m_rect}], []}

      [top | _] ->
        render_structured_or_content_modal(app, top, window_size)

      [] ->
        {[], []}
    end
  end

  defp render_structured_or_content_modal(app, top, window_size) do
    modal_area = modal_area_for(app, window_size)
    m_rect = Layout.to_rect(modal_area)
    rendered_info = modal_rendered_info(top, modal_area)

    raw_title = Map.get(rendered_info, :title)
    title = if is_binary(raw_title) and raw_title != "", do: raw_title, else: "Modal"
    focused = Map.get(rendered_info, :focused_field)

    {content_lines, modal_regions} =
      case Map.get(rendered_info, :fields) do
        fields when is_list(fields) ->
          {input_fields, button_fields} = Enum.split_with(fields, &(&1.type != :button))
          input_lines = Enum.map(input_fields, &render_modal_field_line(&1, focused))

          button_lines =
            if button_fields == [] do
              []
            else
              [
                Line.new([]),
                render_modal_button_bar(button_fields, focused, max(12, modal_area.width - 2))
              ]
            end

          {input_lines ++ button_lines, []}

        _ ->
          render_unstructured_modal_content(top, rendered_info, modal_area)
      end

    status_lines = render_modal_status_lines(rendered_info, modal_area, content_lines)
    clear_widget = %ExRatatui.Widgets.Clear{}

    modal_widget = %ExRatatui.Widgets.Paragraph{
      text: content_lines ++ status_lines,
      block: %ExRatatui.Widgets.Block{
        title: " #{title} ",
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: :cyan}
      }
    }

    dropdown_widgets = render_modal_dropdown(app, window_size)
    {[{clear_widget, m_rect}, {modal_widget, m_rect}] ++ dropdown_widgets, modal_regions}
  end

  defp render_unstructured_modal_content(top, rendered_info, modal_area) do
    raw_content =
      case Map.get(rendered_info, :content) do
        content when is_binary(content) -> content
        other -> to_string(other || inspect(top))
      end

    {body_text, hint_metas} =
      case String.split(raw_content, "\n─────", parts: 2) do
        [body, hint] ->
          hint_line = Line.new([Span.new("─────" <> hint, style: %Style{fg: :dark_gray})])
          {body, [%{line: hint_line, continued?: false, text: "─────" <> hint}]}

        _ ->
          {raw_content, []}
      end

    max_mw = max(12, modal_area.width - 4)

    line_metas =
      cond do
        match?(%{format: :json}, rendered_info) ->
          Strata.Formatter.highlight_json_lines_with_meta(body_text, max_mw) ++ hint_metas

        Map.get(rendered_info, :wrap_lines, false) ->
          Strata.Formatter.wrap_text_lines_with_meta(body_text, max_mw) ++ hint_metas

        true ->
          raw_content
          |> String.split("\n")
          |> Enum.map(fn ln ->
            %{line: Line.new([Span.new(ln)]), continued?: false, text: ln}
          end)
      end

    {Enum.map(line_metas, & &1.line), Layout.wrapped_region_for_rect(modal_area, line_metas)}
  end

  defp render_modal_status_lines(rendered_info, modal_area, content_lines) do
    status_max_w = modal_status_width(modal_area.width)

    case wrapped_status_lines(Map.get(rendered_info, :status_message), status_max_w) do
      [] ->
        []

      wrapped ->
        msg = Map.get(rendered_info, :status_message)
        status_atom = Map.get(rendered_info, :status)

        st =
          cond do
            status_atom == :error or String.contains?(msg, ["❌", "failed", "Error"]) ->
              %Style{fg: :red, modifiers: [:bold]}

            status_atom in [:testing, :checking, :updating, :saving] or
                String.contains?(msg, [
                  "⏳",
                  "Testing",
                  "Checking",
                  "Downloading",
                  "Updating",
                  "Committing"
                ]) ->
              %Style{fg: :yellow, modifiers: [:bold]}

            status_atom == :update_available ->
              %Style{fg: :cyan, modifiers: [:bold]}

            status_atom in [:ok, :updated, :up_to_date, :ahead] or
                String.starts_with?(msg, ["⚡", "✅"]) ->
              %Style{fg: :green, modifiers: [:bold]}

            true ->
              %Style{fg: :gray}
          end

        max_status_rows =
          if is_list(Map.get(rendered_info, :fields)) do
            max(1, modal_area.height - 2 - length(content_lines) - 1)
          else
            length(wrapped)
          end

        visible_wrapped =
          if length(wrapped) > max_status_rows do
            kept = Enum.take(wrapped, max_status_rows)

            List.update_at(kept, -1, fn last ->
              String.slice(last, 0, max(0, status_max_w - 1)) <> "…"
            end)
          else
            wrapped
          end

        [
          Line.new([])
          | Enum.map(visible_wrapped, fn ln ->
              Line.new([Span.new("   " <> ln, style: st)])
            end)
        ]
    end
  end

  @doc """
  Returns the dropdown options `[%{value, label, selected?}]` exported by `top` for `field`.
  """
  def modal_dropdown_options(top, field) when is_struct(top) do
    mod = top.__struct__

    if Code.ensure_loaded?(mod) and function_exported?(mod, :dropdown_options, 2) do
      mod.dropdown_options(top, field)
    else
      []
    end
  end

  def modal_dropdown_options(_top, _field), do: []

  @doc """
  Computes geometry and filtered/scrolled options for the active modal dropdown overlay.
  """
  def modal_dropdown_data(app, window_size) do
    with %{field: field} = dd <- Map.get(app, :modal_dropdown),
         [top | _] <- Map.get(app, :modals, []),
         modal_area = modal_area_for(app, window_size),
         rendered_info = modal_rendered_info(top, modal_area),
         fields when is_list(fields) <- Map.get(rendered_info, :fields),
         input_fields = Enum.reject(fields, &(&1.type == :button)),
         {field_def, field_row_idx} <-
           input_fields
           |> Enum.with_index()
           |> Enum.find(fn {f, _idx} -> f.key == field and Map.get(f, :type) == :select end) do
      search_raw = to_string(Map.get(dd, :search, ""))
      search = String.downcase(String.trim(search_raw))

      items =
        modal_dropdown_options(top, field)
        |> Enum.filter(fn item ->
          search == "" or String.contains?(String.downcase(to_string(item.label)), search)
        end)
        |> Enum.sort_by(fn item ->
          low = String.downcase(to_string(item.label))
          if search != "" and String.starts_with?(low, search), do: 0, else: 1
        end)

      {win_w, win_h} = window_size
      anchor_y = modal_area.y + 1 + field_row_idx

      longest_label =
        items
        |> Enum.map(&String.length(to_string(&1.label)))
        |> Enum.max(fn -> 18 end)

      desired_w = max(28, min(54, longest_label + 6))
      w = min(desired_w, max(20, win_w - 4))
      x = max(2, min(modal_area.x + 21, max(2, win_w - w - 2)))

      wanted_h = max(3, min(10, length(items) + 2))
      space_below = max(0, win_h - anchor_y - 2)
      space_above = max(0, anchor_y - 1)

      {y, h} =
        cond do
          space_below >= min(wanted_h, 5) ->
            {anchor_y + 1, max(3, min(wanted_h, space_below))}

          space_above > space_below and space_above >= 3 ->
            box_h = max(3, min(wanted_h, space_above))
            {max(1, anchor_y - box_h), box_h}

          true ->
            box_h = max(3, min(wanted_h, max(3, win_h - anchor_y - 1)))
            {min(anchor_y + 1, max(0, win_h - box_h)), box_h}
        end

      inner_h = max(1, h - 2)
      idx = min(max(0, Map.get(dd, :index, 0)), max(0, length(items) - 1))

      scroll_top =
        if idx < inner_h,
          do: 0,
          else: min(idx - inner_h + 1, max(0, length(items) - inner_h))

      %{
        field: field,
        field_label: Map.get(field_def, :label, to_string(field)),
        rect: %{x: x, y: y, width: w, height: h},
        items: items,
        visible_items: Enum.slice(items, scroll_top, inner_h),
        scroll_top: scroll_top,
        selected_index: idx,
        visible_selected: idx - scroll_top,
        search: search_raw
      }
    else
      _ -> nil
    end
  end

  defp render_modal_dropdown(app, window_size) do
    case modal_dropdown_data(app, window_size) do
      nil ->
        []

      %{
        field_label: field_label,
        rect: rect,
        items: items,
        visible_items: visible_items,
        selected_index: idx,
        visible_selected: vis_idx,
        search: search
      } ->
        dd_rect = Layout.to_rect(rect)
        clear_w = %ExRatatui.Widgets.Clear{}

        title =
          cond do
            search != "" ->
              " #{field_label}: #{search}▏ "

            length(items) > length(visible_items) ->
              " #{field_label} (#{idx + 1}/#{length(items)}) "

            rect.width >= 36 ->
              " #{field_label} (↑/↓ · Enter · Esc) "

            true ->
              " #{field_label} "
          end

        list_items =
          if items == [], do: ["(No matching options)"], else: Enum.map(visible_items, & &1.label)

        list_w = %ExRatatui.Widgets.List{
          items: list_items,
          selected: if(items == [], do: 0, else: vis_idx),
          highlight_symbol: "▸ ",
          highlight_style: %Style{fg: :black, bg: :yellow, modifiers: [:bold]},
          block: %ExRatatui.Widgets.Block{
            title: title,
            borders: [:all],
            border_type: :rounded,
            border_style: %Style{fg: :yellow}
          }
        }

        [{clear_w, dd_rect}, {list_w, dd_rect}]
    end
  end

  @doc """
  Returns structured render metadata (`title`, `fields`, `focused_field`, etc.) for a modal.
  """
  def modal_rendered_info(top, modal_area) do
    case top do
      %Strata.UI.Components.ConnectionModal{} = conn_modal ->
        Strata.UI.Components.ConnectionModal.render(conn_modal, modal_area)

      %Strata.UI.Components.ExportModal{} = export_modal ->
        Strata.UI.Components.ExportModal.render(export_modal, modal_area)

      %Strata.UI.Components.AISettingsModal{} = ai_settings_modal ->
        Strata.UI.Components.AISettingsModal.render(ai_settings_modal, modal_area)

      %Strata.UI.Components.UpdateModal{} = update_modal ->
        Strata.UI.Components.UpdateModal.render(update_modal, modal_area)

      %Strata.UI.Components.ConfirmModal{} = confirm_modal ->
        Strata.UI.Components.ConfirmModal.render(confirm_modal, modal_area)

      map when is_map(map) ->
        map

      other ->
        %{title: "Modal", content: inspect(other)}
    end
  end

  @doc """
  Computes balanced left/right horizontal placement and 0-based inner X bounds
  for modal `button_fields` inside `inner_width` columns.
  """
  def modal_button_bar_layout(button_fields, inner_width) when is_list(button_fields) do
    {left_btns, right_btns} =
      case length(button_fields) do
        0 -> {[], []}
        1 -> {button_fields, []}
        2 -> {[hd(button_fields)], tl(button_fields)}
        _ -> Enum.split(button_fields, length(button_fields) - 2)
      end

    side_pad = 1
    btn_gap = 1
    slot_w = fn btn -> 1 + display_width(to_string(btn.label)) end

    left_slots_w = left_btns |> Enum.map(slot_w) |> Enum.intersperse(btn_gap) |> Enum.sum()
    right_slots_w = right_btns |> Enum.map(slot_w) |> Enum.intersperse(btn_gap) |> Enum.sum()

    usable_w = max(1, inner_width - side_pad * 2)
    middle_gap = max(2, usable_w - left_slots_w - right_slots_w)

    {left_items, cursor_after_left} = layout_button_group(left_btns, side_pad, btn_gap, slot_w)
    right_start = max(cursor_after_left + 1, side_pad + left_slots_w + middle_gap)
    {right_items, _} = layout_button_group(right_btns, right_start, btn_gap, slot_w)

    %{left: left_items, right: right_items, all: left_items ++ right_items}
  end

  defp layout_button_group(buttons, start_x, btn_gap, slot_w) do
    {rev_items, cursor} =
      Enum.reduce(buttons, {[], start_x}, fn btn, {acc, x} ->
        w = slot_w.(btn)
        item = %{key: btn.key, label: to_string(btn.label), start_x: x, end_x: x + w - 1}
        {[item | acc], x + w + btn_gap}
      end)

    trimmed_cursor = if buttons == [], do: start_x, else: cursor - btn_gap
    {Enum.reverse(rev_items), trimmed_cursor}
  end

  defp render_modal_field_line(f, focused) do
    focused? = f.key == focused
    prefix = if focused?, do: " ▸ ", else: "   "
    label = String.pad_trailing(to_string(f.label), 17)
    val = to_string(Map.get(f, :value) || "")
    type = Map.get(f, :type)

    hint_spans =
      case type do
        :select -> [Span.new(" ▾  Enter/←/→", style: %Style{fg: :dark_gray})]
        :toggle -> [Span.new("  ←/→", style: %Style{fg: :dark_gray})]
        _ -> []
      end

    if focused? do
      Line.new(
        [
          Span.new(prefix <> label <> ": ", style: %Style{fg: :yellow, modifiers: [:bold]}),
          Span.new(val, style: %Style{fg: :black, bg: :yellow, modifiers: [:bold]})
        ] ++ hint_spans
      )
    else
      placeholder? = String.starts_with?(val, "(") and String.ends_with?(val, ")")
      val_fg = if placeholder?, do: :dark_gray, else: :white

      Line.new(
        [
          Span.new(prefix <> label <> ": ", style: %Style{fg: :cyan}),
          Span.new(val, style: %Style{fg: val_fg})
        ] ++ hint_spans
      )
    end
  end

  defp render_modal_button_bar(button_fields, focused, inner_width) do
    layout = modal_button_bar_layout(button_fields, inner_width)

    {rev_spans, _col} =
      Enum.reduce(layout.all, {[], 0}, fn item, {acc, col} ->
        pad_n = max(0, item.start_x - col)
        acc = if pad_n > 0, do: [Span.new(String.duplicate(" ", pad_n)) | acc], else: acc

        focused? = item.key == focused
        prefix = if focused?, do: "▸", else: " "
        prefix_style = if focused?, do: %Style{fg: :yellow, modifiers: [:bold]}, else: %Style{}

        btn_style =
          cond do
            focused? ->
              %Style{fg: :black, bg: :yellow, modifiers: [:bold]}

            item.key in [:delete_button, :discard_button] ->
              %Style{fg: :red, modifiers: [:bold]}

            item.key in [:save_button, :export_button, :update_button, :commit_button] ->
              %Style{fg: :cyan, modifiers: [:bold]}

            true ->
              %Style{fg: :white, modifiers: [:bold]}
          end

        spans = [Span.new(item.label, style: btn_style), Span.new(prefix, style: prefix_style)]
        {spans ++ acc, item.end_x + 1}
      end)

    Line.new(Enum.reverse(rev_spans))
  end

  defp display_width(str) when is_binary(str) do
    str
    |> String.graphemes()
    |> Enum.reduce(0, fn g, acc ->
      acc + if(wide_grapheme?(g), do: 2, else: 1)
    end)
  end

  defp wide_grapheme?(g) do
    case String.to_charlist(g) do
      [cp | _] when cp >= 0x1F300 -> true
      [cp | _] when cp in [0x26A1, 0x2B07, 0x274C, 0x23F3, 0x2705] -> true
      _ -> false
    end
  end

  defp dynamic_modal_dims(w, base_h, input_count, status_message, max_wh) do
    status_count = length(wrapped_status_lines(status_message, modal_status_width(w)))
    needed_h = if status_count > 0, do: input_count + 5 + status_count, else: base_h
    {w, max(base_h, min(max_wh, min(30, needed_h)))}
  end

  defp modal_status_width(modal_w), do: max(12, modal_w - 7)

  defp wrapped_status_lines(nil, _max_w), do: []
  defp wrapped_status_lines("", _max_w), do: []

  defp wrapped_status_lines(msg, max_w) when is_binary(msg) do
    Strata.Formatter.wrap_words(msg, max_w)
  end
end
