defmodule Breeze.Implicit.SplitTest do
  use ExUnit.Case, async: true

  alias Breeze.Test

  defmodule View do
    use Breeze.View
    import Breeze.Blocks

    def mount(opts, term) do
      {:ok,
       term
       |> assign(direction: opts[:direction] || "horizontal", changes: [], visible: true)
       |> assign(focusable: opts[:focusable] || false)
       |> focus("first")
       |> put_local_keybindings([
         {"[", fn _, term -> {:noreply, resize_split(term, "split", -2)} end},
         {"]", fn _, term -> {:noreply, resize_split(term, "split", 2)} end},
         {"=", fn _, term -> {:noreply, reset(term, "split")} end}
       ])}
    end

    def render(assigns) do
      ~H"""
      <box class="grid w-screen h-screen">
        <.split
          :if={@visible}
          id="split"
          focusable={@focusable}
          direction={@direction}
          initial={60}
          class="border p-1"
          br-change="changed"
        >
          <:pane min={4}>
            <.scroll id="first" class="w-full h-full">First</.scroll>
          </:pane>
          <:pane min={3}>
            <.scroll id="second" class="w-full h-full">Second</.scroll>
          </:pane>
        </.split>
      </box>
      """
    end

    def handle_event("changed", sizes, term),
      do: {:noreply, assign(term, changes: [sizes | term.assigns.changes])}

    def handle_event(_, _, term), do: {:noreply, term}

    def handle_info(:toggle, term), do: {:noreply, assign(term, visible: !term.assigns.visible)}
  end

  defmodule NestedView do
    use Breeze.View
    import Breeze.Blocks

    def render(assigns) do
      ~H"""
      <.split id="outer" initial={60}>
        <:pane>
          <.split id="inner" initial={25}>
            <:pane>A</:pane>
            <:pane>B</:pane>
          </.split>
        </:pane>
        <:pane>C</:pane>
      </.split>
      """
    end
  end

  defmodule DeepView do
    use Breeze.View
    import Breeze.Blocks

    def render(assigns) do
      ~H"""
      <.split id="outer" initial={60}>
        <:pane>
          <.split id="middle" initial={60}>
            <:pane>
              <.split id="inner" initial={60}>
                <:pane>A</:pane>
                <:pane>B</:pane>
              </.split>
            </:pane>
            <:pane>C</:pane>
          </.split>
        </:pane>
        <:pane>D</:pane>
      </.split>
      """
    end
  end

  defmodule LiveParent do
    use Breeze.View
    import Breeze.Blocks

    def mount(_, term), do: {:ok, focus(term, "sidebar")}

    def render(assigns) do
      ~H"""
      <box class="grid grid-cols-2 w-screen h-screen">
        <.scroll id="sidebar" class="w-10 h-full">Sidebar</.scroll>
        <live id="child" view={Breeze.Implicit.SplitTest.View} class="w-full h-full">
        </live>
      </box>
      """
    end

    def handle_event(_, _, term), do: {:noreply, term}
  end

  test "three levels of splits settle in one frame on mount and terminal resize" do
    session = Test.start!(DeepView, size: {81, 1})
    on_exit(fn -> Test.stop(session) end)

    for {width, dividers} <- [{81, [16, 28, 48]}, {61, [12, 21, 36]}] do
      session = Test.resize(session, {width, 1})
      frame = Test.render_text!(session)
      positions = for {"│", x} <- Enum.with_index(String.graphemes(frame)), do: x
      assert positions == dividers
      assert Test.render_text!(session) == frame
    end
  end

  test "a live child receives drag and release outside its viewport without taking focus" do
    session = Test.start!(LiveParent, size: {35, 15})
    on_exit(fn -> Test.stop(session) end)
    id = "child::split-divider"
    assert Test.element!(session, id).left == 24
    assert {:noreply, "sidebar", true} = Test.click(session, id)
    assert {:noreply, "sidebar", true} = mouse(session, "move", 4, 5)
    assert Test.element!(session, id).left == 16
    assert {:noreply, "sidebar", true} = mouse(session, "release", 1, 5)
    mouse(session, "move", 25, 5)
    assert Test.element!(session, id).left == 16
    refute Test.render_text!(session) =~ "┃"
  end

  test "a key in the parent cancels the drag in a live child" do
    session = Test.start!(LiveParent, size: {35, 15})
    on_exit(fn -> Test.stop(session) end)
    id = "child::split-divider"
    left = Test.element!(session, id).left
    Test.click(session, id)
    Test.input(session, "Escape")
    mouse(session, "move", 19, 5)
    mouse(session, "release", 19, 5)
    assert Test.element!(session, id).left == left
    refute Test.render_text!(session) =~ "┃"
  end

  test "nested splits use the settled parent size on the first frame and after resize" do
    session = Test.start!(NestedView, size: {41, 2})
    on_exit(fn -> Test.stop(session) end)
    assert Test.render_text!(session) =~ "A     │B                │C"
    session = Test.resize(session, {21, 2})
    assert Test.render_text!(session) =~ "A  │B       │C"
    assert {:noreply, nil, true} = Test.click(session, "inner-divider")
    assert {:noreply, nil, true} = mouse(session, "release", 7, 0)
    assert Test.render_text!(session) =~ "A      │B   │C"
  end

  defp start(direction \\ "horizontal") do
    session = Test.start!(View, size: {25, 15}, start_opts: [direction: direction])
    on_exit(fn -> Test.stop(session) end)
    session
  end

  test "hover highlights without a press and leaving restores the muted divider" do
    session = start()
    resting = Test.render!(session)
    {:ok, hover} = Breeze.Mouse.decode("\e[<35;15;6M")
    assert {:noreply, "first", true} = Test.input(session, %{"mouse" => hover})
    highlighted = Test.render!(session)
    assert highlighted =~ "┃"
    refute String.replace(highlighted, "┃", "│") == resting
    assert Test.metadata(session).assigns.changes == []
    assert {:noreply, "first", true} = Test.input(session, %{"mouse" => %{hover | "x" => 0}})
    assert Test.render!(session) == resting
  end

  test "keyboard focus on an opt-in focusable split also highlights the divider" do
    session = Test.start!(View, size: {25, 15}, start_opts: [focusable: true])
    on_exit(fn -> Test.stop(session) end)
    resting = Test.render!(session)
    assert {:noreply, "second", true} = Test.input(session, "\t")
    assert {:noreply, nil, true} = Test.input(session, "\t")
    assert {:noreply, "split", true} = Test.input(session, "\t")
    highlighted = Test.render!(session)
    assert highlighted =~ "┃"
    refute String.replace(highlighted, "┃", "│") == resting
    assert {:noreply, "first", true} = Test.input(session, "\t")
    assert Test.render!(session) == resting
  end

  test "the terminal receives a resize pointer on hover and a reset on leave" do
    terminal =
      Termite.Terminal.start(adapter: Breeze.LiveViewTest.RecordingAdapter, owner: self())

    {:ok, pid} =
      Breeze.TestSupport.ProcessHelpers.start_app_server(
        view: View,
        terminal: terminal,
        mouse: [mode: :motion],
        start_opts: [direction: "vertical"]
      )

    state = :sys.get_state(pid)
    divider = Breeze.ChildServer.layout_snapshot(state.view_pid).elements["split-divider"]
    send(pid, {terminal.reader, {:data, "\e[<35;5;#{divider.top + 1}M"}})
    assert_receive {:terminal_write, "\e]22;ns-resize\e\\"}, 1000
    send(pid, {terminal.reader, {:data, "\e[<0;5;#{divider.top + 1}M"}})
    send(pid, {terminal.reader, {:data, "\e[<0;5;#{divider.top + 1}m"}})
    assert :sys.get_state(pid).terminal_state.pointer == :ns_resize
    send(pid, {terminal.reader, {:data, "\e[<35;5;1M"}})
    assert_receive {:terminal_write, "\e]22;\e\\"}, 1000
  end

  test "dragging uses the inner bounds and release can supply a newer position" do
    session = start()
    assert Test.render_text!(session) =~ "First       │Second"
    assert %{left: 14, top: 2, height: 11, width: 1} = Test.element!(session, "split-divider")
    assert {:noreply, "first", true} = Test.click(session, "split-divider")

    assert {:noreply, "first", true} = mouse(session, "move", 9, 4)
    assert Test.render_text!(session) =~ "┃"
    assert Test.element!(session, "first").width == 7
    assert Test.element!(session, "second").width == 13

    assert {:noreply, "first", true} = mouse(session, "release", 10, 0)
    refute Test.render_text!(session) =~ "┃"
    assert Test.element!(session, "split-divider").left == 10

    assert Test.metadata(session).assigns.changes == [
             %{first: 8, second: 12},
             %{first: 7, second: 13}
           ]

    mouse(session, "move", 17, 4)
    assert Test.element!(session, "split-divider").left == 10
    assert {:noreply, "second", true} = Test.click(session, "second")
  end

  test "queued drag moves share a frame and the release position wins" do
    assert_queued_drag(View, "split-divider", "first")
  end

  test "queued drag moves across live child boundaries share a frame" do
    assert_queued_drag(LiveParent, "child::split-divider", "sidebar")
  end

  defp assert_queued_drag(view, id, focus) do
    terminal =
      Termite.Terminal.start(adapter: Breeze.LiveViewTest.RecordingAdapter, owner: self())

    {:ok, pid} =
      Breeze.TestSupport.ProcessHelpers.start_app_server(
        view: view,
        terminal: terminal,
        mouse: [mode: :motion]
      )

    initial = :sys.get_state(pid)
    divider = initial.rendered.elements[id]
    :ok = :sys.suspend(pid)
    send(pid, {terminal.reader, {:data, "\e[<0;#{divider.left + 1};5M"}})

    for x <- 10..30 do
      send(pid, {terminal.reader, {:data, "\e[<32;#{x};5M"}})
    end

    send(pid, {terminal.reader, {:data, "\e[<0;32;5m"}})
    :ok = :sys.resume(pid)

    Breeze.TestSupport.WaitUntil.wait_until(fn ->
      :sys.get_state(pid).rendered.elements[id].left == 31
    end)

    final = :sys.get_state(pid)
    assert final.debug.stats.render_base_count - initial.debug.stats.render_base_count <= 3
    refute final.rendered.dragging?
    assert final.focused == focus
  end

  test "the divider is skipped by Tab and only view-defined keys resize" do
    session = start()
    Test.render!(session)
    assert {:noreply, "second", true} = Test.input(session, "\t")
    Test.input(session, "ArrowRight")
    assert Test.element!(session, "first").width == 12
    assert {:noreply, "second", true} = Test.input(session, "]")
    assert Test.element!(session, "first").width == 14
    Test.input(session, "[")
    Test.input(session, "[")
    assert Test.element!(session, "first").width == 10
    Test.input(session, "=")
    assert Test.element!(session, "first").width == 12
    assert Test.metadata(session).assigns.changes == []
  end

  test "stacked panes use rows and clamp dragging outside both edges" do
    session = start("vertical")
    assert Test.render_text!(session) =~ String.duplicate("─", 21)
    assert %{top: 8, left: 2, width: 21, height: 1} = Test.element!(session, "split-divider")
    Test.click(session, "split-divider")
    mouse(session, "move", 0, 0)
    assert Test.render_text!(session) =~ String.duplicate("━", 21)
    assert Test.element!(session, "first").height == 4
    mouse(session, "release", 0, 14)
    assert Test.element!(session, "second").height == 3
    Test.input(session, "[")
    assert Test.element!(session, "first").height == 5
  end

  test "resizing the terminal preserves the preferred proportion across a tight fit" do
    session = start()
    Test.click(session, "split-divider")
    mouse(session, "release", 7, 5)
    assert Test.element!(session, "first").width == 5

    session = Test.resize(session, {11, 15})
    assert Test.element!(session, "first").width == 3
    assert Test.element!(session, "second").width == 3

    session = Test.resize(session, {45, 15})
    assert Test.element!(session, "first").width == 10
    assert Test.element!(session, "second").width == 30
  end

  test "interrupted drags do not resume after another press, key or removal" do
    session = start()

    for interrupt <- [
          fn -> Test.click(session, "second") end,
          fn -> Test.input(session, "Escape") end,
          fn ->
            Test.info(session, :toggle)
            Test.render!(session)
            Test.info(session, :toggle)
            Test.render!(session)
          end
        ] do
      Test.click(session, "split-divider")
      interrupt.()
      mouse(session, "move", 8, 4)
      mouse(session, "release", 8, 4)
      assert Test.element!(session, "first").width == 12
      assert Test.metadata(session).assigns.changes == []
    end
  end

  defp mouse(session, action, x, y) do
    Test.input(session, %{
      "mouse" => %{"button" => "left", "action" => action, "x" => x, "y" => y}
    })
  end
end
