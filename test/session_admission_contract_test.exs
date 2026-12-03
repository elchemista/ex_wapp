defmodule ExWapp.SessionAdmissionContractTest do
  use ExUnit.Case, async: true

  alias ExWapp.{Media, Message, Session}
  alias ExWapp.Session.{SendCoordinator, Worker}
  alias ExWapp.Session.Worker.Connection

  @jid "123@lid"

  setup do
    pid = start_supervised!({Worker, [store: ExWapp.Store.Memory.new(), reconnect: false]})
    %{pid: pid, state: :sys.get_state(pid)}
  end

  test "session convenience functions return the disconnected status for valid commands", %{
    pid: pid
  } do
    for {fun, args} <- [
          {:send_image, [{:bytes, "img"}]},
          {:send_video, [{:bytes, "mp4"}]},
          {:send_sticker, [{:bytes, "webp"}]},
          {:send_audio, [{:bytes, "ogg"}]},
          {:send_document, [{:bytes, "doc"}]},
          {:send_location, [1.0, 2.0]},
          {:send_contact, ["Anna", "BEGIN:VCARD"]},
          {:send_event, ["Lunch", 100]},
          {:send_reaction, ["id", ""]},
          {:request_history, [%{id: "id", from_me: false, timestamp: 100}]}
        ] do
      assert {:error, {:not_connected, :idle}} = apply(Session, fun, [pid, @jid | args])
    end

    assert {:error, {:not_connected, :idle}} = Session.download_media(pid, %Media.Ref{})
    assert {:error, {:not_connected, :idle}} = Session.retry_media(pid, "missing")
    assert {:error, {:pairing_not_ready, :idle}} = Worker.request_pairing_code(pid, "12345")
    assert {:error, {:not_connected, :idle}} = GenServer.call(pid, {:send_iq, nil, "id"})
    assert {:error, {:not_connected, :idle}} = GenServer.call(pid, {:send_worker_iq, self(), nil})
  end

  test "only registered workers may authorize, cache and retry sends", %{state: initial} do
    state = %{initial | status: :connected, conn: self(), transport_ready?: true}
    from = {self(), make_ref()}
    request = {:authorize_outbound, @jid, :infinity}

    for cmd <- [request, {:admit_recovery, @jid}, {:remember_outgoing_proto, @jid, "id", %{}, []}] do
      assert {:reply, {:error, :stale_send_worker}, ^state} = Worker.handle_call(cmd, from, state)
    end

    state = %{
      state
      | send_coordinator:
          SendCoordinator.register(state.send_coordinator, self(), make_ref(), :send)
    }

    assert {:reply, :ok, _} = Worker.handle_call(request, from, state)
    assert {:reply, :ok, _} = Worker.handle_call({:admit_recovery, @jid}, from, state)

    assert {:reply, {:error, :send_deadline_exceeded}, _} =
             Worker.handle_call(
               {:authorize_outbound, @jid, System.monotonic_time(:millisecond) - 1},
               from,
               state
             )

    locked = put_in(state.safety.forbidden, true)
    assert {:reply, {:error, :forbidden_locked}, _} = Worker.handle_call(request, from, locked)

    assert {:reply, {:error, :forbidden_locked}, _} =
             Worker.handle_call({:admit_recovery, @jid}, from, locked)
  end

  test "media workers share a four-slot limit across uploads, blobs and downloads", %{
    state: state
  } do
    labels = [
      {:send, :image, @jid},
      {:send, :audio, @jid},
      {:history_sync, %{}},
      "media_download",
      :recovery
    ]

    operations = Map.new(Enum.with_index(labels), fn {label, i} -> {i, %{label: label}} end)

    state = %{
      state
      | conn: self(),
        status: :connected,
        transport_ready?: true,
        send_coordinator: %SendCoordinator{operations: operations}
    }

    assert {:reply, {:error, {:download_worker_start_failed, :send_workers_busy}}, ^state} =
             Worker.handle_call({:download_media, %Media.Ref{}, []}, {self(), make_ref()}, state)
  end

  test "history requests enforce in-flight, per-chat and cross-chat cooldowns", %{state: state} do
    history = Message.history_request(@jid, %{id: "id", from_me: false, timestamp: 123})
    state = %{state | conn: self(), status: :connected, transport_ready?: true}
    command = {:send_message, history}
    from = {self(), make_ref()}

    active =
      put_in(state.send_coordinator.operations, %{
        1 => %{label: {:send, :history_request, "123:2@lid"}}
      })

    assert {:reply, {:error, :history_request_in_flight}, _} =
             Worker.handle_call(command, from, active)

    until = System.monotonic_time(:millisecond) + 60_000

    for jid <- [@jid, "other@lid"] do
      busy = put_in(state.pending.history_requests, %{jid => until})

      assert {:reply, {:error, {:history_request_cooldown, wait}}, _} =
               Worker.handle_call(command, from, busy)

      if jid == @jid, do: assert(wait > 59_000), else: assert(wait == 1_000)
    end
  end

  test "late worker events and stale timers cannot revive an idle session", %{state: state} do
    for msg <- [
          {:refresh_identity_session, @jid},
          {:identity_prekey_bundle, @jid, {:error, :timeout}},
          {:media_retry_timeout, "old"},
          {:delayed_send_due, make_ref()},
          {:send_worker_timeout, make_ref()},
          :unrecognized
        ] do
      assert {:noreply, ^state} = Worker.handle_info(msg, state)
    end

    assert {:noreply, updated} =
             Worker.handle_info({:remember_outgoing_proto, @jid, "id", %{}, []}, state)

    assert updated.outgoing_retry_payloads["id"].proto == %{}
  end

  test "reconnect respects disabled and blocked states and notifies delayed callers", %{
    state: state
  } do
    for blocked <- [
          %{state | session_invalid: true},
          %{state | auto_reconnect_blocked?: true},
          %{state | status: :connecting}
        ] do
      assert Connection.do_connect(blocked) == blocked
    end

    assert Connection.do_health_check(state) == state

    assert Connection.handle_connection_event({:transport, {:closed, %RuntimeError{}}}, state) ==
             state

    assert Connection.handle_connection_event({:unrecognized, 1}, state) == state

    assert {:transport, {:closed, %{code: 401}}} =
             Connection.connection_event_summary(
               {:transport, {:closed, %{code: 401, secret: "hidden"}}}
             )

    tag = make_ref()
    timer = Process.send_after(self(), :unexpected, 60_000)
    state = put_in(state.pending.delayed_sends, %{tag => %{timer: timer, from: {self(), tag}}})

    state =
      put_in(state.pending.pending_session_repairs, %{
        "id" => Process.send_after(self(), :repair, 60_000)
      })

    stopped = Connection.restart_connection_now(state, :network_changed)
    assert stopped.status == :idle
    assert stopped.pending.delayed_sends == %{}
    assert_receive {^tag, {:error, _}}
    refute Process.read_timer(timer)
    enabled = put_in(stopped.runtime_cfg.reconnect.enabled, true)
    enabled = put_in(enabled.opts.reconnect, true)
    assert Connection.restart_connection_now(enabled, :network_changed).reconnect_attempts == 0
    assert_receive :connect
  end

  test "a connected session without a transport refuses typing and timed IQ requests", %{
    state: initial
  } do
    state = %{initial | status: :connected, conn: nil}
    assert {:error, {:not_connected, :connected}} = Connection.ensure_connected_for_send(state)

    for command <- [
          {:send_typing, @jid, true},
          {:send_iq, %ExWapp.Binary.Node{tag: "iq"}, "id", 1}
        ] do
      assert {:reply, {:error, {:not_connected, :connected}}, ^state} =
               Worker.handle_call(command, {self(), make_ref()}, state)
    end
  end

  test "retry admission waits for a short throttle but returns cooldowns beyond its deadline" do
    alias ExWapp.Session.Worker.SendRecovery
    server = self()
    task = Task.async(fn -> SendRecovery.await_recovery_admission(server, @jid) end)
    assert_receive {:"$gen_call", from, {:admit_recovery, @jid}}
    GenServer.reply(from, {:error, {:rate_limited, :recipient, 1}})
    assert_receive {:"$gen_call", retry_from, {:admit_recovery, @jid}}
    GenServer.reply(retry_from, :ok)
    assert :ok = Task.await(task)
    task = Task.async(fn -> SendRecovery.await_recovery_admission(server, @jid) end)
    assert_receive {:"$gen_call", from, {:admit_recovery, @jid}}
    cooldown = {:error, {:rate_limited, :global, 60_000}}
    GenServer.reply(from, cooldown)
    assert ^cooldown = Task.await(task)
  end

  test "health check clears a dead transport and pending requests", %{state: initial} do
    {conn, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^conn, :normal}
    state = %{initial | conn: conn, status: :connected, send_worker_sup: nil}
    next = Connection.do_health_check(state)
    assert next.conn == nil
    assert next.last_disconnect_reason == :process_died
    assert next.pending_iqs == %{}
    refute next.transport_ready?
  end

  test "max_concurrency limits supervised work and survives a supervisor restart" do
    pid =
      start_supervised!(%{
        id: :limited,
        start: {Worker, :start_link, [[store: ExWapp.Store.Memory.new(), max_concurrency: 1]]}
      })

    state = :sys.get_state(pid)
    assert state.runtime_cfg.send.max_concurrency == 1

    assert {:ok, _task} =
             Task.Supervisor.start_child(state.send_worker_sup, fn ->
               receive do
                 :finish -> :ok
               end
             end)

    assert {:error, :max_children} =
             Task.Supervisor.start_child(state.send_worker_sup, fn -> :ok end)

    coord = SendCoordinator.register(state.send_coordinator, self(), make_ref(), :send)

    assert {:error, :send_workers_busy} =
             SendCoordinator.ensure_capacity(coord, state.runtime_cfg, :text)

    old = state.send_worker_sup
    monitor = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^old, :killed}
    fresh = await_new_supervisor(pid, old, 100)

    assert {:ok, _} =
             Task.Supervisor.start_child(fresh, fn ->
               receive do
                 :finish -> :ok
               end
             end)

    assert {:error, :max_children} = Task.Supervisor.start_child(fresh, fn -> :ok end)

    assert {:error, {:invalid_runtime_config, [:send, :max_concurrency], 0, _}} =
             ExWapp.Config.resolve(max_concurrency: 0)
  end

  defp await_new_supervisor(session, old, attempts) do
    case :sys.get_state(session).send_worker_sup do
      ^old when attempts > 0 ->
        Process.sleep(2)
        await_new_supervisor(session, old, attempts - 1)

      fresh ->
        assert fresh != old
        fresh
    end
  end
end
