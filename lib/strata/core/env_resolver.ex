defmodule Strata.Core.EnvResolver do
  @moduledoc """
  Resolves `${ENV_VAR}` placeholders in `ConnectionProfile` and `SSHProfile` fields
  at runtime without mutating stored credentials on disk.
  """

  alias Strata.{ConnectionProfile, SSHProfile}

  @env_var_re ~r/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/

  @doc """
  Resolves `${VAR}` references in a string using `System.get_env/1`.
  Leaves unresolved placeholders intact unless `strict: true` is passed.
  """
  @spec resolve_string(String.t() | nil, keyword()) :: String.t() | nil
  def resolve_string(val, opts \\ [])
  def resolve_string(nil, _opts), do: nil

  def resolve_string(val, opts) when is_binary(val) do
    strict? = Keyword.get(opts, :strict, false)

    Regex.replace(@env_var_re, val, fn full, var_name ->
      case System.get_env(var_name) do
        nil -> if strict?, do: "", else: full
        resolved -> resolved
      end
    end)
  end

  def resolve_string(val, _opts), do: val

  @doc """
  Returns true if `val` contains at least one `${VAR}` placeholder.
  """
  @spec has_env_placeholder?(term()) :: boolean()
  def has_env_placeholder?(val) when is_binary(val), do: Regex.match?(@env_var_re, val)
  def has_env_placeholder?(_), do: false

  @doc """
  Resolves `${VAR}` placeholders across a `%ConnectionProfile{}` (including inline `:ssh` map).
  """
  @spec resolve_profile(ConnectionProfile.t()) :: ConnectionProfile.t()
  def resolve_profile(%ConnectionProfile{} = profile) do
    resolved_port =
      case profile.port do
        p when is_binary(p) ->
          case Integer.parse(to_string(resolve_string(p))) do
            {num, ""} -> num
            _ -> profile.port
          end

        other ->
          other
      end

    resolved_ssh =
      case profile.ssh do
        %{} = ssh ->
          ssh
          |> Map.update(:host, nil, &resolve_string/1)
          |> Map.update(:username, nil, &resolve_string/1)
          |> Map.update(:password, nil, &resolve_string/1)
          |> Map.update(:identity_file, nil, &resolve_string/1)
          |> then(fn s ->
            if Map.has_key?(s, :passphrase),
              do: Map.update(s, :passphrase, nil, &resolve_string/1),
              else: s
          end)

        other ->
          other
      end

    resolved_options =
      case profile.options do
        %{} = opts ->
          if is_binary(Map.get(opts, :cacertfile)),
            do: Map.update(opts, :cacertfile, nil, &resolve_string/1),
            else: opts

        other ->
          other
      end

    %{
      profile
      | host: resolve_string(profile.host),
        port: resolved_port,
        database: resolve_string(profile.database),
        username: resolve_string(profile.username),
        password: resolve_string(profile.password),
        ssh: resolved_ssh,
        options: resolved_options
    }
  end

  @doc """
  Resolves `${VAR}` placeholders across an `%SSHProfile{}`.
  """
  @spec resolve_ssh_profile(SSHProfile.t()) :: SSHProfile.t()
  def resolve_ssh_profile(%SSHProfile{} = ssh) do
    %{
      ssh
      | host: resolve_string(ssh.host),
        username: resolve_string(ssh.username),
        password: resolve_string(ssh.password),
        identity_file: resolve_string(ssh.identity_file),
        passphrase: resolve_string(ssh.passphrase)
    }
  end
end
