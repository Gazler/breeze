defmodule SplitExampleTest do
  use ExUnit.Case, async: true

  alias Breeze.Test

  test "the header tracks the live widths and listeners receive the settled sizes" do
    session =
      Test.start!(SplitExample, size: {80, 16}, start_opts: [resize_listeners: [self()]])

    on_exit(fn -> Test.stop(session) end)
    assert Test.render_text!(session) =~ "Files 24 · Preview 55"
    Test.click(session, "browser-divider")

    for {action, x} <- [{"move", 30}, {"move", 32}, {"release", 34}] do
      Test.input(session, %{
        "mouse" => %{"action" => action, "button" => "left", "x" => x, "y" => 3}
      })
    end

    assert Test.render_text!(session) =~ "Files 34 · Preview 45"
    assert_receive {:split_resized, "browser", %{first: 34, second: 45}}, 500
    refute_received {:split_resized, _, _}

    Test.input(session, "]")
    assert Test.render_text!(session) =~ "Files 36 · Preview 43"
    assert_receive {:split_resized, "browser", %{first: 36, second: 43}}, 500

    Test.input(session, "=")
    assert Test.render_text!(session) =~ "Files 24 · Preview 55"
    assert_receive {:split_resized, "browser", %{first: 24, second: 55}}, 500

    session = Test.resize(session, {100, 16})
    Test.info(session, :resize)
    assert Test.render_text!(session) =~ "Files 30 · Preview 69"
    assert_receive {:split_resized, "browser", %{first: 30, second: 69}}, 500
  end

  test "the source reflows as the divider moves and can expand again" do
    session = Test.start!(SplitExample, size: {80, 16})
    on_exit(fn -> Test.stop(session) end)
    source = "defmodule LongExampleModule do\n  def foo, do: :ok\nend"
    :ok = Breeze.ChildServer.update_assigns(session.pid, source: source)
    assert Test.render_text!(session) =~ "defmodule LongExampleModule do"
    Test.click(session, "browser-divider")

    Test.input(session, %{
      "mouse" => %{"action" => "move", "button" => "left", "x" => 59, "y" => 3}
    })

    wrapped = Test.render_text!(session)
    refute wrapped =~ "defmodule LongExampleModule do"
    assert wrapped =~ "LongExampleModule"
    assert wrapped =~ "def foo, do: :ok"

    Test.input(session, %{
      "mouse" => %{"action" => "release", "button" => "left", "x" => 22, "y" => 3}
    })

    assert Test.render_text!(session) =~ "defmodule LongExampleModule do"
  end
end
