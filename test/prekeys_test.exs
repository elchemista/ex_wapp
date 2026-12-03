defmodule ExWapp.Session.Outbound.PrekeysTest do
  use ExUnit.Case, async: true

  alias ExWapp.Session.Outbound.Prekeys
  alias ExWapp.Signal.SessionStore

  test "selects missing and forced-identity devices while keeping fresh sessions" do
    now_ms = 1_000_000
    fresh = "15550001111:5@s.whatsapp.net"
    missing = "15550001111:7@s.whatsapp.net"
    own = "15550002222:9@s.whatsapp.net"

    signal_sessions =
      SessionStore.new()
      |> Map.put(:sessions, %{fresh => %{}, own => %{}})
      |> Map.put(:session_touched_at_ms, %{fresh => now_ms, own => now_ms})

    assert Prekeys.devices_needing_prekeys(
             signal_sessions,
             [fresh, missing, own],
             [own],
             %{},
             60_000,
             now_ms
           ) == [missing, own]
  end

  test "expands a recipient prekey refresh to every known recipient device" do
    recipient = "15550001111@s.whatsapp.net"
    recipient_device = "15550001111:5@s.whatsapp.net"
    second_recipient_device = "15550001111:7@s.whatsapp.net"
    own_device = "15550002222:9@s.whatsapp.net"

    assert Prekeys.expand_recipient_identity_targets(
             [recipient_device, own_device],
             [recipient, recipient_device, second_recipient_device]
           ) == [
             recipient,
             recipient_device,
             second_recipient_device,
             own_device
           ]
  end

  test "reports only requested devices without returned bundles" do
    returned = "15550001111:5@s.whatsapp.net"
    missing = "15550001111:7@s.whatsapp.net"

    assert Prekeys.missing_bundle_targets(
             [returned, missing],
             %{returned => %{registration_id: 42}}
           ) == [missing]
  end

  test "preserves the empty bundle bootstrap error" do
    assert Prekeys.create_sessions_for_bundles(
             SessionStore.new(),
             "15550001111@s.whatsapp.net",
             [],
             :local_identity,
             42,
             %{}
           ) == {:error, :no_sessions_created}
  end

  test "falls back to a direct recipient fetch when the batch request fails" do
    recipient = "15550001111@s.whatsapp.net"
    signal_sessions = SessionStore.new()

    fetch_many = fn [^recipient], ^signal_sessions ->
      {:error, :batch_failed}
    end

    fetch_one = fn ^recipient, ^signal_sessions ->
      {:ok, signal_sessions, %{recipient => %{registration_id: 42}}}
    end

    assert {^signal_sessions, bundles} =
             Prekeys.fetch_direct(
               [recipient],
               signal_sessions,
               recipient,
               fetch_many,
               fetch_one
             )

    assert Map.has_key?(bundles, recipient)
  end

  test "retries only group devices missing from the batch response" do
    returned = "15550001111:5@s.whatsapp.net"
    missing = "15550001111:7@s.whatsapp.net"
    signal_sessions = SessionStore.new()
    caller = self()

    fetch_many = fn [^returned, ^missing], ^signal_sessions ->
      {:ok, signal_sessions, %{returned => %{registration_id: 42}}}
    end

    fetch_one = fn target, ^signal_sessions ->
      send(caller, {:fetched_prekey, target})
      {:ok, signal_sessions, %{target => %{registration_id: 43}}}
    end

    assert {^signal_sessions, bundles} =
             Prekeys.fetch_group(
               [returned, missing],
               signal_sessions,
               "group",
               fetch_many,
               fetch_one
             )

    assert_receive {:fetched_prekey, ^missing}
    refute_receive {:fetched_prekey, ^returned}
    assert Map.keys(bundles) |> Enum.sort() == Enum.sort([returned, missing])
  end

  test "server count parsing and refill thresholds handle absent or malformed count nodes" do
    alias ExWapp.Binary.Node

    for {value, expected} <- [{nil, 0}, {"invalid", 0}, {[], 0}, {12, 12}] do
      assert ExWapp.Prekeys.parse_count_response([
               %Node{tag: "other"},
               %Node{tag: "count", attrs: %{"value" => value}}
             ]) == expected
    end

    assert ExWapp.Prekeys.parse_count_response(nil) == 0
    assert ExWapp.Prekeys.initial_upload?(0, 0)
    refute ExWapp.Prekeys.initial_upload?(0, 1)
    assert ExWapp.Prekeys.needs_upload?(0, 50)
    refute ExWapp.Prekeys.needs_upload?(50, 50)
    assert ExWapp.Prekeys.needs_upload?(10, 5, %{prekeys: %{min_threshold: 6}})
  end

  test "missing upload credentials identify the missing key before reserving any prekeys" do
    store = ExWapp.Store.Memory.new()

    for {signal, reason} <- [
          {%{}, :missing_registration_id},
          {%{registration_id: 1}, :missing_identity_public},
          {%{registration_id: 1, identity_key: %{public: <<1::256>>}}, :missing_signed_prekey}
        ] do
      :ok = ExWapp.Store.put(store, :signal, signal)
      assert {:error, ^reason} = ExWapp.Prekeys.build_prekey_upload(store)
      assert ExWapp.Store.get(store, :signal) == signal
    end

    :ok = ExWapp.Store.put(store, :identity, %{public: <<1::256>>})
    :ok = ExWapp.Store.put(store, :signal, %{registration_id: 1})
    assert {:error, :missing_signed_prekey} = ExWapp.Prekeys.build_prekey_upload(store)
  end

  test "group prekey lookup falls back per device and reports which device failed" do
    sessions = SessionStore.new()
    devices = ["1555:1@s.whatsapp.net", "1555:2@s.whatsapp.net"]
    batch = fn ^devices, ^sessions -> {:error, :timeout} end
    individual = fn jid, current -> {:ok, current, %{jid => %{jid: jid}}} end

    assert {^sessions, bundles} =
             Prekeys.fetch_group(devices, sessions, :group, batch, individual)

    assert Map.keys(bundles) |> Enum.sort() == devices
    [first, second] = devices

    partial = fn
      ^first, current -> individual.(first, current)
      ^second, _ -> {:error, :unavailable}
    end

    assert {{:error, {:prekey_fetch_failed, ^second, :unavailable}}, %{}} =
             Prekeys.fetch_group(devices, sessions, :group, batch, partial)
  end
end
