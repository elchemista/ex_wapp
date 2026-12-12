defmodule ExWapp.Store.MessageCursor do
  @moduledoc false

  @type t :: {non_neg_integer(), String.t()}

  # Keep only the sort key. A lazy history stream must not retain an entire
  # message (including media and raw payloads) just to remember its position.
  @spec normalize(term()) :: t() | nil | :invalid
  def normalize(nil), do: nil
  def normalize(%{timestamp: timestamp, id: id}), do: normalize({timestamp, id})

  def normalize({timestamp, id})
      when is_integer(timestamp) and timestamp >= 0 and is_binary(id) and id != "",
      do: {timestamp, id}

  def normalize(_), do: :invalid
end
