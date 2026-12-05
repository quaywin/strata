defmodule Strata.UI.State do
  @moduledoc """
  Typed state structs for workspace tabs, UI domain sub-states, and monotonic cache version keys.
  """

  defmodule Versions do
    @moduledoc "Monotonic integer version counters used for O(1) render cache keys."
    defstruct grid: 0, editor: 0, filter: 0, sidebar: 0, inspector: 0

    @type t :: %__MODULE__{
            grid: non_neg_integer(),
            editor: non_neg_integer(),
            filter: non_neg_integer(),
            sidebar: non_neg_integer(),
            inspector: non_neg_integer()
          }
  end

  defmodule FilterBarState do
    @moduledoc "Structured domain view of the inline Filter & Sort Bar state."
    defstruct open: false,
              focused: false,
              transient: false,
              focus_part: :value,
              col: "* All",
              op: :contains,
              ref: nil,
              text: "",
              dropdown: nil,
              dropdown_idx: 0,
              dropdown_search: "",
              history: %{},
              history_idx: nil,
              history_draft: nil
  end

  defmodule AIState do
    @moduledoc "Structured domain view of the Right AI Chat Panel state."
    defstruct request: nil,
              panel_open: false,
              panel_focus: :input,
              input_text: "",
              input_cursor: 0,
              pastes: %{},
              paste_seq: 0,
              history_scroll: 0,
              selected_msg_idx: nil
  end

  defmodule InspectorState do
    @moduledoc "Structured domain view of the Right Inspector Drawer state."
    defstruct open: false, value_scroll: 0, summary_scroll: 0, format: :auto
  end

  defmodule SelectionState do
    @moduledoc "Structured domain view of drag-to-copy screen selection state."
    defstruct drag_anchor: nil, text_selection: nil, screen: nil, bounds: nil
  end

  defmodule TabAccess do
    @moduledoc false
    defmacro __using__(_opts) do
      quote do
        @behaviour Access
        @impl Access
        def fetch(struct, key), do: Map.fetch(struct, key)
        @impl Access
        def get_and_update(struct, key, fun), do: Map.get_and_update(struct, key, fun)
        @impl Access
        def pop(struct, key), do: {Map.get(struct, key), struct}
      end
    end
  end

  defmodule TableTab do
    @moduledoc "Typed state struct for a `:table` workspace tab."
    use Strata.UI.State.TabAccess

    defstruct [
      :id,
      :name,
      :table_name,
      :schema,
      :profile_id,
      :table_request_id,
      :datagrid_state,
      :structure_restore_grid,
      :active_filter,
      :watch_timer,
      :watch_listener_pid,
      kind: :table,
      watch_enabled?: false,
      watch_interval_ms: 2000,
      watch_limit: 100,
      watch_pending?: false,
      version: 0,
      filter_bar_open: false,
      filter_bar_focused: false,
      filter_bar_transient: false,
      filter_bar_focus_part: :value,
      filter_bar_col: "* All",
      filter_bar_op: :contains,
      filter_bar_text: "",
      filter_dropdown: nil,
      filter_dropdown_idx: 0,
      filter_dropdown_search: "",
      inspector_open: false,
      inspector_value_scroll: 0,
      inspector_summary_scroll: 0,
      inspector_format: :auto
    ]
  end

  defmodule QueryTab do
    @moduledoc "Typed state struct for a `:query` SQL workspace tab."
    use Strata.UI.State.TabAccess

    defstruct [
      :id,
      :name,
      :profile_id,
      :executed_sql,
      :query_request_id,
      :ai_session_id,
      :ai_session_provider,
      :ai_applied_msg_id,
      :last_query_error,
      :datagrid_state,
      :watch_timer,
      :watch_listener_pid,
      kind: :query,
      query_running?: false,
      watch_enabled?: false,
      watch_interval_ms: 2000,
      watch_limit: 100,
      watch_pending?: false,
      version: 0,
      editor_version: 0,
      content: "",
      cursor: {0, 0},
      scroll_offset: nil,
      undo_stack: [],
      redo_stack: [],
      diagnostics: [],
      ai_messages: [],
      completion: %{active?: false, suggestions: [], selected_index: 0, prefix: ""},
      inspector_open: false,
      inspector_value_scroll: 0,
      inspector_summary_scroll: 0,
      inspector_format: :auto
    ]
  end

  @doc "Projects an App state into grouped domain sub-structs for introspection and Core bridges."
  def to_domain_views(app) do
    %{
      filter_bar: %FilterBarState{
        open: Map.get(app, :filter_bar_open, false),
        focused: Map.get(app, :filter_bar_focused, false),
        transient: Map.get(app, :filter_bar_transient, false),
        focus_part: Map.get(app, :filter_bar_focus_part, :value),
        col: Map.get(app, :filter_bar_col, "* All"),
        op: Map.get(app, :filter_bar_op, :contains),
        ref: Map.get(app, :filter_bar_ref),
        text: Map.get(app, :filter_bar_text, ""),
        dropdown: Map.get(app, :filter_dropdown),
        dropdown_idx: Map.get(app, :filter_dropdown_idx, 0),
        dropdown_search: Map.get(app, :filter_dropdown_search, ""),
        history: Map.get(app, :filter_history, %{}),
        history_idx: Map.get(app, :filter_history_idx),
        history_draft: Map.get(app, :filter_history_draft)
      },
      ai: %AIState{
        request: Map.get(app, :ai_request),
        panel_open: Map.get(app, :ai_panel_open, false),
        panel_focus: Map.get(app, :ai_panel_focus, :input),
        input_text: Map.get(app, :ai_input_text, ""),
        input_cursor: Map.get(app, :ai_input_cursor, 0),
        pastes: Map.get(app, :ai_pastes, %{}),
        paste_seq: Map.get(app, :ai_paste_seq, 0),
        history_scroll: Map.get(app, :ai_history_scroll, 0),
        selected_msg_idx: Map.get(app, :ai_selected_msg_idx)
      },
      inspector: %InspectorState{
        open: Map.get(app, :inspector_open, false),
        value_scroll: Map.get(app, :inspector_value_scroll, 0),
        summary_scroll: Map.get(app, :inspector_summary_scroll, 0),
        format: Map.get(app, :inspector_format, :auto)
      },
      selection: %SelectionState{
        drag_anchor: Map.get(app, :drag_anchor),
        text_selection: Map.get(app, :text_selection),
        screen: Map.get(app, :selection_screen),
        bounds: Map.get(app, :selection_bounds)
      }
    }
  end
end
