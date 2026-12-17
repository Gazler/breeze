defmodule Breeze.Implicit do
  @moduledoc """
  Behaviour implemented by stateful renderer extensions.

  An implicit owns state for an element without requiring the parent view to
  handle every interaction itself. It must implement `init/3` and
  `handle_modifiers/3`. Event handling and animation are optional.

  ## Initialization

  `children` is a list of attribute maps for elements owned by the implicit.
  `root_attrs` is the implicit root's attribute map with `:id` included.
  `last_state` is the state from the preceding render; once layout is known it
  also contains the latest measured `Breeze.Viewport` under `:__element__`.

  Implicit modules must be referenced statically in compiled templates. Initialization may run
  during input-routing reconciliation as well as while a render settles state and layout, so
  `init/3` must not rely on a particular call count and should not perform side effects.

  An initializer returns `{:ok, state}` or `{:ok, state, options}`. The options are:

    * `:rerender_every` - a positive interval in milliseconds for asynchronous
      `animate/5` calls, or `:change` to collect overlays on renders without
      scheduling animation ticks. It has no effect unless `animate/5` is implemented.
    * `:active_when_pending` - run periodic animation only while an input event
      is pending. If this and `:active_when_focused` are both true, pending state
      takes precedence.
    * `:active_when_focused` - run periodic animation only while the implicit
      root is focused.
    * `:captures_keys` - `true` to capture every key, or a list of key names to
      capture selectively.
    * `:captures_printable_keys` - capture printable input and supported text
      editing keys.
    * `:batch_printable_keys` - deliver adjacent printable input as one event whose
      `"key"` contains the combined text and whose `"__batched_printable__"` flag is
      true. This is opt-in and only applies with `:captures_printable_keys`.
    * `:captures_control_keys` - capture control-modified key input.
    * `:captures_focus_keys` - capture Tab and Shift-Tab input.
    * `:requires_layout_rerender` - rerender after the implicit's dimensions
      change so layout-dependent state can settle. Use `:width` or `:height`
      when only one dimension affects the layout.
    * `:state_change_requires_rerender` - set to `false` when changing only the
      implicit state does not require another render. The default is `true`.

  ## Events

  `handle_event/3` receives a reserved event-kind argument, the event payload,
  and the current implicit state. Input payloads use string keys. Breeze adds
  the target's `Breeze.Viewport` to the payload as `"element"` when one is
  available.

  Every reply stores the returned state. Without an explicit `consumed` option,
  a `:noreply` reply consumes the event when its implicit or routing state changes;
  otherwise the event continues to the view.
  `consumed: true` explicitly stops routing. `consumed: false` opts into fallback
  delegation or view handling, regardless of whether the returned state changes.

      # Recognized navigation at a boundary still belongs to this control.
      def handle_event(_, %{"key" => "ArrowDown"}, state),
        do: {:noreply, state, consumed: true}

      # Unknown events may be delegated or passed to the view.
      def handle_event(_, _, state), do: {:noreply, state, consumed: false}

  `{{:change, event}, state}` and `{{:submit, event}, state}` route `event` through
  the root element's `br-change` or `br-submit` handler. The event payload may
  be any term; Breeze's built-in implicits currently use atom-keyed maps. A
  change reply may also contain `focus: id` (or `focus: nil`) as its third
  element. Finally, `{{:delegate, id}, state}` sends the original input event to
  another implicit.

  Noreply and change replies may include `capture_mouse: true` to route subsequent
  mouse events to the focused implicit even outside its bounds. Omit the option
  to keep capture unchanged, and return `capture_mouse: false` on release or
  cancellation. Capture also ends when the implicit loses focus or is removed.
  `"row"` and `"col"` remain relative to the element's content origin and are
  clamped at zero; `"mouse"` retains the original screen coordinates.

      def handle_event(_, %{"mouse" => %{"button" => "left", "action" => "press"}}, state),
        do: {:noreply, state, capture_mouse: true}

      def handle_event(_, %{"mouse" => %{"button" => "left", "action" => "release"}}, state),
        do: {:noreply, state, capture_mouse: false}

  For a left-button drag that should preserve keyboard focus, return
  `capture_mouse: :drag` on press. Breeze routes movement and release to
  the implicit with `"captured" => true`, then releases capture automatically.
  Other input or removal of the implicit also ends the drag.

  Use `br-delegate-events="target-id"` on an element to forward events its implicit
  does not consume to another element, without moving focus. Change and submit
  replies always consume the event. Only explicit `consumed: false` replies allow
  fallback delegation from an implicit, even if the returned state has changed.
  Delegation runs before the view's `handle_event/3`. If no implicit consumes the
  event, it falls through to the view. The `consumed` option applies to implicit
  handlers, not view callbacks.
  The target receives its own viewport; missing targets and delegation cycles stop
  safely. Elements without an implicit can also declare a delegation target.

      <.checkbox id="option" br-delegate-events="panel">Option</.checkbox>

  Currently, checkbox, input, and tabs opt into fallback handling for unhandled
  events. Other built-in controls retain state-based consumption without opting
  into delegation.

  ## Render modifiers

  `handle_modifiers/3` runs for the implicit root and each owned child during
  rendering. Its first argument is `:root` or `:child`; its second is the
  element's attribute keyword list, with `:layout_element` added when a previous
  `Breeze.Viewport` is available.

  It returns a keyword list. `style: value` adds a binary, map, or list of style
  modifiers. `scroll_y: top`, `scroll_x: left`, and
  `scroll: {top, left}` control the viewport offset. Any other atom/value pair
  becomes a renderer flag; common examples include `selected: true`,
  `default_focus: true`, and `focus_scope: :trap`.

  ## Animation

  `animate/5` receives the element type, its rendered `BackBreeze.Box`, the
  element flags, implicit state, and a context map. It may return a box directly,
  `{:ok, box}`, or `{:ok, box, options}`. The only animation option is
  `overlays: overlays`; overlays are collected when `:rerender_every` is a
  positive interval or `:change`. If omitted, only the returned box is used;
  returned overlays are ignored.

  Breeze calls `animate/5` for roots and children during a normal render.
  `:rerender_every` additionally schedules lightweight asynchronous calls for
  the root when set to a positive interval. Use `:change` to update overlays
  without scheduling animation ticks. Other components' animation ticks may
  still cause these overlays to be recomputed.
  The context contains `:phase`, `:frame`, `:now`, `:pending?`,
  `:focused?`, `:last_render_at`, `:last_interaction_at`, `:theme`, `:id`, and
  `:layout`.
  """

  @typedoc "State map owned by an implicit implementation."
  @type state :: map()

  @typedoc "The implicit root or one of its child elements."
  @type element_type :: :root | :child

  @typedoc "Attributes collected from an implicit element."
  @type attributes :: map()

  @typedoc "Renderer flags attached to an implicit element."
  @type flags :: keyword()

  @typedoc "A decoded terminal key name."
  @type key_name :: String.t()

  @typedoc "The kind of input event dispatched to an implicit."
  @type event_type :: :input

  @typedoc "A string-keyed terminal input payload supplied to an implicit."
  @type input_event :: %{optional(String.t()) => term()}

  @typedoc "An unrestricted named-event payload emitted by an implicit."
  @type event_payload :: term()

  @typedoc "An option returned while initializing implicit state."
  @type init_option ::
          {:rerender_every, pos_integer() | :change}
          | {:active_when_pending, boolean()}
          | {:active_when_focused, boolean()}
          | {:captures_keys, boolean() | [key_name()]}
          | {:captures_printable_keys, boolean()}
          | {:batch_printable_keys, boolean()}
          | {:captures_control_keys, boolean()}
          | {:captures_focus_keys, boolean()}
          | {:requires_layout_rerender, boolean() | :width | :height}
          | {:state_change_requires_rerender, boolean()}
  @typedoc "A valid return value from `c:init/3`."
  @type init_result :: {:ok, state()} | {:ok, state(), [init_option()]}

  @typedoc "An option returned with an implicit event action."
  @type event_option :: {:focus, String.t() | nil} | {:capture_mouse, boolean() | :drag}

  @typedoc "A valid return value from `c:handle_event/3`."
  @type event_reply ::
          {:noreply, state()}
          | {:noreply, state(), [{:consumed, boolean()} | {:capture_mouse, boolean() | :drag}]}
          | {{:change, event_payload()}, state()}
          | {{:change, event_payload()}, state(), [event_option()]}
          | {{:submit, event_payload()}, state()}
          | {{:delegate, String.t()}, state()}
  @typedoc "A style, scroll, or state modifier returned during rendering."
  @type modifier ::
          {:style, binary() | map() | list()}
          | {:scroll_y, integer()}
          | {:scroll_x, integer()}
          | {:scroll, {integer(), integer()}}
          | {atom(), term()}
  @typedoc "Runtime context supplied to `c:animate/5`."
  @type animation_context :: %{
          required(:phase) => :base | :async,
          required(:frame) => non_neg_integer(),
          required(:now) => integer() | nil,
          required(:pending?) => boolean(),
          required(:focused?) => boolean(),
          required(:last_render_at) => integer() | nil,
          required(:last_interaction_at) => integer() | nil,
          required(:theme) => Breeze.Theme.t(),
          required(:id) => String.t() | nil,
          required(:layout) => Breeze.Viewport.t() | nil
        }
  @typedoc "An option returned from an animation pass."
  @type animation_option :: {:overlays, [map()]}

  @typedoc "A valid return value from `c:animate/5`."
  @type animation_reply ::
          %BackBreeze.Box{}
          | {:ok, %BackBreeze.Box{}}
          | {:ok, %BackBreeze.Box{}, [animation_option()]}

  @doc """
  Initializes state from the owned children, root attributes, and previous state.
  """
  @callback init([attributes()], attributes(), state()) :: init_result()

  @doc """
  Handles an event captured by the implicit and returns its next state and action.
  """
  @callback handle_event(event_type(), input_event(), state()) :: event_reply()

  @doc """
  Returns renderer modifiers for the implicit root or one of its children.
  """
  @callback handle_modifiers(element_type(), flags(), state()) :: [modifier()]

  @doc """
  Transforms a rendered box during the normal render or a periodic animation pass.
  """
  @callback animate(
              element_type(),
              %BackBreeze.Box{},
              flags(),
              state(),
              animation_context()
            ) :: animation_reply()

  @doc """
  Projects read-only state passed to `animate/5` in a compact snapshot.

  Event handling and local rendering retain the original state in the view
  process. The compositor receives the projected state for painting and
  asynchronous animation, so `animate/5` must accept both representations.
  Use this to exclude buffers or precompute visible data before crossing a
  process boundary. The callback must not schedule work or mutate view state.

  Without this callback, animation receives the original state as before.
  Inspector snapshots also retain the original state.
  """
  @callback animation_state(state(), Breeze.Viewport.t() | map() | nil) :: state()

  @optional_callbacks handle_event: 3, animate: 5, animation_state: 2
end
