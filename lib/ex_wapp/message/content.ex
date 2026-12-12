defmodule ExWapp.Message.Content do
  @moduledoc """
  Canonical content contract for inbound WhatsApp messages.

  The struct is intentionally independent from transport and Signal details.
  Legacy message-map fields remain available at the publishing boundary while
  wrappers can consume this single typed value.
  """

  alias ExWapp.Media.Ref

  @type kind ::
          :poll
          | :poll_vote
          | :edit
          | :revoke
          | :album
          | :text
          | :media
          | :location
          | :contact
          | :event
          | :reaction
          | :protocol
          | :unsupported

  @enforce_keys [:kind]
  defstruct [
    :kind,
    :details,
    :album_id,
    :text,
    :media,
    :media_type,
    :location,
    :contact,
    :event,
    :reaction,
    :protocol_payload,
    spoiler?: false,
    bot_forwarded?: false,
    bot_invoke?: false,
    diagnostics: %{}
  ]

  @type t :: %__MODULE__{
          kind: kind(),
          details: map() | nil,
          album_id: String.t() | nil,
          text: binary() | nil,
          media: Ref.t() | nil,
          media_type: atom() | nil,
          location: map() | nil,
          contact: map() | nil,
          event: map() | nil,
          reaction: map() | nil,
          protocol_payload: binary() | nil,
          spoiler?: boolean(),
          bot_forwarded?: boolean(),
          bot_invoke?: boolean(),
          diagnostics: map()
        }

  @doc """
  Builds a canonical content value from one supported kind and its fields.
  """
  @spec new(kind(), keyword()) :: t()
  def new(kind, attrs \\ [])
      when kind in [
             :poll,
             :poll_vote,
             :edit,
             :revoke,
             :album,
             :text,
             :media,
             :location,
             :contact,
             :event,
             :reaction,
             :protocol,
             :unsupported
           ] and
             is_list(attrs) do
    struct!(__MODULE__, Keyword.put(attrs, :kind, kind))
  end

  @doc """
  Adapts an already-normalized legacy message map to the canonical contract.
  """
  @spec from_legacy(map()) :: t()
  def from_legacy(%{content: %__MODULE__{} = content}), do: content

  def from_legacy(message_data) when is_map(message_data) do
    diagnostics = legacy_diagnostics(message_data)

    content =
      cond do
        legacy_protocol?(message_data) ->
          protocol_content(message_data, diagnostics)

        legacy_unsupported?(message_data) ->
          unsupported_content(message_data, diagnostics)

        match?(%Ref{}, Map.get(message_data, :media)) ->
          media = Map.fetch!(message_data, :media)
          media_content(message_data, media, diagnostics)

        true ->
          structured_content(message_data, diagnostics)
      end

    with_metadata(content, message_data)
  end

  @doc false
  @spec with_metadata(t(), map()) :: t()
  def with_metadata(%__MODULE__{} = content, fields) do
    %{
      content
      | spoiler?: Map.get(fields, :spoiler?) == true,
        bot_forwarded?: Map.get(fields, :bot_forwarded?) == true,
        bot_invoke?: Map.get(fields, :bot_invoke?) == true,
        album_id: Map.get(fields, :album_id)
    }
  end

  @spec legacy_protocol?(map()) :: boolean()
  defp legacy_protocol?(message_data) do
    Map.get(message_data, :message_content_type) == :protocol
  end

  @spec legacy_unsupported?(map()) :: boolean()
  defp legacy_unsupported?(message_data) do
    match?({:error, _}, Map.get(message_data, :decrypt_status)) or
      Map.get(message_data, :placeholder_unavailable) == true
  end

  @spec protocol_content(map(), map()) :: t()
  defp protocol_content(message_data, diagnostics) do
    new(:protocol,
      text: Map.get(message_data, :text),
      protocol_payload: Map.get(message_data, :protocol_payload),
      diagnostics: diagnostics
    )
  end

  @spec unsupported_content(map(), map()) :: t()
  defp unsupported_content(message_data, diagnostics) do
    new(:unsupported,
      text: Map.get(message_data, :text),
      diagnostics: diagnostics
    )
  end

  @spec media_content(map(), Ref.t(), map()) :: t()
  defp media_content(message_data, media, diagnostics) do
    new(:media,
      text: Map.get(message_data, :text),
      media: media,
      media_type: Map.get(message_data, :media_type) || media.type,
      diagnostics: diagnostics
    )
  end

  @spec structured_content(map(), map()) :: t()
  defp structured_content(%{content_type: type, details: details}, diagnostics)
       when type in [:poll, :poll_vote, :edit, :revoke, :album],
       do: new(type, details: details, diagnostics: diagnostics)

  defp structured_content(message_data, diagnostics) do
    cond do
      is_map(Map.get(message_data, :location)) ->
        new(:location,
          text: Map.get(message_data, :text),
          location: Map.get(message_data, :location),
          diagnostics: diagnostics
        )

      is_map(Map.get(message_data, :contact)) ->
        new(:contact,
          text: Map.get(message_data, :text),
          contact: Map.get(message_data, :contact),
          diagnostics: diagnostics
        )

      is_map(Map.get(message_data, :reaction)) ->
        new(:reaction, reaction: Map.get(message_data, :reaction), diagnostics: diagnostics)

      is_map(Map.get(message_data, :event)) ->
        new(:event,
          text: Map.get(message_data, :text),
          event: Map.get(message_data, :event),
          diagnostics: diagnostics
        )

      is_binary(Map.get(message_data, :text)) ->
        new(:text,
          text: Map.get(message_data, :text),
          diagnostics: diagnostics
        )

      true ->
        new(:unsupported, diagnostics: diagnostics)
    end
  end

  @doc """
  Converts canonical content to the existing message-map fields.
  """
  @spec to_legacy(t()) :: map()
  def to_legacy(%__MODULE__{} = content) do
    fields = legacy_fields(content)

    fields =
      if Map.get(content, :album_id),
        do: Map.put(fields, :album_id, content.album_id),
        else: fields

    Enum.reduce([:spoiler?, :bot_forwarded?, :bot_invoke?], fields, fn flag, acc ->
      if Map.get(content, flag), do: Map.put(acc, flag, true), else: acc
    end)
  end

  defp legacy_fields(%__MODULE__{kind: type, details: details})
       when type in [:poll, :poll_vote, :edit, :revoke, :album],
       do: %{content_type: type, details: details, message_content_type: :user_message}

  defp legacy_fields(%__MODULE__{kind: :text} = content) do
    %{text: content.text, message_content_type: :user_message}
  end

  defp legacy_fields(%__MODULE__{kind: :media} = content) do
    %{
      text: content.text,
      media: content.media,
      media_type: content.media_type,
      content_type: content.media_type,
      message_content_type: :user_message
    }
  end

  defp legacy_fields(%__MODULE__{kind: :location} = content) do
    %{
      text: content.text,
      location: content.location,
      content_type: :location,
      message_content_type: :user_message
    }
  end

  defp legacy_fields(%__MODULE__{kind: :contact} = content) do
    %{
      text: content.text,
      contact: content.contact,
      content_type: :contact,
      message_content_type: :user_message
    }
  end

  defp legacy_fields(%__MODULE__{kind: :event} = content) do
    %{
      text: content.text,
      event: content.event,
      content_type: :event,
      message_content_type: :user_message
    }
  end

  defp legacy_fields(%__MODULE__{kind: :reaction} = content) do
    %{
      text: nil,
      reaction: content.reaction,
      content_type: :reaction,
      message_content_type: :user_message
    }
  end

  defp legacy_fields(%__MODULE__{kind: :protocol} = content) do
    %{
      text: content.text,
      message_content_type: :protocol,
      protocol_payload: content.protocol_payload
    }
  end

  defp legacy_fields(%__MODULE__{kind: :unsupported} = content) do
    %{
      text: content.text,
      message_content_type: :unsupported,
      unsupported_content: content.diagnostics
    }
  end

  @spec legacy_diagnostics(map()) :: map()
  defp legacy_diagnostics(message_data) do
    %{
      decrypt_status: Map.get(message_data, :decrypt_status),
      encrypted: Map.get(message_data, :encrypted, false),
      enc_type: Map.get(message_data, :enc_type),
      placeholder_unavailable: Map.get(message_data, :placeholder_unavailable, false)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == false end)
    |> Map.new()
  end
end
