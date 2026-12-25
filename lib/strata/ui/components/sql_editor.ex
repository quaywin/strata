defmodule Strata.UI.Components.SQLEditor do
  @moduledoc """
  Multi-tab SQL Query Editor component with cursor navigation, text editing,
  and SQL syntax highlighting.

  Pure document operations (tokenizer, cursor movement, visual wrapping, scroll
  bounds) live in `Strata.UI.Components.SQLEditor.Document` and are delegated
  from this module so callers keep a single entry point.
  """

  alias Strata.UI.Components.SQLCompleter
  alias Strata.UI.Components.SQLEditor.Document
  alias Strata.UI.Components.SQLLinter

  @type cursor :: Document.cursor()
  @type token :: Document.token()

  defdelegate tokenize(sql), to: Document
  defdelegate insert_text(content, cursor, text), to: Document
  defdelegate backspace(content, cursor), to: Document
  defdelegate delete_char(content, cursor), to: Document
  defdelegate kill_to_line_end(content, cursor), to: Document
  defdelegate move_cursor(content, cursor, direction), to: Document
  defdelegate move_cursor_visual(content, cursor, direction, code_width), to: Document
  defdelegate gutter_digits(line_count), to: Document
  defdelegate editor_metrics(content, editor_area), to: Document
  defdelegate visual_layout(content, cursor \\ {0, 0}, code_width \\ nil), to: Document
  defdelegate scroll_bounds(active_tab, editor_area), to: Document
  defdelegate effective_scroll_top(active_tab, editor_area), to: Document
  defdelegate max_scroll_offset(active_tab, editor_area), to: Document

  @doc """
  Adjusts `tab.scroll_offset` on the active SQL tab by `delta` visual lines, clamped cleanly.
  """
  @spec scroll_viewport(map(), map(), integer()) :: map()
  def scroll_viewport(app, editor_area, delta) when is_integer(delta) do
    active_tab = Enum.find(Map.get(app, :tabs, []), &(&1.id == Map.get(app, :active_tab_id)))

    if active_tab do
      {current, max_top} = scroll_bounds(active_tab, editor_area)
      next_offset = max(0, min(max_top, current + delta))
      update_active_tab(app, Map.put(active_tab, :scroll_offset, next_offset))
    else
      app
    end
  end

  defp ensure_cursor_visible(app, tab, editor_area) do
    case Map.get(tab, :scroll_offset) do
      curr
      when is_integer(curr) and is_map(editor_area) and editor_area.height > 0 and
             editor_area.width > 0 ->
        content = Map.get(tab, :content, "") || ""
        cursor = Map.get(tab, :cursor, {0, 0}) || {0, 0}
        %{code_width: cw, viewport_h: vh} = editor_metrics(content, editor_area)
        v_layout = visual_layout(content, cursor, cw)
        total_v = length(v_layout.visual_lines)
        max_top = max(0, total_v - vh)
        {v_row, _} = v_layout.cursor_v_pos

        next_offset =
          cond do
            v_row < curr -> v_row
            v_row >= curr + vh -> v_row - vh + 1
            true -> curr
          end
          |> max(0)
          |> min(max_top)

        update_active_tab(app, Map.put(tab, :scroll_offset, next_offset))

      _ ->
        update_active_tab(app, tab)
    end
  end

  @doc """
  Handles keypress events for active SQL editor tab.
  """
  def handle_key(app, key) do
    active_tab = Enum.find(app.tabs, &(&1.id == app.active_tab_id))

    if active_tab do
      comp =
        Map.get(active_tab, :completion, %{
          active?: false,
          suggestions: [],
          selected_index: 0,
          prefix: ""
        })

      editor_area =
        if is_tuple(Map.get(app, :window_size)) do
          Strata.UI.Renderer.layout(
            app.window_size,
            Map.get(app, :active_view, :query_view)
          ).editor
        else
          nil
        end

      cond do
        key == {:ctrl, "space"} ->
          {prefix, _start_c} = SQLCompleter.extract_prefix(active_tab.content, active_tab.cursor)
          table_cols = Strata.DataStore.cached_columns(Map.get(active_tab, :profile_id))

          suggs =
            SQLCompleter.suggestions(prefix,
              sidebar_nodes: app.sidebar.nodes,
              table_columns: table_cols,
              sql: active_tab.content,
              cursor: active_tab.cursor,
              allow_empty_prefix: true
            )

          new_comp =
            if suggs != [] do
              %{active?: true, suggestions: suggs, selected_index: 0, prefix: prefix}
            else
              %{active?: false, suggestions: [], selected_index: 0, prefix: ""}
            end

          update_active_tab_completion(app, active_tab, new_comp)

        comp.active? and key == :down ->
          cnt = max(1, length(comp.suggestions))
          new_idx = rem(comp.selected_index + 1, cnt)
          update_active_tab_completion(app, active_tab, %{comp | selected_index: new_idx})

        comp.active? and key == :up ->
          cnt = max(1, length(comp.suggestions))
          new_idx = rem(comp.selected_index - 1 + cnt, cnt)
          update_active_tab_completion(app, active_tab, %{comp | selected_index: new_idx})

        comp.active? and key in [:enter, :tab] ->
          sug = Enum.at(comp.suggestions, comp.selected_index)

          if sug do
            {new_content, new_cursor} =
              SQLCompleter.apply_completion(
                active_tab.content,
                active_tab.cursor,
                sug,
                comp.prefix
              )

            table_cols = Strata.DataStore.cached_columns(Map.get(active_tab, :profile_id))
            terminal? = Map.get(app, :terminal, false) == true

            diags =
              if terminal? do
                Map.get(active_tab, :diagnostics, [])
              else
                SQLLinter.check(new_content,
                  sidebar_nodes: app.sidebar.nodes,
                  table_columns: table_cols
                )
              end

            new_comp = %{active?: false, suggestions: [], selected_index: 0, prefix: ""}

            updated_tab =
              %{active_tab | content: new_content, cursor: new_cursor}
              |> push_undo(active_tab.content, active_tab.cursor, new_content)
              |> Map.put(:completion, new_comp)
              |> Map.put(:diagnostics, diags)

            next_app = ensure_cursor_visible(app, updated_tab, editor_area)
            if terminal?, do: schedule_debounced_lint(next_app, active_tab.id)
            next_app
          else
            update_active_tab_completion(app, active_tab, %{comp | active?: false})
          end

        comp.active? and key == :esc ->
          update_active_tab_completion(app, active_tab, %{comp | active?: false})

        key == {:ctrl, "z"} ->
          undo_active_tab(app, active_tab, editor_area)

        key == {:alt, "z"} ->
          redo_active_tab(app, active_tab, editor_area)

        true ->
          cur_content = Map.get(active_tab, :content, "") || ""
          cur_cursor = Map.get(active_tab, :cursor, {0, 0}) || {0, 0}

          {new_content, new_cursor} =
            case key do
              char when is_binary(char) ->
                insert_text(cur_content, cur_cursor, char)

              {:char, char} ->
                insert_text(cur_content, cur_cursor, char)

              {:paste, text} ->
                insert_text(cur_content, cur_cursor, text)

              {:ctrl, "k"} ->
                kill_to_line_end(cur_content, cur_cursor)

              k when k in [{:alt, "k"}, {:ctrl, "u"}] ->
                {"", {0, 0}}

              :tab ->
                insert_text(cur_content, cur_cursor, "  ")

              :enter ->
                insert_text(cur_content, cur_cursor, "\n")

              :backspace ->
                backspace(cur_content, cur_cursor)

              :delete ->
                delete_char(cur_content, cur_cursor)

              nav when nav in [:left, :right, :up, :down, :home, :end, :page_up, :page_down] ->
                new_cursor =
                  if nav in [:up, :down, :page_up, :page_down] and
                       is_map(editor_area) and editor_area.height > 0 and editor_area.width > 0 do
                    %{code_width: cw} = editor_metrics(cur_content, editor_area)
                    move_cursor_visual(cur_content, cur_cursor, nav, cw)
                  else
                    move_cursor(cur_content, cur_cursor, nav)
                  end

                {cur_content, new_cursor}

              _other ->
                {cur_content, cur_cursor}
            end

          editing_key? =
            is_binary(key) or match?({:char, _}, key) or match?({:paste, _}, key) or
              key in [:backspace, :delete]

          table_cols = cached_columns_for_tab(active_tab)

          new_comp =
            if editing_key? do
              {prefix, _start_c} = SQLCompleter.extract_prefix(new_content, new_cursor)
              {stmt_sql, before_cur} = SQLCompleter.statement_at_cursor(new_content, new_cursor)
              clause = SQLCompleter.suggest_type(before_cur, prefix)

              trigger_char =
                case key do
                  c when is_binary(c) -> c
                  {:char, c} -> c
                  _ -> nil
                end

              allow_empty? =
                trigger_char == "." or
                  (trigger_char == " " and clause in [:table, :column] and
                     clause_keyword_before_space?(before_cur))

              suggs =
                SQLCompleter.suggestions(prefix,
                  sidebar_nodes: app.sidebar.nodes,
                  table_columns: table_cols,
                  sql: new_content,
                  cursor: new_cursor,
                  stmt_sql: stmt_sql,
                  before_cursor: before_cur,
                  allow_empty_prefix: allow_empty?
                )

              exact_only? =
                case suggs do
                  [only] when prefix != "" ->
                    String.downcase(only.insert_text) == String.downcase(prefix)

                  _ ->
                    false
                end

              if suggs != [] and (String.length(prefix) >= 1 or allow_empty?) and not exact_only? do
                %{active?: true, suggestions: suggs, selected_index: 0, prefix: prefix}
              else
                %{active?: false, suggestions: [], selected_index: 0, prefix: ""}
              end
            else
              %{active?: false, suggestions: [], selected_index: 0, prefix: ""}
            end

          terminal? = Map.get(app, :terminal, false) == true

          diags =
            if editing_key? and not terminal? do
              SQLLinter.check(new_content,
                sidebar_nodes: app.sidebar.nodes,
                table_columns: table_cols
              )
            else
              Map.get(active_tab, :diagnostics, [])
            end

          updated_tab =
            active_tab
            |> Map.merge(%{
              content: new_content,
              cursor: new_cursor,
              completion: new_comp,
              diagnostics: diags
            })
            |> push_undo(cur_content, cur_cursor, new_content)

          next_app = ensure_cursor_visible(app, updated_tab, editor_area)

          if editing_key? and terminal? do
            schedule_debounced_lint(next_app, active_tab.id)
          end

          next_app
      end
    else
      app
    end
  end

  defp schedule_debounced_lint(app, tab_id) do
    ed_ver =
      case Enum.find(app.tabs, &(&1.id == tab_id)) do
        %{editor_version: ev} -> ev
        _ -> 0
      end

    Process.send_after(self(), {:debounced_sql_lint, tab_id, ed_ver}, 120)
  end

  @max_undo_entries 50

  @doc """
  Pushes `{prev_content, prev_cursor}` onto `tab.undo_stack` when content changes.
  """
  @spec push_undo(map(), String.t(), cursor(), String.t()) :: map()
  def push_undo(tab, prev_content, _prev_cursor, prev_content), do: tab

  def push_undo(tab, prev_content, prev_cursor, _new_content) do
    stack = Map.get(tab, :undo_stack, [])
    next_stack = [{prev_content, prev_cursor} | stack] |> Enum.take(@max_undo_entries)

    tab
    |> Map.put(:undo_stack, next_stack)
    |> Map.put(:redo_stack, [])
  end

  defp undo_active_tab(app, active_tab, editor_area) do
    case Map.get(active_tab, :undo_stack, []) do
      [{prev_content, prev_cursor} | rest_stack] ->
        cur_content = Map.get(active_tab, :content, "") || ""
        cur_cursor = Map.get(active_tab, :cursor, {0, 0}) || {0, 0}

        next_redo =
          [{cur_content, cur_cursor} | Map.get(active_tab, :redo_stack, [])]
          |> Enum.take(@max_undo_entries)

        diags = lint_sql_for_tab(app, active_tab, prev_content)

        updated_tab =
          Map.merge(active_tab, %{
            content: prev_content,
            cursor: prev_cursor,
            undo_stack: rest_stack,
            redo_stack: next_redo,
            completion: %{active?: false, suggestions: [], selected_index: 0, prefix: ""},
            diagnostics: diags
          })

        app
        |> ensure_cursor_visible(updated_tab, editor_area)
        |> Map.put(:status_message, "↩️ Undid SQL change")

      [] ->
        Map.put(app, :status_message, "Nothing to undo in SQL editor")
    end
  end

  defp redo_active_tab(app, active_tab, editor_area) do
    case Map.get(active_tab, :redo_stack, []) do
      [{next_content, next_cursor} | rest_redo] ->
        cur_content = Map.get(active_tab, :content, "") || ""
        cur_cursor = Map.get(active_tab, :cursor, {0, 0}) || {0, 0}

        next_undo =
          [{cur_content, cur_cursor} | Map.get(active_tab, :undo_stack, [])]
          |> Enum.take(@max_undo_entries)

        diags = lint_sql_for_tab(app, active_tab, next_content)

        updated_tab =
          Map.merge(active_tab, %{
            content: next_content,
            cursor: next_cursor,
            undo_stack: next_undo,
            redo_stack: rest_redo,
            completion: %{active?: false, suggestions: [], selected_index: 0, prefix: ""},
            diagnostics: diags
          })

        app
        |> ensure_cursor_visible(updated_tab, editor_area)
        |> Map.put(:status_message, "↪️ Redid SQL change")

      [] ->
        Map.put(app, :status_message, "Nothing to redo in SQL editor")
    end
  end

  defp cached_columns_for_tab(tab) do
    profile_id = Map.get(tab, :profile_id)
    ver = Strata.DataStore.columns_version(profile_id)

    Strata.UI.Cache.fetch_latest(:sql_cached_columns, {profile_id, ver}, fn ->
      Strata.DataStore.cached_columns(profile_id)
    end)
  end

  defp lint_sql_for_tab(app, tab, sql) do
    table_cols = cached_columns_for_tab(tab)

    SQLLinter.check(sql,
      sidebar_nodes: app.sidebar.nodes,
      table_columns: table_cols
    )
  end

  defp clause_keyword_before_space?(before_cur) do
    trimmed = String.trim_trailing(before_cur)

    Regex.match?(
      ~r/\b(?:FROM|JOIN|UPDATE|INTO|WHERE|ON|AND|OR|SET|HAVING|GROUP\s+BY|ORDER\s+BY)\s*$/i,
      trimmed
    )
  end

  defp update_active_tab(app, updated_tab) do
    bumped_tab =
      case updated_tab do
        %{editor_version: ev} when is_integer(ev) -> %{updated_tab | editor_version: ev + 1}
        other -> other
      end

    updated_tabs =
      Enum.map(app.tabs, fn t ->
        if t.id == bumped_tab.id, do: bumped_tab, else: t
      end)

    %{app | tabs: updated_tabs}
    |> Strata.UI.StateHelpers.bump_version(:editor)
  end

  defp update_active_tab_completion(app, active_tab, new_comp) do
    updated_tab = Map.put(active_tab, :completion, new_comp)
    update_active_tab(app, updated_tab)
  end

  @doc """
  Returns list of formatted tab titles for ExRatatui.Widgets.Tabs.
  """
  @spec tab_titles(map()) :: [String.t()]
  def tab_titles(app) do
    Enum.map(Enum.with_index(app.tabs), fn {t, idx} ->
      "#{idx + 1}: #{t.name}"
    end)
  end

  @doc """
  Returns 0-based index of active tab.
  """
  @spec active_tab_index(map()) :: non_neg_integer()
  def active_tab_index(app) do
    Enum.find_index(app.tabs, &(&1.id == app.active_tab_id)) || 0
  end

  @doc """
  Renders editor pane state for given area.
  """
  def render(app, area) do
    active_tab = Enum.find(app.tabs, &(&1.id == app.active_tab_id))
    content = if active_tab, do: active_tab.content, else: ""
    cursor = if active_tab, do: active_tab.cursor, else: {0, 0}
    active_idx = active_tab_index(app)
    titles = tab_titles(app)

    comp =
      Map.get(active_tab || %{}, :completion, %{
        active?: false,
        suggestions: [],
        selected_index: 0,
        prefix: ""
      })

    %{code_width: code_width} = editor_metrics(content, area)
    v_layout = visual_layout(content, cursor, code_width)

    %{
      title: "SQL EDITOR",
      area: area,
      active_tab: active_tab,
      active_index: active_idx,
      tab_titles: titles,
      lines: v_layout.visual_lines,
      cursor: cursor,
      cursor_v_pos: v_layout.cursor_v_pos,
      gutter_width: v_layout.gutter_width,
      code_width: code_width,
      completion: comp,
      diagnostics: Map.get(active_tab || %{}, :diagnostics, [])
    }
  end
end
