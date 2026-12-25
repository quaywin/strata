defmodule Strata.UI.Components.ConnectionInfoModal do
  @moduledoc """
  Read-only Connection Info & Quick Copy modal displaying structured connection details,
  URI, CLI command, SSH tunnel forwarding command, live server version/latency,
  and one-key clipboard copy actions with password reveal toggle.
  """

  alias Strata.Clipboard
  alias Strata.ConnectionProfile
  alias Strata.Core.{ConnectionEnv, EnvResolver, SafeMode}
  alias Strata.UI.Components.ConnectionURI

  @behaviour Strata.UI.Modal

  defstruct [
    :profile,
    connection_status: :idle,
    reveal_password?: false,
    server_version: nil,
    latency_ms: nil,
    focused_field: :copy_uri_button,
    status: :idle,
    status_message: nil
  ]

  @type t :: %__MODULE__{
          profile: ConnectionProfile.t(),
          connection_status: atom(),
          reveal_password?: boolean(),
          server_version: String.t() | nil,
          latency_ms: integer() | nil,
          focused_field: atom(),
          status: :idle | :probing | :ok | :error,
          status_message: String.t() | nil
        }

  @default_hint "Keys: [u] URI · [c] CLI · [p] pass · [v] .env · [s] show/hide · [t] ping · [e] edit"
  @no_pass_hint "Keys: [u] URI · [c] CLI · [v] .env · [t] ping · [e] edit"

  @doc "Creates a new `ConnectionInfoModal` for `profile`."
  @spec new(ConnectionProfile.t(), keyword()) :: t()
  def new(%ConnectionProfile{} = profile, opts \\ []) do
    %__MODULE__{
      profile: profile,
      connection_status: Keyword.get(opts, :connection_status, :idle),
      reveal_password?: Keyword.get(opts, :reveal_password?, false),
      server_version: Keyword.get(opts, :server_version),
      latency_ms: Keyword.get(opts, :latency_ms),
      focused_field: Keyword.get(opts, :focused_field, :copy_uri_button),
      status: Keyword.get(opts, :status, :idle),
      status_message: Keyword.get(opts, :status_message)
    }
  end

  @doc "Returns `true` when the connection supports and stores a non-empty password."
  @spec has_password?(t()) :: boolean()
  def has_password?(%__MODULE__{profile: profile}) do
    driver = Strata.Adapter.normalize_driver(profile.driver)
    driver != :sqlite and to_string(profile.password || "") != ""
  end

  @doc "Returns the ordered action buttons currently visible in the modal."
  @spec visible_buttons(t()) :: [atom()]
  def visible_buttons(%__MODULE__{} = modal) do
    if has_password?(modal) do
      [:copy_uri_button, :copy_cli_button, :toggle_pass_button, :edit_button, :close_button]
    else
      [:copy_uri_button, :copy_cli_button, :edit_button, :close_button]
    end
  end

  @doc "Handles keyboard shortcuts, button navigation, and copy actions inside `ConnectionInfoModal`."
  @spec handle_key(t(), term()) :: t() | {:edit, t()} | {:probe, t()} | {:cancel, t()}
  def handle_key(%__MODULE__{} = modal, key) when key in [:esc, "q"] do
    {:cancel, modal}
  end

  def handle_key(%__MODULE__{} = modal, key) when key in [:tab, :right, :down] do
    %{modal | focused_field: step_button(modal, 1)}
  end

  def handle_key(%__MODULE__{} = modal, key) when key in [:shift_tab, :left, :up] do
    %{modal | focused_field: step_button(modal, -1)}
  end

  def handle_key(%__MODULE__{} = modal, key) when key in ["u", "y"] do
    copy_uri(modal)
  end

  def handle_key(%__MODULE__{} = modal, "c") do
    copy_cli(modal)
  end

  def handle_key(%__MODULE__{} = modal, "p") do
    copy_password(modal)
  end

  def handle_key(%__MODULE__{} = modal, "v") do
    copy_env(modal)
  end

  def handle_key(%__MODULE__{} = modal, "s") do
    toggle_password_reveal(modal)
  end

  def handle_key(%__MODULE__{} = modal, "t") do
    {:probe, modal}
  end

  def handle_key(%__MODULE__{} = modal, "e") do
    {:edit, modal}
  end

  def handle_key(%__MODULE__{focused_field: :copy_uri_button} = modal, key)
      when key in [:enter, :space, " "] do
    copy_uri(modal)
  end

  def handle_key(%__MODULE__{focused_field: :copy_cli_button} = modal, key)
      when key in [:enter, :space, " "] do
    copy_cli(modal)
  end

  def handle_key(%__MODULE__{focused_field: :toggle_pass_button} = modal, key)
      when key in [:enter, :space, " "] do
    toggle_password_reveal(modal)
  end

  def handle_key(%__MODULE__{focused_field: :edit_button} = modal, key)
      when key in [:enter, :space, " "] do
    {:edit, modal}
  end

  def handle_key(%__MODULE__{focused_field: :close_button} = modal, key)
      when key in [:enter, :space, " "] do
    {:cancel, modal}
  end

  def handle_key(modal, _key), do: modal

  @doc "Applies an async probe or live diagnostics result onto the modal."
  @spec apply_probe_result(t(), {:ok, map()} | {:error, term()}) :: t()
  def apply_probe_result(%__MODULE__{} = modal, {:ok, info}) when is_map(info) do
    ver = Map.get(info, :server_version) || modal.server_version
    ms = Map.get(info, :latency_ms)
    diag_status = Map.get(info, :status, :connected)

    {next_conn_status, next_status, msg} =
      cond do
        diag_status == :idle and modal.status == :idle ->
          {modal.connection_status, :idle, modal.status_message}

        modal.status == :idle ->
          # Auto-diagnostics on modal open: update Status row without clobbering bottom shortcut hints
          {:connected, :idle, modal.status_message}

        true ->
          ver_part = if is_binary(ver) and ver != "", do: "#{ver} ", else: ""
          ms_part = if is_integer(ms), do: "(#{ms}ms)", else: ""

          {
            :connected,
            :ok,
            String.trim("⚡ Live ping OK: #{ver_part}#{ms_part}")
          }
      end

    %{
      modal
      | server_version: ver,
        latency_ms: ms || modal.latency_ms,
        connection_status: next_conn_status,
        status: next_status,
        status_message: msg
    }
  end

  def apply_probe_result(%__MODULE__{} = modal, {:error, reason}) do
    msg = Strata.Formatter.format_error(reason)

    %{
      modal
      | connection_status: :disconnected,
        status: :error,
        status_message: "❌ Probe failed: " <> msg
    }
  end

  @impl Strata.UI.Modal
  def render(%__MODULE__{profile: profile} = modal, area) do
    driver = Strata.Adapter.normalize_driver(profile.driver)
    driver_upper = String.upcase(Atom.to_string(driver))
    env = ConnectionEnv.get(profile)
    env_badge = ConnectionEnv.badge(env)

    name_value =
      if env_badge,
        do: "#{profile.name}  #{env_badge}",
        else: to_string(profile.name || "Connection")

    {status_text, status_fg} = format_status_display(modal)

    ssl_mode = Strata.Adapter.effective_ssl_mode(profile.options || %{})
    safe_label = profile |> SafeMode.mode() |> SafeMode.label()

    security_text =
      if driver == :sqlite do
        "Safe Mode: #{safe_label}"
      else
        ssl_text = Strata.Adapter.ssl_mode_label(ssl_mode)
        "SSL: #{ssl_text}  ·  Safe Mode: #{safe_label}"
      end

    ssh_details = ConnectionURI.resolve_ssh_details(profile)
    ssh_cmd = ConnectionURI.format_ssh_command(profile)

    uri =
      ConnectionURI.format_uri(profile, include_password?: modal.reveal_password?)

    cli_cmd =
      ConnectionURI.format_cli_command(profile, include_password?: modal.reveal_password?)

    pass_raw = to_string(profile.password || "")

    pass_display =
      cond do
        pass_raw == "" -> "(empty)"
        modal.reveal_password? -> pass_raw
        true -> String.duplicate("*", min(16, max(8, String.length(pass_raw))))
      end

    has_env? =
      Enum.any?(
        [profile.host, profile.database, profile.username, profile.password],
        &EnvResolver.has_env_placeholder?/1
      )

    info_fields =
      [
        %{
          label: "Name",
          key: :info_name,
          value: name_value,
          style_fg: ConnectionEnv.color(env),
          type: :info
        },
        %{
          label: "Status",
          key: :info_status,
          value: status_text,
          style_fg: status_fg,
          type: :info
        },
        %{
          label: "Driver",
          key: :info_driver,
          value: Atom.to_string(driver),
          type: :info
        }
      ] ++
        if(driver == :sqlite,
          do: [
            %{
              label: "DB File Path",
              key: :info_database,
              value: to_string(profile.database || ":memory:"),
              type: :info
            }
          ],
          else: [
            %{
              label: "Host / Port",
              key: :info_endpoint,
              value:
                "#{profile.host || "localhost"}:#{profile.port || Strata.Adapter.default_port(driver)}",
              type: :info
            },
            %{
              label: "Database",
              key: :info_database,
              value: to_string(profile.database || ""),
              type: :info
            },
            %{
              label: "Username",
              key: :info_username,
              value: to_string(profile.username || ""),
              type: :info
            },
            %{
              label: "Password",
              key: :info_password,
              value: pass_display,
              type: :info
            }
          ]
        ) ++
        [
          %{
            label: "Security",
            key: :info_security,
            value: security_text,
            type: :info
          }
        ] ++
        if(ssh_details,
          do: [
            %{
              label: "SSH Tunnel",
              key: :info_ssh,
              value: ssh_details.label,
              type: :info
            }
          ],
          else: []
        ) ++
        [
          %{
            label: "URI",
            key: :info_uri,
            value: uri,
            wrap: true,
            type: :info
          },
          %{
            label: "CLI Command",
            key: :info_cli,
            value: cli_cmd,
            wrap: true,
            type: :info
          }
        ] ++
        if(ssh_cmd,
          do: [
            %{
              label: "SSH Forward",
              key: :info_ssh_cmd,
              value: ssh_cmd,
              wrap: true,
              type: :info
            }
          ],
          else: []
        )

    toggle_label =
      if modal.reveal_password?, do: "[ Hide (s) ]", else: "[ Show (s) ]"

    button_defs = %{
      copy_uri_button: %{label: "[ URI (u) ]", key: :copy_uri_button, type: :button},
      copy_cli_button: %{label: "[ CLI (c) ]", key: :copy_cli_button, type: :button},
      toggle_pass_button: %{label: toggle_label, key: :toggle_pass_button, type: :button},
      edit_button: %{label: "[ Edit (e) ]", key: :edit_button, type: :button},
      close_button: %{label: "[ Close ]", key: :close_button, type: :button}
    }

    buttons = Enum.map(visible_buttons(modal), &Map.fetch!(button_defs, &1))
    base_hint = if has_password?(modal), do: @default_hint, else: @no_pass_hint

    status_msg =
      modal.status_message ||
        if(has_env?,
          do: "🌿 Contains ${VAR} placeholders  ·  " <> base_hint,
          else: base_hint
        )

    %{
      title: "CONNECTION INFO (#{driver_upper})",
      area: area,
      focused_field: modal.focused_field,
      fields: info_fields ++ buttons,
      status: modal.status,
      status_message: status_msg
    }
  end

  @impl Strata.UI.Modal
  def modal_dims(%__MODULE__{} = modal, {win_w, win_h}) do
    w = min(win_w, 80)
    rendered = render(modal, %{width: w, height: win_h})
    info_rows = Strata.UI.Renderer.Modals.modal_input_row_count(rendered.fields, w)
    base_h = max(18, info_rows + 5)
    Strata.UI.Modal.dynamic_dims(w, base_h, info_rows, rendered.status_message, win_h)
  end

  defp step_button(modal, delta) do
    btns = visible_buttons(modal)
    idx = Enum.find_index(btns, &(&1 == modal.focused_field)) || 0
    Enum.at(btns, rem(idx + delta + length(btns), length(btns)))
  end

  defp format_status_display(%__MODULE__{
         connection_status: status,
         server_version: ver,
         latency_ms: ms
       }) do
    {dot_label, fg} =
      case status do
        :connected -> {"● Connected", :green}
        :connecting -> {"◐ Connecting", :yellow}
        :disconnected -> {"○ Disconnected", :red}
        _ -> {"○ Idle (not connected)", :dark_gray}
      end

    details =
      [
        if(is_binary(ver) and ver != "", do: ver),
        if(is_integer(ms), do: "#{ms}ms")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" · ")

    text = if details != "", do: "#{dot_label}  (#{details})", else: dot_label
    {text, fg}
  end

  defp copy_uri(modal) do
    driver = Strata.Adapter.normalize_driver(modal.profile.driver)
    uri = ConnectionURI.format_uri(modal.profile, include_password?: modal.reveal_password?)

    msg =
      cond do
        driver == :sqlite -> "📋 Copied DB path"
        not has_password?(modal) -> "📋 Copied URI"
        modal.reveal_password? -> "📋 Copied URI (with password)"
        true -> "📋 Copied URI (masked)"
      end

    do_copy(modal, uri, msg)
  end

  defp copy_cli(modal) do
    cmd =
      ConnectionURI.format_cli_command(modal.profile, include_password?: modal.reveal_password?)

    do_copy(modal, cmd, "📋 Copied CLI command")
  end

  defp copy_password(modal) do
    pass = to_string(modal.profile.password || "")

    if pass == "" do
      %{modal | status: :idle, status_message: "⚠️ Password is empty"}
    else
      do_copy(modal, pass, "📋 Copied password to clipboard")
    end
  end

  defp copy_env(modal) do
    snippet =
      ConnectionURI.format_env_snippet(modal.profile, include_password?: modal.reveal_password?)

    do_copy(modal, snippet, "📋 Copied .env DATABASE_URL snippet")
  end

  defp toggle_password_reveal(modal) do
    if not has_password?(modal) do
      %{modal | status: :idle, status_message: "ℹ️ This connection has no password"}
    else
      revealed? = not modal.reveal_password?

      msg =
        if revealed?,
          do: "👁 Password visible — press [u] / [c] / [v] to copy with password",
          else: "🙈 Password masked"

      %{modal | reveal_password?: revealed?, status: :idle, status_message: msg}
    end
  end

  defp do_copy(modal, text, ok_msg) do
    case Clipboard.copy(text) do
      :ok ->
        %{modal | status: :ok, status_message: ok_msg}

      {:error, _} ->
        %{modal | status: :error, status_message: "📋 Copy failed (no OS clipboard tool)"}
    end
  end
end
