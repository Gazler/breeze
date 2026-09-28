defmodule HostPickerTest do
  use ExUnit.Case, async: true
  alias Breeze.Test

  test "sizes the list to the picker and keeps the highlight visible with one row" do
    session = Test.start!(HostPicker, size: {80, 6}, theme: :system)
    on_exit(fn -> Test.stop(session) end)

    assert %{width: 20, height: 5} = Test.element!(session, "hosts")
    assert Test.render_text!(session) =~ ">bastion-01"

    session = Test.resize(session, {12, 1})
    assert %{width: 12, height: 1} = Test.element!(session, "hosts")
    Test.input(session, "ArrowDown")
    assert Test.render_text!(session) =~ ">api-01"
  end
end
