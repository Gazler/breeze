defmodule Breeze.InputRouter.CursorPositionTest do
  use ExUnit.Case, async: true

  alias Breeze.InputRouter.CursorPosition

  test "extracts a cursor report without consuming surrounding input" do
    assert CursorPosition.feed("", "a\e[12;34Rb") == {{12, 34}, "ab", ""}
    assert CursorPosition.feed("", "\e[A") == {nil, "\e[A", ""}
  end

  test "handles reports split at every byte boundary" do
    report = "\e[12;34R"

    for split <- 1..(byte_size(report) - 1) do
      <<prefix::binary-size(^split), suffix::binary>> = report
      assert {nil, "a", ^prefix} = CursorPosition.feed("", "a" <> prefix)
      assert {{12, 34}, "b", ""} = CursorPosition.feed(prefix, suffix <> "b")
    end
  end

  test "releases incomplete candidates when they become normal input" do
    assert CursorPosition.feed("\e[1", ";5A") == {nil, "\e[1;5A", ""}
  end

  test "waiting buffers input until a fragmented report completes the active query" do
    query = CursorPosition.waiting()
    {query, [], nil} = CursorPosition.consume(query, "before")
    ref = make_ref()
    recipient = self()
    query = CursorPosition.start(query, ref, recipient)
    {query, [], nil} = CursorPosition.consume(query, "during\e[12;")

    assert {nil, ["before", "during", "after"],
            {^recipient, {:inline_cursor_reply, ^ref, {12, 3}}}} =
             CursorPosition.consume(query, "3Rafter")
  end

  test "replacement preserves partial input and ignores the previous timer" do
    query = CursorPosition.draining()
    old_ref = query.ref
    {query, [], nil} = CursorPosition.consume(query, "a\e[1;")
    query = CursorPosition.start(query, make_ref(), self())
    assert {^query, []} = CursorPosition.expire(query, old_ref)
    {query, [], nil} = CursorPosition.consume(query, "5Ab")
    assert {nil, ["a", "\e[1;5Ab"]} = CursorPosition.expire(query, query.ref)
  end

  test "expiration releases buffered chunks and incomplete reports in their original order" do
    query = CursorPosition.start(nil, make_ref(), self())
    {query, [], nil} = CursorPosition.consume(query, "a")
    {query, [], nil} = CursorPosition.consume(query, "b\e[12;")
    assert {nil, ["a", "b", "\e[12;"]} = CursorPosition.expire(query, query.ref)
    assert {nil, []} = CursorPosition.expire(nil, query.ref)
    assert {nil, ["c"], nil} = CursorPosition.consume(nil, "c")
  end

  test "waiting expires and late reports are drained without replying to a finished query" do
    waiting = CursorPosition.waiting()
    {waiting, [], nil} = CursorPosition.consume(waiting, "typed")
    assert {nil, ["typed"]} = CursorPosition.expire(waiting, waiting.ref)

    query = CursorPosition.draining()
    assert {nil, ["ab"], nil} = CursorPosition.consume(query, "a\e[12;3Rb")
  end
end
