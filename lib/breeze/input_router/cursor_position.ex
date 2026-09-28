defmodule Breeze.InputRouter.CursorPosition do
  @moduledoc false

  @timeout_ms 200
  @report ~r/\e\[([0-9]{1,5});([0-9]{1,5})R/
  @partial ~r/\e(?:\[(?:[0-9]{0,5}(?:;[0-9]{0,5})?)?)?$/

  defstruct [:ref, :recipient, status: :active, buffer: "", deferred: []]

  # Keep routing late reports after the querying process has timed out.
  def expiry_ms, do: @timeout_ms * 2

  def waiting, do: %__MODULE__{ref: make_ref(), status: :waiting}
  def draining, do: start(nil, make_ref(), nil)

  def start(previous, ref, recipient) do
    query = previous || %__MODULE__{}
    %{query | ref: ref, recipient: recipient, status: :active}
  end

  def consume(nil, data), do: {nil, [data], nil}

  def consume(%{status: :waiting} = query, data),
    do: {%{query | deferred: [data | query.deferred]}, [], nil}

  def consume(query, data) when is_binary(data) do
    {position, input, buffer} = feed(query.buffer, data)
    query = %{query | buffer: buffer, deferred: [input | query.deferred]}

    if position do
      reply =
        if is_pid(query.recipient),
          do: {query.recipient, {:inline_cursor_reply, query.ref, position}}

      {nil, release(query), reply}
    else
      {query, [], nil}
    end
  end

  def consume(query, data), do: {query, [data], nil}

  def expire(%{ref: ref} = query, ref), do: {nil, release(query)}
  def expire(query, _ref), do: {query, []}

  defp release(query),
    do: Enum.reverse([query.buffer | query.deferred]) |> Enum.reject(&(&1 == ""))

  def query(terminal, router \\ nil)

  def query(terminal, nil) do
    terminal = Termite.Terminal.write(terminal, "\e[6n")
    deadline = System.monotonic_time(:millisecond) + @timeout_ms
    {position, deferred} = collect(terminal.reader, deadline, "", [])
    {terminal, position, Enum.reverse(deferred)}
  end

  def query(terminal, router) do
    ref = make_ref()
    send(router, {:inline_cursor_query, ref, self()})
    terminal = Termite.Terminal.write(terminal, "\e[6n")

    receive do
      {:inline_cursor_reply, ^ref, position} -> {terminal, position, []}
    after
      @timeout_ms -> {terminal, nil, []}
    end
  end

  # Process input read during the query before checking the mailbox for newer input.
  def replay([], state, _handle), do: {:noreply, state}

  def replay([message | rest], state, handle) do
    case handle.(message, state) do
      {:noreply, state} -> replay(rest, state, handle)
      stopped -> stopped
    end
  end

  # Only used while a query is pending: CPR shares a sequence with modified F3.
  # Preserve unrelated input, including input surrounding a fragmented report.
  def feed(buffer, data) do
    data = buffer <> data

    case Regex.run(@report, data) do
      [report, row, col] ->
        row = String.to_integer(row)
        col = String.to_integer(col)
        input = :binary.replace(data, report, "")
        position = if row > 0 and col > 0, do: {row, col}
        {position, input, ""}

      nil ->
        case Regex.run(@partial, data, return: :index) do
          [{start, size}] -> {nil, binary_part(data, 0, start), binary_part(data, start, size)}
          nil -> {nil, data, ""}
        end
    end
  end

  defp collect(reader, deadline, buffer, deferred) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^reader, {:data, data}} when is_binary(data) ->
        {position, input, buffer} = feed(buffer, data)
        deferred = defer(deferred, reader, input)

        if position,
          do: {position, deferred},
          else: collect(reader, deadline, buffer, deferred)

      {^reader, _event} = message ->
        collect(reader, deadline, buffer, [message | deferred])
    after
      timeout -> {nil, defer(deferred, reader, buffer)}
    end
  end

  defp defer(messages, _reader, ""), do: messages
  defp defer(messages, reader, data), do: [{reader, {:data, data}} | messages]
end
