defmodule Strata.Core.ConnectionEnv do
  @moduledoc """
  Connection environment classification (`:none`, `:local`, `:dev`, `:staging`, `:prod`)
  used for Sidebar/Tab visual badges, colors, and production safety hints.
  """

  alias Strata.ConnectionProfile

  @type env :: :none | :local | :dev | :staging | :prod

  @all [:none, :local, :dev, :staging, :prod]

  @doc "Returns all supported environment tag atoms in display order."
  @spec all() :: [env()]
  def all, do: @all

  @doc "Normalizes an atom or string into a canonical environment tag."
  @spec normalize(term()) :: env()
  def normalize(val) when val in @all, do: val

  def normalize(val) when is_binary(val) do
    case String.downcase(String.trim(val)) do
      "local" -> :local
      "loc" -> :local
      "dev" -> :dev
      "development" -> :dev
      "staging" -> :staging
      "stage" -> :staging
      "stg" -> :staging
      "prod" -> :prod
      "production" -> :prod
      "prd" -> :prod
      _ -> :none
    end
  end

  def normalize(_), do: :none

  @doc "Extracts and normalizes `:environment` from a `%ConnectionProfile{}` or map."
  @spec get(ConnectionProfile.t() | map() | nil) :: env()
  def get(nil), do: :none

  def get(%{options: opts}) when is_map(opts) do
    raw = Map.get(opts, :environment) || Map.get(opts, "environment")
    normalize(raw)
  end

  def get(_), do: :none

  @doc "Returns human-readable label for the given environment tag."
  @spec label(env()) :: String.t()
  def label(:local), do: "Local"
  def label(:dev), do: "Dev"
  def label(:staging), do: "Staging"
  def label(:prod), do: "Prod"
  def label(_), do: "None"

  @doc "Returns compact pure-ASCII badge text for Sidebar/Tabs, or `nil` for `:none`."
  @spec badge(env()) :: String.t() | nil
  def badge(:local), do: "[LOC]"
  def badge(:dev), do: "[DEV]"
  def badge(:staging), do: "[STG]"
  def badge(:prod), do: "[PROD]"
  def badge(_), do: nil

  @doc "Returns terminal foreground color atom for the given environment tag."
  @spec color(env()) :: atom() | nil
  def color(:prod), do: :red
  def color(:staging), do: :yellow
  def color(:dev), do: :green
  def color(:local), do: :cyan
  def color(_), do: nil
end
