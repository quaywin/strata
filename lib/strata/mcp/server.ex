defmodule Strata.MCP.Server do
  @moduledoc """
  Pure-Elixir Model Context Protocol (MCP) stdio JSON-RPC 2.0 server (`strata mcp`).

  Works both headlessly against configured `Strata` database profiles (`SafeMode` enforced)
  and live-linked against a running `Strata` TUI instance over `Strata.LiveBridge` when available.
  Uses only Elixir standard IO + `Jason` so Burrito single-binary builds need zero extra deps.
  """

  alias Strata.Actions

  @protocol_version "2024-11-05"

  @doc """
  Runs the MCP JSON-RPC 2.0 stdio loop until EOF.
  Options:
    - `:input_device` - IO device to read JSON-RPC lines from (default `:stdio`)
    - `:output_device` - IO device to write JSON-RPC replies to (default `:stdio`)
  """
  @spec run(keyword()) :: :ok
  def run(opts \\ []) do
    input = Keyword.get(opts, :input_device, :stdio)
    output = Keyword.get(opts, :output_device, :stdio)
    loop(input, output, opts)
  end

  defp loop(input, output, opts) do
    case IO.read(input, :line) do
      :eof ->
        :ok

      {:error, _reason} ->
        :ok

      line when is_binary(line) ->
        trimmed = String.trim(line)

        if trimmed != "" do
          case handle_line(trimmed, opts) do
            {:reply, json_line} -> IO.puts(output, json_line)
            :noreply -> :ok
          end
        end

        loop(input, output, opts)
    end
  end

  @doc """
  Processes a single raw JSON-RPC 2.0 request line, returning `{:reply, encoded_json}` or `:noreply`
  (for JSON-RPC notifications without an `id`).
  """
  @spec handle_line(String.t(), keyword()) :: {:reply, String.t()} | :noreply
  def handle_line(line, opts \\ []) when is_binary(line) do
    case Jason.decode(line) do
      {:ok, %{} = request} ->
        case handle_message(request, opts) do
          {:reply, response} -> {:reply, Jason.encode!(response)}
          :noreply -> :noreply
        end

      {:ok, _non_object} ->
        {:reply, Jason.encode!(error_response(nil, -32600, "Invalid Request"))}

      {:error, _} ->
        {:reply, Jason.encode!(error_response(nil, -32700, "Parse error"))}
    end
  end

  @doc """
  Dispatches a decoded JSON-RPC 2.0 request map through Strata's `Actions` layer.
  """
  @spec handle_message(map(), keyword()) :: {:reply, map()} | :noreply
  def handle_message(req, opts \\ [])

  def handle_message(%{"method" => method} = req, opts) do
    id = Map.get(req, "id")
    params = Map.get(req, "params") || %{}

    cond do
      # Notifications (no id) require no JSON-RPC response
      is_nil(id) ->
        :noreply

      method == "initialize" ->
        {:reply,
         ok_response(id, %{
           "protocolVersion" => @protocol_version,
           "capabilities" => %{
             "tools" => %{"listChanged" => false}
           },
           "serverInfo" => %{
             "name" => "strata",
             "version" => Strata.CLI.version()
           }
         })}

      method == "ping" ->
        {:reply, ok_response(id, %{})}

      method == "tools/list" ->
        tools =
          Enum.map(Actions.tools(), fn tool ->
            %{
              "name" => tool.name,
              "description" => tool.description,
              "inputSchema" => tool.inputSchema
            }
          end)

        {:reply, ok_response(id, %{"tools" => tools})}

      method == "tools/call" ->
        name = to_string(Map.get(params, "name") || "")
        args = Map.get(params, "arguments") || %{}

        if is_map(args) do
          result = dispatch_tool_call(name, args, opts)
          {:reply, ok_response(id, result)}
        else
          {:reply, error_response(id, -32602, "Invalid tool arguments: expected object")}
        end

      true ->
        {:reply, error_response(id, -32601, "Method not found: #{method}")}
    end
  end

  def handle_message(%{"id" => id}, _opts) do
    {:reply, error_response(id, -32600, "Invalid Request")}
  end

  def handle_message(_other, _opts), do: :noreply

  defp dispatch_tool_call(name, args, opts) do
    case Actions.execute(name, args, opts) do
      {:ok, payload} ->
        %{
          "content" => [
            %{"type" => "text", "text" => Jason.encode!(payload, pretty: true)}
          ],
          "isError" => false
        }

      {:error, reason} ->
        msg = if is_binary(reason), do: reason, else: inspect(reason)

        %{
          "content" => [
            %{"type" => "text", "text" => msg}
          ],
          "isError" => true
        }
    end
  end

  defp ok_response(id, result) do
    %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  end

  defp error_response(id, code, message) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => code, "message" => message}
    }
  end
end
