defmodule Strata.UI.Renderer.Modals do
  @moduledoc """
  Rendering, sizing, dropdown overlay, and button-bar layout helpers for active modal dialogs.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias Strata.UI.Modal
  alias Strata.UI.Renderer.Layout

  @doc """
  Computes the modal rect for the top active modal based on its type.
  """
  def modal_area_for(%{modals: [top | _]}, window_size) do
    dims = Modal.dims_for(top, window_size)
    Layout.modal_layout(window_size, dims)
  end

  def modal_area_for(_app, window_size), do: Layout.modal_layout(window_size, {64, 18})

  @doc """
  Renders the top modal overlay and any open dropdown along with soft-wrap regions.
  """
  def render_with_meta(app, window_size) do
    case app.modals do
      [top | _] ->
        case Modal.list_spec(top) do
          %{title: title, labels: labels, selected_index: sel_idx} ->
            modal_area = modal_area_for(app, window_size)
            m_rect = Layout.to_rect(modal_area)
            clear_widget = %ExRatatui.Widgets.Clear{}
            bounded_idx = min(sel_idx, max(0, length(labels) - 1))

            list_widget = %ExRatatui.Widgets.List{
              items: labels,
              selected: bounded_idx,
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

          nil ->
            render_structured_or_content_modal(app, top, window_size)
        end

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
          inner_width = max(12, modal_area.width - 2)
          {input_fields, button_fields} = Enum.split_with(fields, &(&1.type != :button))

          input_lines =
            Enum.flat_map(input_fields, &render_modal_field_lines(&1, focused, inner_width))

          button_lines =
            if button_fields == [] do
              []
            else
              [
                Line.new([]),
                render_modal_button_bar(button_fields, focused, inner_width)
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
              " #{field_label} (↑/↓ · enter · esc) "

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
    cond do
      is_struct(top) and Code.ensure_loaded?(top.__struct__) and
          function_exported?(top.__struct__, :render, 2) ->
        top.__struct__.render(top, modal_area)

      is_map(top) ->
        top

      true ->
        %{title: "Modal", content: inspect(top)}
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

  @doc """
  Computes `[{field, row_count}]` for form/info modal input fields inside `inner_width` columns,
  accounting for wrapped `:info` fields (`wrap: true`).
  """
  def modal_field_row_map(input_fields, inner_width) when is_list(input_fields) do
    val_w = max(12, inner_width - 22)

    Enum.map(input_fields, fn f ->
      rows =
        if Map.get(f, :type) == :info and Map.get(f, :wrap) == true do
          val = to_string(Map.get(f, :value) || "")
          length(wrap_value_chunks(val, val_w))
        else
          1
        end

      {f, rows}
    end)
  end

  @doc """
  Returns the total rendered input row count across all non-button fields for `modal_width`.
  """
  def modal_input_row_count(fields, modal_width) when is_list(fields) do
    inner_width = max(12, modal_width - 2)

    fields
    |> Enum.reject(&(&1.type == :button))
    |> modal_field_row_map(inner_width)
    |> Enum.reduce(0, fn {_f, count}, acc -> acc + count end)
  end

  defp wrap_value_chunks("", _width), do: [""]

  defp wrap_value_chunks(val, width) when is_binary(val) and width > 0 do
    graphemes = String.graphemes(val)

    if length(graphemes) <= width do
      [val]
    else
      graphemes
      |> Enum.chunk_every(width)
      |> Enum.map(&Enum.join/1)
    end
  end

  defp render_modal_field_lines(f, focused, inner_width) do
    focused? = f.key == focused
    prefix = if focused?, do: " ▸ ", else: "   "
    label = String.pad_trailing(to_string(f.label), 17)
    val = to_string(Map.get(f, :value) || "")
    type = Map.get(f, :type)

    hint_spans =
      case type do
        :select ->
          [Span.new(" ▾  enter/←/→", style: %Style{fg: :dark_gray})]

        :toggle ->
          [Span.new("  ←/→", style: %Style{fg: :dark_gray})]

        :password ->
          hint = if Map.get(f, :revealed?) == true, do: "  ctrl+r hide", else: "  ctrl+r show"
          [Span.new(hint, style: %Style{fg: :dark_gray})]

        _ ->
          []
      end

    hint_width = Enum.reduce(hint_spans, 0, fn s, acc -> acc + String.length(s.content) end)

    if focused? do
      value_spans = focused_field_value_spans(f, val, type, inner_width, hint_width)

      [
        Line.new(
          [
            Span.new(prefix <> label <> ": ", style: %Style{fg: :yellow, modifiers: [:bold]})
          ] ++ value_spans ++ hint_spans
        )
      ]
    else
      placeholder? =
        Map.get(f, :placeholder?) == true or
          (type != :info and String.starts_with?(val, "(") and String.ends_with?(val, ")"))

      custom_fg = Map.get(f, :style_fg)

      val_style =
        cond do
          is_atom(custom_fg) and custom_fg != nil ->
            %Style{fg: custom_fg, modifiers: [:bold]}

          placeholder? ->
            %Style{fg: :dark_gray}

          true ->
            %Style{fg: :white}
        end

      if type == :info and Map.get(f, :wrap) == true do
        val_w = max(12, inner_width - 22)
        [first | rest] = wrap_value_chunks(val, val_w)

        first_line =
          Line.new(
            [
              Span.new(prefix <> label <> ": ", style: %Style{fg: :cyan}),
              Span.new(first, style: val_style)
            ] ++ hint_spans
          )

        cont_lines =
          Enum.map(rest, fn chunk ->
            Line.new([
              Span.new(String.duplicate(" ", 22)),
              Span.new(chunk, style: val_style)
            ])
          end)

        [first_line | cont_lines]
      else
        [
          Line.new(
            [
              Span.new(prefix <> label <> ": ", style: %Style{fg: :cyan}),
              Span.new(val, style: val_style)
            ] ++ hint_spans
          )
        ]
      end
    end
  end

  defp focused_field_value_spans(f, val, type, inner_width, hint_width) do
    cursor_pos = Map.get(f, :cursor_pos)

    if is_integer(cursor_pos) and type in [:text, :password] do
      cursor_style = %Style{fg: :white, bg: :blue, modifiers: [:bold, :underlined]}
      base_style = %Style{fg: :black, bg: :yellow, modifiers: [:bold]}
      scroll_ind_style = %Style{fg: :dark_gray, bg: :yellow, modifiers: [:bold]}

      if Map.get(f, :placeholder?) == true do
        [
          Span.new(" ", style: cursor_style),
          Span.new(val, style: %Style{fg: :dark_gray})
        ]
      else
        graphemes = String.graphemes(val)
        len = length(graphemes)
        pos = max(0, min(cursor_pos, len))
        avail_w = max(12, inner_width - 22 - hint_width)

        {start_idx, end_idx} = horizontal_window(len, pos, avail_w)
        left_clipped? = start_idx > 0
        right_clipped? = end_idx < len

        {before_str, cursor_ch, after_str} =
          if pos == len do
            vis_before =
              graphemes |> Enum.slice(start_idx, max(0, len - start_idx)) |> Enum.join()

            {vis_before, " ", ""}
          else
            vis_before =
              graphemes |> Enum.slice(start_idx, max(0, pos - start_idx)) |> Enum.join()

            ch = Enum.at(graphemes, pos) || " "
            vis_after = graphemes |> Enum.slice(pos + 1, max(0, end_idx - pos - 1)) |> Enum.join()
            {vis_before, ch, vis_after}
          end

        [
          if(left_clipped?, do: Span.new("‹", style: scroll_ind_style)),
          if(before_str != "", do: Span.new(before_str, style: base_style)),
          Span.new(cursor_ch, style: cursor_style),
          if(after_str != "", do: Span.new(after_str, style: base_style)),
          if(right_clipped?, do: Span.new("›", style: scroll_ind_style))
        ]
        |> Enum.reject(&is_nil/1)
      end
    else
      [Span.new(val, style: %Style{fg: :black, bg: :yellow, modifiers: [:bold]})]
    end
  end

  defp horizontal_window(len, pos, avail_w) do
    needed = max(len, pos + 1)

    if needed <= avail_w do
      {0, len}
    else
      # Reserve up to 2 cols for ‹ / › markers while keeping cursor visible
      content_w = max(4, avail_w - 2)
      start_idx = max(0, min(pos - div(content_w, 2), max(0, needed - content_w)))
      end_idx = min(len, start_idx + content_w)
      {start_idx, end_idx}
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

  defp modal_status_width(modal_w), do: Modal.status_width(modal_w)

  defp wrapped_status_lines(msg, max_w), do: Modal.wrapped_status_lines(msg, max_w)
end
