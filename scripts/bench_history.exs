# Run with mix run --no-start scripts/bench_history.exs
# Compare the same page in a synthetic chat once its cursor is known.
alias ExWapp.Store.MessageTable

table = MessageTable.new()
jid = "100@lid"
raw = %{attributes: Map.new(1..20, fn n -> {n, "value-#{n}"} end)}
text = String.duplicate("text", 30)

for batch <- 0..49 do
  rows =
    for n <- (batch * 1_000 + 1)..((batch + 1) * 1_000) do
      %{id: "msg-#{n}", timestamp: n, text: text, raw: raw}
    end

  :ok = MessageTable.upsert(table, jid, rows)
end

expected = Enum.map(5_000..4_951//-1, &"msg-#{&1}")
IO.puts("50 rows from a 50,000-message chat, median of 11 reads")

for opts <- [[offset: 45_000], [cursor: {5_001, "msg-5001"}]] do
  read = fn -> MessageTable.list(table, jid, [limit: 50] ++ opts) end
  ^expected = Enum.map(read.(), & &1.id)

  # Use a fresh reader for each sample. Process memory is sampled just after
  # the read and excludes ETS storage. It does not measure peak allocation.
  samples =
    for _ <- 1..11 do
      Task.async(fn ->
        :erlang.garbage_collect()
        {time, page} = :timer.tc(read)
        {:memory, bytes} = Process.info(self(), :memory)
        ^expected = Enum.map(page, & &1.id)
        {time, bytes}
      end)
      |> Task.await()
    end

  {times, sizes} = Enum.unzip(samples)
  median_us = Enum.at(Enum.sort(times), 5)
  median_bytes = Enum.at(Enum.sort(sizes), 5)
  IO.puts("#{inspect(opts)}  #{median_us} µs  #{median_bytes} reader bytes")
end
