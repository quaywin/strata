defmodule Strata.Core.SchemaService do
  @moduledoc """
  Headless schema inspection service shared across TUI, AI context builder, and MCP tools.
  Uses ETS caching in `Strata.DataStore` and `Strata.SchemaInspector`.
  """

  alias Strata.{ConnectionProfile, DataStore, SchemaInspector}

  @doc "Lists tables and views for a connection profile using cached columns or live DB inspection."
  @spec list_tables(ConnectionProfile.t(), keyword()) ::
          {:ok, [%{schema: String.t() | nil, table: String.t(), type: atom()}]} | {:error, term()}
  def list_tables(%ConnectionProfile{} = profile, _opts \\ []) do
    tree = SchemaInspector.fetch_tree_nodes(profile, expanded?: true)

    case extract_tables_from_tree(tree) do
      {:error, reason} -> {:error, reason}
      items -> {:ok, items}
    end
  end

  @doc "Returns column definitions and primary keys for `table_name` (serving from ETS cache when available)."
  @spec describe_table(ConnectionProfile.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def describe_table(%ConnectionProfile{} = profile, table_name, opts \\ [])
      when is_binary(table_name) do
    schema = Keyword.get(opts, :schema)
    refresh? = Keyword.get(opts, :refresh, false)

    case if refresh?, do: :miss, else: DataStore.get_schema_cache(profile.id, schema, table_name) do
      {:ok, info} ->
        {:ok, info}

      :miss ->
        case SchemaInspector.fetch_table_schema(profile, table_name, schema: schema) do
          {:ok, info} = ok ->
            DataStore.put_schema_cache(profile.id, schema, table_name, info)
            ok

          err ->
            err
        end
    end
  end

  @doc "Returns tables, columns, and FK edges for `profile`, using ETS cache when available."
  @spec get_schema_graph(ConnectionProfile.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_schema_graph(%ConnectionProfile{} = profile, opts \\ []) do
    refresh? = Keyword.get(opts, :refresh, false)

    case if refresh?, do: :miss, else: DataStore.get_schema_graph_cache(profile.id, opts) do
      {:ok, graph} ->
        {:ok, graph}

      :miss ->
        case SchemaInspector.fetch_schema_graph(profile, opts) do
          {:ok, graph} = ok ->
            DataStore.put_schema_graph_cache(profile.id, graph, opts)
            ok

          err ->
            err
        end
    end
  end

  defp extract_tables_from_tree(%{children: [%{label: "(Offline" <> _ = lbl}]}) do
    {:error, lbl}
  end

  defp extract_tables_from_tree(%{children: children}) when is_list(children) do
    Enum.flat_map(children, fn node ->
      case node.type do
        :schema ->
          Enum.flat_map(Map.get(node, :children, []), fn child ->
            if child.type in [:table, :view] do
              [%{schema: Map.get(child, :schema), table: child.label, type: child.type}]
            else
              []
            end
          end)

        t when t in [:table, :view] ->
          [%{schema: Map.get(node, :schema), table: node.label, type: t}]

        _ ->
          []
      end
    end)
  end

  defp extract_tables_from_tree(_), do: []
end
