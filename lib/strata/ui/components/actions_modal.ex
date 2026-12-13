defmodule Strata.UI.Components.ActionsModal do
  @moduledoc """
  Unified Table Actions popup (`[?] Actions`) exposing extended Table View
  commands so the bottom status/menu bar stays minimal and clean.
  """

  alias Strata.UI.Components.DataGrid
  alias Strata.UI.KeyRegistry

  @behaviour Strata.UI.Modal

  defstruct items: [], selected_index: 0

  @type action_item :: %{id: atom(), label: String.t(), shortcut: String.t()}
  @type t :: %__MODULE__{
          items: [action_item()],
          selected_index: non_neg_integer()
        }

  @doc """
  Builds the contextual action list for the given `DataGrid`, source view, and focus pane.
  """
  @spec new(DataGrid.t(), atom(), keyword()) :: t()
  def new(%DataGrid{} = grid \\ DataGrid.new(), data_source \\ :table_view, opts \\ []) do
    focus = Keyword.get(opts, :focus, :datagrid)
    inspector_open? = Keyword.get(opts, :inspector_open, false)
    has_jump_back? = Keyword.get(opts, :has_jump_back, false)
    update_info = Keyword.get(opts, :update_info)
    update_item = update_action_item(update_info)

    items =
      case focus do
        :sidebar ->
          sidebar_items() ++ [update_item] ++ navigation_items(data_source, focus)

        :graph ->
          graph_items() ++ [update_item] ++ navigation_items(data_source, focus)

        :ai_panel ->
          ai_panel_items() ++ [update_item] ++ navigation_items(data_source, focus)

        :editor ->
          editor_result_items =
            if grid.columns != [] do
              datagrid_items(grid, data_source, inspector_open?, has_jump_back?)
              |> Enum.map(fn item ->
                if String.starts_with?(item.shortcut, ["ctrl+", "alt+"]),
                  do: item,
                  else: %{item | shortcut: "actions"}
              end)
            else
              []
            end

          editor_items() ++
            [update_item] ++ navigation_items(data_source, focus) ++ editor_result_items

        _ ->
          datagrid_items(grid, data_source, inspector_open?, has_jump_back?) ++
            [
              %{id: :ai_settings, label: "AI Assistant Settings", shortcut: "actions"},
              update_item
            ] ++
            navigation_items(data_source, focus)
      end
      |> Enum.uniq_by(& &1.id)

    %__MODULE__{items: items, selected_index: 0}
  end

  defp update_action_item(%{status: :update_available, latest_version: ver})
       when is_binary(ver) do
    %{id: :check_updates, label: "Check for Updates (🆕 v#{ver})", shortcut: "actions"}
  end

  defp update_action_item(_info) do
    %{
      id: :check_updates,
      label: "Check for Updates (v#{Strata.CLI.version()})",
      shortcut: "actions"
    }
  end

  defp sidebar_items do
    [
      %{
        id: :sidebar_add_conn,
        label: "Add Database Connection",
        shortcut: KeyRegistry.shortcut_label(:sidebar_add_conn)
      },
      %{
        id: :sidebar_edit_conn,
        label: "Edit Selected Connection",
        shortcut: KeyRegistry.shortcut_label(:sidebar_edit_conn)
      },
      %{
        id: :sidebar_conn_info,
        label: "Connection Info & Copy",
        shortcut: KeyRegistry.shortcut_label(:sidebar_conn_info)
      },
      %{
        id: :sidebar_copy_uri,
        label: "Copy Connection URI",
        shortcut: KeyRegistry.shortcut_label(:sidebar_copy_uri)
      },
      %{
        id: :sidebar_duplicate_conn,
        label: "Duplicate Selected Connection",
        shortcut: KeyRegistry.shortcut_label(:sidebar_duplicate_conn)
      },
      %{
        id: :sidebar_delete_conn,
        label: "Delete Selected Connection",
        shortcut: KeyRegistry.shortcut_label(:sidebar_delete_conn)
      },
      %{
        id: :sidebar_refresh,
        label: "Connect / Refresh Schema",
        shortcut: KeyRegistry.shortcut_label(:sidebar_refresh)
      },
      %{
        id: :sidebar_disconnect,
        label: "Disconnect Selected Connection",
        shortcut: KeyRegistry.shortcut_label(:sidebar_disconnect)
      },
      %{
        id: :sidebar_filter,
        label: "Filter Sidebar Tree",
        shortcut: KeyRegistry.shortcut_label(:sidebar_filter)
      },
      %{
        id: :sidebar_expand_all,
        label: "Expand All Nodes",
        shortcut: KeyRegistry.shortcut_label(:sidebar_expand_all)
      },
      %{
        id: :sidebar_collapse_all,
        label: "Collapse All Nodes",
        shortcut: KeyRegistry.shortcut_label(:sidebar_collapse_all)
      },
      %{id: :ai_settings, label: "AI Assistant Settings", shortcut: "actions"}
    ]
  end

  defp graph_items do
    [
      %{
        id: :graph_open_table,
        label: "Open Selected Table in Data View",
        shortcut: KeyRegistry.shortcut_label(:graph_open_table)
      },
      %{
        id: :graph_toggle_edges,
        label: "Toggle Focused / All FK Edges",
        shortcut: KeyRegistry.shortcut_label(:graph_toggle_edges)
      },
      %{
        id: :graph_filter,
        label: "Filter Schema Graph Tables",
        shortcut: KeyRegistry.shortcut_label(:graph_filter)
      },
      %{
        id: :graph_refresh,
        label: "Refresh Schema Graph",
        shortcut: KeyRegistry.shortcut_label(:graph_refresh)
      },
      %{id: :ai_settings, label: "AI Assistant Settings", shortcut: "actions"}
    ]
  end

  defp ai_panel_items do
    [
      %{
        id: :ai_reset,
        label: "Reset AI Conversation",
        shortcut: KeyRegistry.shortcut_label(:ai_reset)
      },
      %{
        id: :ai_sql_assistant,
        label: "Close AI SQL Assistant",
        shortcut: KeyRegistry.shortcut_label(:ai_sql_assistant)
      },
      %{id: :ai_settings, label: "AI Assistant Settings", shortcut: "actions"}
    ]
  end

  defp editor_items do
    [
      %{id: :run_query, label: "Run SQL Query", shortcut: KeyRegistry.shortcut_label(:run_query)},
      %{
        id: :explain_query,
        label: "Explain SQL Query (EXPLAIN ANALYZE)",
        shortcut: KeyRegistry.shortcut_label(:explain_query)
      },
      %{id: :fanout_query, label: "Fan-out SQL Across All Connections", shortcut: "actions"},
      %{
        id: :toggle_watch,
        label: "Toggle Watch Mode (Live Diff Refresh)",
        shortcut: "actions"
      },
      %{
        id: :save_current_query,
        label: "Save Current SQL Bookmark",
        shortcut: KeyRegistry.shortcut_label(:save_current_query)
      },
      %{id: :redo_edit, label: "Redo SQL Edit", shortcut: KeyRegistry.shortcut_label(:redo_edit)},
      %{
        id: :ai_sql_assistant,
        label: "AI SQL Assistant",
        shortcut: KeyRegistry.shortcut_label(:ai_sql_assistant)
      },
      %{
        id: :trigger_autocomplete,
        label: "Trigger SQL Autocomplete",
        shortcut: KeyRegistry.shortcut_label(:trigger_autocomplete)
      },
      %{
        id: :clear_editor,
        label: "Clear SQL Editor",
        shortcut: KeyRegistry.shortcut_label(:clear_editor)
      },
      %{
        id: :focus_grid,
        label: "Focus Result Grid",
        shortcut: KeyRegistry.shortcut_label(:focus_grid)
      },
      %{id: :ai_settings, label: "AI Assistant Settings", shortcut: "actions"}
    ]
  end

  defp datagrid_items(grid, data_source, inspector_open?, has_jump_back?) do
    dirty = DataGrid.dirty_count(grid)
    in_data? = grid.view_mode == :data
    items = []

    items =
      if dirty > 0 do
        items ++
          [
            %{
              id: :commit_changes,
              label: "Commit #{dirty} Staged Change(s)",
              shortcut: KeyRegistry.shortcut_label(:commit_changes)
            },
            %{
              id: :revert_changes,
              label: "Revert All Staged Changes",
              shortcut: KeyRegistry.shortcut_label(:revert_changes)
            }
          ]
      else
        items
      end

    items =
      if in_data? and grid.columns != [] do
        select_label =
          if grid.mode == :selecting,
            do: "Exit Select Mode (Browse)",
            else: "Enter Select Mode (Cells)"

        items ++
          [
            %{
              id: :edit_cell,
              label: "Edit Selected Cell",
              shortcut: KeyRegistry.shortcut_label(:edit_cell)
            },
            %{
              id: :insert_row,
              label: "Insert Blank Row",
              shortcut: KeyRegistry.shortcut_label(:insert_row)
            },
            %{
              id: :delete_row,
              label: "Delete / Unmark Selected Row",
              shortcut: KeyRegistry.shortcut_label(:delete_row)
            },
            %{
              id: :toggle_select_mode,
              label: select_label,
              shortcut: KeyRegistry.shortcut_label(:toggle_select_mode)
            }
          ]
      else
        items
      end

    items =
      items ++
        [
          %{
            id: :sort_col,
            label: "Sort Active Column (ASC / DESC)",
            shortcut: KeyRegistry.shortcut_label(:sort_col)
          }
        ]

    items =
      if grid.sort_by != nil do
        items ++
          [
            %{
              id: :clear_sort,
              label: "Clear Active Sort",
              shortcut: KeyRegistry.shortcut_label(:clear_sort)
            }
          ]
      else
        items
      end

    items =
      if data_source == :table_view do
        target_label =
          if grid.view_mode == :data,
            do: "Switch to Table Structure View",
            else: "Switch to Table Data View"

        items ++
          [
            %{
              id: :toggle_structure,
              label: target_label,
              shortcut: KeyRegistry.shortcut_label(:toggle_structure)
            },
            %{
              id: :open_in_sql,
              label: "Open Table Query in SQL Editor",
              shortcut: KeyRegistry.shortcut_label(:open_in_sql)
            }
          ]
      else
        items
      end

    inspector_items =
      if inspector_open? do
        [
          %{
            id: :toggle_inspector,
            label: "Toggle Right Inspector Drawer",
            shortcut: KeyRegistry.shortcut_label(:toggle_inspector)
          },
          %{
            id: :cycle_inspector_format,
            label: "Cycle Inspector Format (Auto/Text/Raw)",
            shortcut: KeyRegistry.shortcut_label(:cycle_inspector_format)
          }
        ]
      else
        [
          %{
            id: :toggle_inspector,
            label: "Toggle Right Inspector Drawer",
            shortcut: KeyRegistry.shortcut_label(:toggle_inspector)
          }
        ]
      end

    fk_items =
      if data_source == :table_view and in_data? do
        {_r, c} = grid.selected_cell
        sel_col = Enum.at(grid.columns, c)
        fk = sel_col && Map.get(Map.get(grid, :foreign_keys) || %{}, sel_col)

        jump =
          if fk do
            [
              %{
                id: :jump_foreign_key,
                label: "Jump to FK Target (#{fk.table}.#{fk.column})",
                shortcut: KeyRegistry.shortcut_label(:jump_foreign_key)
              }
            ]
          else
            []
          end

        back =
          if has_jump_back? do
            [
              %{
                id: :jump_back_fk,
                label: "Return from FK Jump",
                shortcut: KeyRegistry.shortcut_label(:jump_back_fk)
              }
            ]
          else
            []
          end

        jump ++ back
      else
        []
      end

    items ++
      fk_items ++
      [
        %{
          id: :filter_table,
          label: "Filter & Sort Bar",
          shortcut: KeyRegistry.shortcut_label(:filter_table)
        },
        %{
          id: :filter_by_cell,
          label: "Filter by Selected Cell Value",
          shortcut: KeyRegistry.shortcut_label(:filter_by_cell)
        },
        %{
          id: :clear_filter,
          label: "Clear Active Filter",
          shortcut: KeyRegistry.shortcut_label(:clear_filter)
        }
      ] ++
      inspector_items ++
      [
        %{
          id: :export_data,
          label: "Export Data (CSV / JSON / SQL)",
          shortcut: KeyRegistry.shortcut_label(:export_data)
        },
        %{
          id: :toggle_watch,
          label: "Toggle Watch Mode (Live Diff Refresh)",
          shortcut: KeyRegistry.shortcut_label(:toggle_watch)
        },
        %{
          id: :copy_cell,
          label: "Copy Selected Cell",
          shortcut: KeyRegistry.shortcut_label(:copy_cell)
        },
        %{
          id: :copy_row,
          label: "Copy Entire Row (TSV)",
          shortcut: KeyRegistry.shortcut_label(:copy_row)
        },
        %{
          id: :refresh,
          label: "Refresh Table / Query",
          shortcut: KeyRegistry.shortcut_label(:refresh)
        }
      ]
  end

  defp navigation_items(data_source, focus) do
    text_input_focus? = focus in [:editor, :ai_panel]

    view_items =
      cond do
        focus == :graph or data_source == :graph_view ->
          [
            %{
              id: :switch_table_view,
              label: "Switch to Table Data View",
              shortcut: KeyRegistry.shortcut_label(:switch_table_view)
            },
            %{
              id: :switch_query_view,
              label: "Switch to SQL Query View",
              shortcut: KeyRegistry.shortcut_label(:switch_query_view)
            }
          ]

        data_source == :table_view ->
          [
            %{
              id: :switch_query_view,
              label: "Switch to SQL Query View",
              shortcut:
                if(text_input_focus?,
                  do: "actions",
                  else: KeyRegistry.shortcut_label(:switch_query_view)
                )
            },
            %{
              id: :open_schema_graph,
              label: "Open Schema Graph / ERD View",
              shortcut:
                if(text_input_focus?,
                  do: "actions",
                  else: KeyRegistry.shortcut_label(:open_schema_graph)
                )
            }
          ]

        true ->
          [
            %{
              id: :switch_table_view,
              label: "Switch to Table Data View",
              shortcut:
                if(text_input_focus?,
                  do: "actions",
                  else: KeyRegistry.shortcut_label(:switch_table_view)
                )
            },
            %{
              id: :open_schema_graph,
              label: "Open Schema Graph / ERD View",
              shortcut:
                if(text_input_focus?,
                  do: "actions",
                  else: KeyRegistry.shortcut_label(:open_schema_graph)
                )
            }
          ]
      end

    view_items ++
      [
        %{
          id: :query_history,
          label: "Query History & Saved Queries",
          shortcut: KeyRegistry.shortcut_label(:query_history)
        },
        %{
          id: :new_sql_tab,
          label: "New SQL Query Tab",
          shortcut: KeyRegistry.shortcut_label(:new_sql_tab)
        },
        %{
          id: :close_tab,
          label: "Close Current Tab",
          shortcut: KeyRegistry.shortcut_label(:close_tab)
        },
        %{
          id: :next_tab,
          label: "Switch Next Tab",
          shortcut: KeyRegistry.shortcut_label(:next_tab)
        }
      ]
  end

  @doc """
  Handles key navigation and selection inside the Actions popup.
  Returns `{:execute, action_id, modal}`, `{:cancel, modal}`, or `modal`.
  """
  @spec handle_key(t(), term()) :: t() | {:execute, atom(), t()} | {:cancel, t()}
  def handle_key(%__MODULE__{items: items} = modal, key) do
    max_idx = max(0, length(items) - 1)

    case key do
      k when k in [:esc, "?", "q"] ->
        {:cancel, modal}

      k when k in [:up, "k"] ->
        next = if modal.selected_index <= 0, do: max_idx, else: modal.selected_index - 1
        %{modal | selected_index: next}

      k when k in [:down, "j"] ->
        next = if modal.selected_index >= max_idx, do: 0, else: modal.selected_index + 1
        %{modal | selected_index: next}

      :home ->
        %{modal | selected_index: 0}

      :end ->
        %{modal | selected_index: max_idx}

      k when k in [:enter, :space, " "] ->
        case Enum.at(items, modal.selected_index) do
          %{id: id} -> {:execute, id, modal}
          nil -> {:cancel, modal}
        end

      _ ->
        modal
    end
  end

  @impl Strata.UI.Modal
  def modal_dims(%__MODULE__{items: items}, _window_size) do
    {64, max(10, min(22, length(items) + 4))}
  end

  @impl Strata.UI.Modal
  def list_spec(%__MODULE__{items: items, selected_index: sel_idx}) do
    %{
      title: " ⚡ Actions Menu (↑/↓ · enter run · esc close) ",
      items: items,
      labels:
        Enum.map(items, fn item ->
          "#{String.pad_trailing(item.label, 42)} [#{item.shortcut}]"
        end),
      selected_index: sel_idx
    }
  end
end
