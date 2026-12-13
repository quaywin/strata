defmodule Strata.UI.Components.ConnectionURI do
  @moduledoc """
  Connection URI parser, driver defaults, SSH label formatting, dropdown options,
  and structured field definitions for `Strata.UI.Components.ConnectionModal`.
  """

  alias Strata.Core.{EnvResolver, SafeMode}

  @doc """
  Parses a database URI (`postgres://...`, `mysql://...`) or SQLite file path into field attributes.
  Returns `{:ok, attrs}` or `:error`.
  """
  def parse_uri(input) when is_binary(input) do
    trimmed = String.trim(input)

    cond do
      String.starts_with?(trimmed, ["postgres://", "postgresql://", "mysql://"]) ->
        uri = URI.parse(trimmed)
        driver = if String.starts_with?(trimmed, "mysql://"), do: :mysql, else: :postgres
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

        ssl? =
          Map.get(query_map, "sslmode") in ["require", "verify-ca", "verify-full"] or
            Map.get(query_map, "ssl") == "true"

        {:ok,
         %{
           driver: driver,
           host: host,
           port: port,
           database: db,
           username: user,
           password: pass,
           ssl: ssl?
         }}

      Regex.match?(~r/\.(db|sqlite|sqlite3)$/i, trimmed) or trimmed == ":memory:" ->
        {:ok, %{driver: :sqlite, port: 0, database: trimmed}}

      true ->
        :error
    end
  end

  def parse_uri(_), do: :error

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

  def dropdown_options(modal, :safety_mode, _drivers, safety_modes) do
    current = SafeMode.normalize_mode(modal.safety_mode)

    Enum.map(safety_modes, fn mode ->
      %{value: mode, label: SafeMode.label(mode), selected?: mode == current}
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

    all_field_defs = %{
      name: %{
        label: "Name",
        key: :name,
        value: if(modal.name == "", do: "(Type Name or Paste URI...)", else: modal.name),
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
      port: %{label: "Port", key: :port, value: Integer.to_string(modal.port), type: :text},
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
        value: String.duplicate("*", String.length(modal.password)),
        type: :password
      },
      ssl: %{
        label: "SSL Mode",
        key: :ssl,
        value: if(modal.ssl, do: "Enabled", else: "Disabled"),
        type: :toggle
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
        value: Integer.to_string(modal.ssh_port || 22),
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
        value: String.duplicate("*", String.length(modal.ssh_password || "")),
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
        type: :text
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
          modal.ssh_host,
          modal.ssh_username,
          modal.ssh_password,
          modal.ssh_identity_file
        ],
        &EnvResolver.has_env_placeholder?/1
      )

    status_message =
      modal.status_message ||
        if(has_env_vars?,
          do: "🌿 Env placeholders (${VAR}) detected — resolved dynamically at connect time",
          else: nil
        )

    %{
      title: "CONNECTION PROFILE (" <> String.upcase(Atom.to_string(modal.driver)) <> ")",
      area: area,
      focused_field: modal.focused_field,
      fields: Enum.map(visible_fields_list, &Map.fetch!(all_field_defs, &1)),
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
