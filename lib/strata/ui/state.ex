defmodule Strata.UI.State do
  @moduledoc """
  Typed state structs for workspace tabs, UI domain sub-states, and monotonic cache version keys.
  """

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

  defmodule Versions do
    @moduledoc "Monotonic integer version counters used for O(1) render cache keys."
    use Strata.UI.State.TabAccess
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
    use Strata.UI.State.TabAccess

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
    use Strata.UI.State.TabAccess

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
    use Strata.UI.State.TabAccess
    defstruct open: false, value_scroll: 0, summary_scroll: 0, format: :auto
  end

  defmodule SelectionState do
    @moduledoc "Structured domain view of drag-to-copy screen selection state."
    use Strata.UI.State.TabAccess
    defstruct drag_anchor: nil, text_selection: nil, screen: nil, bounds: nil
  end

  defmodule SidebarState do
    @moduledoc "Structured domain view of the Left Connection/Schema Sidebar state."
    use Strata.UI.State.TabAccess
    defstruct nodes: [], selected_id: nil, scroll_offset: 0, filter: "", filter_active: false
  end

  defmodule SchemaGraphState do
    @moduledoc "Structured domain view of the Schema Graph / ERD View state."
    use Strata.UI.State.TabAccess

    defstruct profile_id: nil,
              profile_name: nil,
              loading?: false,
              raw_graph: nil,
              selected_id: nil,
              scroll_x: 0,
              scroll_y: 0,
              filter: "",
              filter_active: false,
              edges_mode: :focused,
              return_view: :table_view,
              error: nil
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
      filter_bar: %Strata.UI.State.FilterBarState{},
      inspector: %Strata.UI.State.InspectorState{}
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
      inspector: %Strata.UI.State.InspectorState{}
    ]
  end
end
