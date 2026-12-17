defmodule Breeze.Server.State.Terminal do
  @moduledoc false

  defstruct [
    :terminal,
    :reader,
    :terminal_cleanup,
    :inline,
    :alt_screen?,
    :alt_screen_active?,
    :hide_cursor?,
    :mouse_mode,
    :pointer,
    :crash_scrollback?,
    :terminal_size_override,
    clipboard: %{capabilities: %{osc52: :unknown, supported: false}, opts: []}
  ]
end

defmodule Breeze.Server.State.Input do
  @moduledoc false

  defstruct [
    :pending_ref,
    :pending_started_at,
    :pending_sync_child_render_id,
    :render_cause,
    :render_timer,
    :render_timer_token,
    queued_input: :queue.new(),
    flush_scheduled?: false,
    render_after_flush?: false,
    render_boundary?: false,
    last_interaction_at: nil,
    global_keybindings: []
  ]
end

defmodule Breeze.Server.State.Frame do
  @moduledoc false

  defstruct [
    :last_payload,
    :last_lines,
    :display,
    :display_owner,
    :display_owner_ref,
    :display_sys_timeout,
    renderer: Breeze.Server.Frame,
    base_output: "",
    last_overlays: [],
    display_suspended_pids: [],
    resume_on_input?: false,
    decorations: [],
    animation_timer: nil,
    animation_generation: nil,
    next_tick_at: nil,
    last_render_at: nil,
    last_render_started_at: nil
  ]
end

defmodule Breeze.Server.State.Debug do
  @moduledoc false

  defstruct subscribers: MapSet.new(),
            stats: %{},
            push_timer: nil,
            push_interval_ms: 250,
            busy_delay_ms: 120,
            frame_delay_ms: 80
end

defmodule Breeze.Server.State.Inspector do
  @moduledoc false

  defstruct config: false,
            visible?: false,
            selected_id: nil,
            hovered_id: nil,
            panel_position: :bottom,
            subscribers: MapSet.new()
end

defmodule Breeze.Server.State.Rendered do
  @moduledoc false

  defstruct tracking_table: nil,
            dragging?: false,
            runtime_hooks: [],
            screen_dim?: false,
            boxes: %{},
            elements: %{},
            render_tree: nil,
            render_tree_meta: %{},
            code_tree_meta: %{},
            viewports: %{},
            mouse_targets: %{},
            flags: %{},
            focus_meta: %{},
            implicit_state: %{},
            implicit_meta: %{}
end
