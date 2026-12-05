defmodule Strata.CLITest do
  use ExUnit.Case, async: true

  test "parse_args recognizes version, help, update, empty, and invalid args" do
    assert Strata.CLI.parse_args([]) == :continue
    assert Strata.CLI.parse_args(["--version"]) == :version
    assert Strata.CLI.parse_args(["-v"]) == :version
    assert Strata.CLI.parse_args(["--help"]) == :help
    assert Strata.CLI.parse_args(["-h"]) == :help
    assert Strata.CLI.parse_args(["mcp"]) == {:mcp, []}
    assert Strata.CLI.parse_args(["update"]) == {:update, [check_only: false]}
    assert Strata.CLI.parse_args(["--update"]) == {:update, [check_only: false]}
    assert Strata.CLI.parse_args(["update", "--check"]) == {:update, [check_only: true]}
    assert Strata.CLI.parse_args(["--check-update"]) == {:update, [check_only: true]}

    assert Strata.CLI.parse_args(["update", "--version", "v0.1.10"]) ==
             {:update, [check_only: false, version: "v0.1.10"]}

    assert Strata.CLI.parse_args(["--unknown"]) == {:error, ["--unknown"]}
  end

  test "run_update reports check-only update availability" do
    {:ok, io} = StringIO.open("")

    payload =
      Jason.encode!(%{
        "tag_name" => "v99.0.0",
        "html_url" => "https://github.com/quaywin/strata/releases/tag/v99.0.0",
        "assets" => []
      })

    assert :ok ==
             Strata.CLI.run_update(
               check_only: true,
               io: io,
               http_get: fn _url, _headers -> {:ok, 200, [], payload} end
             )

    {_in, out} = StringIO.contents(io)
    assert out =~ "99.0.0"
  end

  test "version returns application version string" do
    assert is_binary(Strata.CLI.version())
    assert Strata.CLI.version() != ""
  end

  test "tui_start_opts enables terminal and mouse capture while keeping keyboard enhancement off for IME compatibility" do
    opts = Strata.CLI.tui_start_opts()
    assert Keyword.get(opts, :name) == Strata.UI.App
    assert Keyword.get(opts, :terminal) == true
    assert Keyword.get(opts, :mouse_capture) == true
    assert Keyword.get(opts, :keyboard_enhancement) == false
  end

  test "run_mcp/1 emits strictly JSON-RPC 2.0 lines on output stream across valid, notification, and error inputs" do
    req_lines =
      [
        "{bad json",
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "initialize",
          "params" => %{}
        }),
        Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"}),
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => 2, "method" => "unknown/method"}),
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => 3, "method" => "tools/list"})
      ]
      |> Enum.join("\n")
      |> Kernel.<>("\n")

    {:ok, in_io} = StringIO.open(req_lines)
    {:ok, out_io} = StringIO.open("")

    assert :ok == Strata.CLI.run_mcp(input_device: in_io, output_device: out_io)

    {_in, out_str} = StringIO.contents(out_io)
    lines = String.split(out_str, "\n", trim: true)
    assert length(lines) == 4

    decoded = Enum.map(lines, &Jason.decode!/1)
    assert Enum.at(decoded, 0)["error"]["code"] == -32_700
    assert Enum.at(decoded, 1)["id"] == 1
    assert Enum.at(decoded, 1)["result"]["serverInfo"]["name"] == "strata"
    assert Enum.at(decoded, 2)["id"] == 2
    assert Enum.at(decoded, 2)["error"]["code"] == -32_601
    assert Enum.at(decoded, 3)["id"] == 3
    tool_names = Enum.map(Enum.at(decoded, 3)["result"]["tools"], & &1["name"])
    assert "fanout_query" in tool_names
    assert "list_tui_instances" in tool_names
  end
end
