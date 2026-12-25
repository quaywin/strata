defmodule Strata.UI.Components.ConnectionModal do
  @moduledoc """
  Modal form component for creating and editing Database Connection Profiles.
  Includes driver selection, host/port/db credentials, SSH profile selection,
  and [ Test Connection ] action with live status feedback.
  """

  alias Strata.ConnectionProfile
  alias Strata.Core.{ConnectionEnv, SafeMode}
  alias Strata.UI.Components.ConnectionURI

  @drivers [:postgres, :mysql, :sqlite]
  @safety_modes [:unrestricted, :confirm_writes, :read_only]
  @base_fields [
    :name,
    :driver,
    :host,
    :port,
    :database,
    :username,
    :password,
    :ssl_mode,
    :auto_connect,
    :safety_mode,
    :environment,
    :ssh_profile_id
  ]
  @manual_ssh_fields [
    :ssh_host,
    :ssh_port,
    :ssh_username,
    :ssh_password,
    :ssh_identity_file,
    :ssh_passphrase,
    :ssh_strict_host_key
  ]
  @button_fields [
    :test_button,
    :save_button,
    :cancel_button
  ]
  @text_fields [
    :name,
    :host,
    :port,
    :database,
    :username,
    :password,
    :cacertfile,
    :ssh_host,
    :ssh_port,
    :ssh_username,
    :ssh_password,
    :ssh_identity_file,
    :ssh_passphrase
  ]

  @behaviour Strata.UI.Modal

  defstruct [
    :id,
    name: "New Connection",
    driver: :postgres,
    host: "localhost",
    port: 5432,
    database: "postgres",
    username: "postgres",
    password: "",
    ssl: false,
    ssl_mode: :disable,
    cacertfile: "",
    auto_connect: false,
    safety_mode: :unrestricted,
    environment: :none,
    extra_options: %{},
    reveal_password?: false,
    cursor_pos: nil,
    ssh_mode: :none,
    ssh_profile_id: nil,
    ssh_host: "",
    ssh_port: 22,
    ssh_username: "",
    ssh_password: "",
    ssh_identity_file: "",
    ssh_passphrase: "",
    ssh_strict_host_key: false,
    focused_field: :name,
    status: :idle,
    status_message: nil
  ]

  @type t :: %__MODULE__{
          id: String.t() | nil,
          name: String.t(),
          driver: atom(),
          host: String.t(),
          port: integer(),
          database: String.t(),
          username: String.t(),
          password: String.t(),
          ssl: boolean(),
          ssl_mode: atom(),
          cacertfile: String.t(),
          auto_connect: boolean(),
          safety_mode: SafeMode.mode(),
          environment: ConnectionEnv.env(),
          extra_options: map(),
          reveal_password?: boolean(),
          cursor_pos: non_neg_integer() | nil,
          ssh_mode: :none | :profile | :manual,
          ssh_profile_id: String.t() | nil,
          ssh_host: String.t(),
          ssh_port: integer(),
          ssh_username: String.t(),
          ssh_password: String.t(),
          ssh_identity_file: String.t(),
          ssh_passphrase: String.t(),
          ssh_strict_host_key: boolean(),
          focused_field: atom(),
          status: :idle | :testing | :ok | :error,
          status_message: String.t() | nil
        }

  @doc """
  Initializes a new ConnectionModal struct.
  Accepts keyword options or `:profile` with an existing ConnectionProfile.
  """
  def new(opts \\ []) do
    profile = Keyword.get(opts, :profile)

    base =
      if profile do
        ssh_map = Map.get(profile, :ssh)

        {ssh_mode, ssh_id, ssh_host, ssh_port, ssh_user, ssh_pass, ssh_key, ssh_passphrase,
         ssh_strict_hk} =
          cond do
            is_map(ssh_map) and to_string(Map.get(ssh_map, :host) || "") |> String.trim() != "" ->
              {
                :manual,
                nil,
                Map.get(ssh_map, :host, ""),
                Map.get(ssh_map, :port) || 22,
                Map.get(ssh_map, :username) || "",
                Map.get(ssh_map, :password) || "",
                Map.get(ssh_map, :identity_file) || "",
                Map.get(ssh_map, :passphrase) || "",
                Map.get(ssh_map, :strict_host_key) == true or
                  Map.get(profile.options || %{}, :strict_host_key) == true
              }

            is_binary(profile.ssh_profile_id) and profile.ssh_profile_id != "" ->
              {:profile, profile.ssh_profile_id, "", 22, "", "", "", "", false}

            true ->
              {:none, nil, "", 22, "", "", "", "", false}
          end

        prof_opts = profile.options || %{}
        eff_ssl_mode = Strata.Adapter.effective_ssl_mode(prof_opts)

        %__MODULE__{
          id: profile.id,
          name: profile.name || "",
          driver: profile.driver || :postgres,
          host: profile.host || "localhost",
          port: profile.port || Strata.Adapter.default_port(profile.driver),
          database: profile.database || "",
          username: profile.username || "",
          password: profile.password || "",
          ssl: eff_ssl_mode != :disable,
          ssl_mode: eff_ssl_mode,
          cacertfile: to_string(Map.get(prof_opts, :cacertfile) || ""),
          auto_connect: Map.get(profile, :auto_connect, false) == true,
          safety_mode: SafeMode.mode(profile),
          environment: ConnectionEnv.get(profile),
          extra_options:
            Map.drop(prof_opts, [:ssl, :ssl_mode, :cacertfile, :safety_mode, :environment]),
          ssh_mode: ssh_mode,
          ssh_profile_id: ssh_id,
          ssh_host: ssh_host,
          ssh_port: ssh_port,
          ssh_username: ssh_user,
          ssh_password: ssh_pass,
          ssh_identity_file: ssh_key,
          ssh_passphrase: ssh_passphrase,
          ssh_strict_host_key: ssh_strict_hk
        }
      else
        %__MODULE__{
          name: "",
          driver: :postgres,
          host: "localhost",
          port: 5432,
          database: "postgres",
          username: "postgres",
          password: "",
          ssl: false,
          auto_connect: false
        }
      end

    opts_without_profile = Keyword.delete(opts, :profile)
    modal = struct(base, opts_without_profile)

    cond do
      Keyword.has_key?(opts_without_profile, :ssl_mode) ->
        mode = Strata.Adapter.normalize_ssl_mode(modal.ssl_mode)
        %{modal | ssl_mode: mode, ssl: mode != :disable}

      Keyword.has_key?(opts_without_profile, :ssl) and modal.ssl == true and
          modal.ssl_mode == :disable ->
        %{modal | ssl_mode: :verify_full}

      true ->
        modal
    end
    |> then(fn m ->
      cond do
        Keyword.has_key?(opts_without_profile, :ssh_mode) ->
          m

        is_binary(m.ssh_profile_id) and m.ssh_profile_id != "" ->
          %{m | ssh_mode: :profile}

        String.trim(m.ssh_host || "") != "" ->
          %{m | ssh_mode: :manual}

        true ->
          m
      end
    end)
  end

  @doc """
  Converts modal form state to a Strata.ConnectionProfile struct.
  """
  def to_profile(%__MODULE__{} = modal) do
    name =
      cond do
        modal.name && String.trim(modal.name) != "" ->
          String.trim(modal.name)

        modal.database && String.trim(modal.database) != "" ->
          "#{String.upcase(to_string(modal.driver))} - #{modal.database}"

        true ->
          "#{String.upcase(to_string(modal.driver))} (#{modal.host})"
      end

    {ssh_profile_id, ssh} =
      case modal.ssh_mode do
        :manual ->
          ssh_host = String.trim(modal.ssh_host || "")

          if ssh_host != "" do
            base_ssh = %{
              host: ssh_host,
              port: modal.ssh_port || 22,
              username: String.trim(modal.ssh_username || ""),
              password: modal.ssh_password || "",
              identity_file: String.trim(modal.ssh_identity_file || "")
            }

            base_ssh =
              if to_string(modal.ssh_passphrase || "") != "",
                do: Map.put(base_ssh, :passphrase, modal.ssh_passphrase),
                else: base_ssh

            base_ssh =
              if modal.ssh_strict_host_key == true,
                do: Map.put(base_ssh, :strict_host_key, true),
                else: base_ssh

            {nil, base_ssh}
          else
            {nil, nil}
          end

        :profile when is_binary(modal.ssh_profile_id) and modal.ssh_profile_id != "" ->
          {modal.ssh_profile_id, nil}

        _ ->
          if is_binary(modal.ssh_profile_id) and modal.ssh_profile_id != "" do
            {modal.ssh_profile_id, nil}
          else
            {nil, nil}
          end
      end

    eff_ssl_mode =
      cond do
        modal.ssl_mode != :disable -> Strata.Adapter.normalize_ssl_mode(modal.ssl_mode)
        modal.ssl == true -> :verify_full
        true -> :disable
      end

    managed_opts = %{
      ssl: eff_ssl_mode != :disable,
      ssl_mode: eff_ssl_mode,
      safety_mode: SafeMode.normalize_mode(modal.safety_mode),
      environment: ConnectionEnv.normalize(modal.environment)
    }

    cacert = String.trim(to_string(modal.cacertfile || ""))

    managed_opts =
      if cacert != "", do: Map.put(managed_opts, :cacertfile, cacert), else: managed_opts

    extra_options =
      if eff_ssl_mode == :disable do
        Map.drop(modal.extra_options || %{}, [:ssl_opts, "ssl_opts"])
      else
        modal.extra_options || %{}
      end

    extra_options =
      if modal.ssh_mode == :manual do
        Map.drop(extra_options, [:strict_host_key, "strict_host_key"])
      else
        extra_options
      end

    %ConnectionProfile{
      id: modal.id || "conn_" <> Integer.to_string(System.unique_integer([:positive])),
      name: name,
      driver: modal.driver,
      host: modal.host,
      port: modal.port,
      database: modal.database,
      username: modal.username,
      password: modal.password,
      ssh_profile_id: ssh_profile_id,
      ssh: ssh,
      auto_connect: modal.auto_connect == true,
      options: Map.merge(extra_options, managed_opts)
    }
  end

  @doc """
  Returns the visible ordered field keys for the given driver or `ConnectionModal` struct.
  """
  def visible_fields(%__MODULE__{driver: :sqlite}),
    do: [:name, :driver, :database, :auto_connect, :safety_mode, :environment] ++ @button_fields

  def visible_fields(%__MODULE__{} = modal) do
    base =
      if modal.ssl_mode in [:verify_ca, :verify_full] do
        List.insert_at(
          @base_fields,
          Enum.find_index(@base_fields, &(&1 == :ssl_mode)) + 1,
          :cacertfile
        )
      else
        @base_fields
      end

    if modal.ssh_mode == :manual do
      base ++ @manual_ssh_fields ++ @button_fields
    else
      base ++ @button_fields
    end
  end

  def visible_fields(:sqlite),
    do: [:name, :driver, :database, :auto_connect, :safety_mode, :environment] ++ @button_fields

  def visible_fields(_driver),
    do: @base_fields ++ @button_fields

  @doc """
  Parses a database URI (`postgres://...`, `mysql://...`) or SQLite file path into field attributes.
  Returns `{:ok, attrs}` or `:error`.
  """
  defdelegate parse_uri(input), to: ConnectionURI

  @doc """
  Applies a parsed connection URI or SQLite file path onto the modal state if valid.
  """
  def apply_uri(%__MODULE__{} = modal, input) when is_binary(input),
    do: ConnectionURI.apply_uri(modal, input)

  @doc """
  Handles key events for field navigation, dropdown cycling, toggle, and typing.
  """
  def handle_key(%__MODULE__{} = modal, :tab) do
    next_field = get_next_field(modal, modal.focused_field, 1)
    %{modal | focused_field: next_field, cursor_pos: nil}
  end

  def handle_key(%__MODULE__{} = modal, :shift_tab) do
    prev_field = get_next_field(modal, modal.focused_field, -1)
    %{modal | focused_field: prev_field, cursor_pos: nil}
  end

  def handle_key(%__MODULE__{} = modal, :down) do
    handle_key(modal, :tab)
  end

  def handle_key(%__MODULE__{} = modal, :up) do
    handle_key(modal, :shift_tab)
  end

  # Driver cycling with smart defaults
  def handle_key(%__MODULE__{focused_field: :driver} = modal, key)
      when key in [:right, :space, " ", :enter] do
    cycle_driver(modal, 1)
  end

  def handle_key(%__MODULE__{focused_field: :driver} = modal, :left) do
    cycle_driver(modal, -1)
  end

  # SSL mode cycling: Disabled -> Require -> Verify CA -> Verify Full
  def handle_key(%__MODULE__{focused_field: :ssl_mode} = modal, key)
      when key in [:space, " ", :enter, :right, :left] do
    modes = Strata.Adapter.ssl_modes()
    current = Strata.Adapter.normalize_ssl_mode(modal.ssl_mode)
    idx = Enum.find_index(modes, &(&1 == current)) || 0
    delta = if key == :left, do: -1, else: 1
    next = Enum.at(modes, rem(idx + delta + length(modes), length(modes)))

    %{
      modal
      | ssl_mode: next,
        ssl: next != :disable,
        extra_options: Map.drop(modal.extra_options || %{}, [:ssl_opts, "ssl_opts"])
    }
  end

  # SSH strict host key verification toggle
  def handle_key(%__MODULE__{focused_field: :ssh_strict_host_key} = modal, key)
      when key in [:space, " ", :enter, :right, :left] do
    %{modal | ssh_strict_host_key: not modal.ssh_strict_host_key}
  end

  # Auto-connect on startup toggle
  def handle_key(%__MODULE__{focused_field: :auto_connect} = modal, key)
      when key in [:space, " ", :enter, :right, :left] do
    %{modal | auto_connect: not modal.auto_connect}
  end

  # Safe mode cycling: Unrestricted -> Confirm Writes -> Read-Only
  def handle_key(%__MODULE__{focused_field: :safety_mode} = modal, key)
      when key in [:right, :left, :space, " ", :enter] do
    current = SafeMode.normalize_mode(modal.safety_mode)
    idx = Enum.find_index(@safety_modes, &(&1 == current)) || 0
    delta = if key == :left, do: -1, else: 1
    next = Enum.at(@safety_modes, rem(idx + delta + length(@safety_modes), length(@safety_modes)))
    %{modal | safety_mode: next}
  end

  # Environment tag cycling: None -> Local -> Dev -> Staging -> Prod
  def handle_key(%__MODULE__{focused_field: :environment} = modal, key)
      when key in [:right, :left, :space, " ", :enter] do
    envs = ConnectionEnv.all()
    current = ConnectionEnv.normalize(modal.environment)
    idx = Enum.find_index(envs, &(&1 == current)) || 0
    delta = if key == :left, do: -1, else: 1
    next = Enum.at(envs, rem(idx + delta + length(envs), length(envs)))
    apply_environment(modal, next)
  end

  # SSH tunnel cycling: (None) -> Manual -> ~/.ssh/config profiles
  def handle_key(%__MODULE__{focused_field: :ssh_profile_id} = modal, key)
      when key in [:right, :left, :space, " ", :enter] do
    options = modal |> dropdown_options(:ssh_profile_id) |> Enum.map(& &1.value)
    current = ConnectionURI.current_ssh_option(modal)

    idx = Enum.find_index(options, &(&1 == current)) || 0
    delta = if key == :left, do: -1, else: 1
    next = Enum.at(options, rem(idx + delta + length(options), length(options)))
    apply_ssh_selection(modal, next)
  end

  # Global shortcuts inside modal
  def handle_key(%__MODULE__{} = modal, {:ctrl, "s"}) do
    {:save, modal}
  end

  def handle_key(%__MODULE__{} = modal, {:ctrl, "r"}) do
    revealed? = not modal.reveal_password?

    msg =
      if revealed?,
        do: "👁 Passwords visible — press ctrl+r to hide",
        else: "🙈 Passwords masked"

    %{modal | reveal_password?: revealed?, status_message: msg}
  end

  def handle_key(%__MODULE__{} = modal, {:ctrl, "y"}) do
    profile = to_profile(modal)
    driver = Strata.Adapter.normalize_driver(profile.driver)
    has_pass? = driver != :sqlite and to_string(profile.password || "") != ""
    uri = ConnectionURI.format_uri(profile, include_password?: modal.reveal_password?)

    case Strata.Clipboard.copy(uri) do
      :ok ->
        msg =
          cond do
            driver == :sqlite -> "📋 Copied DB path: #{uri}"
            not has_pass? -> "📋 Copied URI: #{uri}"
            modal.reveal_password? -> "📋 Copied URI (with password): #{uri}"
            true -> "📋 Copied URI (masked): #{uri}"
          end

        %{modal | status: :ok, status_message: msg}

      {:error, _} ->
        %{modal | status: :error, status_message: "📋 Copy failed (no OS clipboard tool)"}
    end
  end

  # Pressing enter in text input fields advances to the next field safely
  def handle_key(%__MODULE__{focused_field: field} = modal, :enter)
      when field in @text_fields do
    handle_key(modal, :tab)
  end

  # Cursor navigation & editing inside text fields
  def handle_key(%__MODULE__{focused_field: field} = modal, :left)
      when field in @text_fields do
    pos = resolved_cursor(modal, field)
    %{modal | cursor_pos: max(0, pos - 1)}
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, :right)
      when field in @text_fields do
    text = field_text(modal, field)
    len = String.length(text)
    pos = resolved_cursor(modal, field)
    %{modal | cursor_pos: min(len, pos + 1)}
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, key)
      when field in @text_fields and key in [:home, {:ctrl, "a"}] do
    %{modal | cursor_pos: 0}
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, key)
      when field in @text_fields and key in [:end, {:ctrl, "e"}] do
    len = String.length(field_text(modal, field))
    %{modal | cursor_pos: len}
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, {:ctrl, "u"})
      when field in @text_fields do
    modal
    |> put_field_text(field, "")
    |> Map.put(:cursor_pos, 0)
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, {:ctrl, "k"})
      when field in @text_fields do
    text = field_text(modal, field)
    pos = resolved_cursor(modal, field)
    new_text = String.slice(text, 0, pos)

    modal
    |> put_field_text(field, new_text)
    |> Map.put(:cursor_pos, min(pos, String.length(new_text)))
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, {:ctrl, "w"})
      when field in @text_fields do
    text = field_text(modal, field)
    pos = resolved_cursor(modal, field)
    {before, after_str} = split_at_grapheme(text, pos)
    trimmed_before = delete_prev_word(before)
    new_text = trimmed_before <> after_str
    new_pos = String.length(trimmed_before)

    modal
    |> put_field_text(field, new_text)
    |> Map.put(:cursor_pos, new_pos)
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, :delete)
      when field in @text_fields do
    text = field_text(modal, field)
    pos = resolved_cursor(modal, field)
    len = String.length(text)

    if pos >= len do
      modal
    else
      {before, after_str} = split_at_grapheme(text, pos)
      new_text = before <> String.slice(after_str, 1, len)
      put_field_text(modal, field, new_text)
    end
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, :right)
      when field in [:test_button, :save_button, :cancel_button] do
    handle_key(modal, :tab)
  end

  def handle_key(%__MODULE__{focused_field: field} = modal, :left)
      when field in [:test_button, :save_button, :cancel_button] do
    handle_key(modal, :shift_tab)
  end

  # Buttons handling
  def handle_key(%__MODULE__{focused_field: :test_button} = modal, key)
      when key in [:enter, :space, " "] do
    test_connection(modal)
  end

  def handle_key(%__MODULE__{focused_field: :save_button} = modal, key)
      when key in [:enter, :space, " "] do
    {:save, modal}
  end

  def handle_key(%__MODULE__{focused_field: :cancel_button} = modal, key)
      when key in [:enter, :space, " "] do
    {:cancel, modal}
  end

  # Backspace handling (text fields only, never :ssh_profile_id)
  def handle_key(%__MODULE__{focused_field: field} = modal, :backspace)
      when field in @text_fields do
    text = field_text(modal, field)
    pos = resolved_cursor(modal, field)

    if pos <= 0 do
      modal
    else
      {before, after_str} = split_at_grapheme(text, pos)
      new_before = String.slice(before, 0, max(0, String.length(before) - 1))
      new_text = new_before <> after_str

      modal
      |> put_field_text(field, new_text)
      |> Map.put(:cursor_pos, String.length(new_before))
    end
  end

  # Text entry / URI paste handling (text fields only)
  def handle_key(%__MODULE__{focused_field: field} = modal, key)
      when is_binary(key) and field in @text_fields do
    if field in [:name, :host, :database] and String.length(key) > 1 and parse_uri(key) != :error do
      apply_uri(modal, key) |> Map.put(:cursor_pos, nil)
    else
      text = field_text(modal, field)
      pos = resolved_cursor(modal, field)
      {before, after_str} = split_at_grapheme(text, pos)
      new_text = before <> key <> after_str

      if field in [:port, :ssh_port] and not Regex.match?(~r/^\d*$/, new_text) do
        modal
      else
        modal
        |> put_field_text(field, new_text)
        |> Map.put(:cursor_pos, pos + String.length(key))
      end
    end
  end

  def handle_key(modal, _key), do: modal

  defp field_text(modal, field) when field in [:port, :ssh_port] do
    case Map.get(modal, field) do
      nil -> ""
      0 -> ""
      i when is_integer(i) -> Integer.to_string(i)
      other -> to_string(other)
    end
  end

  defp field_text(modal, field), do: to_string(Map.get(modal, field) || "")

  defp put_field_text(modal, field, "") when field in [:port, :ssh_port] do
    Map.put(modal, field, 0)
  end

  defp put_field_text(modal, field, str) when field in [:port, :ssh_port] do
    case Integer.parse(str) do
      {i, ""} -> Map.put(modal, field, i)
      _ -> modal
    end
  end

  defp put_field_text(modal, field, str), do: Map.put(modal, field, str)

  defp resolved_cursor(modal, field) do
    len = String.length(field_text(modal, field))

    case Map.get(modal, :cursor_pos) do
      p when is_integer(p) -> max(0, min(p, len))
      _ -> len
    end
  end

  defp split_at_grapheme(text, pos) do
    graphemes = String.graphemes(text)
    {before_list, after_list} = Enum.split(graphemes, max(0, pos))
    {Enum.join(before_list), Enum.join(after_list)}
  end

  defp delete_prev_word(""), do: ""

  defp delete_prev_word(before) do
    # Strip trailing delimiters first only if none of the word chars precede them,
    # otherwise delete the last word segment (delimited by whitespace or . / : - _)
    cond do
      Regex.match?(~r/[^\s.\/:\-_]+[\s.\/:\-_]*$/, before) ->
        Regex.replace(~r/[^\s.\/:\-_]+[\s.\/:\-_]*$/, before, "")

      true ->
        Regex.replace(~r/[\s.\/:\-_]+$/, before, "")
    end
  end

  defp cycle_driver(modal, delta) do
    old_driver = modal.driver
    idx = Enum.find_index(@drivers, &(&1 == old_driver)) || 0
    next_driver = Enum.at(@drivers, rem(idx + delta + length(@drivers), length(@drivers)))
    ConnectionURI.apply_driver(modal, next_driver)
  end

  @doc """
  Returns dropdown options `[%{value, label, selected?}]` for a `:select` field.
  """
  @impl Strata.UI.Modal
  @spec dropdown_options(t(), atom()) :: [map()]
  def dropdown_options(%__MODULE__{} = modal, field) do
    ConnectionURI.dropdown_options(modal, field, @drivers, @safety_modes)
  end

  def dropdown_options(_modal, _field), do: []

  @doc """
  Applies a chosen dropdown value to a `:select` field.
  """
  @impl Strata.UI.Modal
  @spec apply_dropdown_selection(t(), atom(), term()) :: t()
  def apply_dropdown_selection(%__MODULE__{} = modal, :driver, driver)
      when driver in @drivers do
    ConnectionURI.apply_driver(modal, driver)
  end

  def apply_dropdown_selection(%__MODULE__{} = modal, :ssl_mode, mode) do
    norm = Strata.Adapter.normalize_ssl_mode(mode)

    %{
      modal
      | ssl_mode: norm,
        ssl: norm != :disable,
        extra_options: Map.drop(modal.extra_options || %{}, [:ssl_opts, "ssl_opts"])
    }
  end

  def apply_dropdown_selection(%__MODULE__{} = modal, :safety_mode, mode) do
    %{modal | safety_mode: SafeMode.normalize_mode(mode)}
  end

  def apply_dropdown_selection(%__MODULE__{} = modal, :environment, env) do
    apply_environment(modal, ConnectionEnv.normalize(env))
  end

  def apply_dropdown_selection(%__MODULE__{} = modal, :ssh_profile_id, selection) do
    apply_ssh_selection(modal, selection)
  end

  def apply_dropdown_selection(modal, _field, _value), do: modal

  defp apply_environment(modal, :prod) do
    if SafeMode.normalize_mode(modal.safety_mode) == :unrestricted do
      %{
        modal
        | environment: :prod,
          safety_mode: :confirm_writes,
          status_message: "🛡 Prod environment: Safe Mode set to Confirm Writes"
      }
    else
      %{modal | environment: :prod}
    end
  end

  defp apply_environment(modal, env), do: %{modal | environment: env}

  defp apply_ssh_selection(modal, :none), do: %{modal | ssh_mode: :none, ssh_profile_id: nil}

  defp apply_ssh_selection(modal, {:profile, id}) when is_binary(id),
    do: %{modal | ssh_mode: :profile, ssh_profile_id: id}

  defp apply_ssh_selection(modal, :manual), do: %{modal | ssh_mode: :manual, ssh_profile_id: nil}
  defp apply_ssh_selection(modal, _other), do: modal

  @doc """
  Executes connection test using supplied or default Strata.ConnectionWorker.probe_connection/1.
  Updates `status` and `status_message`.
  """
  def test_connection(%__MODULE__{} = modal, test_fn \\ nil) do
    test_fn = test_fn || (&Strata.ConnectionWorker.probe_connection/1)
    profile = to_profile(modal)
    apply_test_result(modal, test_fn.(profile))
  end

  @doc """
  Applies a connection test result (`:ok`, `{:ok, info}`, or `{:error, reason}`) onto the modal.
  """
  @spec apply_test_result(t(), :ok | {:ok, term()} | {:error, term()}) :: t()
  def apply_test_result(%__MODULE__{} = modal, :ok) do
    %{modal | status: :ok, status_message: "⚡ Connection successful!"}
  end

  def apply_test_result(%__MODULE__{} = modal, {:ok, %{latency_ms: ms} = info}) do
    ver = Map.get(info, :server_version)
    ssh_part = if Map.get(info, :ssh?) == true, do: " via SSH", else: ""

    msg =
      if is_binary(ver) and ver != "" do
        "⚡ Connected — #{ver}#{ssh_part} (#{ms}ms)"
      else
        "⚡ Connection successful!#{ssh_part} (#{ms}ms)"
      end

    %{modal | status: :ok, status_message: msg}
  end

  def apply_test_result(%__MODULE__{} = modal, {:ok, _}) do
    %{modal | status: :ok, status_message: "⚡ Connection successful!"}
  end

  def apply_test_result(%__MODULE__{} = modal, {:error, reason}) do
    msg = Strata.Formatter.format_error(reason)
    %{modal | status: :error, status_message: "❌ Connection failed: " <> msg}
  end

  @doc """
  Renders structured map representation of the modal for TUI rendering.
  """
  @impl Strata.UI.Modal
  def render(%__MODULE__{} = modal, area) do
    ConnectionURI.render_spec(modal, area, visible_fields(modal), @drivers, @safety_modes)
  end

  defp get_next_field(modal_or_driver, current, delta) do
    fields = visible_fields(modal_or_driver)
    idx = Enum.find_index(fields, &(&1 == current)) || 0
    cnt = length(fields)
    Enum.at(fields, rem(idx + delta + cnt, cnt))
  end

  @impl Strata.UI.Modal
  def modal_dims(
        %__MODULE__{ssh_mode: ssh_mode, driver: driver, status_message: msg} = modal,
        {_w, h}
      ) do
    input_count =
      Enum.count(
        visible_fields(modal),
        &(&1 not in [:test_button, :save_button, :cancel_button])
      )

    base_h =
      if ssh_mode == :manual and driver != :sqlite,
        do: max(22, input_count + 4),
        else: 22

    Strata.UI.Modal.dynamic_dims(72, base_h, input_count, msg, h)
  end
end
