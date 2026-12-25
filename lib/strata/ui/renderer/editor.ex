defmodule Strata.UI.Renderer.Editor do
  @moduledoc """
  Rendering and hit-box geometry helpers for the SQL Editor pane,
  including syntax highlighting, diagnostics, cursor rendering, and autocomplete popup.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias Strata.UI.Components.{Sidebar, SQLEditor}
  alias Strata.UI.Renderer.Layout

  @doc """
  Renders the SQL Editor pane along with wrapped line metadata for text selection.
  """
  def render_with_meta(app, area) do
    if area.height > 0 do
      fg = if app.focus == :editor, do: :yellow, else: :cyan
      body_rect = Layout.to_rect(area)
      editor_focused? = app.focus == :editor and not Map.get(app, :selection_capture?, false)
      active_tab = Enum.find(app.tabs, &(&1.id == app.active_tab_id))
      ed_ver = get_in(app, [:versions, :editor]) || 0
      tab_ed_ver = (active_tab && Map.get(active_tab, :editor_version, 0)) || 0

      cache_key =
        {ed_ver, tab_ed_ver, active_tab && active_tab.id, active_tab && active_tab.content,
         active_tab && active_tab.cursor, active_tab && Map.get(active_tab, :scroll_offset),
         active_tab && Map.get(active_tab, :diagnostics, []),
         active_tab && Map.get(active_tab, :completion), editor_focused?, area.width, area.height}

      {editor_chunk, styled_lines, visible_lines, total_v_lines, viewport_h, max_top, scroll_top,
       diagnostics} =
        Strata.UI.Cache.fetch_latest(:strata_editor_lines_cache, cache_key, fn ->
          chunk = SQLEditor.render(app, area)
          tab_ref = Map.get(chunk, :active_tab)
          vp_h = max(1, area.height - 2)
          tot_v = length(chunk.lines)
          m_top = max(0, tot_v - vp_h)
          s_top = SQLEditor.effective_scroll_top(tab_ref, area)

          vis_lines =
            chunk.lines
            |> Enum.drop(s_top)
            |> Enum.take(vp_h)

          diags = Map.get(chunk, :diagnostics, [])
          diags_by_row = Enum.group_by(diags, & &1.line)

          s_lines =
            Enum.map(vis_lines, fn line_info ->
              row_diags = Map.get(diags_by_row, line_info.logical_row, [])
              build_highlighted_sql_line(line_info, editor_focused?, row_diags)
            end)

          {chunk, s_lines, vis_lines, tot_v, vp_h, m_top, s_top, diags}
        end)

      editor_title = build_editor_title(app, diagnostics)
      {cur_r, cur_c} = (active_tab && active_tab.cursor) || {0, 0}

      editor_bottom_label =
        if total_v_lines > viewport_h do
          " Ln #{cur_r + 1}:#{cur_c + 1} · #{scroll_top + 1}/#{total_v_lines} "
        else
          " Ln #{cur_r + 1}:#{cur_c + 1} "
        end

      editor_titles =
        cond do
          area.height >= 3 and area.width >= 44 ->
            [
              %ExRatatui.Widgets.Block.Title{
                content: editor_bottom_label,
                position: :bottom,
                alignment: :left,
                style: %Style{fg: :dark_gray}
              }
            ]

          area.height >= 3 and area.width >= 34 ->
            [
              %ExRatatui.Widgets.Block.Title{
                content: " Ln #{cur_r + 1}:#{cur_c + 1} ",
                position: :bottom,
                alignment: :left,
                style: %Style{fg: :dark_gray}
              }
            ]

          true ->
            []
        end

      paragraph_widget = %ExRatatui.Widgets.Paragraph{
        text: styled_lines,
        block: %ExRatatui.Widgets.Block{
          title: editor_title,
          titles: editor_titles,
          borders: [:all],
          border_type: :rounded,
          border_style: %Style{fg: fg}
        }
      }

      completion_items = render_completion_popup(app, area, editor_chunk)

      v_scrollbar =
        render_editor_scrollbar(total_v_lines, viewport_h, max_top, scroll_top, fg, body_rect)

      bottom_btn_widgets = render_bottom_buttons(app, area)
      regions = Layout.wrapped_region_for_rect(area, visible_lines, editor_chunk.gutter_width)

      {[{paragraph_widget, body_rect}] ++ v_scrollbar ++ bottom_btn_widgets ++ completion_items,
       regions}
    else
      widget = %ExRatatui.Widgets.Paragraph{text: ""}
      {{widget, Layout.to_rect(area)}, []}
    end
  end

  defp build_editor_title(app, diagnostics) do
    base_editor_title =
      case Sidebar.resolve_selection_context(app) do
        {%{name: conn_name} = prof, schema} when is_binary(conn_name) and conn_name != "" ->
          raw_db = to_string(Map.get(prof, :database) || "") |> String.trim()

          db_name =
            cond do
              raw_db in ["", ":memory:"] -> ""
              Map.get(prof, :driver) == :sqlite -> Path.basename(raw_db)
              true -> raw_db
            end

          db_part =
            if db_name != "" and String.downcase(db_name) != String.downcase(conn_name) and
                 db_name != schema,
               do: " · #{db_name}",
               else: ""

          schema_part = if is_binary(schema) and schema != "", do: " · #{schema}", else: ""
          " SQL EDITOR [#{conn_name}#{db_part}#{schema_part}] "

        _ ->
          " SQL EDITOR "
      end

    case diagnostics do
      [first | _] ->
        badge = if first.severity == :error, do: "✖", else: "⚠"
        raw_msg = to_string(first.message)

        msg =
          if String.length(raw_msg) > 38,
            do: String.slice(raw_msg, 0, 35) <> "...",
            else: raw_msg

        "#{String.trim_trailing(base_editor_title)} · #{badge} L#{first.line + 1}: #{msg} "

      [] ->
        base_editor_title
    end
  end

  defp render_completion_popup(app, area, editor_chunk) do
    comp = Map.get(editor_chunk, :completion, %{})

    case completion_rect(app, area) do
      %{} = comp_rect ->
        suggs = Map.get(comp, :suggestions, [])
        sel_idx = Map.get(comp, :selected_index) || 0
        popup_rect = Layout.to_rect(comp_rect)
        items = Enum.map(suggs, &format_completion_item/1)
        clear_w = %ExRatatui.Widgets.Clear{}

        list_w = %ExRatatui.Widgets.List{
          items: items,
          selected: sel_idx,
          highlight_symbol: "> ",
          highlight_style: %Style{fg: :black, bg: :yellow, modifiers: [:bold]},
          block: %ExRatatui.Widgets.Block{
            title: " SUGGESTIONS ",
            borders: [:all],
            border_type: :rounded,
            border_style: %Style{fg: :yellow}
          }
        }

        [{clear_w, popup_rect}, {list_w, popup_rect}]

      nil ->
        []
    end
  end

  defp render_editor_scrollbar(total_v_lines, viewport_h, max_top, scroll_top, fg, body_rect) do
    if total_v_lines > viewport_h do
      [
        {%ExRatatui.Widgets.Scrollbar{
           orientation: :vertical_right,
           content_length: max(1, max_top),
           position: scroll_top,
           thumb_symbol: "┃",
           track_symbol: "│",
           begin_symbol: "▲",
           end_symbol: "▼",
           thumb_style: %Style{fg: fg, modifiers: [:bold]},
           track_style: %Style{fg: :dark_gray}
         }, body_rect}
      ]
    else
      []
    end
  end

  defp render_bottom_buttons(app, area) do
    %{run_rect: run_rect, ai_rect: ai_rect} = bottom_buttons(app, area)

    []
    |> then(fn acc ->
      case run_rect do
        %{} = r ->
          acc ++
            [
              {%ExRatatui.Widgets.Paragraph{
                 text: run_button_label(),
                 style: %Style{fg: :green, bg: :black, modifiers: [:bold]}
               }, Layout.to_rect(r)}
            ]

        nil ->
          acc
      end
    end)
    |> then(fn acc ->
      case ai_rect do
        %{} = r ->
          ai_style =
            if get_in(app, [:ai, :panel_open]) == true do
              %Style{fg: :black, bg: :magenta, modifiers: [:bold]}
            else
              %Style{fg: :magenta, bg: :black, modifiers: [:bold]}
            end

          acc ++
            [
              {%ExRatatui.Widgets.Paragraph{
                 text: ai_button_label(area),
                 style: ai_style
               }, Layout.to_rect(r)}
            ]

        nil ->
          acc
      end
    end)
  end

  @doc """
  Computes clickable `[Run]` and `[AI]` button rects along the bottom border of the SQL Editor.
  """
  @spec bottom_buttons(map(), Layout.rect()) :: %{
          run_rect: Layout.rect() | nil,
          ai_rect: Layout.rect() | nil
        }
  def bottom_buttons(app, %{x: x, y: y, width: w, height: h} = area)
      when h >= 3 and w >= 10 do
    if Map.get(app, :active_view, :query_view) == :query_view do
      ai_label = ai_button_label(area)
      ai_w = String.length(ai_label)
      ai_x = max(x + 1, x + w - ai_w - 2)

      ai_rect = %{
        x: ai_x,
        y: y + h - 1,
        width: min(ai_w, max(1, w - 2)),
        height: 1
      }

      run_label = run_button_label()
      run_w = String.length(run_label)
      run_x = ai_rect.x - run_w - 1

      run_rect =
        if run_x >= x + 1 do
          %{x: run_x, y: y + h - 1, width: run_w, height: 1}
        else
          nil
        end

      %{run_rect: run_rect, ai_rect: ai_rect}
    else
      %{run_rect: nil, ai_rect: nil}
    end
  end

  def bottom_buttons(_app, _area), do: %{run_rect: nil, ai_rect: nil}

  @doc """
  Computes the clickable `[Run]` button rect along the bottom border of the SQL Editor.
  """
  @spec run_button_rect(map(), Layout.rect()) :: Layout.rect() | nil
  def run_button_rect(app, area), do: bottom_buttons(app, area).run_rect

  @doc """
  Computes the clickable `[AI]` button rect along the bottom border of the SQL Editor.
  """
  @spec ai_button_rect(map(), Layout.rect()) :: Layout.rect() | nil
  def ai_button_rect(app, area), do: bottom_buttons(app, area).ai_rect

  defp run_button_label, do: " [Run] "
  defp ai_button_label(_area), do: " [AI] "

  @doc """
  Computes the floating SQL Editor autocomplete popup rect when active, or `nil` when hidden.
  """
  @spec completion_rect(map(), Layout.rect()) :: Layout.rect() | nil
  def completion_rect(app, %{height: h} = area) when h > 0 do
    active_tab = Enum.find(Map.get(app, :tabs, []), &(&1.id == Map.get(app, :active_tab_id)))
    comp = Map.get(active_tab || %{}, :completion, %{})
    suggs = Map.get(comp, :suggestions, [])

    if comp != %{} and Map.get(comp, :active?, false) and suggs != [] do
      content = Map.get(active_tab, :content, "")
      cursor = Map.get(active_tab, :cursor, {0, 0})

      %{code_width: cw, gutter_width: gw} = SQLEditor.editor_metrics(content, area)
      %{cursor_v_pos: {v_row, v_col}} = SQLEditor.visual_layout(content, cursor, cw)
      scroll_top = SQLEditor.effective_scroll_top(active_tab, area)

      max_item_w =
        suggs
        |> Enum.map(&String.length(format_completion_item(&1)))
        |> Enum.max(fn -> 20 end)

      popup_width = min(48, max(24, min(max_item_w + 5, max(20, area.width - 2))))
      popup_height = min(8, length(suggs) + 2)

      px = min(area.x + area.width - popup_width, area.x + v_col + gw)
      py = min(area.y + area.height - popup_height, area.y + max(0, v_row - scroll_top) + 1)

      %{
        x: max(area.x, px),
        y: max(area.y, py),
        width: popup_width,
        height: popup_height
      }
    else
      nil
    end
  end

  def completion_rect(_app, _area), do: nil

  defp format_completion_item(sug) do
    icon =
      case sug.type do
        :keyword -> "K"
        :table -> "⊞"
        :column -> "•"
        _ -> "·"
      end

    detail = Map.get(sug, :detail)

    if is_binary(detail) and detail != "" and detail not in ["keyword", "table"] do
      " #{icon} #{sug.label}  [#{detail}]"
    else
      " #{icon} #{sug.label}"
    end
  end

  defp build_highlighted_sql_line(line_info, editor_focused?, row_diags) do
    prefix_style =
      cond do
        Enum.any?(row_diags, &(&1.severity == :error)) -> %Style{fg: :red, modifiers: [:bold]}
        row_diags != [] -> %Style{fg: :yellow, modifiers: [:bold]}
        true -> %Style{fg: :dark_gray}
      end

    prefix_span = Span.new(line_info.prefix, style: prefix_style)
    diag_tokens = row_diags |> Enum.map(&Map.get(&1, :token)) |> Enum.reject(&is_nil/1)

    token_spans =
      case Map.get(line_info, :tokens, []) do
        [] ->
          [Span.new(line_info.text)]

        tokens ->
          Enum.map(tokens, fn %{type: type, text: text} ->
            base_style =
              case type do
                :keyword -> %Style{fg: :cyan, modifiers: [:bold]}
                :string -> %Style{fg: :green}
                :number -> %Style{fg: :magenta}
                :comment -> %Style{fg: :dark_gray}
                :operator -> %Style{fg: :yellow}
                _ -> %Style{}
              end

            style =
              if diag_tokens != [] and Enum.any?(diag_tokens, &(&1 == text)) do
                %{
                  base_style
                  | fg: :red,
                    modifiers: Enum.uniq([:underlined | base_style.modifiers])
                }
              else
                base_style
              end

            Span.new(text, style: style)
          end)
      end

    spans_with_cursor =
      if editor_focused? and Map.get(line_info, :has_cursor?, false) do
        cursor_col = Map.get(line_info, :cursor_col) || 0
        apply_cursor_to_spans(token_spans, cursor_col)
      else
        token_spans
      end

    Line.new([prefix_span | spans_with_cursor])
  end

  defp apply_cursor_to_spans(spans, cursor_col) do
    cursor_style = %Style{fg: :black, bg: :yellow, modifiers: [:bold]}
    total_len = Enum.reduce(spans, 0, fn s, acc -> acc + String.length(s.content) end)

    if cursor_col >= total_len do
      spans ++ [Span.new("█", style: %Style{fg: :yellow})]
    else
      {acc_spans, _pos} =
        Enum.reduce(spans, {[], 0}, fn span, {acc, pos} ->
          len = String.length(span.content)
          span_end = pos + len

          if cursor_col >= pos and cursor_col < span_end do
            local_idx = cursor_col - pos
            before = String.slice(span.content, 0, local_idx)
            char = String.slice(span.content, local_idx, 1)
            after_str = String.slice(span.content, (local_idx + 1)..-1//1)

            parts =
              [
                if(before != "", do: Span.new(before, style: span.style)),
                Span.new(char, style: cursor_style),
                if(after_str != "", do: Span.new(after_str, style: span.style))
              ]
              |> Enum.reject(&is_nil/1)

            {acc ++ parts, span_end}
          else
            {acc ++ [span], span_end}
          end
        end)

      acc_spans
    end
  end
end
