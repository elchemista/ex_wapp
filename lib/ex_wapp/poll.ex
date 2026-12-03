defmodule ExWapp.Poll do
  @moduledoc """
  WhatsApp poll vote encryption and authentication. `decrypt_vote/4` returns the
  selected option names, including an empty list when a voter clears their vote.
  Supply the original poll details and the authenticated creator and voter JIDs.
  """
  alias ExWapp.Session.JIDUtils
  alias WAWebProtobufsE2E.{PollEncValue, PollVoteMessage}

  @doc false
  def valid?(%{name: name, options: options, max_selections: max}) do
    is_binary(name) and String.trim(name) != "" and is_list(options) and
      length(options) in 2..12 and Enum.all?(options, &(is_binary(&1) and String.trim(&1) != "")) and
      options == Enum.uniq(options) and is_integer(max) and max in 0..length(options)
  end

  def valid?(_), do: false

  @doc false
  def encrypt_vote(poll, id, creator, voter, choices) do
    with :ok <- validate_choices(poll, choices),
         {:ok, key, aad} <- vote_key(Map.get(poll, :secret), id, creator, voter) do
      hashes = Enum.map(choices, &:crypto.hash(:sha256, &1))
      {bytes, _size} = PollVoteMessage.encode!(%PollVoteMessage{selectedOptions: hashes})
      iv = :crypto.strong_rand_bytes(12)
      {cipher, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, bytes, aad, true)
      {:ok, %PollEncValue{encIV: iv, encPayload: cipher <> tag}}
    end
  end

  @spec decrypt_vote(map(), map(), String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, atom()}
  def decrypt_vote(
        %{secret: secret, options: options} = poll,
        %{id: id, iv: <<_::96>> = iv, ciphertext: bytes},
        creator,
        voter
      )
      when is_binary(bytes) and byte_size(bytes) >= 16 do
    size = byte_size(bytes) - 16
    <<cipher::binary-size(^size), tag::binary-size(16)>> = bytes

    with true <- valid?(poll),
         {:ok, key, aad} <- vote_key(secret, id, creator, voter),
         plaintext when is_binary(plaintext) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, cipher, aad, tag, false),
         {:ok, decoded} <- PollVoteMessage.decode(plaintext) do
      by_hash = Map.new(options, &{:crypto.hash(:sha256, &1), &1})
      selected = Enum.map(decoded.selectedOptions, &Map.get(by_hash, &1))
      with :ok <- validate_choices(poll, selected), do: {:ok, selected}
    else
      _ -> {:error, :invalid_poll_vote}
    end
  end

  def decrypt_vote(_, _, _, _), do: {:error, :invalid_poll_vote}

  defp validate_choices(poll, choices) do
    if valid?(poll) and is_list(choices) and choices == Enum.uniq(choices) and
         Enum.all?(choices, &(&1 in poll.options)) and
         (poll.max_selections == 0 or length(choices) <= poll.max_selections),
       do: :ok,
       else: {:error, :invalid_poll_choices}
  end

  defp vote_key(<<_::256>> = secret, id, creator, voter) when is_binary(id) and id != "" do
    creator = JIDUtils.strip_device(creator)
    voter = JIDUtils.strip_device(voter)

    if creator == "" or voter == "" do
      {:error, :missing_poll_identity}
    else
      prk = :crypto.mac(:hmac, :sha256, <<0::256>>, secret)
      key = :crypto.mac(:hmac, :sha256, prk, [id, creator, voter, "Poll Vote", <<1>>])
      {:ok, key, id <> <<0>> <> voter}
    end
  end

  defp vote_key(_, _, _, _), do: {:error, :invalid_poll_key}
end
