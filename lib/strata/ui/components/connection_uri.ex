defmodule Strata.UI.Components.ConnectionURI do
  @moduledoc """
  Connection URI parser, driver defaults, SSH label formatting, dropdown options,
  and structured field definitions for `Strata.UI.Components.ConnectionModal`.
  """

  alias Strata.Core.{ConnectionEnv, EnvResolver, SafeMode}

  @doc """
  Parses a database URI (`postgres://...`, `mysql://...`) or SQLite file path into field attributes.
  Returns `{:ok, attrs}` or `:error`.
  """
  def parse_uri(input) when is_binary(input) do
    trimmed = String.trim(input)

    cond do
      String.starts_with?(trimmed, [
        "postgres://",
        "postgresql://",
        "mysql://",
        "mysql2://",
        "mariadb://"
      ]) ->
        uri = URI.parse(trimmed)

        driver =
          if String.starts_with?(trimmed, ["mysql://", "mysql2://", "mariadb://"]),
            do: :mysql,
            else: :postgres

        port = uri.port || default_port(driver)
        host = if is_binary(uri.host) and uri.host != "", do: uri.host, else: "localhost"
        db = uri.path |> to_string() |> String.trim_leading("/")

        {user, pass} =
          case uri.userinfo do
            nil ->
              {default_username(driver), ""}

            info ->
              case String.split(info, ":", parts: 2) do
                [u, p] -> {URI.decode(u), URI.decode(p)}
                [u] -> {URI.decode(u), ""}
              end
          end

        query_map = if is_binary(uri.query), do: URI.decode_query(uri.query), else: %{}

        ssl_mode =
          cond do
            Map.has_key?(query_map, "sslmode") ->
              Strata.Adapter.normalize_ssl_mode(Map.get(query_map, "sslmode"))

            Map.has_key?(query_map, "ssl-mode") ->
              Strata.Adapter.normalize_ssl_mode(Map.get(query_map, "ssl-mode"))

            Map.get(query_map, "ssl") == "true" ->
              :verify_full

            true ->
              :disable
          end

        ssl? = ssl_mode != :disable
        cacertfile = Map.get(query_map, "sslrootcert") || Map.get(query_map, "cacertfile") || ""

        {:ok,
         %{
           driver: driver,
           host: host,
           port: port,
           database: db,
           username: user,
           password: pass,
           ssl: ssl?,
           ssl_mode: ssl_mode,
           cacertfile: cacertfile
         }}

      String.starts_with?(trimmed, ["sqlite://", "sqlite3://"]) ->
        raw_path =
          trimmed
          |> String.replace_prefix("sqlite3://", "")
          |> String.replace_prefix("sqlite://", "")
          |> String.split("?", parts: 2)
          |> hd()
          |> URI.decode()

        db_path = if raw_path == "", do: ":memory:", else: raw_path
        {:ok, %{driver: :sqlite, port: 0, database: db_path}}

      Regex.match?(~r/\.(db|sqlite|sqlite3)$/i, trimmed) or trimmed == ":memory:" ->
        {:ok, %{driver: :sqlite, port: 0, database: trimmed}}

      true ->
        :error
    end
  end

  def parse_uri(_), do: :error

  @doc """
  Formats a `%ConnectionProfile{}` or `%ConnectionModal{}` into a connection URI string
  (or file path for SQLite). Pass `include_password?: true` to include the raw password;
  defaults to masking non-empty passwords as `***`.
  """
  @spec format_uri(map(), keyword()) :: String.t()
  def format_uri(profile_or_modal, opts \\ []) when is_map(profile_or_modal) do
    include_password? = Keyword.get(opts, :include_password?, false)
    driver = Strata.Adapter.normalize_driver(Map.get(profile_or_modal, :driver))

    if driver == :sqlite do
      db = profile_or_modal |> Map.get(:database) |> to_string() |> String.trim()
      if db == "", do: ":memory:", else: db
    else
      scheme = if driver == :mysql, do: "mysql", else: "postgres"
      host = non_empty_or(Map.get(profile_or_modal, :host), "localhost")
      port = Map.get(profile_or_modal, :port) || default_port(driver)
      db = profile_or_modal |> Map.get(:database) |> to_string() |> String.trim()
      user = profile_or_modal |> Map.get(:username) |> to_string()
      pass = profile_or_modal |> Map.get(:password) |> to_string()

      userinfo = format_userinfo(user, pass, include_password?)
      auth_part = if userinfo != "", do: "#{userinfo}@", else: ""

      ssl_query = format_ssl_query(driver, profile_or_modal)

      "#{scheme}://#{auth_part}#{host}:#{port}/#{db}#{ssl_query}"
    end
  end

  @doc """
  Formats a ready-to-run terminal CLI command (`psql`, `mysql`, `sqlite3`) for the profile or modal.
  Pass `include_password?: true` to embed the raw password; defaults to omitting/prompting for passwords.
  """
  @spec format_cli_command(map(), keyword()) :: String.t()
  def format_cli_command(profile_or_modal, opts \\ []) when is_map(profile_or_modal) do
    include_password? = Keyword.get(opts, :include_password?, false)
    driver = Strata.Adapter.normalize_driver(Map.get(profile_or_modal, :driver))

    case driver do
      :sqlite ->
        db = format_uri(profile_or_modal)
        "sqlite3 #{shell_quote(db)}"

      :postgres ->
        pass = profile_or_modal |> Map.get(:password) |> to_string()

        uri =
          if include_password? and pass != "" do
            format_uri(profile_or_modal, include_password?: true)
          else
            format_uri(Map.put(profile_or_modal, :password, ""), include_password?: false)
          end

        "psql \"#{uri}\""

      :mysql ->
        host = non_empty_or(Map.get(profile_or_modal, :host), "localhost")
        port = Map.get(profile_or_modal, :port) || default_port(:mysql)
        user = non_empty_or(Map.get(profile_or_modal, :username), default_username(:mysql))
        pass = profile_or_modal |> Map.get(:password) |> to_string()
        db = profile_or_modal |> Map.get(:database) |> to_string() |> String.trim()

        pass_flag =
          cond do
            pass == "" -> ""
            include_password? -> " -p#{shell_quote(pass)}"
            true -> " -p"
          end

        db_part = if db != "", do: " #{shell_quote(db)}", else: ""
        ssl_flag = if ssl_enabled?(profile_or_modal), do: " --ssl-mode=REQUIRED", else: ""

        "mysql -h #{shell_quote(host)} -P #{port} -u #{shell_quote(user)}#{pass_flag}#{db_part}#{ssl_flag}"
    end
  end

  @doc """
  Formats a `.env`-ready `DATABASE_URL="..."` snippet for the profile or modal.
  """
  @spec format_env_snippet(map(), keyword()) :: String.t()
  def format_env_snippet(profile_or_modal, opts \\ []) when is_map(profile_or_modal) do
    ~s(DATABASE_URL="#{format_uri(profile_or_modal, opts)}")
  end

  @doc """
  Resolves inline SSH or referenced `SSHProfileStore` details for `profile_or_modal`.
  Returns `nil` when no SSH tunnel is configured.
  """
  @spec resolve_ssh_details(map()) :: map() | nil
  def resolve_ssh_details(profile_or_modal) when is_map(profile_or_modal) do
    ssh_map = Map.get(profile_or_modal, :ssh)
    ssh_mode = Map.get(profile_or_modal, :ssh_mode)
    manual_host = to_string(Map.get(profile_or_modal, :ssh_host) || "") |> String.trim()
    ssh_id = to_string(Map.get(profile_or_modal, :ssh_profile_id) || "") |> String.trim()

    cond do
      is_map(ssh_map) and to_string(Map.get(ssh_map, :host) || "") |> String.trim() != "" ->
        host = String.trim(to_string(Map.get(ssh_map, :host)))
        port = Map.get(ssh_map, :port) || 22
        username = to_string(Map.get(ssh_map, :username) || "") |> String.trim()
        password = to_string(Map.get(ssh_map, :password) || "")
        identity_file = to_string(Map.get(ssh_map, :identity_file) || "") |> String.trim()
        user_part = if username != "", do: "#{username}@", else: ""

        %{
          host: host,
          port: port,
          username: username,
          password: password,
          identity_file: identity_file,
          label: "Manual (#{user_part}#{host}:#{port})"
        }

      ssh_mode == :manual and manual_host != "" ->
        port = Map.get(profile_or_modal, :ssh_port) || 22
        username = to_string(Map.get(profile_or_modal, :ssh_username) || "") |> String.trim()
        password = to_string(Map.get(profile_or_modal, :ssh_password) || "")

        identity_file =
          to_string(Map.get(profile_or_modal, :ssh_identity_file) || "") |> String.trim()

        user_part = if username != "", do: "#{username}@", else: ""

        %{
          host: manual_host,
          port: port,
          username: username,
          password: password,
          identity_file: identity_file,
          label: "Manual (#{user_part}#{manual_host}:#{port})"
        }

      ssh_id != "" and ssh_mode != :none ->
        profile =
          try do
            Strata.SSHProfileStore.get_profile(ssh_id)
          catch
            _, _ -> nil
          end

        case profile do
          %{host: sh} = p when is_binary(sh) and sh != "" ->
            %{
              host: String.trim(sh),
              port: Map.get(p, :port) || 22,
              username: to_string(Map.get(p, :username) || "") |> String.trim(),
              password: to_string(Map.get(p, :password) || ""),
              identity_file: to_string(Map.get(p, :identity_file) || "") |> String.trim(),
              label: format_ssh_profile_label(p, ssh_id)
            }

          _ ->
            %{
              host: ssh_id,
              port: 22,
              username: "",
              password: "",
              identity_file: "",
              label: format_ssh_profile_label(profile, ssh_id)
            }
        end

      true ->
        nil
    end
  end

  @doc """
  Formats an `ssh -N -L ...` port-forwarding command when an SSH tunnel is configured.
  Returns `nil` if no SSH tunnel is configured or for SQLite.
  """
  @spec format_ssh_command(map()) :: String.t() | nil
  def format_ssh_command(profile_or_modal) when is_map(profile_or_modal) do
    driver = Strata.Adapter.normalize_driver(Map.get(profile_or_modal, :driver))

    if driver == :sqlite do
      nil
    else
      case resolve_ssh_details(profile_or_modal) do
        nil ->
          nil

        ssh ->
          db_host = non_empty_or(Map.get(profile_or_modal, :host), "localhost")
          db_port = Map.get(profile_or_modal, :port) || default_port(driver)
          user_at = if ssh.username != "", do: "#{ssh.username}@", else: ""
          port_flag = if ssh.port != 22, do: " -p #{ssh.port}", else: ""

          key_flag =
            if ssh.identity_file != "", do: " -i #{shell_quote(ssh.identity_file)}", else: ""

          "ssh -N -L 15432:#{db_host}:#{db_port} #{user_at}#{ssh.host}#{port_flag}#{key_flag}"
      end
    end
  end

  defp format_userinfo("", "", _include_password?), do: ""
  defp format_userinfo("", _pass, _include_password?), do: ""

  defp format_userinfo(user, "", _include_password?) do
    encode_uri_component(user)
  end

  defp format_userinfo(user, pass, true) do
    "#{encode_uri_component(user)}:#{encode_uri_component(pass)}"
  end

  defp format_userinfo(user, _pass, false) do
    "#{encode_uri_component(user)}:***"
  end

  defp encode_uri_component(str) when is_binary(str) do
    if EnvResolver.has_env_placeholder?(str) do
      str
    else
      URI.encode(str, &URI.char_unreserved?/1)
    end
  end

  defp format_ssl_query(driver, map) do
    case effective_ssl_mode(map) do
      :disable ->
        ""

      :require ->
        if driver == :mysql, do: "?ssl-mode=REQUIRED", else: "?sslmode=require"

      :verify_ca ->
        if driver == :mysql, do: "?ssl-mode=VERIFY_CA", else: "?sslmode=verify-ca"

      :verify_full ->
        if driver == :mysql, do: "?ssl-mode=VERIFY_IDENTITY", else: "?sslmode=verify-full"
    end
  end

  defp effective_ssl_mode(map) do
    opts = Map.get(map, :options) || %{}

    cond do
      Map.get(map, :ssl_mode) != nil ->
        Strata.Adapter.normalize_ssl_mode(Map.get(map, :ssl_mode))

      is_map(opts) and (Map.get(opts, :ssl_mode) != nil or Map.get(opts, "ssl_mode") != nil) ->
        Strata.Adapter.effective_ssl_mode(opts)

      ssl_enabled?(map) ->
        :verify_full

      true ->
        :disable
    end
  end

  defp ssl_enabled?(map) do
    opts = Map.get(map, :options) || %{}

    Map.get(map, :ssl) == true or
      (is_map(opts) and (Map.get(opts, :ssl) == true or Map.get(opts, "ssl") == true))
  end

  defp non_empty_or(val, fallback) do
    trimmed = val |> to_string() |> String.trim()
    if trimmed == "", do: fallback, else: trimmed
  end

  defp shell_quote(str) do
    if Regex.match?(~r/^[A-Za-z0-9_.\-:\/~]+$/, str) do
      str
    else
      "'" <> String.replace(str, "'", "'\"'\"'") <> "'"
    end
  end

  @doc "Applies a parsed connection URI or SQLite file path onto the modal state if valid."
  def apply_uri(modal, input) when is_binary(input) do
    case parse_uri(input) do
      {:ok, attrs} ->
        updated = struct(modal, attrs)

        name =
          if String.trim(updated.name || "") == "",
            do:
              Path.basename(updated.database || "")
              |> then(&if(&1 == "", do: "New Connection", else: &1)),
            else: updated.name

        %{
          updated
          | name: name,
            status_message: "⚡ Parsed #{String.upcase(to_string(updated.driver))} URI"
        }

      :error ->
        modal
    end
  end

  @doc "Updates driver-specific default port, database, and username on driver switch."
  def apply_driver(modal, next_driver) do
    old_driver = modal.driver

    new_db =
      if modal.database in [default_database(old_driver), ""],
        do: default_database(next_driver),
        else: modal.database

    new_user =
      if modal.username in [default_username(old_driver), ""],
        do: default_username(next_driver),
        else: modal.username

    %{
      modal
      | driver: next_driver,
        port: default_port(next_driver),
        database: new_db,
        username: new_user
    }
  end

  @doc "Builds dropdown option maps for `:driver`, `:safety_mode`, and `:ssh_profile_id`."
  def dropdown_options(modal, :driver, drivers, _safety_modes) do
    Enum.map(drivers, fn drv ->
      %{value: drv, label: Atom.to_string(drv), selected?: drv == modal.driver}
    end)
  end

  def dropdown_options(modal, :ssl_mode, _drivers, _safety_modes) do
    current = Strata.Adapter.normalize_ssl_mode(Map.get(modal, :ssl_mode, :disable))

    Enum.map(Strata.Adapter.ssl_modes(), fn mode ->
      %{value: mode, label: Strata.Adapter.ssl_mode_label(mode), selected?: mode == current}
    end)
  end

  def dropdown_options(modal, :safety_mode, _drivers, safety_modes) do
    current = SafeMode.normalize_mode(modal.safety_mode)

    Enum.map(safety_modes, fn mode ->
      %{value: mode, label: SafeMode.label(mode), selected?: mode == current}
    end)
  end

  def dropdown_options(modal, :environment, _drivers, _safety_modes) do
    current = ConnectionEnv.normalize(Map.get(modal, :environment))

    Enum.map(ConnectionEnv.all(), fn env ->
      %{value: env, label: ConnectionEnv.label(env), selected?: env == current}
    end)
  end

  def dropdown_options(modal, :ssh_profile_id, _drivers, _safety_modes) do
    current = current_ssh_option(modal)
    profiles = list_ssh_profiles()
    none_opt = %{value: :none, label: "(None)", selected?: current == :none}

    profile_opts =
      Enum.map(profiles, fn profile ->
        value = {:profile, profile.id}

        %{
          value: value,
          label: format_ssh_profile_label(profile, profile.id),
          selected?: current == value
        }
      end)

    manual_opt = %{
      value: :manual,
      label: "Manual (Enter SSH below)",
      selected?: current == :manual
    }

    [none_opt, manual_opt | profile_opts]
  end

  def dropdown_options(_modal, _field, _drivers, _safety_modes), do: []

  @doc "Builds structured render metadata (`title`, `fields`, `status_message`) for `ConnectionModal`."
  def render_spec(modal, area, visible_fields_list, drivers, safety_modes) do
    reveal? = Map.get(modal, :reveal_password?, false) == true
    env_val = ConnectionEnv.normalize(Map.get(modal, :environment))

    ssh_display =
      case modal.ssh_mode do
        :manual ->
          "Manual (Enter SSH below)"

        :profile when is_binary(modal.ssh_profile_id) and modal.ssh_profile_id != "" ->
          profile =
            try do
              Strata.SSHProfileStore.get_profile(modal.ssh_profile_id)
            catch
              :exit, _ -> nil
            end

          format_ssh_profile_label(profile, modal.ssh_profile_id)

        _ ->
          "(None)"
      end

    pass_raw = to_string(modal.password || "")
    ssh_pass_raw = to_string(modal.ssh_password || "")
    ssh_passphrase_raw = to_string(Map.get(modal, :ssh_passphrase) || "")

    pass_display =
      if reveal?, do: pass_raw, else: String.duplicate("*", String.length(pass_raw))

    ssh_pass_display =
      if reveal?, do: ssh_pass_raw, else: String.duplicate("*", String.length(ssh_pass_raw))

    ssh_passphrase_display =
      if reveal?,
        do: ssh_passphrase_raw,
        else: String.duplicate("*", String.length(ssh_passphrase_raw))

    ssl_mode = Strata.Adapter.normalize_ssl_mode(Map.get(modal, :ssl_mode, :disable))
    cacertfile = to_string(Map.get(modal, :cacertfile) || "")
    strict_hk? = Map.get(modal, :ssh_strict_host_key, false) == true

    all_field_defs = %{
      name: %{
        label: "Name",
        key: :name,
        value: if(modal.name == "", do: "(Type Name or Paste URI...)", else: modal.name),
        placeholder?: modal.name == "",
        type: :text
      },
      driver: %{
        label: "Driver",
        key: :driver,
        value: Atom.to_string(modal.driver),
        type: :select,
        options: Enum.map(drivers, &Atom.to_string/1)
      },
      host: %{label: "Host", key: :host, value: modal.host, type: :text},
      port: %{
        label: "Port",
        key: :port,
        value: if(modal.port in [nil, 0], do: "", else: Integer.to_string(modal.port)),
        type: :text
      },
      database: %{
        label: if(modal.driver == :sqlite, do: "DB File Path", else: "Database"),
        key: :database,
        value: modal.database,
        type: :text
      },
      username: %{label: "Username", key: :username, value: modal.username, type: :text},
      password: %{
        label: "Password",
        key: :password,
        value: pass_display,
        revealed?: reveal?,
        type: :password
      },
      ssl_mode: %{
        label: "SSL Mode",
        key: :ssl_mode,
        value: Strata.Adapter.ssl_mode_label(ssl_mode),
        type: :select,
        options: Enum.map(Strata.Adapter.ssl_modes(), &Strata.Adapter.ssl_mode_label/1)
      },
      cacertfile: %{
        label: "CA Cert File",
        key: :cacertfile,
        value:
          if(cacertfile == "",
            do: "(Optional, system CAs if blank)",
            else: cacertfile
          ),
        placeholder?: cacertfile == "",
        type: :text
      },
      auto_connect: %{
        label: "Auto-Connect",
        key: :auto_connect,
        value: if(modal.auto_connect, do: "Enabled (On Startup)", else: "Disabled (Manual)"),
        type: :toggle
      },
      safety_mode: %{
        label: "Safe Mode",
        key: :safety_mode,
        value: SafeMode.label(modal.safety_mode),
        type: :select,
        options: Enum.map(safety_modes, &SafeMode.label/1)
      },
      environment: %{
        label: "Environment",
        key: :environment,
        value: ConnectionEnv.label(env_val),
        style_fg: ConnectionEnv.color(env_val),
        type: :select,
        options: Enum.map(ConnectionEnv.all(), &ConnectionEnv.label/1)
      },
      ssh_profile_id: %{
        label: "SSH Tunnel",
        key: :ssh_profile_id,
        value: ssh_display,
        type: :select
      },
      ssh_host: %{label: "SSH Host", key: :ssh_host, value: modal.ssh_host, type: :text},
      ssh_port: %{
        label: "SSH Port",
        key: :ssh_port,
        value:
          if(modal.ssh_port in [nil, 0], do: "", else: Integer.to_string(modal.ssh_port || 22)),
        type: :text
      },
      ssh_username: %{
        label: "SSH User",
        key: :ssh_username,
        value: modal.ssh_username,
        type: :text
      },
      ssh_password: %{
        label: "SSH Password",
        key: :ssh_password,
        value: ssh_pass_display,
        revealed?: reveal?,
        type: :password
      },
      ssh_identity_file: %{
        label: "SSH Key Path",
        key: :ssh_identity_file,
        value:
          if(modal.ssh_identity_file == "",
            do: "(Optional, e.g. ~/.ssh/id_ed25519)",
            else: modal.ssh_identity_file
          ),
        placeholder?: modal.ssh_identity_file == "",
        type: :text
      },
      ssh_passphrase: %{
        label: "Key Passphrase",
        key: :ssh_passphrase,
        value: ssh_passphrase_display,
        revealed?: reveal?,
        type: :password
      },
      ssh_strict_host_key: %{
        label: "Verify Host Key",
        key: :ssh_strict_host_key,
        value: if(strict_hk?, do: "Enabled (known_hosts)", else: "Disabled (accept new hosts)"),
        type: :toggle
      },
      test_button: %{label: "[⚡ Test Connection]", key: :test_button, type: :button},
      save_button: %{label: "[ Save (ctrl+s) ]", key: :save_button, type: :button},
      cancel_button: %{label: "[ Cancel (esc) ]", key: :cancel_button, type: :button}
    }

    has_env_vars? =
      Enum.any?(
        [
          modal.host,
          modal.database,
          modal.username,
          modal.password,
          Map.get(modal, :cacertfile),
          modal.ssh_host,
          modal.ssh_username,
          modal.ssh_password,
          modal.ssh_identity_file,
          Map.get(modal, :ssh_passphrase)
        ],
        &EnvResolver.has_env_placeholder?/1
      )

    status_message =
      modal.status_message ||
        if(has_env_vars?,
          do: "🌿 Env placeholders (${VAR}) detected — resolved dynamically at connect time",
          else: nil
        )

    fields =
      Enum.map(visible_fields_list, fn key ->
        f = Map.fetch!(all_field_defs, key)

        if key == modal.focused_field and f.type in [:text, :password] do
          len =
            if Map.get(f, :placeholder?) == true,
              do: 0,
              else: String.length(to_string(f.value || ""))

          pos =
            case Map.get(modal, :cursor_pos) do
              p when is_integer(p) -> max(0, min(p, len))
              _ -> len
            end

          Map.put(f, :cursor_pos, pos)
        else
          f
        end
      end)

    %{
      title: "CONNECTION PROFILE (" <> String.upcase(Atom.to_string(modal.driver)) <> ")",
      area: area,
      focused_field: modal.focused_field,
      fields: fields,
      status: modal.status,
      status_message: status_message
    }
  end

  @doc "Returns the normalized SSH dropdown option key for the modal."
  def current_ssh_option(modal) do
    case modal.ssh_mode do
      :manual -> :manual
      :profile when is_binary(modal.ssh_profile_id) -> {:profile, modal.ssh_profile_id}
      _ -> :none
    end
  end

  defp list_ssh_profiles do
    try do
      Strata.SSHProfileStore.list_profiles()
    catch
      _, _ -> []
    end
  end

  defp format_ssh_profile_label(%{name: sname, username: suser, host: shost}, _fallback_id)
       when is_binary(sname) and sname != "" and is_binary(shost) and shost != "" do
    user_part = if is_binary(suser) and suser != "", do: "#{suser}@", else: ""
    "#{sname} (#{user_part}#{shost})"
  end

  defp format_ssh_profile_label(%{name: sname}, fallback_id)
       when is_binary(sname) and sname != "" do
    "#{sname} (#{fallback_id})"
  end

  defp format_ssh_profile_label(_profile, fallback_id), do: to_string(fallback_id || "")

  defp default_port(driver), do: Strata.Adapter.default_port(driver)
  defp default_database(:postgres), do: "postgres"
  defp default_database(_), do: ""
  defp default_username(:postgres), do: "postgres"
  defp default_username(:mysql), do: "root"
  defp default_username(_), do: ""
end
