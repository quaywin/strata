defmodule Strata.SSHProfile do
  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          host: String.t(),
          port: integer(),
          username: String.t() | nil,
          password: String.t() | nil,
          identity_file: String.t() | nil,
          passphrase: String.t() | nil,
          strict_host_key: boolean()
        }

  defstruct [
    :id,
    :name,
    :host,
    port: 22,
    username: nil,
    password: nil,
    identity_file: nil,
    passphrase: nil,
    strict_host_key: false
  ]
end
