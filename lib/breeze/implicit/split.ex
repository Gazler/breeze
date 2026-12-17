defmodule Breeze.Implicit.Split do
  @moduledoc false

  @behaviour Breeze.Implicit

  alias Breeze.Implicit.Common

  @impl Breeze.Implicit
  def init(_children, attrs, last_state) do
    axis = if attrs[:"split-direction"] == "vertical", do: :height, else: :width
    element = last_state[:__element__]

    state = %{
      divider: "#{attrs.id}-divider",
      axis: axis,
      available: if(element, do: max(Map.fetch!(element, axis) - 1, 0)),
      ratio: last_state[:ratio] || Common.int_option(attrs, :"split-initial", 50) / 100,
      min_first: max(Common.int_option(attrs, :"split-min-first", 1), 1),
      min_second: max(Common.int_option(attrs, :"split-min-second", 1), 1)
    }

    {:ok, state, requires_layout_rerender: axis}
  end

  @impl Breeze.Implicit
  def handle_modifiers(:child, flags, state) do
    if flags[:"split-first"] && state.available do
      [style: %{state.axis => first_size(state)}]
    else
      []
    end
  end

  def handle_modifiers(:root, _, _), do: []

  @impl Breeze.Implicit
  def handle_event(
        _,
        %{"target" => id, "mouse" => %{"button" => "left", "action" => "press"}},
        %{divider: id} = state
      ),
      do: {:noreply, state, capture_mouse: :drag}

  def handle_event(_, %{"captured" => true, "col" => col, "row" => row}, state) do
    position = if state.axis == :width, do: col, else: row
    next = resize(state, position)

    if next == state do
      {:noreply, state, consumed: true}
    else
      {{:change, sizes(next)}, next}
    end
  end

  def handle_event(_, _, state), do: {:noreply, state, consumed: false}

  def sizes(%{available: nil}), do: nil

  def sizes(state) do
    first = first_size(state)
    %{first: first, second: state.available - first}
  end

  def resize_by(state, delta), do: resize(state, first_size(state) + delta)

  defp resize(state, size) do
    first = clamp(state, size)
    if first == first_size(state), do: state, else: %{state | ratio: first / state.available}
  end

  defp first_size(state), do: clamp(state, round(state.available * state.ratio))

  defp clamp(state, size) do
    if state.available < state.min_first + state.min_second do
      div(state.available + 1, 2)
    else
      size |> max(state.min_first) |> min(state.available - state.min_second)
    end
  end
end
