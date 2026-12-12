defmodule ExWapp.Store.MessageTable do
  @moduledoc """
  Indexed message storage used by the built-in store adapters.

  Chat metadata and message payloads deliberately live in different tables.
  A chat can therefore be listed or updated without copying its whole history
  onto the caller process heap. Message streams walk the ordered ETS table one
  record at a time and only materialize a list when a caller explicitly asks
  for a paginated list or a complete snapshot.

  Custom ExWapp.Store adapters do not need to use this module. They can
  implement the message callbacks directly with a database cursor.
  """

  alias ExWapp.Store.MessageCursor

  @max_timestamp 18_446_744_073_709_551_615
  # Unbounded by default: how much history is worth keeping is the host's call,
  # not this module's, and a library that silently forgets a caller's data is
  # worse than one that costs more than it should.
  @default_max_per_chat :all

  defstruct [
    :table,
    :index_table,
    :id_index_table,
    :dirty_table,
    :count_table,
    max_per_chat: @default_max_per_chat
  ]

  @type order :: :newest_first | :oldest_first
  @type t :: %__MODULE__{
          table: :ets.tid(),
          index_table: :ets.tid(),
          id_index_table: :ets.tid(),
          dirty_table: :ets.tid() | nil,
          count_table: :ets.tid(),
          max_per_chat: pos_integer() | :all
        }

  @doc """
  Creates an empty message table and imports optional initial messages.

  Initial data is a map keyed by chat JID. Duplicate message IDs are replaced
  by the last value imported.

  `:max_per_chat` bounds how much history a chat keeps, oldest dropped first;
  `:all`, the default, keeps everything.

  Bounding it is worth considering for any host that does not read old messages
  back. The built-in file adapter re-encodes its whole snapshot on every write,
  so unbounded history makes each arriving message cost more than the last one
  did — the price of storing a conversation grows with the conversation. What the
  window has to stay above is the library's own reads: finding a payload to
  resend after a rejection, recognising a redelivery, matching a media retry.
  Those all look at recent traffic, so a few hundred is generous; anything older
  is being kept for the host's benefit, not the protocol's.
  """
  @spec new(map(), keyword()) :: t()
  def new(initial_messages \\ %{}, opts \\ []) do
    message_store = %__MODULE__{
      table:
        :ets.new(:ex_wapp_messages, [
          :ordered_set,
          :public,
          :compressed,
          read_concurrency: true
        ]),
      index_table:
        :ets.new(:ex_wapp_message_index, [
          :set,
          :public,
          :compressed,
          read_concurrency: true
        ]),
      id_index_table:
        :ets.new(:ex_wapp_message_ids, [:bag, :public, :compressed, read_concurrency: true]),
      dirty_table:
        if(Keyword.get(opts, :track_changes, false),
          do: :ets.new(:ex_wapp_message_dirty, [:set, :public]),
          else: nil
        ),
      count_table:
        :ets.new(:ex_wapp_message_counts, [
          :set,
          :public,
          write_concurrency: true
        ]),
      max_per_chat:
        normalize_max_per_chat(Keyword.get(opts, :max_per_chat, @default_max_per_chat))
    }

    Enum.each(normalize_initial_messages(initial_messages), fn {jid, messages} ->
      upsert(message_store, jid, messages)
    end)

    message_store
  end

  defp normalize_max_per_chat(:all), do: :all
  defp normalize_max_per_chat(max) when is_integer(max) and max > 0, do: max
  defp normalize_max_per_chat(nil), do: @default_max_per_chat
  defp normalize_max_per_chat(:default), do: @default_max_per_chat

  defp normalize_max_per_chat(other) do
    require Logger

    Logger.warning(
      "[STORE] Ignoring invalid :max_messages_per_chat #{inspect(other)}; " <>
        "keeping #{inspect(@default_max_per_chat)}"
    )

    @default_max_per_chat
  end

  @doc """
  Separates message payloads from persisted chat metadata.

  It understands both the current top-level :chat_messages snapshot and the
  legacy %ExWapp.Chat{messages: [...]} representation. The returned data no
  longer contains either representation.
  """
  @spec extract(map()) :: {map(), map()}
  def extract(data) when is_map(data) do
    persisted_messages = normalize_initial_messages(Map.get(data, :chat_messages, %{}))
    chats = Map.get(data, :chats, %{})

    {clean_chats, legacy_messages} =
      Enum.reduce(chats, {%{}, %{}}, fn {jid, chat}, {chat_acc, message_acc} ->
        messages = if is_map(chat), do: Map.get(chat, :messages, []), else: []
        clean_chat = strip_legacy_messages(chat)

        {
          Map.put(chat_acc, jid, clean_chat),
          maybe_put_initial_messages(message_acc, jid, messages)
        }
      end)

    clean_data = Map.delete(data, :chat_messages)

    clean_data =
      if Map.has_key?(data, :chats) do
        Map.put(clean_data, :chats, clean_chats)
      else
        clean_data
      end

    {clean_data, Map.merge(persisted_messages, legacy_messages, &merge_message_lists/3)}
  end

  @doc """
  Inserts or replaces messages for a chat by message ID.
  """
  @spec upsert(t(), String.t(), [map()]) :: :ok
  def upsert(%__MODULE__{} = message_store, jid, messages)
      when is_binary(jid) and is_list(messages) do
    upsert_count(message_store, jid, messages)
    :ok
  end

  def upsert(%__MODULE__{}, _jid, _messages), do: :ok

  @doc false
  @spec upsert_count(t(), String.t(), [map()]) :: non_neg_integer()
  def upsert_count(%__MODULE__{} = message_store, jid, messages)
      when is_binary(jid) and is_list(messages) do
    changed =
      Enum.reduce(messages, 0, fn message, count ->
        count + upsert_one(message_store, jid, message)
      end)

    trim_chat(message_store, jid)
    changed
  end

  def upsert_count(%__MODULE__{}, _jid, _messages), do: 0

  @doc """
  Returns a lazy stream over messages for one chat.

  The table is not read until the stream is enumerated. Supported options are
  :order, :cursor, :offset, and :limit. A cursor resumes exclusively after
  the given message or {timestamp, id} in the requested order. The default
  stream is newest first and unbounded.
  """
  @spec stream(t(), String.t(), keyword()) :: Enumerable.t()
  def stream(%__MODULE__{} = message_store, jid, opts \\ []) when is_binary(jid) do
    order = normalize_order(Keyword.get(opts, :order, :newest_first))
    offset = normalize_offset(Keyword.get(opts, :offset, 0))
    limit = normalize_limit(Keyword.get(opts, :limit, :all))

    cursor = start_key(jid, order, MessageCursor.normalize(opts[:cursor]))

    Stream.resource(
      fn -> {cursor, offset, limit} end,
      &next_stream_item(message_store.table, jid, order, &1),
      fn _state -> :ok end
    )
    |> Stream.map(& &1)
  end

  defp start_key(jid, :oldest_first, nil), do: {jid, -1, ""}
  defp start_key(jid, :newest_first, nil), do: {jid, @max_timestamp + 1, ""}
  defp start_key(jid, _order, {timestamp, id}), do: {jid, timestamp, id}
  defp start_key(_jid, _order, :invalid), do: :invalid

  @doc """
  Materializes a requested message page.
  """
  @spec list(t(), String.t(), keyword()) :: [map()]
  def list(%__MODULE__{} = message_store, jid, opts \\ []) do
    opts = Keyword.put_new(opts, :limit, 50)
    message_store |> stream(jid, opts) |> Enum.to_list()
  end

  @doc """
  Finds a message by chat JID and message ID.
  """
  @spec find(t(), String.t(), String.t()) :: map() | nil
  def find(%__MODULE__{} = message_store, jid, message_id)
      when is_binary(jid) and is_binary(message_id) do
    with [{{^jid, ^message_id}, key}] <-
           :ets.lookup(message_store.index_table, {jid, message_id}),
         [{^key, message}] <- :ets.lookup(message_store.table, key) do
      message
    else
      _ -> nil
    end
  end

  def find(%__MODULE__{}, _jid, _message_id), do: nil

  @doc """
  Finds the first message with an ID across all chats.
  """
  @spec find_by_id(t(), String.t()) :: {String.t(), map()} | nil
  def find_by_id(%__MODULE__{} = message_store, message_id) when is_binary(message_id) do
    message_store.id_index_table
    |> :ets.lookup(message_id)
    |> Enum.find_value(fn {^message_id, jid} ->
      case find(message_store, jid, message_id) do
        nil -> nil
        message -> {jid, message}
      end
    end)
  end

  def find_by_id(%__MODULE__{}, _message_id), do: nil

  @doc """
  Updates the status of one stored message.
  """
  @spec update_status(t(), String.t(), String.t(), atom()) :: :ok
  def update_status(%__MODULE__{} = message_store, jid, message_id, status) do
    update_status_count(message_store, jid, message_id, status)
    :ok
  end

  @doc false
  @spec update_status_count(t(), String.t(), String.t(), atom()) :: non_neg_integer()
  def update_status_count(%__MODULE__{} = message_store, jid, message_id, status) do
    with [{{^jid, ^message_id}, key}] <-
           :ets.lookup(message_store.index_table, {jid, message_id}),
         [{^key, message}] <- :ets.lookup(message_store.table, key) do
      update_stored_status(message_store, jid, message_id, key, message, status)
    else
      _ -> 0
    end
  end

  defp update_stored_status(message_store, jid, message_id, key, message, status) do
    if keep_status?(Map.get(message, :status), status) do
      0
    else
      replace_status(message_store, jid, message_id, key, message, status)
    end
  end

  defp keep_status?(current, status) do
    current == status or
      (current == :read and status != :read) or
      (current in [:received, :delivered] and status in [:failed, :pending, :sent])
  end

  defp replace_status(message_store, jid, message_id, key, message, status) do
    updated = Map.put(message, :status, status)
    match = [{{key, :"$1"}, [{:"=:=", :"$1", {:const, message}}], [{:const, {key, updated}}]}]

    case :ets.select_replace(message_store.table, match) do
      1 ->
        mark_dirty(message_store, jid, message_id)
        1

      0 ->
        # Another receipt won the race; re-read before changing its verdict.
        update_status_count(message_store, jid, message_id, status)
    end
  end

  @doc """
  Updates every stored message matching an ID.
  """
  @spec update_status_by_id(t(), String.t(), atom()) :: :ok
  def update_status_by_id(%__MODULE__{} = message_store, message_id, status)
      when is_binary(message_id) do
    update_status_by_id_count(message_store, message_id, status)
    :ok
  end

  def update_status_by_id(%__MODULE__{}, _message_id, _status), do: :ok

  @doc false
  @spec update_status_by_id_count(t(), String.t(), atom()) :: non_neg_integer()
  def update_status_by_id_count(%__MODULE__{} = message_store, message_id, status)
      when is_binary(message_id) do
    message_store.id_index_table
    |> :ets.lookup(message_id)
    |> Enum.reduce(0, fn {^message_id, jid}, count ->
      count + update_status_count(message_store, jid, message_id, status)
    end)
  end

  def update_status_by_id_count(%__MODULE__{}, _message_id, _status), do: 0

  @doc """
  Deletes selected messages after an application has durably persisted them.
  """
  @spec delete(t(), String.t(), [String.t()]) :: :ok
  def delete(%__MODULE__{} = message_store, jid, message_ids)
      when is_binary(jid) and is_list(message_ids) do
    delete_count(message_store, jid, message_ids)
    :ok
  end

  def delete(%__MODULE__{}, _jid, _message_ids), do: :ok

  @doc false
  @spec delete_count(t(), String.t(), [String.t()]) :: non_neg_integer()
  def delete_count(%__MODULE__{} = message_store, jid, message_ids)
      when is_binary(jid) and is_list(message_ids) do
    Enum.reduce(message_ids, 0, fn message_id, count ->
      case :ets.take(message_store.index_table, {jid, message_id}) do
        [{{^jid, ^message_id}, key}] ->
          :ets.delete(message_store.table, key)
          :ets.delete_object(message_store.id_index_table, {message_id, jid})
          mark_dirty(message_store, jid, message_id)
          bump_count(message_store, jid, -1)
          count + 1

        _ ->
          count
      end
    end)
  end

  def delete_count(%__MODULE__{}, _jid, _message_ids), do: 0

  @doc """
  Deletes all messages for one chat.
  """
  @spec delete_chat(t(), String.t()) :: :ok
  def delete_chat(%__MODULE__{} = message_store, jid) when is_binary(jid) do
    delete_chat_count(message_store, jid)
    :ok
  end

  def delete_chat(%__MODULE__{}, _jid), do: :ok

  @doc false
  @spec delete_chat_count(t(), String.t()) :: non_neg_integer()
  def delete_chat_count(%__MODULE__{} = message_store, jid) when is_binary(jid) do
    Enum.each(stream(message_store, jid), fn message ->
      mark_dirty(message_store, jid, message.id)
      :ets.delete_object(message_store.id_index_table, {message.id, jid})
    end)

    deleted =
      :ets.select_delete(message_store.table, [
        {{{jid, :_, :_}, :_}, [], [true]}
      ])

    :ets.select_delete(message_store.index_table, [
      {{{jid, :_}, :_}, [], [true]}
    ])

    # The per-chat counter drives trimming, so leaving it behind would make the
    # window believe an emptied chat is still full: every message arriving after
    # a delete would be trimmed away as excess the moment it landed.
    :ets.delete(message_store.count_table, jid)

    deleted
  end

  def delete_chat_count(%__MODULE__{}, _jid), do: 0

  @doc """
  Returns a complete, newest-first snapshot grouped by chat JID.

  This intentionally materializes all messages and is reserved for explicit
  backup/export operations.
  """
  @spec snapshot(t()) :: %{optional(String.t()) => [map()]}
  def snapshot(%__MODULE__{} = message_store) do
    :ets.foldl(
      fn {{jid, _timestamp, _id}, message}, acc ->
        Map.update(acc, jid, [message], &[message | &1])
      end,
      %{},
      message_store.table
    )
  end

  @doc """
  Removes all indexed messages.
  """
  @spec clear(t()) :: :ok
  def clear(%__MODULE__{} = message_store) do
    :ets.foldl(
      fn {{jid, id}, _key}, :ok ->
        mark_dirty(message_store, jid, id)
        :ok
      end,
      :ok,
      message_store.index_table
    )

    :ets.delete_all_objects(message_store.id_index_table)
    :ets.delete_all_objects(message_store.table)
    :ets.delete_all_objects(message_store.index_table)
    :ets.delete_all_objects(message_store.count_table)
    :ok
  end

  defp upsert_one(message_store, jid, message) when is_map(message) do
    case Map.get(message, :id) do
      message_id when is_binary(message_id) and message_id != "" ->
        replaced? = delete_previous_key(message_store, jid, message_id)

        timestamp = normalize_timestamp(Map.get(message, :timestamp))
        key = {jid, timestamp, message_id}
        normalized_message = Map.put(message, :timestamp, timestamp)

        :ets.insert(message_store.table, {key, normalized_message})
        :ets.insert(message_store.index_table, {{jid, message_id}, key})
        :ets.insert(message_store.id_index_table, {message_id, jid})
        mark_dirty(message_store, jid, message_id)
        unless replaced?, do: bump_count(message_store, jid, 1)
        1

      _ ->
        0
    end
  end

  defp upsert_one(_message_store, _jid, _message), do: 0

  defp delete_previous_key(message_store, jid, message_id) do
    case :ets.lookup(message_store.index_table, {jid, message_id}) do
      [{{^jid, ^message_id}, old_key}] ->
        :ets.delete(message_store.table, old_key)
        true

      _ ->
        false
    end
  end

  defp trim_chat(%__MODULE__{max_per_chat: :all}, _jid), do: :ok

  defp trim_chat(%__MODULE__{max_per_chat: max} = message_store, jid) do
    drop_oldest(message_store, jid, chat_count(message_store, jid) - max)
  end

  defp drop_oldest(_message_store, _jid, excess) when excess <= 0, do: :ok

  defp drop_oldest(message_store, jid, excess) do
    # All keys for one chat are contiguous under the JID, and timestamps are
    # normalized to non-negative, so this cursor sits just below the chat's
    # oldest entry whatever it happens to be.
    case :ets.next(message_store.table, {jid, -1, ""}) do
      {^jid, _timestamp, message_id} = key ->
        :ets.delete(message_store.table, key)
        :ets.delete(message_store.index_table, {jid, message_id})
        :ets.delete_object(message_store.id_index_table, {message_id, jid})
        mark_dirty(message_store, jid, message_id)
        bump_count(message_store, jid, -1)
        drop_oldest(message_store, jid, excess - 1)

      _end_or_other_chat ->
        :ok
    end
  end

  defp bump_count(message_store, jid, delta) do
    :ets.update_counter(message_store.count_table, jid, delta, {jid, 0})
  end

  defp chat_count(message_store, jid) do
    case :ets.lookup(message_store.count_table, jid) do
      [{^jid, count}] -> count
      [] -> 0
    end
  end

  defp next_stream_item(_table, _jid, _order, {_, _, 0} = state), do: {:halt, state}
  defp next_stream_item(_table, _jid, _order, {:invalid, _, _} = state), do: {:halt, state}

  defp next_stream_item(table, jid, order, {cursor, skip, remaining} = state) do
    case next_lookup(table, jid, order, cursor, skip) do
      {{^jid, _timestamp, _id} = key, [{object_key, message}]} when object_key == key ->
        {[message], {key, 0, decrement_remaining(remaining)}}

      _end_or_next_chat ->
        {:halt, state}
    end
  rescue
    ArgumentError -> {:halt, state}
  end

  defp next_lookup(table, _jid, :oldest_first, cursor, 0), do: :ets.next_lookup(table, cursor)
  defp next_lookup(table, _jid, :newest_first, cursor, 0), do: :ets.prev_lookup(table, cursor)

  # Walk only keys for an offset. Looking up each skipped row decompresses
  # its payload and copies it onto the reader's heap.
  defp next_lookup(table, jid, order, cursor, skip) do
    key = if order == :oldest_first, do: :ets.next(table, cursor), else: :ets.prev(table, cursor)

    case key do
      {^jid, _, _} -> next_lookup(table, jid, order, key, skip - 1)
      _ -> :end_of_chat
    end
  end

  defp mark_dirty(%{dirty_table: nil}, _jid, _id), do: :ok
  defp mark_dirty(%{dirty_table: table}, jid, id), do: :ets.insert(table, {{jid, id}})

  defp decrement_remaining(:all), do: :all
  defp decrement_remaining(remaining), do: remaining - 1

  defp normalize_order(:oldest_first), do: :oldest_first
  defp normalize_order(_), do: :newest_first

  defp normalize_offset(offset) when is_integer(offset) and offset >= 0, do: offset
  defp normalize_offset(_), do: 0

  defp normalize_limit(:all), do: :all
  defp normalize_limit(limit) when is_integer(limit) and limit >= 0, do: limit
  defp normalize_limit(_), do: :all

  defp normalize_timestamp(timestamp)
       when is_integer(timestamp) and timestamp >= 0 and timestamp <= @max_timestamp,
       do: timestamp

  defp normalize_timestamp(timestamp) when is_integer(timestamp) and timestamp > @max_timestamp,
    do: @max_timestamp

  defp normalize_timestamp(_), do: 0

  defp normalize_initial_messages(messages) when is_map(messages) do
    Enum.reduce(messages, %{}, fn
      {jid, values}, acc when is_binary(jid) and is_list(values) -> Map.put(acc, jid, values)
      _, acc -> acc
    end)
  end

  defp normalize_initial_messages(_), do: %{}

  defp maybe_put_initial_messages(acc, jid, messages)
       when is_binary(jid) and is_list(messages) and messages != [],
       do: Map.put(acc, jid, messages)

  defp maybe_put_initial_messages(acc, _jid, _messages), do: acc

  defp merge_message_lists(_jid, left, right), do: left ++ right

  defp strip_legacy_messages(%{__struct__: ExWapp.Chat} = chat) do
    attrs =
      chat
      |> Map.delete(:__struct__)
      |> Map.delete(:messages)

    struct(ExWapp.Chat, attrs)
  end

  defp strip_legacy_messages(chat) when is_map(chat), do: Map.delete(chat, :messages)
  defp strip_legacy_messages(chat), do: chat
end
