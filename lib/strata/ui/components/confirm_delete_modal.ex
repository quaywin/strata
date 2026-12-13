defmodule Strata.UI.Components.ConfirmDeleteModal do
  @moduledoc """
  Confirmation modal displayed before deleting a saved database connection profile.
  """

  @behaviour Strata.UI.Modal

  defstruct type: :confirm_delete_connection,
            title: "CONFIRM DELETE",
            profile_id: nil,
            profile_name: nil,
            content: ""

  @type t :: %__MODULE__{
          type: :confirm_delete_connection,
          title: String.t(),
          profile_id: String.t() | nil,
          profile_name: String.t() | nil,
          content: String.t()
        }

  @doc "Builds a delete confirmation modal for `profile`."
  @spec new(map()) :: t()
  def new(profile) do
    %__MODULE__{
      profile_id: profile.id,
      profile_name: profile.name,
      content:
        "\n  Delete connection '#{profile.name}'?\n\n  All cached schema/table state for this profile will be cleared.\n\n  [y / enter] Confirm Delete    [n / esc] Cancel"
    }
  end

  @impl Strata.UI.Modal
  def modal_dims(_modal, _window_size), do: {68, 9}
end
