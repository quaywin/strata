defmodule Strata.UI.Handlers.AI do
  @moduledoc """
  Handlers for the Right AI Chat Panel, session history, prompt submission, and SQL turn application.
  """

  alias Strata.UI.Components.{AIChatPanel, AISettingsModal}
  alias Strata.UI.Handlers.Tabs
  alias Strata.UI.{Renderer, StateHelpers}
  alias Strata.UI.State.AIState

  @doc "Opens the AI Assistant Settings modal."
  def open_ai_settings_modal(app) do
    StateHelpers.push_modal(app, AISettingsModal.new())
  end

  @doc "Opens, focuses, or toggles the Right AI Chat Panel for the active SQL tab."
  def open_ai_sql_prompt(%{ai: %AIState{} = ai} = app) do
    cond do
      StateHelpers.active_tab_kind(app) != :query ->
        app
        |> Tabs.open_tab()
        |> then(&%{&1 | ai: %{&1.ai | panel_open: true, panel_focus: :input}, focus: :ai_panel})
        |> StateHelpers.sync_ai_panel_scroll_to_bottom()

      not ai.panel_open ->
        app
        |> StateHelpers.persist_active_tab()
        |> then(&%{&1 | ai: %{&1.ai | panel_open: true, panel_focus: :input}, focus: :ai_panel})
        |> StateHelpers.sync_ai_panel_scroll_to_bottom()
        |> StateHelpers.save_workspace_async()

      app.focus != :ai_panel ->
        %{app | ai: %{ai | panel_focus: :input}, focus: :ai_panel}

      true ->
        %{app | ai: %{ai | panel_open: false}, focus: :editor}
        |> StateHelpers.save_workspace_async()
    end
  end

  @doc "Submits the current `ai.input_text` inside the Right AI Chat Panel."
  def submit_ai_chat_input(%{ai: %AIState{} = ai} = app, opts \\ []) do
    display_prompt = String.trim(to_string(ai.input_text || ""))

    if display_prompt == "" do
      %{app | status_message: "⚠️ Enter a question or instruction for AI first"}
    else
      expanded_prompt = AIChatPanel.expand_pastes(display_prompt, ai.pastes || %{})

      cleared = %{
        app
        | ai: %{ai | input_text: "", input_cursor: 0, pastes: %{}, paste_seq: 0}
      }

      start_ai_sql_task(
        cleared,
        display_prompt,
        Keyword.put(opts, :expanded_prompt, expanded_prompt)
      )
    end
  end

  @doc "Applies the SQL generated in turn `msg_idx` back into the active SQL Editor tab."
  def apply_ai_history_turn(app, msg_idx) when is_integer(msg_idx) do
    app = StateHelpers.persist_active_tab(app)
    tab = StateHelpers.active_tab(app)
    messages = (tab && Map.get(tab, :ai_messages, [])) || []

    case Enum.at(messages, msg_idx) do
      %{status: :done, sql: sql, id: msg_id} = msg when is_binary(sql) and sql != "" ->
        app =
          StateHelpers.update_tab_by_id(app, tab.id, fn t ->
            %{
              t
              | content: sql,
                cursor: {0, 0},
                scroll_offset: 0,
                diagnostics: [],
                ai_applied_msg_id: msg_id,
                last_query_error: nil
            }
          end)

        app =
          case Enum.find(app.tabs, &(&1.id == tab.id)) do
            nil -> app
            updated_tab -> StateHelpers.hydrate_tab(app, updated_tab)
          end

        StateHelpers.save_workspace_async(app)

        warn =
          if Map.get(msg, :is_read_only, true),
            do: "✨ Applied AI turn ##{msg_idx + 1} to SQL Editor",
            else: "⚠️ Applied WRITE/DDL turn ##{msg_idx + 1} — review before running!"

        %{app | ai: %{app.ai | selected_msg_idx: msg_idx}, status_message: warn}

      %{status: :running} ->
        %{app | status_message: "⏳ AI turn ##{msg_idx + 1} is still running..."}

      _ ->
        %{app | status_message: "⚠️ Selected AI turn has no SQL to apply"}
    end
  end

  @doc "Clears the active tab's AI session ID and chat history."
  def reset_ai_tab_conversation(app) do
    app = cancel_ai_request(app)

    app =
      if app.active_tab_id do
        StateHelpers.update_tab_by_id(app, app.active_tab_id, fn t ->
          Map.merge(t, %{
            ai_session_id: nil,
            ai_session_provider: nil,
            ai_messages: [],
            ai_applied_msg_id: nil
          })
        end)
      else
        app
      end

    StateHelpers.save_workspace_async(app)

    %{
      app
      | ai: %{app.ai | selected_msg_idx: nil, history_scroll: 0, panel_focus: :input},
        status_message: "↺ Reset AI conversation for active tab"
    }
  end

  @doc "Returns the tab's AI session ID only if it matches `current_provider`."
  def matching_tab_session_id(nil, _current_provider), do: nil

  def matching_tab_session_id(tab, current_provider) do
    stored_provider = normalize_optional_provider(Map.get(tab, :ai_session_provider))

    if stored_provider == current_provider do
      Map.get(tab, :ai_session_id)
    else
      nil
    end
  end

  @doc "Handles `:ai_task_finished` message delivery."
  def handle_ai_task_finished(state, req_id, tab_id, msg_id, res) do
    case state.ai.request do
      %{id: ^req_id} = req ->
        req_provider = Map.get(req, :provider)
        state = %{state | ai: %{state.ai | request: nil}} |> StateHelpers.cancel_throbber_timer()
        {:noreply, apply_ai_task_result(state, tab_id, msg_id, res, req_provider)}

      _ ->
        {:noreply, state, render?: false}
    end
  end

  @doc "Handles keyboard events when focus is on `:ai_panel`."
  def handle_ai_panel_key(%{ai: %AIState{} = ai} = app, :esc) do
    cond do
      ai.request != nil -> cancel_ai_request(app)
      ai.panel_focus == :history -> %{app | ai: %{ai | panel_focus: :input}}
      true -> %{app | focus: :editor}
    end
  end

  def handle_ai_panel_key(%{ai: %AIState{panel_focus: :history} = ai} = app, key) do
    tab = StateHelpers.active_tab(app)
    messages = (tab && Map.get(tab, :ai_messages, [])) || []

    if messages == [] do
      %{app | ai: %{ai | panel_focus: :input}}
    else
      max_idx = length(messages) - 1
      curr_idx = max(0, min(max_idx, ai.selected_msg_idx || max_idx))

      case key do
        k when k in [:up, "k"] ->
          next_idx = max(0, curr_idx - 1)
          scroll_to_ai_turn(%{app | ai: %{ai | selected_msg_idx: next_idx}}, next_idx)

        k when k in [:down, "j"] ->
          if curr_idx >= max_idx do
            %{app | ai: %{ai | panel_focus: :input}}
          else
            next_idx = curr_idx + 1
            scroll_to_ai_turn(%{app | ai: %{ai | selected_msg_idx: next_idx}}, next_idx)
          end

        :home ->
          scroll_to_ai_turn(%{app | ai: %{ai | selected_msg_idx: 0}}, 0)

        :end ->
          scroll_to_ai_turn(%{app | ai: %{ai | selected_msg_idx: max_idx}}, max_idx)

        :page_up ->
          page_scroll_ai_history(app, -1)

        :page_down ->
          page_scroll_ai_history(app, 1)

        k when k in [:enter, :space, " "] ->
          apply_ai_history_turn(app, curr_idx)

        {:ctrl, "l"} ->
          reset_ai_tab_conversation(app)

        _ ->
          app
      end
    end
  end

  def handle_ai_panel_key(%{ai: %AIState{panel_focus: :input} = ai} = app, key) do
    case key do
      :enter ->
        if ai.request != nil, do: app, else: submit_ai_chat_input(app)

      k when k in [:shift_enter, :alt_enter, "\n", {:ctrl, "j"}] ->
        insert_ai_input_text(app, "\n")

      :up ->
        tab = StateHelpers.active_tab(app)
        messages = (tab && Map.get(tab, :ai_messages, [])) || []

        if messages != [] do
          last_idx = length(messages) - 1

          scroll_to_ai_turn(
            %{app | ai: %{ai | panel_focus: :history, selected_msg_idx: last_idx}},
            last_idx
          )
        else
          app
        end

      :left ->
        pos = clamp_ai_cursor(ai.input_cursor, ai.input_text)
        new_pos = AIChatPanel.move_cursor_left(ai.input_text || "", pos, ai.pastes || %{})
        %{app | ai: %{ai | input_cursor: new_pos}}

      :right ->
        pos = clamp_ai_cursor(ai.input_cursor, ai.input_text)
        new_pos = AIChatPanel.move_cursor_right(ai.input_text || "", pos, ai.pastes || %{})
        %{app | ai: %{ai | input_cursor: new_pos}}

      :home ->
        %{app | ai: %{ai | input_cursor: 0}}

      :end ->
        %{app | ai: %{ai | input_cursor: String.length(ai.input_text || "")}}

      :page_up ->
        page_scroll_ai_history(app, -1)

      :page_down ->
        page_scroll_ai_history(app, 1)

      {:ctrl, "u"} ->
        %{app | ai: %{ai | input_text: "", input_cursor: 0, pastes: %{}, paste_seq: 0}}

      {:ctrl, "k"} ->
        val = ai.input_text || ""
        pos = clamp_ai_cursor(ai.input_cursor, val)
        before = String.slice(val, 0, pos)
        after_cursor = String.slice(val, pos, String.length(val))

        rest =
          case String.split(after_cursor, "\n", parts: 2) do
            ["", next_lines] -> next_lines
            [_line, next_lines] -> "\n" <> next_lines
            [_line] -> ""
          end

        %{app | ai: %{ai | input_text: before <> rest, input_cursor: pos}}

      {:ctrl, "f"} ->
        trigger_ai_fix_error(app)

      {:ctrl, "l"} ->
        reset_ai_tab_conversation(app)

      :backspace ->
        val = ai.input_text || ""
        pos = clamp_ai_cursor(ai.input_cursor, val)

        {new_val, new_pos, new_pastes} =
          AIChatPanel.delete_before_cursor(val, pos, ai.pastes || %{})

        %{app | ai: %{ai | input_text: new_val, input_cursor: new_pos, pastes: new_pastes}}

      :delete ->
        val = ai.input_text || ""
        pos = clamp_ai_cursor(ai.input_cursor, val)

        {new_val, new_pos, new_pastes} =
          AIChatPanel.delete_at_cursor(val, pos, ai.pastes || %{})

        %{app | ai: %{ai | input_text: new_val, input_cursor: new_pos, pastes: new_pastes}}

      ch when is_binary(ch) ->
        if String.printable?(ch), do: insert_ai_input_text(app, ch), else: app

      _ ->
        app
    end
  end

  @doc "Inserts text into the AI chat input at the current cursor position."
  def insert_ai_input_text(%{ai: %AIState{} = ai} = app, text) when is_binary(text) do
    val = ai.input_text || ""
    pos = clamp_ai_cursor(ai.input_cursor, val)
    prefix = String.normalize(String.slice(val, 0, pos) <> text, :nfc)
    suffix = String.slice(val, pos..-1//1)
    new_val = String.normalize(prefix <> suffix, :nfc)
    %{app | ai: %{ai | input_text: new_val, input_cursor: String.length(prefix)}}
  end

  @doc "Handles mouse clicks inside the AI chat panel."
  def handle_ai_panel_click(%{ai: %AIState{} = ai} = app, x, y, ai_area) do
    %{history_area: hist_area, input_area: inp_area} =
      AIChatPanel.areas(ai_area, input_text: ai.input_text)

    tab = StateHelpers.active_tab(app)

    cond do
      inp_area != nil and StateHelpers.inside_area?(x, y, inp_area) ->
        %{app | focus: :ai_panel, ai: %{ai | panel_focus: :input}}

      StateHelpers.inside_area?(x, y, hist_area) ->
        data = AIChatPanel.history_data(app, tab, hist_area)
        rel_y = y - hist_area.y - 1

        if rel_y >= 0 and rel_y < data.viewport_h do
          clicked_line = data.scroll_top + rel_y

          case Enum.find(data.turn_ranges, fn {_idx, s, e} ->
                 clicked_line >= s and clicked_line <= e
               end) do
            {msg_idx, _s, _e} ->
              %{app | focus: :ai_panel, ai: %{ai | panel_focus: :history}}
              |> apply_ai_history_turn(msg_idx)

            nil ->
              %{app | focus: :ai_panel, ai: %{ai | panel_focus: :history}}
          end
        else
          %{app | focus: :ai_panel, ai: %{ai | panel_focus: :history}}
        end

      true ->
        %{app | focus: :ai_panel}
    end
  end

  @doc "Scrolls the AI chat history by `delta` lines."
  def scroll_ai_history(%{ai: %AIState{} = ai} = app, ai_area, delta) do
    %{history_area: hist_area} = AIChatPanel.areas(ai_area, input_text: ai.input_text)
    tab = StateHelpers.active_tab(app)
    data = AIChatPanel.history_data(app, tab, hist_area)
    new_scroll = max(0, min(data.scroll_top + delta, data.max_scroll))
    %{app | ai: %{ai | history_scroll: new_scroll}}
  end

  defp start_ai_sql_task(app, display_prompt, opts \\ []) do
    settings = Strata.AISettingsStore.get()
    context = Strata.AI.ContextBuilder.build(app, settings)
    tab = StateHelpers.active_tab(app)
    tab_id = tab && tab.id
    current_provider = Strata.AISettings.normalize_provider(settings.provider)
    session_id = matching_tab_session_id(tab, current_provider)
    msg_id = "ai_" <> Integer.to_string(System.unique_integer([:positive]))
    ai_prompt = Keyword.get(opts, :expanded_prompt, display_prompt)

    pending_msg = %{
      id: msg_id,
      prompt: display_prompt,
      sql: nil,
      is_read_only: true,
      explanation: nil,
      error: nil,
      status: :running
    }

    app =
      if tab_id do
        StateHelpers.update_tab_by_id(app, tab_id, fn t ->
          msgs = Map.get(t, :ai_messages, []) ++ [pending_msg]
          %{t | ai_messages: msgs}
        end)
      else
        app
      end

    req_id = make_ref()
    caller = self()
    client_opts = Keyword.merge([session_id: session_id], Keyword.delete(opts, :expanded_prompt))

    {:ok, pid} =
      Strata.TaskRunner.start(fn ->
        res = Strata.AI.Client.generate_sql(settings, context, ai_prompt, client_opts)
        send(caller, {:ai_task_finished, req_id, :sql, tab_id, msg_id, res})
      end)

    provider_name = Strata.AISettings.cli_command(settings.provider)
    updated_tab = Enum.find(app.tabs, &(&1.id == tab_id))

    new_sel_idx =
      max(0, length((updated_tab && Map.get(updated_tab, :ai_messages, [])) || []) - 1)

    %{
      app
      | ai: %{
          app.ai
          | request: %{
              id: req_id,
              pid: pid,
              tab_id: tab_id,
              msg_id: msg_id,
              provider: current_provider
            },
            selected_msg_idx: new_sel_idx
        },
        status_message: "⏳ Asking #{provider_name} AI..."
    }
    |> StateHelpers.sync_ai_panel_scroll_to_bottom()
    |> StateHelpers.start_throbber_timer()
  end

  defp cancel_ai_request(%{ai: %{request: %{pid: pid, tab_id: tab_id, msg_id: msg_id}}} = app) do
    if is_pid(pid) and Process.alive?(pid) do
      Process.exit(pid, :kill)
    end

    app =
      if tab_id do
        StateHelpers.update_tab_by_id(app, tab_id, fn t ->
          msgs =
            Map.get(t, :ai_messages, [])
            |> Enum.map(fn m ->
              if Map.get(m, :id) == msg_id and Map.get(m, :status) == :running do
                %{m | status: :error, error: "Cancelled"}
              else
                m
              end
            end)

          %{t | ai_messages: msgs}
        end)
      else
        app
      end

    %{app | ai: %{app.ai | request: nil}, status_message: "Cancelled AI request"}
    |> StateHelpers.cancel_throbber_timer()
  end

  defp cancel_ai_request(app), do: app

  defp apply_ai_task_result(app, tab_id, msg_id, {:error, msg}, _req_provider) do
    err_text = Strata.Formatter.format_error(msg)

    app =
      if tab_id do
        StateHelpers.update_tab_by_id(app, tab_id, fn t ->
          msgs =
            Map.get(t, :ai_messages, [])
            |> Enum.map(fn m ->
              if Map.get(m, :id) == msg_id, do: %{m | status: :error, error: err_text}, else: m
            end)

          %{t | ai_messages: msgs}
        end)
      else
        app
      end

    StateHelpers.save_workspace_sync(app)

    %{app | status_message: "❌ AI error: #{err_text}"}
    |> StateHelpers.sync_ai_panel_scroll_to_bottom()
  end

  defp apply_ai_task_result(app, tab_id, msg_id, {:ok, res}, req_provider) do
    sql = to_string(res.sql || "")
    session_id = Map.get(res, :session_id)

    result_provider =
      normalize_optional_provider(Map.get(res, :provider)) ||
        normalize_optional_provider(req_provider) ||
        current_ai_provider()

    target_id =
      cond do
        is_binary(tab_id) and Enum.any?(app.tabs, &(&1.id == tab_id and &1.kind == :query)) ->
          tab_id

        StateHelpers.active_tab_kind(app) == :query ->
          app.active_tab_id

        true ->
          nil
      end

    app =
      if target_id do
        StateHelpers.update_tab_by_id(app, target_id, fn t ->
          msgs =
            Map.get(t, :ai_messages, [])
            |> Enum.map(fn m ->
              if Map.get(m, :id) == msg_id do
                %{
                  m
                  | status: :done,
                    sql: sql,
                    is_read_only: res.is_read_only,
                    explanation: res.explanation,
                    error: nil
                }
              else
                m
              end
            end)

          next_session_id =
            if normalize_optional_provider(Map.get(t, :ai_session_provider)) == result_provider do
              session_id || Map.get(t, :ai_session_id)
            else
              session_id
            end

          %{
            t
            | content: sql,
              cursor: {0, 0},
              scroll_offset: 0,
              diagnostics: [],
              ai_session_id: next_session_id,
              ai_session_provider: result_provider,
              ai_applied_msg_id: msg_id,
              ai_messages: msgs,
              last_query_error: nil
          }
        end)
      else
        opened = Tabs.open_tab(app, content: sql)

        if opened.active_tab_id do
          StateHelpers.update_tab_by_id(opened, opened.active_tab_id, fn t ->
            %{
              t
              | ai_session_id: session_id,
                ai_session_provider: result_provider,
                ai_applied_msg_id: msg_id
            }
          end)
        else
          opened
        end
      end

    app =
      case Enum.find(app.tabs, &(&1.id == (target_id || app.active_tab_id))) do
        nil -> app
        tab -> StateHelpers.hydrate_tab(app, tab)
      end

    StateHelpers.save_workspace_sync(app)

    status_msg =
      if res.is_read_only do
        "✨ AI SQL ready (#{res.explanation}) — ctrl+enter to run"
      else
        "⚠️ AI SQL ready (WRITE/DDL — review carefully!): #{res.explanation}"
      end

    %{app | status_message: status_msg}
    |> StateHelpers.sync_ai_panel_scroll_to_bottom()
  end

  defp normalize_optional_provider(p) when p in [:claude, :codex, :agy], do: p
  defp normalize_optional_provider("claude"), do: :claude
  defp normalize_optional_provider("codex"), do: :codex
  defp normalize_optional_provider("agy"), do: :agy
  defp normalize_optional_provider(_), do: nil

  defp current_ai_provider do
    try do
      Strata.AISettings.normalize_provider(Strata.AISettingsStore.get().provider)
    catch
      _, _ -> :claude
    end
  end

  defp clamp_ai_cursor(pos, str) do
    len = String.length(to_string(str || ""))
    max(0, min(pos || len, len))
  end

  defp trigger_ai_fix_error(app) do
    tab = StateHelpers.active_tab(app)
    err = tab && Map.get(tab, :last_query_error)

    if is_binary(err) and String.trim(err) != "" and app.ai.request == nil do
      prompt = "Fix the SQL error in the current query: #{String.slice(String.trim(err), 0, 220)}"
      start_ai_sql_task(app, prompt)
    else
      app
    end
  end

  defp page_scroll_ai_history(app, direction) do
    areas = Renderer.layout_for(app)

    case Map.get(areas, :ai_panel) do
      %{} = ai_area ->
        %{history_area: hist_area} = AIChatPanel.areas(ai_area, input_text: app.ai.input_text)
        step = max(1, div(max(1, hist_area.height - 2), 2))
        scroll_ai_history(app, ai_area, direction * step)

      nil ->
        app
    end
  end

  defp scroll_to_ai_turn(app, idx) do
    areas = Renderer.layout_for(app)

    case Map.get(areas, :ai_panel) do
      %{} = ai_area ->
        %{history_area: hist_area} = AIChatPanel.areas(ai_area, input_text: app.ai.input_text)
        tab = StateHelpers.active_tab(app)
        data = AIChatPanel.history_data(app, tab, hist_area)

        new_scroll =
          AIChatPanel.scroll_for_selected_turn(
            data.turn_ranges,
            idx,
            data.scroll_top,
            data.viewport_h
          )

        %{app | ai: %{app.ai | history_scroll: new_scroll}}

      nil ->
        app
    end
  end
end
