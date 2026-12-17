defmodule Breeze.Server do
  @moduledoc """
  Public server entrypoint for Breeze applications.

  `start_link/1` returns the PID of the complete Breeze session. Use that PID
  with `stop/1`; renderer and view processes behind the session are private
  implementation details.

  A view that returns `{:stop, term}` ends only its session. It restores the
  terminal and releases session-owned processes without halting the host VM,
  so SSH listeners, supervisors, and sibling sessions continue running.

  ## Startup Options

  `start_link/1` and `run/1` accept these public startup options:

    * `:view` - the root view module. Required.
    * `:start_opts` - keyword options passed to the root view's
      `mount/2`. Defaults to `[]`.
    * `:theme` - a `Breeze.Theme`, theme map/keyword, or built-in
      theme atom.
    * `:global_keybindings` - app-wide keybindings checked before
      focused event handling.
    * `:reload` - enables live code reload. Defaults to
      `Application.get_env(:breeze, :reload, false)`. Pass `true`
      to enable reload in dev, or a keyword list for reload options.
      Pass `{module, function, args}` to synchronize with an external reloader
      and retry an undefined render call once, without starting a file watcher.
    * `:inspector` - enables inspector support. Defaults to `false`.
      Pass `true` or keyword options such as `:toggle_key`, `:move_key`,
      and `remote: false` to keep inspection local without starting
      distributed Erlang. See `Breeze.Inspector` for the complete feature and
      option reference.
    * `:logger` - configures Breeze log capture. Pass `:attach` to add a
      handler while preserving existing handlers, `:replace` to temporarily
      silence the default handler, a keyword list with `:mode` and
      `:max_entries`, or `false` to disable capture. Inspector-enabled servers
      default to `:attach`; other servers default to `false`.
    * `:runtime_hooks` - opt-in lifecycle hooks used by external development
      tooling. Pass a list of hook modules or `{module, options}` tuples. Hooks
      can lazily read runtime state and diagnostics from their event context.
      Periodic animation passes are excluded unless that hook sets
      `notify_animation?: true`.
    * `:alt_screen` - enters the terminal alternate screen. Defaults
      to `true`.
    * `:screen` - `:fullscreen` (default) or `:inline`. Inline mode draws below
      existing output on the normal screen and leaves its final frame visible.
      It overrides `:alt_screen` to `false`.
    * `:inline_height` - `:auto` (default) grows the inline region with its
      content, up to the terminal height. A positive integer reserves that many
      rows, capped at the terminal height, and becomes the view's screen height.
    * `:hide_cursor` - hides the terminal cursor while the app runs.
      Defaults to `true`.
    * `:enhanced_keyboard` - enables enhanced keyboard reporting.
      Defaults to `true`.
    * `:mouse` - enables mouse tracking. Defaults to `false`. Pass
      `true` for click mode or keyword options for
      `Termite.Screen.enable_mouse/2`. Mouse tracking also captures wheel
      events, so normal mouse-wheel scrollback is generally unavailable while
      enabled, including in inline mode. History is retained. Use the terminal's
      scrollback shortcuts or mouse-capture bypass, if supported. Keep `false`
      for normal terminal scrolling and text selection.
    * `:terminal_opts` - options passed to `Termite.Terminal.start/1`
      when Breeze starts the terminal.
    * `:terminal` - an existing `%Termite.Terminal{}` to use instead
      of starting one.
    * `:frame_renderer` - module implementing `build_payload/5` with the same
      arguments as `Breeze.Server.Frame`. Defaults to `Breeze.Server.Frame`.
      Receives complete base rows and overlays before terminal/SSH output.
      Inline sessions use the built-in renderer unless the module also implements
      `build_payload/6` and honors the `:row_offset` and `:clear` options.
    * `:render_errors` - crash rendering options. Pass
      `view: MyErrorView` to override the crash screen view. Defaults
      to the built-in crash view. See `Breeze.ErrorView` for the custom view
      behaviour and its optional callbacks. Pass `keybindings: [...]` to configure
      custom crash screen actions as `{key, label, action}` tuples.
      Supported actions are `:restart`, `:hard_restart`, `:stop`,
      `:copy_details`, and `:print_details`. A restart restores surviving
      runtime state when possible. A hard restart remounts the root view from
      its original start options. The built-in crash view uses `y` to attempt
      clipboard copying and `p` to print details to the normal screen for manual
      copying. Printed details remain visible until `r` resumes, `R` hard restarts,
      or `q` quits. Custom error views receive these assigns: `@view`, the crashed
      root view module; `@crash`, the crash map; `@kind`, the crash kind;
      `@reason`, the exception, exit reason, or thrown value; `@stacktrace`, the
      captured stacktrace; and `@breeze.keybindings`, the configured visible
      keybindings.
  """

  use GenServer

  alias Breeze.Runtime.Hook

  alias Breeze.InputRouter.CursorPosition

  alias Breeze.Server.{
    StateReplacement,
    Debug,
    Dimensions,
    Error,
    Frame,
    FrameDisplay,
    Inline,
    Input,
    Inspector,
    RenderTracking
  }

  alias Breeze.Server.State

  @flush_input_batch :flush_input_batch
  @flush_input_render :flush_input_render
  @input_render_interval_ms 16
  @logger_collector_attempts 3
  defstruct [
    :input_router,
    :child_view_supervisor,
    :owns_child_view_supervisor?,
    :remote_inspector_supervisor,
    :view_pid,
    :view,
    :start_opts,
    :reload_opts,
    :reloader_pid,
    :logger_collector,
    :focused,
    :theme,
    :apply_theme_defaults?,
    :render_errors,
    :child_process_flags,
    :crash,
    children: %{},
    terminal_state: %State.Terminal{},
    input: %State.Input{},
    frame: %State.Frame{},
    debug: %State.Debug{},
    inspector_state: %State.Inspector{},
    rendered: %State.Rendered{}
  ]

  @type runtime_hook_config :: Breeze.Runtime.Hook.config()

  @typedoc "A public Breeze server startup option."
  @type option ::
          {:view, module()}
          | {:start_opts, keyword()}
          | {:alt_screen, boolean()}
          | {:screen, :fullscreen | :inline}
          | {:inline_height, :auto | pos_integer()}
          | {:hide_cursor, boolean()}
          | {:enhanced_keyboard, boolean()}
          | {:mouse, boolean() | keyword()}
          | {:terminal_opts, keyword()}
          | {:terminal, %Termite.Terminal{}}
          | {:frame_renderer, module()}
          | {:reload, boolean() | keyword() | {module(), atom(), list()}}
          | {:theme, Breeze.Theme.t() | map() | keyword() | atom()}
          | {:global_keybindings, list()}
          | {:inspector, boolean() | keyword()}
          | {:logger, false | :attach | :replace | keyword()}
          | {:runtime_hooks, [runtime_hook_config()]}
          | {:render_errors, keyword()}

  @doc """
  Start the Breeze application.

  Returns the session PID. See the module documentation for startup options.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    Breeze.InputRouter.start_link(opts)
  end

  @doc """
  Run the Breeze application until it exits.

  This is intended for interactive sessions such as IEx. It starts the terminal
  input router without linking it to the caller, waits for the app to stop, and
  returns `:ok` instead of halting the VM.

  In SSH-backed IEx sessions (including NervesSSH), input and output use that
  session's I/O device. Local and distributed remote IEx retain the terminal
  driver proxy. Explicit `:terminal` or `:terminal_opts` adapters take precedence.
  """
  @spec run(keyword()) :: :ok | {:error, term()}
  def run(opts) do
    opts = put_internal_new(opts, :pause_iex, true)

    case Breeze.InputRouter.start(opts) do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, :normal} -> :ok
          {:DOWN, ^ref, :process, ^pid, :shutdown} -> :ok
          {:DOWN, ^ref, :process, ^pid, {:shutdown, _}} -> :ok
          {:DOWN, ^ref, :process, ^pid, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Stops a Breeze session after restoring its terminal and releasing owned
  resources.

  Stopping an already-terminated session is a no-op.
  """
  @spec stop(pid()) :: :ok
  def stop(pid) when is_pid(pid) do
    GenServer.stop(pid, :normal, :infinity)
  catch
    :exit, :noproc -> :ok
    :exit, {:noproc, {GenServer, :stop, _args}} -> :ok
  end

  @doc """
  Appends text above an inline session's live region, then redraws it.

  Text is wrapped to the terminal width and terminated with a newline. ANSI
  colors, text styles and OSC 8 hyperlinks are preserved. Other terminal controls
  are removed. Styles are reset and hyperlinks are closed before redrawing the
  live region. Completed output becomes
  normal terminal scrollback as the screen fills. Returns `{:error, :not_inline}`
  for fullscreen sessions.

  From a view callback, use `Breeze.View.append_scrollback/2` instead.
  """
  @spec append_scrollback(pid(), IO.chardata()) :: :ok | {:error, :not_inline}
  def append_scrollback(session, content) when is_pid(session) do
    server = runtime_pid(session)
    GenServer.call(server, {:append_scrollback, IO.chardata_to_string(content)})
  end

  @doc false
  @spec runtime_pid(pid()) :: pid()
  def runtime_pid(session_pid) when is_pid(session_pid) do
    GenServer.call(session_pid, :runtime_pid)
  end

  @doc false
  @spec start_app_link(keyword()) :: GenServer.on_start()
  def start_app_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc false
  def live_snapshot(pid, child_id, opts \\ []) when is_pid(pid) and is_binary(child_id) do
    GenServer.call(pid, {:live_snapshot, child_id, opts})
  end

  @doc false
  @spec runtime_state(pid(), keyword()) ::
          {:ok, Breeze.Runtime.State.t()} | {:error, term()}
  def runtime_state(pid, opts \\ []) when is_pid(pid) and is_list(opts) do
    GenServer.call(pid, {:runtime_state, opts}, Keyword.get(opts, :call_timeout, :infinity))
  end

  @doc false
  def display_frame(pid, frame, opts \\ [])
      when is_pid(pid) and (frame == :live or is_map(frame)) and is_list(opts) do
    GenServer.call(pid, {:display_frame, frame, opts}, :infinity)
  end

  @doc false
  def pause_runtime(pid) when is_pid(pid) do
    GenServer.call(pid, :pause_runtime, :infinity)
  end

  @doc false
  def replace_state(pid, %Breeze.Runtime.State{} = runtime_state) when is_pid(pid) do
    GenServer.call(pid, {:replace_state, runtime_state}, :infinity)
  end

  @doc false
  def dispatch_live_input(pid, child_id, input, opts \\ [])
      when is_pid(pid) and is_binary(child_id) do
    GenServer.call(pid, {:live_input, child_id, input, opts})
  end

  @doc false
  def request_live_snapshot(pid, child_id, recipient, ref, opts \\ [])
      when is_pid(pid) and is_binary(child_id) and is_pid(recipient) do
    GenServer.cast(pid, {:live_snapshot, child_id, recipient, ref, opts})
  end

  @doc false
  def focused_implicit_metadata(pid) do
    GenServer.call(pid, :focused_implicit_meta)
  end

  @doc false
  @spec inspector_render_tree(pid(), keyword()) :: map()
  def inspector_render_tree(pid, opts \\ []) do
    GenServer.call(pid, {:inspector_render_tree, opts})
  end

  @doc false
  @spec select_inspector(pid(), String.t()) :: :ok
  def select_inspector(pid, id) when is_pid(pid) and is_binary(id) do
    GenServer.cast(pid, {:select_inspector, id})
  end

  defp internal_opts(opts), do: keyword_group(opts, :internal)

  defp render_errors_opts(opts), do: keyword_group(opts, :render_errors)

  defp put_internal_new(opts, key, value) do
    if Keyword.has_key?(keyword_group(opts, :internal), key) do
      opts
    else
      Keyword.put(opts, :internal, Keyword.put(keyword_group(opts, :internal), key, value))
    end
  end

  defp keyword_group(opts, key) do
    case Keyword.get(opts, key, []) do
      group when is_list(group) -> group
      _other -> []
    end
  end

  defp runtime_hook_configs(opts) do
    case Keyword.get(opts, :runtime_hooks, []) do
      configs when is_list(configs) -> configs
      other -> raise ArgumentError, ":runtime_hooks must be a list, got: #{inspect(other)}"
    end
  end

  defp child_view_supervisor(internal_opts) do
    case Keyword.get(internal_opts, :child_view_supervisor) do
      supervisor when is_pid(supervisor) ->
        {supervisor, false}

      _supervisor ->
        {:ok, supervisor} = Breeze.ChildViewSupervisor.start_link()
        {supervisor, true}
    end
  end

  defp remote_inspector_supervisor(false, _internal_opts), do: nil

  defp remote_inspector_supervisor(true, internal_opts) do
    case Keyword.get(internal_opts, :remote_inspector_supervisor) do
      supervisor when is_pid(supervisor) ->
        supervisor

      _supervisor ->
        {:ok, supervisor} = Breeze.RemoteInspector.Supervisor.start_link()
        supervisor
    end
  end

  defp logger_collector(config, _runtime_opts, _attempts) when config in [false, nil],
    do: {:ok, nil}

  defp logger_collector(config, runtime_opts, attempts) do
    with {:ok, pid} <- ensure_logger_collector(),
         :ok <- Breeze.Logger.Collector.configure(self(), config, runtime_opts) do
      {:ok, pid}
    else
      {:error, :not_started} when attempts > 1 ->
        logger_collector(config, runtime_opts, attempts - 1)

      other ->
        other
    end
  end

  defp ensure_logger_collector do
    case Process.whereis(Breeze.Logger.Collector) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        case Breeze.Logger.Collector.start_link(ephemeral: true) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} when is_pid(pid) -> {:ok, pid}
          other -> other
        end
    end
  end

  @impl true
  def init(opts) do
    opts = Inline.validate_options!(opts)
    view = Keyword.fetch!(opts, :view)
    frame_renderer = Keyword.get(opts, :frame_renderer, Frame)

    unless Code.ensure_loaded?(frame_renderer) and
             function_exported?(frame_renderer, :build_payload, 5) do
      raise ArgumentError, "frame_renderer must implement build_payload/5"
    end

    start_opts = Keyword.get(opts, :start_opts, [])
    internal_opts = internal_opts(opts)
    child_process_flags = Keyword.get(internal_opts, :child_process_flags, [])
    terminal_size_override = Keyword.get(internal_opts, :terminal_size_override)
    input_router = Keyword.get(opts, :input_router)
    if is_pid(input_router), do: Process.monitor(input_router)

    {child_view_supervisor, owns_child_view_supervisor?} =
      child_view_supervisor(internal_opts)

    render_errors = Error.normalize(render_errors_opts(opts))

    terminal = Keyword.fetch!(opts, :terminal)
    {terminal, inline, messages} = init_inline(terminal, opts, internal_opts)

    terminal = apply_terminal_layout(terminal, inline, terminal_size_override)
    alt_screen? = is_nil(inline) and Keyword.get(opts, :alt_screen, true)

    theme = Breeze.Theme.new(Keyword.get(opts, :theme), terminal: terminal)
    theme_source = Keyword.get(opts, :theme)
    apply_theme_defaults? = Breeze.Theme.defaults_enabled?(Keyword.get(opts, :theme))
    inspector_config = Keyword.get(opts, :inspector, false)
    inspector_enabled? = inspector_enabled?(inspector_config)

    remote_inspector_enabled? =
      inspector_enabled? and Breeze.Inspector.remote?(%{inspector: inspector_config})

    remote_inspector_supervisor =
      remote_inspector_supervisor(remote_inspector_enabled?, internal_opts)

    logger_config =
      if Keyword.has_key?(opts, :logger) do
        Keyword.fetch!(opts, :logger)
      else
        if remote_inspector_enabled?, do: :attach, else: false
      end

    runtime_hooks =
      Hook.init(
        runtime_hook_configs(opts) ++ Breeze.Inspector.page_runtime_hooks(inspector_config),
        %{
          server_pid: self(),
          view: view,
          screen: terminal.size
        }
      )

    if remote_inspector_enabled? do
      _ = Breeze.RemoteInspector.ensure_app_distribution(view: view)
    end

    {:ok, logger_collector} =
      logger_collector(
        logger_config,
        [remote_inspector: remote_inspector_enabled?, view: view],
        @logger_collector_attempts
      )

    session = self()

    child_start_result =
      Breeze.ChildViewSupervisor.start_child(
        child_view_supervisor,
        view: view,
        reload:
          Keyword.get(
            normalize_reload_opts(
              Keyword.get(opts, :reload, Application.get_env(:breeze, :reload, false))
            ) || [],
            :sync
          ),
        start_opts: start_opts,
        terminal: terminal,
        theme: theme,
        theme_source: theme_source,
        apply_theme_defaults?: apply_theme_defaults?,
        process_flags: child_process_flags,
        render_tree?: inspector_enabled?,
        server: self(),
        global_keybindings: Keyword.get(opts, :global_keybindings, []),
        invalidate: fn
          nil -> send(session, :child_invalidated)
          child_id -> send(session, {:child_invalidated, child_id})
        end
      )

    view_pid = unwrap_start_result(child_start_result)

    Process.monitor(view_pid)

    {focused, theme, apply_theme_defaults?} =
      case Breeze.ChildServer.metadata(view_pid) do
        %{
          focused: focused,
          theme: child_theme,
          apply_theme_defaults?: child_apply_theme_defaults?
        } ->
          {focused, child_theme, child_apply_theme_defaults?}

        %{focused: focused, theme: child_theme} ->
          {focused, child_theme, apply_theme_defaults?}

        %{focused: focused} ->
          {focused, theme, apply_theme_defaults?}

        _ ->
          {nil, theme, apply_theme_defaults?}
      end

    state =
      %__MODULE__{
        terminal_state: %State.Terminal{
          terminal: terminal,
          reader: terminal.reader,
          terminal_cleanup: Keyword.get(internal_opts, :terminal_cleanup),
          inline: inline,
          alt_screen?: alt_screen?,
          alt_screen_active?: alt_screen?,
          hide_cursor?: Keyword.get(opts, :hide_cursor, true),
          mouse_mode: Keyword.get(opts, :mouse, false),
          terminal_size_override: terminal_size_override,
          clipboard: %{
            capabilities: %{osc52: :unknown, supported: false},
            opts: Keyword.get(internal_opts, :clipboard, [])
          }
        },
        input_router: input_router,
        child_view_supervisor: child_view_supervisor,
        owns_child_view_supervisor?: owns_child_view_supervisor?,
        remote_inspector_supervisor: remote_inspector_supervisor,
        view_pid: view_pid,
        view: view,
        start_opts: start_opts,
        reload_opts:
          normalize_reload_opts(
            Keyword.get(opts, :reload, Application.get_env(:breeze, :reload, false))
          ),
        logger_collector: logger_collector,
        focused: focused,
        theme: theme,
        apply_theme_defaults?: apply_theme_defaults?,
        render_errors: render_errors,
        child_process_flags: child_process_flags,
        input: %State.Input{
          global_keybindings: Keyword.get(opts, :global_keybindings, [])
        },
        frame: %State.Frame{
          renderer: frame_renderer,
          last_render_at: System.monotonic_time(:millisecond),
          display_sys_timeout: Keyword.get(internal_opts, :frame_display_sys_timeout)
        },
        debug: %State.Debug{},
        inspector_state: %State.Inspector{config: Keyword.get(opts, :inspector, false)},
        rendered: %State.Rendered{
          tracking_table: RenderTracking.new_table(),
          runtime_hooks: runtime_hooks
        }
      }

    state = maybe_start_reloader(state)

    if remote_inspector_enabled? do
      :ok = Breeze.RemoteInspector.register_app(self())

      {:ok, _connector} =
        Breeze.RemoteInspector.Supervisor.start_connector(
          state.remote_inspector_supervisor,
          self()
        )
    end

    {:ok, render_base(state), {:continue, {:cursor_input, messages}}}
  end

  @impl true
  def handle_continue({:cursor_input, messages}, state),
    do: CursorPosition.replay(messages, state, &handle_info/2)

  defp unwrap_start_result({:ok, pid}) when is_pid(pid), do: pid

  defp unwrap_start_result({:error, {reason, stacktrace}}) when is_list(stacktrace) do
    :erlang.raise(:error, reason, stacktrace)
  end

  defp unwrap_start_result({:error, reason}), do: exit(reason)

  @impl true
  def handle_call(
        {:append_scrollback, _content},
        _from,
        %{terminal_state: %{inline: nil}} = state
      ) do
    {:reply, {:error, :not_inline}, state}
  end

  def handle_call({:append_scrollback, content}, _from, state) do
    {:reply, :ok, state |> append_inline_history(content) |> render_frame()}
  end

  def handle_call(:stats, _from, state) do
    {:reply, Debug.snapshot(state), state}
  end

  def handle_call({:display_frame, :live, _opts}, _from, state) do
    {:reply, :ok, restore_live_frame(state, :frame_display_restore)}
  end

  def handle_call({:display_frame, _frame, _opts}, _from, %{crash: crash} = state)
      when not is_nil(crash) do
    {:reply, {:error, :crash_active}, state}
  end

  def handle_call({:display_frame, frame, opts}, _from, state) do
    case FrameDisplay.normalize(frame) do
      {:ok, frame} ->
        state =
          state
          |> settle_deferred_input_render()
          |> FrameDisplay.activate(frame, Keyword.get(opts, :owner))
          |> render_frame()

        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:pause_runtime, _from, %{crash: crash} = state) when not is_nil(crash) do
    {:reply, {:error, :crash_active}, state}
  end

  def handle_call(:pause_runtime, _from, state) do
    {:reply, :ok, state |> settle_deferred_input_render() |> FrameDisplay.pause_current()}
  end

  def handle_call(
        {:replace_state, %Breeze.Runtime.State{} = runtime_state},
        _from,
        state
      ) do
    case replace_runtime_state(state, runtime_state) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:runtime_state, _opts}, _from, state)
      when not is_nil(state.frame.display) do
    {:reply, {:error, :frame_display_active}, state}
  end

  def handle_call({:runtime_state, opts}, _from, state) do
    state = settle_deferred_input_render(state)
    {:reply, Breeze.Runtime.State.capture_server(state, opts), state}
  end

  def handle_call({:live_snapshot, _child_id, _opts}, _from, state)
      when not is_nil(state.frame.display) do
    {:reply, {:error, :frame_display_active}, state}
  end

  def handle_call({:live_snapshot, child_id, opts}, _from, state) do
    state = settle_deferred_input_render(state)
    {reply, state} = render_live_snapshot(state, child_id, opts)
    {:reply, reply, state}
  end

  def handle_call(
        {:live_input, child_id, input, opts},
        _from,
        %{frame: %{resume_on_input?: true}} = state
      ) do
    state = resume_frame_for_interaction(state)
    {reply, state} = dispatch_live_child_input(state, child_id, input, opts)
    {:reply, reply, state}
  end

  def handle_call({:live_input, _child_id, _input, _opts}, _from, state)
      when not is_nil(state.frame.display) do
    {:reply, {:error, :frame_display_active}, state}
  end

  def handle_call({:live_input, child_id, input, opts}, _from, state) do
    state = settle_deferred_input_render(state)
    {reply, state} = dispatch_live_child_input(state, child_id, input, opts)
    {:reply, reply, state}
  end

  def handle_call(:inspector_snapshot, _from, state) do
    state = settle_deferred_input_render(state)
    {:reply, Breeze.Inspector.snapshot(state), state}
  end

  def handle_call({:inspector_render_tree, opts}, _from, state) do
    state = settle_deferred_input_render(state)
    {:reply, Breeze.Inspector.render_tree(state, opts), state}
  end

  def handle_call(:focused_implicit_meta, _from, state) do
    state = maybe_settle_deferred_input_routing(state)
    metadata = if is_nil(state.frame.display), do: focused_implicit_meta(state), else: %{}
    {:reply, metadata, state}
  end

  @impl true
  def handle_cast({:live_snapshot, child_id, recipient, ref, _opts}, state)
      when not is_nil(state.frame.display) do
    if is_pid(recipient) do
      send(
        recipient,
        {:breeze_live_snapshot, ref, child_id, {:error, :frame_display_active}}
      )
    end

    {:noreply, state}
  end

  def handle_cast({:live_snapshot, child_id, recipient, ref, opts}, state) do
    if is_pid(recipient) do
      state = settle_deferred_input_render(state)
      {reply, state} = render_live_snapshot(state, child_id, opts)

      send(
        recipient,
        {:breeze_live_snapshot, ref, child_id, reply}
      )

      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:subscribe_debug, subscriber}, state) do
    if is_pid(subscriber), do: Process.monitor(subscriber)

    state = update_debug(state, subscribers: MapSet.put(state.debug.subscribers, subscriber))

    state =
      if state.debug.stats == %{} do
        state
      else
        Debug.push_now(state)
      end

    {:noreply, state}
  end

  def handle_cast({:subscribe_inspector, subscriber}, state) do
    if is_pid(subscriber), do: Process.monitor(subscriber)

    state =
      state
      |> settle_deferred_input_render()
      |> update_inspector(subscribers: MapSet.put(state.inspector_state.subscribers, subscriber))

    {:noreply, Inspector.push_snapshot_now(state)}
  end

  def handle_cast({:select_inspector, id}, state) when is_binary(id) do
    state =
      if Breeze.Inspector.enabled?(state) do
        state
        |> update_inspector(selected_id: id, hovered_id: id)
        |> Breeze.Inspector.sync_selected_id()
        |> maybe_render_base(:remote_inspector_select)
      else
        state
      end

    {:noreply, state}
  end

  @impl true
  def handle_info({:breeze_scrollback, content}, state) do
    state = append_inline_history(state, content)

    # An asynchronous callback can still be producing the assigns for this
    # frame. Its reply will render the history and the new live content together.
    render? = state.terminal_state.inline && is_nil(state.input.pending_ref)
    {:noreply, if(render?, do: render_frame(state), else: state)}
  end

  def handle_info(
        {reader, {:data, data}},
        %{terminal_state: %{reader: reader}, frame: %{resume_on_input?: true}} = state
      ) do
    {:noreply, state |> resume_frame_for_interaction() |> enqueue_reader_data(data)}
  end

  def handle_info(
        {reader, {:data, _data}},
        %{terminal_state: %{reader: reader}, frame: %{display: display}} = state
      )
      when not is_nil(display) do
    {:noreply, Input.reset_pipeline(state)}
  end

  def handle_info({reader, {:data, data}}, %{terminal_state: %{reader: reader}} = state) do
    {:noreply, enqueue_reader_data(state, data)}
  end

  def handle_info({reader, {:event, event}}, %{terminal_state: %{reader: reader}} = state) do
    case safe_call(fn ->
           Breeze.ChildServer.dispatch_info(state.view_pid, event, state.terminal_state.terminal)
         end) do
      {:ok, {:stop, _focused}} ->
        stop_runtime(state)

      {:ok, {:noreply, focused}} ->
        {:noreply, %{state | focused: focused}}

      {:crash, crash} ->
        {:noreply, enter_crash_state(state, crash)}
    end
  end

  def handle_info({reader, {:signal, :winch}}, %{terminal_state: %{reader: reader}} = state) do
    {state, messages} = resize_terminal(state)

    case redraw_after_resize(state) do
      {:noreply, state} -> CursorPosition.replay(messages, state, &handle_info/2)
      stopped -> stopped
    end
  end

  def handle_info(
        {:breeze_clipboard, reader, clipboard},
        %{terminal_state: %{reader: reader}} = state
      ) do
    state = put_in(state.terminal_state.clipboard.capabilities, clipboard)

    for pid <- [state.view_pid | Enum.map(state.children, fn {_, child} -> child.pid end)],
        is_pid(pid),
        Process.alive?(pid) do
      safe_call(fn -> Breeze.ChildServer.put_clipboard(pid, clipboard) end)
    end

    state = if state.crash, do: render_crash(state), else: maybe_render_base(state, :clipboard)
    {:noreply, state}
  end

  def handle_info({:ensure_runtime_palette, :system}, %{input_router: pid} = state)
      when is_pid(pid) do
    send(pid, {:ensure_runtime_palette, :system})
    {:noreply, state}
  end

  def handle_info({:clear_crash_notice, ref}, %{crash: %{notice_ref: ref} = crash} = state) do
    crash = Map.drop(crash, [:notice, :notice_ref])
    {:noreply, state |> Map.put(:crash, crash) |> render_crash()}
  end

  def handle_info({:clear_crash_notice, _ref}, state), do: {:noreply, state}

  def handle_info(:child_invalidated, %{crash: crash} = state) when not is_nil(crash) do
    {:noreply, state}
  end

  def handle_info(:child_invalidated, %{frame: %{display: display}} = state)
      when not is_nil(display) do
    {:noreply, render_frame(Debug.increment_stat(state, :child_invalidated_count))}
  end

  def handle_info(:child_invalidated, state) do
    state = Debug.increment_stat(state, :child_invalidated_count)
    {:noreply, maybe_render_base(state, :child_invalidated)}
  end

  def handle_info({:child_invalidated, _child_id}, %{crash: crash} = state)
      when not is_nil(crash) do
    {:noreply, state}
  end

  def handle_info({:child_invalidated, child_id}, %{frame: %{display: display}} = state)
      when not is_nil(display) do
    state =
      if debug_child_id?(child_id) do
        state
      else
        Debug.increment_stat(state, :child_invalidated_count)
      end

    {:noreply, render_frame(state)}
  end

  def handle_info({:child_invalidated, child_id}, state) do
    state =
      if debug_child_id?(child_id) do
        state
      else
        Debug.increment_stat(state, :child_invalidated_count)
      end

    {:noreply, maybe_render_invalidated_child(state, child_id)}
  end

  def handle_info(@flush_input_batch, %{frame: %{display: display}} = state)
      when not is_nil(display) do
    state =
      state
      |> Debug.increment_stat(:flush_input_batch_count)
      |> Input.reset_pipeline()
      |> render_frame()

    {:noreply, state}
  end

  def handle_info(@flush_input_batch, state) do
    state = Debug.increment_stat(state, :flush_input_batch_count)

    state = state |> update_input(flush_scheduled?: false) |> maybe_render_before_input_boundary()

    case flush_input_batch(state) do
      {:stop, state} ->
        stop_runtime(state)

      {:noreply, state} ->
        state =
          state
          |> maybe_render_or_schedule_input()
          |> schedule_input_flush()

        {:noreply, state}
    end
  end

  def handle_info(
        {@flush_input_render, token},
        %{input: %{render_timer_token: token}, frame: %{display: display}} = state
      )
      when not is_nil(display) do
    state = update_input(state, render_timer: nil, render_timer_token: nil)

    {:noreply, state}
  end

  def handle_info({@flush_input_render, token}, %{input: %{render_timer_token: token}} = state) do
    state =
      state
      |> update_input(render_timer: nil, render_timer_token: nil)
      |> maybe_render_after_input()

    {:noreply, state}
  end

  def handle_info({@flush_input_render, _stale_token}, state), do: {:noreply, state}

  def handle_info(
        {:animation_tick, generation},
        %{frame: %{animation_generation: generation, display: display}} = state
      )
      when not is_nil(display) do
    state = Debug.increment_stat(state, :animation_tick_count)

    {:noreply,
     update_frame(state,
       animation_timer: nil,
       animation_generation: nil,
       next_tick_at: nil
     )}
  end

  def handle_info(
        {:animation_tick, generation},
        %{frame: %{animation_generation: generation, decorations: []}} = state
      ) do
    state = Debug.increment_stat(state, :animation_tick_count)

    {:noreply,
     update_frame(state,
       animation_timer: nil,
       animation_generation: nil,
       next_tick_at: nil
     )}
  end

  def handle_info(
        {:animation_tick, generation},
        %{frame: %{animation_generation: generation}} = state
      ) do
    started_at = System.monotonic_time(:microsecond)
    state = Debug.increment_stat(state, :animation_tick_count)

    state =
      state
      |> update_frame(animation_timer: nil, animation_generation: nil, next_tick_at: nil)
      |> advance_decorations()
      |> render_frame()
      |> Debug.put_stat(:last_animation_us, System.monotonic_time(:microsecond) - started_at)
      |> schedule_animation()
      |> notify_runtime_hooks(:rendered, %{cause: :animation_tick, mode: :animation})

    {:noreply, state}
  end

  def handle_info({:animation_tick, _stale_generation}, state), do: {:noreply, state}

  def handle_info(:debug_push, state) do
    state =
      state
      |> update_debug(push_timer: nil)
      |> Debug.push_now()

    {:noreply, state}
  end

  def handle_info({:reload, :code_changed, _files}, state) do
    {:noreply, state |> FrameDisplay.clear() |> reload_after_code_change()}
  end

  def handle_info({:reload, :compile_error, reason, _files}, state) do
    state = FrameDisplay.clear(state)
    shutdown_view_processes(state)
    {:noreply, enter_crash_state(state, crash_info(:error, reason, []))}
  end

  def handle_info(
        {:event_reply, ref, _reply},
        %{input: %{pending_ref: ref}, frame: %{display: display}} = state
      )
      when not is_nil(display) do
    {:noreply, update_input(state, pending_ref: nil, pending_started_at: nil)}
  end

  def handle_info({:event_reply, ref, reply}, %{input: %{pending_ref: ref}} = state) do
    case apply_event_reply(state, reply) do
      {:noreply, state} ->
        {:noreply, state |> maybe_render_or_schedule_input() |> schedule_input_flush()}

      other ->
        other
    end
  end

  def handle_info({:event_reply, _ref, _reply}, state), do: {:noreply, state}

  def handle_info(
        {:DOWN, _ref, :process, pid, _reason},
        %{input_router: pid} = state
      )
      when is_pid(pid) do
    {:stop, :shutdown, state}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{frame: %{display_owner_ref: ref}} = state
      )
      when is_reference(ref) do
    {:noreply, restore_live_frame(state, :frame_display_owner_down)}
  end

  def handle_info({:DOWN, _ref, :process, pid, reason}, %{view_pid: pid} = state) do
    handle_root_view_down(reason, state)
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    {:noreply, remove_monitored_process(state, pid, ref)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp handle_root_view_down(_reason, state) when not is_nil(state.crash), do: {:noreply, state}
  defp handle_root_view_down(:normal, state), do: stop_runtime(state)

  defp handle_root_view_down(reason, state) do
    {:noreply, enter_crash_state(state, crash_info(:exit, reason, []))}
  end

  defp remove_monitored_process(state, pid, ref) do
    cond do
      MapSet.member?(state.debug.subscribers, pid) ->
        update_debug(state, subscribers: MapSet.delete(state.debug.subscribers, pid))

      MapSet.member?(state.inspector_state.subscribers, pid) ->
        update_inspector(state,
          subscribers: MapSet.delete(state.inspector_state.subscribers, pid)
        )

      true ->
        %{state | children: remove_child_by_ref(state.children, ref)}
    end
  end

  defp remove_child_by_ref(children, ref) do
    children
    |> Enum.reject(fn {_id, child} -> child.ref == ref end)
    |> Map.new()
  end

  defp update_input(state, updates), do: %{state | input: struct!(state.input, updates)}

  defp update_frame(state, updates) do
    frame = Map.put_new(state.frame, :last_render_started_at, nil)
    %{state | frame: struct!(frame, updates)}
  end

  defp update_debug(state, updates), do: %{state | debug: struct!(state.debug, updates)}

  defp update_inspector(state, updates),
    do: %{state | inspector_state: struct!(state.inspector_state, updates)}

  defp inspector_enabled?(config), do: config not in [false, nil]

  defp update_rendered(state, updates), do: %{state | rendered: struct!(state.rendered, updates)}

  defp runtime_hooks(state), do: state.rendered.runtime_hooks

  defp put_runtime_hooks(state, hooks) when is_list(hooks),
    do: update_rendered(state, runtime_hooks: hooks)

  defp notify_runtime_hooks(state, event, metadata) do
    case runtime_hooks(state) do
      [] ->
        state

      hooks ->
        put_runtime_hooks(state, Hook.notify(state, hooks, event, metadata))
    end
  end

  defp resume_frame_for_interaction(state) do
    state |> FrameDisplay.release() |> settle_deferred_input_render() |> schedule_animation()
  end

  defp restore_live_frame(%{frame: %{display: nil}} = state, _cause), do: state

  defp restore_live_frame(state, cause) do
    state = FrameDisplay.clear(state)

    if is_nil(state.crash) do
      maybe_render_base(state, cause)
    else
      render_crash(state, force_full_redraw?: true)
    end
  end

  defp enqueue_reader_data(state, data) do
    started_at = System.monotonic_time(:microsecond)

    decoded =
      case Breeze.Input.decode(data) do
        {:mouse, event} ->
          case Inline.translate_mouse(state.terminal_state.inline, event) do
            nil -> :ignore
            event -> {:mouse, event}
          end

        decoded ->
          decoded
      end

    state
    |> Input.enqueue(decoded)
    |> Debug.put_stat(:last_input_us, System.monotonic_time(:microsecond) - started_at)
    |> schedule_input_flush()
  end

  defp replace_runtime_state(state, runtime_state),
    do: replace_runtime_state(state, runtime_state, :runtime_state_replaced)

  defp replace_runtime_state(
         %{view: view} = state,
         %Breeze.Runtime.State{
           view: view,
           root: %Breeze.Runtime.State.View{}
         } = runtime_state,
         render_cause
       ) do
    {candidate, context} = StateReplacement.prepare(state, runtime_state)

    case stage_runtime_state(candidate, context, render_cause) do
      {:ok, candidate} ->
        case StateReplacement.activate(candidate, context) do
          {:ok, candidate} ->
            candidate =
              state
              |> StateReplacement.commit(candidate)
              |> render_frame()
              |> schedule_animation()

            {:ok, candidate}

          {:error, reason, candidate} ->
            StateReplacement.rollback(candidate)
            {:error, replacement_error(:activate, reason), state}
        end

      {:error, phase, reason, candidate} ->
        StateReplacement.rollback(candidate)
        {:error, replacement_error(phase, reason), state}
    end
  end

  defp replace_runtime_state(state, %Breeze.Runtime.State{view: view}, _render_cause) do
    {:error, {:view_mismatch, state.view, view}, state}
  end

  defp stage_runtime_state(candidate, context, render_cause) do
    case start_root_view(candidate, context.root_state) do
      {:ok, pid, focused, theme} ->
        candidate =
          candidate
          |> Map.put(:view_pid, pid)
          |> Map.put(:focused, focused)
          |> Map.put(:theme, theme)

        case StateReplacement.start_children(candidate, context.children) do
          {:ok, candidate} ->
            candidate = maybe_render_base(candidate, render_cause)

            if StateReplacement.ready?(candidate) do
              {:ok, candidate}
            else
              {:error, :render, StateReplacement.failure(candidate), candidate}
            end

          {:error, reason, candidate} ->
            {:error, :children, reason, candidate}
        end

      {:error, reason} ->
        {:error, :root, reason, candidate}
    end
  end

  defp replacement_error(phase, reason), do: {:state_replacement_failed, phase, reason}

  defp flush_input_batch(state) do
    Input.flush_batch(state, input_handlers())
  end

  defp input_handlers do
    %{
      batchable_printable?: &batchable_printable_input?/2,
      sync_message?: &sync_input_message?/2,
      handle_mouse: &handle_mouse/2,
      handle_sync_or_deferred: &handle_deferred_or_sync_input/2
    }
  end

  defp handle_deferred_or_sync_input(decoded, state) do
    if sync_input_message?(decoded, state) do
      handle_decoded_sync_input(decoded, state)
    else
      handle_deferred_input(decoded, state)
    end
  end

  defp handle_decoded_sync_input({:mouse, _event}, %{crash: crash} = state)
       when not is_nil(crash) do
    {:noreply, state}
  end

  defp handle_decoded_sync_input({:mouse, event}, state) do
    cond do
      Inspector.picks_mouse?(state) ->
        {:noreply,
         state
         |> touch_interaction()
         |> Inspector.select_target(event)
         |> maybe_render_base(:inspector_select)}

      true ->
        handle_mouse(event, state)
    end
  end

  defp handle_decoded_sync_input({:key, key}, %{crash: crash} = state) when not is_nil(crash) do
    handle_crash_input({:key, key}, touch_interaction(state))
  end

  defp handle_decoded_sync_input({:key, key}, state) do
    state
    |> touch_interaction()
    |> handle_sync_key_action(sync_key_action(key, state), key)
  end

  defp handle_deferred_input({:key, _key}, %{input: %{pending_ref: ref}} = state)
       when not is_nil(ref) do
    {:noreply, state}
  end

  defp handle_deferred_input({:key, key}, %{crash: crash} = state) when not is_nil(crash) do
    handle_crash_input({:key, key}, touch_interaction(state))
  end

  defp handle_deferred_input({:key, key}, state) do
    {:noreply, start_async_dispatch(touch_interaction(state), key)}
  end

  defp handle_deferred_input(_decoded, state), do: {:noreply, state}

  defp sync_input_message?({:mouse, _event}, %{input: %{pending_ref: nil}}), do: true
  defp sync_input_message?({:mouse, _event}, _state), do: false

  defp sync_input_message?({:key, _key}, %{crash: crash}) when not is_nil(crash), do: true

  defp sync_input_message?({:key, key}, state) do
    input_key = Input.key_name(key)

    Inspector.toggle_key?(input_key, state) or
      Inspector.move_key?(input_key, state) or
      stop_global_key?(key, state) or
      (is_nil(state.input.pending_ref) and
         (tab_input?(key) or sync_input?(state, input_key)))
  end

  defp sync_input_message?(_, _state), do: false

  defp apply_input_reply(state, reply) do
    case reply do
      {:stop, _focused} ->
        {:stop, state}

      {:stop, _focused, _consumed} ->
        {:stop, state}

      {:noreply, focused} ->
        {:noreply, state |> put_input_focus(focused) |> mark_input_render_after_flush(true)}

      {:noreply, focused, render?} ->
        {:noreply, state |> put_input_focus(focused) |> mark_input_render_after_flush(render?)}
    end
  end

  defp apply_hierarchy_input_reply(state, reply) do
    case apply_input_reply(state, reply) do
      {:noreply, next_state} ->
        {:noreply, maybe_schedule_sync_child_render(next_state, state.focused, reply)}

      other ->
        other
    end
  end

  defp mark_input_render_after_flush(state, render?, cause \\ :input_flush)

  defp mark_input_render_after_flush(state, true, cause) do
    update_input(state,
      render_after_flush?: true,
      render_cause: state.input.render_cause || cause
    )
  end

  defp mark_input_render_after_flush(state, _render?, _cause), do: state

  defp apply_event_reply(state, {:crash, crash}) do
    {:noreply, enter_crash_state(state, crash)}
  end

  defp apply_event_reply(state, {:stop, _focused}), do: stop_runtime(state)
  defp apply_event_reply(state, {:stop, _focused, _consumed}), do: stop_runtime(state)

  defp apply_event_reply(state, {:noreply, focused}) do
    {:noreply, finish_event_reply(state, focused, true)}
  end

  defp apply_event_reply(state, {:noreply, focused, render?}) do
    {:noreply, finish_event_reply(state, focused, render?)}
  end

  defp finish_event_reply(state, focused, true) do
    state
    |> finish_event_reply_state(focused)
    |> mark_input_render_after_flush(true, :event_reply)
  end

  defp finish_event_reply(state, focused, _render?) do
    state
    |> finish_event_reply_state(focused)
    |> mark_input_render_after_flush(
      Inline.pending_output?(state.terminal_state.inline),
      :scrollback
    )
  end

  defp finish_event_reply_state(state, focused) do
    state |> update_input(pending_ref: nil, pending_started_at: nil) |> put_input_focus(focused)
  end

  defp put_input_focus(state, focused) do
    state
    |> update_input(render_boundary?: state.input.render_boundary? or state.focused != focused)
    |> Map.put(:focused, focused)
  end

  defp sync_key_action(key, state) do
    cond do
      stop_global_key?(key, state) -> :global_stop
      Inspector.toggle_key?(key, state) -> :inspector_toggle
      Inspector.move_key?(key, state) -> :inspector_move
      tab_input?(key) and not focused_implicit_captures_key?(state, key) -> :tab
      true -> :hierarchy
    end
  end

  defp handle_sync_key_action(state, :global_stop, _key) do
    {:stop, state}
  end

  defp handle_sync_key_action(state, :inspector_toggle, _key) do
    {:noreply,
     state
     |> Breeze.Inspector.toggle()
     |> maybe_render_base(:inspector_toggle)}
  end

  defp handle_sync_key_action(state, :inspector_move, _key) do
    {:noreply,
     state
     |> Breeze.Inspector.toggle_position()
     |> maybe_render_base(:inspector_move)}
  end

  defp handle_sync_key_action(state, :tab, key) do
    safe_apply_tab_input_reply(state, fn state ->
      Breeze.ChildServer.dispatch_input(state.view_pid, normalize_tab_input(key),
        invalidate: false
      )
    end)
  end

  defp handle_sync_key_action(state, :hierarchy, key) do
    safe_apply_hierarchy_input_reply(state, fn state ->
      dispatch_input_hierarchy_with_origin(state, key)
    end)
  end

  defp touch_interaction(state) do
    update_input(state, last_interaction_at: System.monotonic_time(:millisecond))
  end

  defp sync_input?(state, key) do
    key in ["\t", "ShiftTab"] or focused_implicit?(state)
  end

  defp tab_input?(key), do: normalize_tab_input(key) in ["\t", "ShiftTab"]

  defp normalize_tab_input(%{"key" => key} = event) when key in ["\t", "Tab"] do
    if truthy_input_modifier?(Map.get(event, "shiftKey")) do
      "ShiftTab"
    else
      "\t"
    end
  end

  defp normalize_tab_input(key), do: key
  defp truthy_input_modifier?(value), do: value in [true, "true"]

  defp batchable_printable_input?(key, state) do
    Breeze.InputCapture.batches_printable_keys?(focused_implicit_meta(state), key)
  end

  defp stop_global_key?(key, state) do
    Breeze.GlobalKeybindings.stop_action?(%{"key" => key}, state) and
      not focused_implicit_captures_key?(state, key)
  end

  defp focused_implicit?(%{focused: nil}), do: false

  defp focused_implicit?(state) do
    match?(%{focused_implicit_id: id} when not is_nil(id), focused_child_or_root_metadata(state))
  end

  defp focused_implicit_meta(%{focused: nil}), do: %{}

  defp focused_implicit_meta(state) do
    Map.get(focused_child_or_root_metadata(state), :focused_implicit_meta, %{})
  end

  defp focused_implicit_captures_key?(state, key) do
    Breeze.InputCapture.captures_key?(focused_implicit_meta(state), key)
  end

  defp focused_child_or_root_metadata(state) do
    opts = [fields: [:focused_implicit_id, :focused_implicit_meta]]

    case focused_child_chain(state) do
      [{_child_id, %{pid: pid}} | _] ->
        case safe_call(fn -> Breeze.ChildServer.metadata(pid, opts) end) do
          {:ok, metadata} -> metadata
          {:crash, _crash} -> %{}
        end

      [] ->
        case safe_call(fn -> Breeze.ChildServer.metadata(state.view_pid, opts) end) do
          {:ok, metadata} -> metadata
          {:crash, _crash} -> %{}
        end
    end
  end

  defp handle_mouse(event, state) do
    result =
      state
      |> touch_interaction()
      |> safe_apply_input_reply(fn state ->
        Breeze.ChildServer.dispatch_input(state.view_pid, %{"mouse" => event},
          live_children: state.children,
          mouse_mode: state.terminal_state.mouse_mode,
          invalidate: false
        )
      end)

    case result do
      {:noreply, %{input: %{render_after_flush?: true}} = state} ->
        cause =
          case event do
            %{"button" => "left", "action" => "move"} when state.rendered.dragging? -> :drag
            _ -> state.input.render_cause
          end

        {:noreply, update_input(state, render_boundary?: true, render_cause: cause)}

      other ->
        other
    end
  end

  defp render_base(state, cause \\ :unknown, attempts \\ 1)

  defp render_base(%{crash: crash} = state, _cause, _attempts) when not is_nil(crash),
    do: state

  defp render_base(state, cause, attempts) do
    profile_scope = make_ref()
    Breeze.DebugProfiler.reset(profile_scope)

    try do
      tracking_ref = RenderTracking.begin(state.rendered.tracking_table)
      started_at = System.monotonic_time(:microsecond)
      root_started_at = System.monotonic_time(:microsecond)

      {acc, box, decorations} =
        case safe_render_snapshot(state, tracking_ref, profile_scope) do
          {:ok, acc, box, decorations} ->
            {acc, box, decorations}

          {:crash, crash} ->
            throw({:crash_state, enter_crash_state(state, crash)})

          :stopped ->
            throw({:stopped, state})
        end

      root_snapshot_us = System.monotonic_time(:microsecond) - root_started_at

      {metadata_focused, metadata_theme, metadata_apply_theme_defaults?} =
        safe_focused_metadata(state)

      focused = metadata_focused || state.focused

      %{
        missing: missing,
        seen: seen,
        decorations: child_decorations,
        child_timings: child_timings
      } = RenderTracking.finish(tracking_ref)

      profile_entries = Breeze.DebugProfiler.snapshot(profile_scope)
      state = reconcile_live_children(state, seen)
      {state, started?} = ensure_children(state, missing)

      continue_base_render(state, %{
        started?: started?,
        cause: cause,
        attempts: attempts,
        focused: focused,
        metadata_theme: metadata_theme,
        metadata_apply_theme_defaults?: metadata_apply_theme_defaults?,
        acc: acc,
        box: box,
        decorations: decorations,
        child_decorations: child_decorations,
        child_timings: child_timings,
        profile_entries: profile_entries,
        root_snapshot_us: root_snapshot_us,
        started_at: started_at
      })
    catch
      {:stopped, state} -> state
      {:crash_state, crash_state} -> crash_state
    after
      Breeze.DebugProfiler.discard(profile_scope)
    end
  end

  defp continue_base_render(state, %{started?: true, cause: cause, attempts: attempts}) do
    render_base(state, cause, attempts)
  end

  defp continue_base_render(
         %{focused: previous_focused} = state,
         %{attempts: attempts, focused: focused, cause: cause}
       )
       when attempts > 0 and focused != previous_focused do
    render_base(%{state | focused: focused}, cause, attempts - 1)
  end

  defp continue_base_render(
         %{
           theme: previous_theme,
           apply_theme_defaults?: previous_apply_theme_defaults?
         } = state,
         %{
           attempts: attempts,
           metadata_theme: metadata_theme,
           metadata_apply_theme_defaults?: metadata_apply_theme_defaults?,
           cause: cause
         }
       )
       when attempts > 0 and
              (metadata_theme != previous_theme or
                 metadata_apply_theme_defaults? != previous_apply_theme_defaults?) do
    state =
      %{
        state
        | theme: metadata_theme,
          apply_theme_defaults?: metadata_apply_theme_defaults?
      }
      |> cascade_live_child_theme_if_changed(
        previous_theme,
        previous_apply_theme_defaults?
      )

    render_base(state, cause, attempts - 1)
  end

  defp continue_base_render(state, result) do
    finish_base_render(state, result)
  end

  defp finish_base_render(state, result) do
    decorations =
      RenderTracking.dedupe_decorations(result.decorations ++ result.child_decorations)

    state =
      state
      |> cancel_input_render_timer()
      |> update_input(
        pending_sync_child_render_id: nil,
        render_after_flush?: false,
        render_boundary?: false,
        render_cause: nil
      )

    previous_theme = state.theme
    previous_apply_theme_defaults? = state.apply_theme_defaults?

    state =
      %{
        state
        | focused: result.focused,
          theme: result.metadata_theme,
          apply_theme_defaults?: result.metadata_apply_theme_defaults?
      }
      |> cascade_live_child_theme_if_changed(
        previous_theme,
        previous_apply_theme_defaults?
      )

    prep_started_at = System.monotonic_time(:microsecond)
    {base_output, decorations} = prepare_decorations(result.box.content, decorations, state)
    prepare_decorations_us = System.monotonic_time(:microsecond) - prep_started_at
    render_base_us = System.monotonic_time(:microsecond) - result.started_at

    debug_live_child_us = Debug.debug_live_child_us(result.child_timings)
    app_live_children = Debug.non_debug_child_timings(result.child_timings)

    state =
      state
      |> Debug.increment_stat(:render_base_count)
      |> set_pointer(result.acc.pointer)
      |> update_frame(base_output: base_output)
      |> update_rendered(
        dragging?: result.acc.dragging?,
        elements: viewports_from_acc(result.acc),
        boxes: result.acc.boxes,
        screen_dim?: screen_dim_in_acc?(result.acc)
      )
      |> maybe_merge_inspector_render_data(result.acc)
      |> update_frame(decorations: decorations)
      |> Map.put(:focused, result.focused)
      |> update_frame(
        last_render_at: System.monotonic_time(:millisecond),
        last_render_started_at:
          System.convert_time_unit(result.started_at, :microsecond, :millisecond)
      )
      |> Debug.put_stat(:last_render_cause, result.cause)
      |> Debug.put_stat(:last_root_snapshot_us, result.root_snapshot_us)
      |> Debug.put_stat(
        :last_root_snapshot_app_us,
        max(result.root_snapshot_us - debug_live_child_us, 0)
      )
      |> Debug.put_stat(:last_live_children_us, Debug.sum_timing_us(result.child_timings))
      |> Debug.put_stat(:last_live_children_app_us, Debug.sum_timing_us(app_live_children))
      |> Debug.put_stat(:last_live_children, Debug.normalize_child_timings(app_live_children))
      |> Debug.put_stat(:last_render_profile, Debug.summarize_profile(result.profile_entries))
      |> Debug.put_stat(:last_reconcile_passes, 0)
      |> Debug.put_stat(:last_reconcile_changed_ids, nil)
      |> Debug.put_stat(:last_prepare_decorations_us, prepare_decorations_us)
      |> Debug.put_stat(:last_render_base_us, render_base_us)
      |> Debug.put_stat(
        :last_render_base_app_us,
        max(render_base_us - debug_live_child_us, 0)
      )
      |> render_frame()
      |> schedule_animation()

    notify_runtime_hooks(state, :rendered, %{cause: result.cause, mode: :full})
  end

  defp maybe_render_base(%{crash: crash} = state, _cause) when not is_nil(crash), do: state

  defp maybe_render_base(%{frame: %{display: display}} = state, _cause)
       when not is_nil(display),
       do: render_frame(state)

  defp maybe_render_base(%{view_pid: pid} = state, cause) do
    state = prune_dead_children(state)

    if Process.alive?(pid), do: render_base(state, cause), else: state
  end

  defp maybe_render_invalidated_child(%{frame: %{display: display}} = state, _child_id)
       when not is_nil(display),
       do: render_frame(state)

  defp maybe_render_invalidated_child(state, child_id) do
    case render_invalidated_child(state, child_id) do
      {:ok, state} -> state
      {:crash, state} -> state
      {:error, _reason} -> maybe_render_base(state, :child_invalidated)
      :error -> maybe_render_base(state, :child_invalidated)
    end
  end

  defp safe_render_snapshot(state, tracking_ref, profile_scope) do
    live_state = live_render_state(state)

    Breeze.ChildServer.render_snapshot(state.view_pid,
      reload: Keyword.get(state.reload_opts || [], :sync),
      implicit_state: %{},
      terminal: state.terminal_state.terminal,
      theme: state.theme,
      render_tree?: Breeze.Inspector.enabled?(state),
      snapshot_boxes: if(Breeze.Inspector.enabled?(state), do: :all, else: :named),
      render_tracking_ref: tracking_ref,
      profile_scope: profile_scope,
      profile_label: inspect(state.view),
      compact_snapshot: true,
      live_view: fn attrs, opts ->
        render_live_child(attrs, opts, live_state, profile_scope, tracking_ref)
      end
    )
    |> then(fn
      {:ok, acc, box, decorations} -> {:ok, acc, box, decorations}
      {:crash, crash} -> {:crash, crash}
      _ -> :stopped
    end)
  catch
    :exit, _reason -> :stopped
  end

  # This context crosses a process boundary inside the live-view callback.
  # Capturing the entire server copies previous frames and all rendered boxes,
  # even for a root view with no live children.
  defp live_render_state(state) do
    %{
      children: state.children,
      focused: state.focused,
      theme: state.theme,
      reload_opts: state.reload_opts,
      terminal_state: %{terminal: state.terminal_state.terminal},
      inspector_state: %{config: state.inspector_state.config},
      debug: %{stats: state.debug.stats},
      input: %{pending_ref: state.input.pending_ref}
    }
  end

  defp safe_focused_metadata(state) do
    case safe_call(fn ->
           Breeze.ChildServer.metadata(state.view_pid,
             fields: [:focused, :theme, :apply_theme_defaults?]
           )
         end) do
      {:ok,
       %{
         focused: focused,
         theme: theme,
         apply_theme_defaults?: apply_theme_defaults?
       }} ->
        {focused, theme, apply_theme_defaults?}

      {:ok, %{focused: focused, theme: theme}} ->
        {focused, theme, state.apply_theme_defaults?}

      {:ok, %{focused: focused}} ->
        {focused, state.theme, state.apply_theme_defaults?}

      {:crash, _crash} ->
        {nil, state.theme, state.apply_theme_defaults?}

      _ ->
        {nil, state.theme, state.apply_theme_defaults?}
    end
  end

  defp maybe_merge_inspector_render_data(
         %{inspector_state: %{config: false}} = state,
         _render_acc
       ),
       do: state

  defp maybe_merge_inspector_render_data(state, render_acc) do
    Inspector.merge_render_data(state, render_acc, safe_root_metadata(state))
  end

  defp maybe_render_after_input(%{input: %{pending_ref: ref}} = state) when not is_nil(ref),
    do: state

  defp maybe_render_after_input(
         %{input: %{render_after_flush?: true, render_boundary?: true}} = state
       ) do
    cause = state.input.render_cause || :input_flush

    state
    |> update_input(
      pending_sync_child_render_id: nil,
      render_after_flush?: false,
      render_boundary?: false,
      render_cause: nil
    )
    |> maybe_render_base(cause)
  end

  defp maybe_render_after_input(%{input: %{pending_sync_child_render_id: child_id}} = state)
       when is_binary(child_id) do
    state
    |> update_input(
      pending_sync_child_render_id: nil,
      render_after_flush?: false,
      render_boundary?: false,
      render_cause: nil
    )
    |> maybe_render_invalidated_child(child_id)
  end

  defp maybe_render_after_input(%{input: %{render_after_flush?: true}} = state) do
    cause = state.input.render_cause || :input_flush

    state
    |> update_input(render_after_flush?: false, render_boundary?: false, render_cause: nil)
    |> maybe_render_base(cause)
  end

  defp maybe_render_after_input(state) do
    update_input(state, render_after_flush?: false, render_boundary?: false, render_cause: nil)
  end

  defp maybe_render_or_schedule_input(%{input: %{render_after_flush?: false}} = state), do: state

  defp maybe_render_or_schedule_input(%{input: %{pending_ref: ref}} = state)
       when not is_nil(ref),
       do: state

  defp maybe_render_or_schedule_input(state) do
    case input_render_delay(state) do
      0 -> state |> cancel_input_render_timer() |> maybe_render_after_input()
      delay -> schedule_input_render(state, delay)
    end
  end

  defp input_render_delay(state) do
    Frame.input_render_delay(
      state.frame,
      System.monotonic_time(:millisecond),
      @input_render_interval_ms
    )
  end

  defp schedule_input_render(%{input: %{render_timer: timer}} = state, _delay)
       when is_reference(timer),
       do: state

  defp schedule_input_render(state, delay) do
    token = make_ref()
    timer = Process.send_after(self(), {@flush_input_render, token}, delay)

    update_input(state, render_timer: timer, render_timer_token: token)
  end

  defp cancel_input_render_timer(%{input: %{render_timer: timer}} = state)
       when is_reference(timer) do
    Process.cancel_timer(timer)

    update_input(state, render_timer: nil, render_timer_token: nil)
  end

  defp cancel_input_render_timer(state), do: state

  defp maybe_render_before_input_boundary(
         %{input: %{render_after_flush?: true, pending_ref: nil}} = state
       ) do
    case :queue.peek(state.input.queued_input) do
      {:value, decoded} ->
        case input_render_boundary(state, decoded) do
          :boundary -> state |> cancel_input_render_timer() |> maybe_render_after_input()
          :continue -> state
        end

      :empty ->
        state
    end
  end

  defp maybe_render_before_input_boundary(state), do: state

  defp input_render_boundary(state, decoded) do
    cond do
      Input.continue_drag?(state, decoded) -> :continue
      state.input.render_boundary? -> :boundary
      input_render_boundary?(decoded, state) or input_routing_changed?(state) -> :boundary
      true -> :continue
    end
  end

  defp input_render_boundary?({:mouse, _event}, _state), do: true

  defp input_render_boundary?({:key, key}, state) do
    input_key = Input.key_name(key)

    tab_input?(key) or input_key in ["PageUp", "PageDown", "Home", "End"] or
      Inspector.toggle_key?(input_key, state) or
      Inspector.move_key?(input_key, state)
  end

  defp input_render_boundary?(_decoded, _state), do: false

  defp input_routing_changed?(state) do
    case safe_call(fn ->
           Breeze.ChildServer.input_routing_changed?(state.view_pid,
             reload: Keyword.get(state.reload_opts || [], :sync),
             live_children: state.children
           )
         end) do
      {:ok, changed?} -> changed?
      {:crash, _crash} -> true
    end
  end

  defp settle_deferred_input_render(%{input: %{pending_ref: ref}} = state)
       when not is_nil(ref),
       do: state

  defp settle_deferred_input_render(state) do
    state |> cancel_input_render_timer() |> maybe_render_after_input()
  end

  defp maybe_settle_deferred_input_routing(
         %{input: %{render_after_flush?: true, pending_ref: nil}} = state
       ) do
    if state.input.render_boundary? or input_routing_changed?(state),
      do: settle_deferred_input_render(state),
      else: state
  end

  defp maybe_settle_deferred_input_routing(state), do: state

  defp force_full_redraw(state, cause) do
    state
    |> update_frame(last_payload: nil, last_lines: nil, last_overlays: [])
    |> maybe_render_base(cause)
  end

  defp redraw_after_resize(%{crash: crash} = state) when not is_nil(crash),
    do: {:noreply, render_crash(state, force_full_redraw?: true)}

  defp redraw_after_resize(%{frame: %{display: display}} = state) when not is_nil(display) do
    state = update_frame(state, last_payload: nil, last_lines: nil, last_overlays: [])
    {:noreply, render_frame(state)}
  end

  defp redraw_after_resize(state) do
    terminal = state.terminal_state.terminal

    case safe_call(fn ->
           Breeze.ChildServer.dispatch_info(state.view_pid, :resize, terminal, invalidate: false)
         end) do
      {:ok, {:stop, _focused}} ->
        stop_runtime(state)

      {:ok, {:noreply, focused}} ->
        {:noreply, force_full_redraw(%{state | focused: focused}, :resize)}

      {:crash, crash} ->
        {:noreply, enter_crash_state(state, crash)}
    end
  end

  defp resize_terminal(state) do
    terminal = Termite.Terminal.resize(state.terminal_state.terminal)
    override = state.terminal_state.terminal_size_override

    {terminal, inline, messages} =
      case state.terminal_state.inline do
        nil ->
          {terminal, nil, []}

        inline ->
          {terminal, position, messages} = CursorPosition.query(terminal, state.input_router)
          {terminal, Inline.resize(inline, terminal.size, position, override), messages}
      end

    terminal = apply_terminal_layout(terminal, inline, override)
    terminal_state = %{state.terminal_state | terminal: terminal, inline: inline}
    {%{state | terminal_state: terminal_state}, messages}
  end

  defp init_inline(terminal, opts, internal_opts) do
    if Keyword.get(opts, :screen) == :inline do
      {terminal, position, messages} =
        case Keyword.fetch(internal_opts, :cursor_position) do
          {:ok, position} -> {terminal, position, []}
          :error -> CursorPosition.query(terminal)
        end

      {inline, payload} =
        Inline.open(
          terminal.size,
          position,
          Keyword.get(opts, :inline_height, :auto),
          Keyword.get(internal_opts, :terminal_size_override)
        )

      {Termite.Terminal.write(terminal, payload), inline, messages}
    else
      {terminal, nil, []}
    end
  end

  defp apply_terminal_layout(terminal, nil, override) when is_function(override, 1),
    do: %{terminal | size: override.(terminal.size)}

  defp apply_terminal_layout(terminal, nil, _override), do: terminal

  defp apply_terminal_layout(terminal, inline, _override),
    do: %{terminal | size: inline.layout_size}

  defp append_inline_history(%{terminal_state: %{inline: nil}} = state, _content), do: state

  defp append_inline_history(state, content) do
    update_in(state.terminal_state.inline, &Inline.append(&1, content))
  end

  defp render_live_child(attrs, opts, state, profile_scope, tracking_ref) do
    ctx = live_child_context(attrs, opts, state)
    RenderTracking.track_seen_live_child(tracking_ref, {ctx.full_id, ctx.attrs})

    case Map.get(state.children, ctx.full_id) do
      nil ->
        missing_live_child(ctx, tracking_ref)

      child ->
        render_live_child_instance(child, ctx, state, profile_scope, tracking_ref)
    end
  end

  defp live_child_context(attrs, opts, state) do
    id = fetch_live_attr!(attrs, :id)
    full_id = live_id(Keyword.get(opts, :live_prefix), id)
    expected_view = fetch_live_attr!(attrs, :view)
    viewport = Keyword.get(opts, :live_viewport)

    %{
      id: id,
      full_id: full_id,
      pointer_target: strip_live_prefix(opts[:pointer_target], id),
      attrs: attrs,
      preload_only?: fetch_live_attr(attrs, :preload_only, false),
      expected_view: expected_view,
      expected_start_opts:
        child_start_opts(fetch_live_attr(attrs, :start_opts, []), expected_view, state),
      expected_assigns: fetch_live_attr(attrs, :assigns, %{}) |> Map.new(),
      terminal: Keyword.get(opts, :live_terminal, state.terminal_state.terminal),
      viewport: viewport,
      decoration_viewport:
        accumulate_live_viewport(
          viewport,
          Keyword.get(opts, :live_decoration_parent_viewport)
        )
    }
  end

  defp render_live_child_instance(child, ctx, state, profile_scope, tracking_ref) do
    cond do
      stale_live_child?(child, ctx) ->
        missing_live_child(ctx, tracking_ref)

      ctx.preload_only? ->
        :preloaded

      true ->
        render_current_live_child(child, ctx, state, profile_scope, tracking_ref)
    end
  end

  defp stale_live_child?(%{pid: pid}, _ctx) when not is_pid(pid), do: true

  defp stale_live_child?(child, ctx) do
    not Process.alive?(child.pid) or child.view != ctx.expected_view or
      child.start_opts != ctx.expected_start_opts or child.assigns != ctx.expected_assigns
  end

  defp missing_live_child(ctx, tracking_ref) do
    RenderTracking.track_missing_live_child(tracking_ref, {ctx.full_id, ctx.attrs})
    if ctx.preload_only?, do: :preloaded, else: :missing
  end

  defp render_current_live_child(child, ctx, state, profile_scope, tracking_ref) do
    child_started_at = System.monotonic_time(:microsecond)

    case safe_call(fn ->
           Breeze.ChildServer.render_snapshot(child.pid,
             reload: Keyword.get(state.reload_opts || [], :sync),
             focused: strip_live_prefix(state.focused, ctx.full_id),
             pointer_target: ctx.pointer_target,
             implicit_state: %{},
             terminal: ctx.terminal,
             theme: state.theme,
             live_prefix: ctx.full_id,
             render_tree?: Breeze.Inspector.enabled?(state),
             render_tracking_ref: tracking_ref,
             profile_scope: profile_scope,
             profile_label: "#{ctx.full_id} #{inspect(child.view)}",
             live_view: fn child_attrs, child_opts ->
               child_opts =
                 Keyword.put(
                   child_opts,
                   :live_decoration_parent_viewport,
                   ctx.decoration_viewport
                 )

               render_live_child(
                 child_attrs,
                 child_opts,
                 state,
                 profile_scope,
                 tracking_ref
               )
             end
           )
         end) do
      {:ok, {:ok, child_acc, child_box, child_decorations}} ->
        finish_live_child_render(
          child,
          ctx,
          tracking_ref,
          child_started_at,
          child_acc,
          child_box,
          child_decorations
        )

      {:crash, %{reason: {:noproc, _}}} ->
        missing_live_child(ctx, tracking_ref)

      {:ok, {:crash, crash}} ->
        throw({:breeze_render_crash, crash})

      {:crash, crash} ->
        throw({:breeze_render_crash, crash})
    end
  end

  defp finish_live_child_render(
         child,
         ctx,
         tracking_ref,
         child_started_at,
         child_acc,
         child_box,
         child_decorations
       ) do
    RenderTracking.track_child_timing(tracking_ref, %{
      id: ctx.full_id,
      view: child.view,
      us: System.monotonic_time(:microsecond) - child_started_at
    })

    Enum.each(child_decorations, fn decoration ->
      RenderTracking.track_decoration(
        tracking_ref,
        namespace_decoration(decoration, ctx.full_id, ctx.decoration_viewport)
      )
    end)

    child_dimensions =
      case safe_call(fn -> Breeze.ChildServer.layout_snapshot(child.pid) end) do
        {:ok, snapshot} ->
          Dimensions.translate_live(snapshot.elements, ctx.viewport, ctx.full_id, child_box)

        _ ->
          %{}
      end

    {:rendered, ctx.id, child_acc, child_box, child_dimensions}
  end

  defp render_invalidated_child(state, child_id) do
    with {:ok, ctx} <- invalidated_child_context(state, child_id) do
      try do
        with {:ok, ctx} <- render_invalidated_child_snapshot(ctx),
             :ok <- validate_child_patch_render(ctx) do
          {:ok, write_invalidated_child_patch(ctx)}
        end
      catch
        {:crash_state, crash_state} -> {:crash, crash_state}
      after
        Breeze.DebugProfiler.discard(ctx.profile_scope)
      end
    end
  end

  defp render_live_snapshot(state, child_id, opts) do
    result =
      with {:ok, ctx} <- invalidated_child_context(state, child_id) do
        try do
          with {:ok, ctx} <- render_invalidated_child_snapshot(ctx) do
            {:ok, live_snapshot_from_context(ctx, opts)}
          end
        catch
          {:crash_state, crash_state} -> {:crash, crash_state}
        after
          Breeze.DebugProfiler.discard(ctx.profile_scope)
        end
      end

    case result do
      {:crash, crash_state} -> {{:crash, crash_state.crash}, crash_state}
      reply -> {reply, state}
    end
  end

  defp live_snapshot_from_context(ctx, _opts) do
    child_box = ctx.child_box

    %{
      id: ctx.child_id,
      content: child_box.content || "",
      width: child_box.width || ctx.viewport.width,
      height: child_box.height || ctx.viewport.height
    }
  end

  defp dispatch_live_child_input(state, child_id, input, opts) do
    with true <- patchable_live_child?(child_id),
         %{pid: pid} when is_pid(pid) <- Map.get(state.children, child_id),
         true <- Process.alive?(pid) do
      opts = Keyword.put(opts, :invalidate, false)

      case safe_call(fn -> Breeze.ChildServer.dispatch_input(pid, input, opts) end) do
        {:ok, reply} ->
          reply = namespace_child_reply(reply, child_id)
          {reply, apply_live_input_reply(state, child_id, reply)}

        {:crash, crash} ->
          {{:crash, crash}, enter_crash_state(state, crash)}
      end
    else
      false -> {{:error, :not_patchable}, state}
      nil -> {{:error, :missing_child}, state}
      _other -> {{:error, :missing_child}, state}
    end
  end

  defp apply_live_input_reply(state, child_id, {:noreply, focused, true}) do
    state
    |> Map.put(:focused, focused)
    |> maybe_render_invalidated_child(child_id)
  end

  defp apply_live_input_reply(state, _child_id, {:noreply, focused, _render?}) do
    %{state | focused: focused}
  end

  defp apply_live_input_reply(state, _child_id, {:stop, focused}) do
    %{state | focused: focused}
  end

  defp apply_live_input_reply(state, _child_id, {:stop, focused, _consumed}) do
    %{state | focused: focused}
  end

  defp apply_live_input_reply(state, _child_id, _reply), do: state

  defp invalidated_child_context(state, child_id) do
    with true <- patchable_live_child?(child_id),
         %{view: view} = child <- Map.get(state.children, child_id),
         %Breeze.Viewport{} = viewport <- Map.get(state.rendered.elements, child_id) do
      terminal = Dimensions.live_child_terminal(state.terminal_state.terminal, viewport)
      profile_scope = make_ref()
      Breeze.DebugProfiler.reset(profile_scope)

      {:ok,
       %{
         state: state,
         child_id: child_id,
         child: child,
         view: view,
         viewport: viewport,
         terminal: terminal,
         tracking_ref: RenderTracking.begin(state.rendered.tracking_table),
         profile_scope: profile_scope,
         started_at: System.monotonic_time(:microsecond)
       }}
    else
      false -> {:error, :not_patchable}
      nil -> {:error, :missing_child}
      _ -> {:error, :missing_viewport}
    end
  end

  defp render_invalidated_child_snapshot(ctx) do
    case safe_call(fn ->
           Breeze.ChildServer.render_snapshot(ctx.child.pid,
             reload: Keyword.get(ctx.state.reload_opts || [], :sync),
             focused: strip_live_prefix(ctx.state.focused, ctx.child_id),
             implicit_state: %{},
             terminal: ctx.terminal,
             theme: ctx.state.theme,
             live_prefix: ctx.child_id,
             render_tree?: Breeze.Inspector.enabled?(ctx.state),
             render_tracking_ref: ctx.tracking_ref,
             profile_scope: ctx.profile_scope,
             profile_label: "#{ctx.child_id} #{inspect(ctx.view)}",
             live_view: fn child_attrs, child_opts ->
               render_live_child(
                 child_attrs,
                 child_opts,
                 ctx.state,
                 ctx.profile_scope,
                 ctx.tracking_ref
               )
             end
           )
         end) do
      {:ok, {:ok, child_acc, child_box, child_decorations}} ->
        tracking = RenderTracking.finish(ctx.tracking_ref)

        {:ok,
         ctx
         |> Map.put(:child_acc, child_acc)
         |> Map.put(:child_box, child_box)
         |> Map.put(:child_decorations, child_decorations)
         |> Map.put(:tracking, tracking)
         |> Map.put(:child_render_us, System.monotonic_time(:microsecond) - ctx.started_at)}

      {:ok, {:crash, crash}} ->
        throw({:crash_state, enter_crash_state(ctx.state, crash)})

      {:crash, crash} ->
        throw({:crash_state, enter_crash_state(ctx.state, crash)})
    end
  end

  defp validate_child_patch_render(%{tracking: %{missing: missing}}) when missing != [] do
    {:error, {:missing_live_children, missing}}
  end

  defp validate_child_patch_render(%{state: %{rendered: %{screen_dim?: true}}}) do
    {:error, :screen_dim_active}
  end

  defp validate_child_patch_render(%{
         state: %{terminal_state: %{inline: inline}},
         viewport: viewport
       })
       when not is_nil(inline) and
              (inline.pending_history != [] or viewport.top + viewport.height > inline.height) do
    {:error, :outside_inline_region}
  end

  defp validate_child_patch_render(%{child_acc: child_acc} = ctx) do
    if screen_dim_in_acc?(child_acc) do
      {:error, :screen_dim_added}
    else
      ctx |> Map.delete(:child_acc) |> validate_child_patch_render()
    end
  end

  defp validate_child_patch_render(%{
         child_decorations: child_decorations,
         tracking: %{decorations: tracked_decorations}
       })
       when child_decorations != [] or tracked_decorations != [] do
    {:error, {:decorations_present, %{child: child_decorations, tracked: tracked_decorations}}}
  end

  defp validate_child_patch_render(%{state: state, viewport: viewport}) do
    decorations = state.frame.decorations
    overlays = state.frame.last_overlays || []

    cond do
      Enum.any?(decorations, &decoration_intersects_viewport?(&1, viewport)) ->
        {:error, :decoration_intersects_patch}

      Enum.any?(overlays, &overlay_intersects_viewport?(&1, viewport)) ->
        {:error, :overlay_intersects_patch}

      true ->
        :ok
    end
  end

  defp screen_dim_in_acc?(%{elements: elements}) when is_map(elements) do
    Enum.any?(elements, fn {_index, flags} ->
      Keyword.get(flags, :"screen-dim") in [true, "true"]
    end)
  end

  defp screen_dim_in_acc?(_acc), do: false

  defp decoration_intersects_viewport?(%{layout: layout}, viewport),
    do: rectangles_intersect?(layout, viewport)

  defp decoration_intersects_viewport?(_decoration, _viewport), do: true

  defp overlay_intersects_viewport?(%{y: y} = overlay, %{top: top, height: height})
       when is_integer(y) and is_integer(top) and is_integer(height) and height > 0 do
    overlay_height = Map.get(overlay, :height, 1)

    overlay_height =
      if is_integer(overlay_height) and overlay_height > 0, do: overlay_height, else: 1

    y < top + height and top < y + overlay_height
  end

  defp overlay_intersects_viewport?(_overlay, _viewport), do: true

  defp rectangles_intersect?(
         %{left: left_a, top: top_a, width: width_a, height: height_a},
         %{left: left_b, top: top_b, width: width_b, height: height_b}
       )
       when is_integer(left_a) and is_integer(top_a) and is_integer(width_a) and width_a > 0 and
              is_integer(height_a) and height_a > 0 and is_integer(left_b) and is_integer(top_b) and
              is_integer(width_b) and width_b > 0 and is_integer(height_b) and height_b > 0 do
    left_a < left_b + width_b and left_b < left_a + width_a and top_a < top_b + height_b and
      top_b < top_a + height_a
  end

  defp rectangles_intersect?(_left, _right), do: true

  defp write_invalidated_child_patch(ctx) do
    fragment = invalidated_child_fragment(ctx)
    screen_width = ctx.state.terminal_state.terminal.size.width

    last_lines =
      (ctx.state.frame.last_lines ||
         Frame.normalize_lines(
           ctx.state.frame.base_output,
           ctx.state.terminal_state.terminal.size.height
         ))
      |> Frame.patch_lines(fragment, ctx.viewport, screen_width)

    frame = ctx.state.frame

    {inline, payload, last_lines, overlays} =
      if is_nil(ctx.state.terminal_state.inline) and Map.get(frame, :renderer, Frame) == Frame do
        {nil, Frame.child_patch_payload(fragment, ctx.viewport), last_lines, frame.last_overlays}
      else
        build_frame_payload(ctx.state, last_lines, frame.last_overlays)
      end

    composed_at = System.monotonic_time(:microsecond)
    terminal = Termite.Terminal.write(ctx.state.terminal_state.terminal, payload)
    written_at = System.monotonic_time(:microsecond)

    base_output =
      Frame.patch_output(ctx.state.frame.base_output, fragment, ctx.viewport, screen_width)

    state =
      ctx.state
      |> put_in([Access.key(:terminal_state), Access.key(:inline)], inline)
      |> put_in([Access.key(:terminal_state), Access.key(:terminal)], terminal)
      |> update_frame(
        base_output: base_output,
        last_payload: nil,
        last_lines: last_lines,
        last_overlays: overlays
      )
      |> Debug.put_child_patch_stats(ctx, fragment, composed_at, written_at)
      |> Debug.put_stat(:last_frame_bytes, byte_size(payload))

    notify_runtime_hooks(state, :rendered, %{
      cause: :child_patch,
      mode: :patch,
      child_id: ctx.child_id
    })
  end

  defp invalidated_child_fragment(ctx) do
    ctx.child_box
    |> wrap_child_fragment(
      ctx.viewport,
      live_placeholder_style(ctx.child, ctx.state, ctx.terminal)
    )
    |> BackBreeze.Box.render(terminal: ctx.terminal)
    |> Map.fetch!(:content)
  end

  defp render_frame(state) do
    started_at = System.monotonic_time(:microsecond)

    {output, decorations} =
      apply_decorations(state.frame.base_output, state.frame.decorations, state)

    live_overlays = terminal_overlays(decorations, state)

    live_lines =
      if state.terminal_state.inline do
        Inline.lines(state.terminal_state.inline, output)
      else
        Frame.normalize_lines(output, state.terminal_state.terminal.size.height)
      end

    {lines, overlays} = FrameDisplay.resolve(state, live_lines, live_overlays)

    {inline, frame_payload, lines, overlays} = build_frame_payload(state, lines, overlays)

    composed_at = System.monotonic_time(:microsecond)

    Breeze.InputRouter.TerminalCleanup.track_inline(
      state.terminal_state.terminal_cleanup,
      inline
    )

    {terminal, write_duration} =
      if frame_payload == "" do
        {state.terminal_state.terminal, 0}
      else
        terminal = Termite.Terminal.write(state.terminal_state.terminal, frame_payload)
        written_at = System.monotonic_time(:microsecond)
        {terminal, written_at - composed_at}
      end

    state
    |> put_in([Access.key(:terminal_state), Access.key(:inline)], inline)
    |> put_in([Access.key(:terminal_state), Access.key(:terminal)], terminal)
    |> update_frame(
      decorations: decorations,
      last_payload: frame_payload,
      last_lines: lines,
      last_overlays: overlays
    )
    |> Debug.put_stat(:last_frame_compose_us, composed_at - started_at)
    |> Debug.put_stat(:last_terminal_write_us, write_duration)
    |> Debug.put_stat(:last_frame_us, System.monotonic_time(:microsecond) - started_at)
    |> Debug.put_stat(:last_frame_bytes, byte_size(frame_payload))
    |> Debug.put_stat(:overlay_count, length(overlays))
    |> Inspector.push_snapshot_now()
  end

  defp build_frame_payload(%{frame: frame} = state, lines, overlays) do
    renderer = Map.get(frame, :renderer, Frame)
    previous_overlays = frame.last_overlays || []

    case state.terminal_state.inline do
      nil ->
        width = state.terminal_state.terminal.size.width

        payload =
          renderer.build_payload(frame.last_lines, lines, previous_overlays, overlays, width)

        {nil, payload, lines, overlays}

      inline ->
        Inline.render(inline, frame.last_lines, lines, previous_overlays, overlays, renderer)
    end
  end

  defp initialize_decorations(decorations) do
    Enum.map(decorations, fn decoration ->
      decoration
      |> Map.put_new(:frame_index, 0)
      |> Map.put_new(:every_ms, 500)
    end)
  end

  defp prepare_decorations(output, decorations, state) do
    decorations
    |> initialize_decorations()
    |> Enum.reduce({output, []}, fn decoration, {acc, updated} ->
      {_animated_box, current_content, current_overlays} = render_decoration(decoration, state)

      {
        String.replace(
          acc,
          rendered_fragment(decoration.box, state, decoration[:layout]),
          current_content,
          global: false
        ),
        [
          decoration
          |> Map.put(:current_content, current_content)
          |> Map.put(:current_overlays, current_overlays)
          | updated
        ]
      }
    end)
    |> then(fn {prepared_output, updated} -> {prepared_output, Enum.reverse(updated)} end)
  end

  defp advance_decorations(state) do
    decorations =
      Enum.map(state.frame.decorations, fn decoration ->
        if decoration_active?(decoration, state) do
          Map.update(decoration, :frame_index, 1, &(&1 + 1))
        else
          decoration
        end
      end)

    update_frame(state, decorations: decorations)
  end

  defp apply_decorations(output, decorations, state) do
    Enum.reduce(decorations, {output, []}, fn decoration, {acc, updated} ->
      if decoration_active?(decoration, state) do
        {_animated_box, current_content, current_overlays} = render_decoration(decoration, state)

        {
          String.replace(acc, decoration.current_content, current_content, global: false),
          [
            decoration
            |> Map.put(:current_content, current_content)
            |> Map.put(:current_overlays, current_overlays)
            | updated
          ]
        }
      else
        {acc, [decoration | updated]}
      end
    end)
    |> then(fn {final_output, updated} -> {final_output, Enum.reverse(updated)} end)
  end

  defp render_decoration(decoration, state) do
    now = System.monotonic_time(:millisecond)

    ctx = decoration_ctx(decoration, state, now)

    {animated_box, animate_opts} =
      if function_exported?(decoration.mod, :animate, 5) do
        decoration.mod
        |> apply(:animate, [:root, decoration.box, decoration.flags, decoration.state, ctx])
        |> normalize_animation_result()
      else
        {decoration.box, %{}}
      end

    {animated_box, rendered_fragment(animated_box, state, decoration[:layout]),
     Map.get(animate_opts, :overlays, [])}
  end

  defp decoration_ctx(decoration, state, now) do
    %{
      phase: :async,
      frame: decoration.frame_index,
      now: now,
      pending?: pending_active?(state),
      focused?: (decoration[:owner_id] || decoration.id) == state.focused,
      last_render_at: state.frame.last_render_at,
      last_interaction_at: state.input.last_interaction_at,
      theme: state.theme,
      id: decoration.id,
      layout: decoration[:layout]
    }
  end

  defp rendered_fragment(box, state, layout) do
    terminal = render_fragment_terminal(state.terminal_state.terminal, layout)

    box
    |> BackBreeze.Box.render(terminal: terminal)
    |> Map.get(:content)
  end

  defp render_fragment_terminal(%Termite.Terminal{} = terminal, %{width: width, height: height})
       when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    %{terminal | size: %{width: width, height: height}}
  end

  defp render_fragment_terminal(terminal, _layout), do: terminal

  defp schedule_animation(%{frame: %{display: display}} = state) when not is_nil(display),
    do: state

  defp schedule_animation(state) do
    case next_tick_delay(state) do
      nil ->
        cancel_timer(state.frame.animation_timer)
        update_frame(state, animation_timer: nil, animation_generation: nil, next_tick_at: nil)

      delay ->
        schedule_animation_tick(state, delay)
    end
  end

  defp schedule_animation_tick(state, delay) do
    next_tick_at = System.monotonic_time(:millisecond) + delay

    case state.frame do
      %{animation_timer: timer, next_tick_at: current_tick_at}
      when is_reference(timer) and is_integer(current_tick_at) and current_tick_at <= next_tick_at ->
        state

      %{animation_timer: timer} when is_reference(timer) ->
        Process.cancel_timer(timer)
        put_animation_timer(state, next_tick_at, delay)

      _ ->
        put_animation_timer(state, next_tick_at, delay)
    end
  end

  defp put_animation_timer(state, next_tick_at, delay) do
    generation = make_ref()
    timer = Process.send_after(self(), {:animation_tick, generation}, delay)

    %{
      state
      | frame: %{
          state.frame
          | animation_timer: timer,
            animation_generation: generation,
            next_tick_at: next_tick_at
        }
    }
  end

  defp next_tick_delay(state) do
    state.frame.decorations
    |> Enum.map(&decoration_delay(&1, state))
    |> Enum.reject(&is_nil/1)
    |> Enum.min(fn -> nil end)
  end

  defp accumulate_live_viewport(
         %{left: left, top: top} = viewport,
         %{left: parent_left, top: parent_top}
       ) do
    %{viewport | left: left + parent_left, top: top + parent_top}
  end

  defp accumulate_live_viewport(viewport, _parent_viewport), do: viewport

  defp namespace_decoration(decoration, full_id, viewport) do
    decoration
    |> Map.update(:id, nil, &namespace_live_id(&1, full_id))
    |> Map.update(:owner_id, full_id, &namespace_live_id(&1, full_id))
    |> Map.update(:layout, nil, &translate_decoration_layout(&1, viewport))
  end

  defp translate_decoration_layout(%Breeze.Viewport{} = layout, %{left: left, top: top}) do
    %{layout | left: layout.left + left, top: layout.top + top}
  end

  defp translate_decoration_layout(layout, _viewport), do: layout

  defp namespace_live_id(nil, _full_id), do: nil
  defp namespace_live_id(id, full_id), do: full_id <> "::" <> id

  defp decoration_active?(decoration, state) do
    cond do
      decoration[:active_when_pending] ->
        pending_active?(state)

      decoration[:active_when_focused] ->
        (decoration[:owner_id] || decoration[:id]) == state.focused

      true ->
        true
    end
  end

  defp pending_active?(%{input: %{pending_ref: nil}}), do: false

  defp pending_active?(%{
         input: %{pending_started_at: started_at},
         debug: %{busy_delay_ms: delay}
       })
       when is_integer(started_at) do
    System.monotonic_time(:millisecond) - started_at >= delay
  end

  defp pending_active?(_state), do: false

  defp decoration_delay(%{every_ms: :change}, _state), do: nil

  defp decoration_delay(decoration, state) do
    cond do
      decoration[:active_when_pending] && is_nil(state.input.pending_ref) ->
        nil

      decoration[:active_when_pending] && pending_active?(state) ->
        Map.get(decoration, :every_ms, state.debug.frame_delay_ms)

      decoration[:active_when_pending] ->
        remaining_busy_delay(state)

      decoration_active?(decoration, state) ->
        Map.get(decoration, :every_ms, state.debug.frame_delay_ms)

      true ->
        nil
    end
  end

  defp remaining_busy_delay(%{
         input: %{pending_started_at: started_at},
         debug: %{busy_delay_ms: delay}
       })
       when is_integer(started_at) do
    max(delay - (System.monotonic_time(:millisecond) - started_at), 0)
  end

  defp remaining_busy_delay(_state), do: nil

  defp terminal_overlays(decorations, state) do
    decoration_overlays =
      decorations
      |> Enum.filter(&decoration_active?(&1, state))
      |> Enum.flat_map(&Map.get(&1, :current_overlays, []))
      |> Enum.reject(&is_nil/1)

    decoration_overlays ++ Breeze.Inspector.overlays(state)
  end

  defp normalize_animation_result({:ok, %BackBreeze.Box{} = box, opts}) when is_list(opts) do
    {box, Map.new(opts)}
  end

  defp normalize_animation_result({:ok, %BackBreeze.Box{} = box}) do
    {box, %{}}
  end

  defp normalize_animation_result(%BackBreeze.Box{} = box) do
    {box, %{}}
  end

  defp viewports_from_acc(acc) do
    acc
    |> Breeze.RenderState.build_dimensions()
    |> Map.merge(Map.get(acc, :live_dimensions, %{}))
    |> Map.new(fn {id, dims} -> {id, Breeze.Viewport.from_dimensions(dims)} end)
  end

  defp patchable_live_child?(child_id) when is_binary(child_id), do: true
  defp patchable_live_child?(_child_id), do: false

  defp debug_child_id?("debug"), do: true
  defp debug_child_id?(_child_id), do: false

  defp wrap_child_fragment(child_box, viewport, fill_style) do
    fill_style = fill_style || %{}
    child_box = disable_rendered_child_cache(child_box)

    BackBreeze.Box.new(
      style:
        Map.merge(fill_style, %{
          width: viewport.width,
          height: viewport.height,
          overflow: :hidden
        }),
      children: [child_box]
    )
  end

  defp disable_rendered_child_cache(%BackBreeze.Box{state: :rendered} = box) do
    # BackBreeze's cache key for an already-rendered box does not include its
    # layer map. Mark this snapshot as volatile so overlays cannot reuse the
    # previous child patch while leaving its materialized content unchanged.
    cache_marker =
      BackBreeze.Box.new(content: %{BackBreeze.VirtualText.new("") | cache?: false})

    %{box | children: [cache_marker | box.children]}
  end

  defp disable_rendered_child_cache(box), do: box

  defp live_placeholder_style(%{attrs: attrs}, state, terminal)
       when is_list(attrs) or is_map(attrs) do
    style_state =
      Breeze.Style.empty()
      |> Breeze.Style.put_class(fetch_live_attr(attrs, :class, nil))
      |> Breeze.Style.put_style(fetch_live_attr(attrs, :style, nil))

    element =
      Breeze.Style.to_element(style_state,
        theme: state.theme,
        terminal: terminal,
        apply_theme_defaults: state.apply_theme_defaults?
      )

    element.style
    |> Map.take([:background_color, :foreground_color, :bold, :italic, :reverse])
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp live_placeholder_style(_child, _state, _terminal), do: %{}

  defp stop_runtime(%{terminal_state: %{inline: inline}} = state) when not is_nil(inline) do
    {:stop, :normal, drain_inline_history(state)}
  end

  defp stop_runtime(state) do
    state = state |> set_pointer(nil) |> FrameDisplay.clear()
    shutdown_root_view(state.child_view_supervisor, state.view_pid)

    terminal =
      state.terminal_state.terminal
      |> Termite.Screen.disable_mouse()
      |> clear_screen_on_stop(state.terminal_state.crash_scrollback?)
      |> Termite.Screen.show_cursor()
      |> maybe_exit_alt_screen(state.terminal_state.alt_screen_active?)

    terminal = Termite.Terminal.write(terminal, "\r")

    Breeze.InputRouter.TerminalCleanup.preserve_screen(
      state.terminal_state.terminal_cleanup,
      true
    )

    {:stop, :normal, put_in(state.terminal_state.terminal, terminal)}
  end

  defp clear_screen_on_stop(terminal, true), do: terminal
  defp clear_screen_on_stop(terminal, _), do: Termite.Screen.clear_screen(terminal)

  # A callback may append history and return {:stop, term} in the same call.
  # Those messages arrive before the callback reply, while the server is still
  # inside the synchronous dispatch, so drain them before shutting down.
  defp drain_inline_history(state) do
    receive do
      {:breeze_scrollback, content} ->
        state |> append_inline_history(content) |> drain_inline_history()
    after
      0 ->
        if Inline.pending_output?(state.terminal_state.inline),
          do: render_frame(state),
          else: state
    end
  end

  @impl true
  def terminate(_reason, state) do
    state = set_pointer(state, nil)

    if state.terminal_state.inline && is_nil(state.terminal_state.terminal_cleanup) do
      inline = state.terminal_state.inline
      bottom = inline.top + max(inline.height - 1, 0)

      Termite.Terminal.write(
        state.terminal_state.terminal,
        Inline.position(bottom) <> Inline.history_region() <> "\e[0m\r\n"
      )
    end

    Breeze.DebugProfiler.discard_owner(self())
    state = FrameDisplay.clear(state)
    shutdown_view_processes(state)
    stop_reloader(state.reloader_pid)

    if state.logger_collector do
      _ = Breeze.Logger.Collector.release(self())
    end

    if state.owns_child_view_supervisor?,
      do: Breeze.ChildViewSupervisor.stop(state.child_view_supervisor)

    Breeze.RemoteInspector.Supervisor.stop(state.remote_inspector_supervisor)

    :ok
  end

  defp stop_reloader(nil), do: :ok

  defp stop_reloader(pid) when is_pid(pid) do
    Process.unlink(pid)
    if Process.alive?(pid), do: GenServer.stop(pid, :shutdown)
    :ok
  catch
    :exit, :noproc -> :ok
    :exit, {:noproc, {GenServer, :stop, _args}} -> :ok
  end

  defp maybe_exit_alt_screen(terminal, true), do: Termite.Screen.exit_alt_screen(terminal)
  defp maybe_exit_alt_screen(terminal, _active?), do: terminal

  defp safe_apply_input_reply(state, fun) do
    case safe_call(fn -> fun.(state) end) do
      {:ok, {:crash, crash}} -> {:noreply, enter_crash_state(state, crash)}
      {:ok, reply} -> apply_input_reply(state, reply)
      {:crash, crash} -> {:noreply, enter_crash_state(state, crash)}
    end
  end

  defp safe_apply_tab_input_reply(state, fun) do
    previous_focused = state.focused

    case safe_call(fn -> fun.(state) end) do
      {:ok, {:crash, crash}} ->
        {:noreply, enter_crash_state(state, crash)}

      {:ok, reply} ->
        apply_tab_input_reply(state, previous_focused, reply)

      {:crash, crash} ->
        {:noreply, enter_crash_state(state, crash)}
    end
  end

  defp safe_apply_hierarchy_input_reply(state, fun) do
    case safe_call(fn -> fun.(state) end) do
      {:ok, {_origin, {:crash, crash}}} -> {:noreply, enter_crash_state(state, crash)}
      {:ok, {:root, reply}} -> apply_input_reply(state, reply)
      {:ok, {:live_child, reply}} -> apply_hierarchy_input_reply(state, reply)
      {:crash, crash} -> {:noreply, enter_crash_state(state, crash)}
    end
  end

  defp apply_tab_input_reply(state, previous_focused, reply) do
    case apply_input_reply(state, reply) do
      {:noreply, next_state} ->
        {:noreply, maybe_schedule_sync_child_render(next_state, previous_focused, reply)}

      other ->
        other
    end
  end

  defp maybe_schedule_sync_child_render(state, previous_focused, {:noreply, focused, true}),
    do: put_sync_child_render_id(state, previous_focused, focused)

  defp maybe_schedule_sync_child_render(state, _previous_focused, _reply), do: state

  defp put_sync_child_render_id(state, previous_focused, focused) do
    case live_child_id_for_focus(state, focused) ||
           live_child_id_for_focus(state, previous_focused) do
      nil -> state
      child_id -> update_input(state, pending_sync_child_render_id: child_id)
    end
  end

  defp live_child_id_for_focus(%{children: children}, focused) when is_binary(focused) do
    children
    |> Map.keys()
    |> Enum.filter(fn child_id ->
      focused == child_id or String.starts_with?(focused, child_id <> "::")
    end)
    |> Enum.max_by(&String.length/1, fn -> nil end)
  end

  defp live_child_id_for_focus(_state, _focused), do: nil

  defp safe_call(fun), do: Error.safe_call(fun)
  defp crash_info(kind, reason, stacktrace), do: Error.crash_info(kind, reason, stacktrace)

  defp enter_crash_state(state, crash) do
    state = state |> set_pointer(nil) |> cancel_input_render_timer() |> FrameDisplay.clear()
    cancel_timer(state.frame.animation_timer)
    terminal = apply_mouse_mode(state.terminal_state.terminal, false)
    crash = Error.prepare_crash(state.render_errors, state.view, crash, terminal.size)

    state
    |> put_in([Access.key(:terminal_state), Access.key(:terminal)], terminal)
    |> Map.put(:crash, crash)
    |> Input.reset_pipeline()
    |> update_frame(
      animation_timer: nil,
      animation_generation: nil,
      next_tick_at: nil,
      decorations: []
    )
    |> Debug.put_stat(:last_render_cause, :crash)
    |> render_crash(force_full_redraw?: true)
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  defp render_crash(state, opts \\ [])

  defp render_crash(%{terminal_state: %{crash_scrollback?: true}} = state, _opts), do: state

  defp render_crash(state, opts) do
    crash =
      Error.prepare_crash(
        state.render_errors,
        state.view,
        state.crash,
        state.terminal_state.terminal.size
      )

    content =
      Error.render_assigns(
        state.render_errors,
        state.view,
        crash,
        state.terminal_state.terminal.size
      )
      |> Map.update(
        :breeze,
        %{clipboard: state.terminal_state.clipboard.capabilities},
        fn breeze ->
          Map.put(breeze, :clipboard, state.terminal_state.clipboard.capabilities)
        end
      )
      |> then(
        &Breeze.Renderer.render_to_string(Error.view(state.render_errors), &1,
          terminal: state.terminal_state.terminal,
          focused: crash.focused,
          implicit_state: crash.implicit_state
        )
      )

    state = Map.put(state, :crash, crash)

    frame_opts =
      if Keyword.get(opts, :force_full_redraw?, false) do
        [base_output: content, last_payload: nil, last_lines: nil, last_overlays: []]
      else
        [base_output: content]
      end

    state
    |> update_frame(frame_opts)
    |> render_frame()
  end

  defp handle_crash_input(input, %{crash: crash} = state) do
    case Error.handle_input(
           state.render_errors,
           state.view,
           crash,
           input,
           state.terminal_state.terminal.size
         ) do
      :ignore ->
        {:noreply, state}

      :restart ->
        {:noreply, restart_root(state, :restart)}

      :hard_restart ->
        {:noreply, hard_restart_root(state)}

      :stop ->
        {:stop, state}

      {:copy_details, crash} ->
        copy_or_print_crash_details(state, crash)

      {:print_details, crash} ->
        details = Error.details_text(state.render_errors, state.view, crash)
        print_crash_details_to_scrollback(state, details)

      {:update, updated_crash} ->
        {:noreply, state |> Map.put(:crash, updated_crash) |> render_crash()}
    end
  end

  defp copy_or_print_crash_details(state, crash) do
    details = Error.details_text(state.render_errors, state.view, crash)

    case Breeze.ErrorView.Clipboard.copy(details, state.terminal_state.clipboard.opts) do
      {:ok, {:osc52, sequence}} ->
        terminal = Termite.Terminal.write(state.terminal_state.terminal, sequence)

        {:noreply,
         show_temporary_crash_notice(
           put_in(state.terminal_state.terminal, terminal),
           crash,
           :clipboard_sent
         )}

      {:ok, command} ->
        {:noreply,
         show_temporary_crash_notice(state, crash, "Copied crash details to #{command}.")}

      {:error, :unavailable} ->
        print_crash_details_to_scrollback(state, details)

      {:error, reason} ->
        details = details <> "\n\nClipboard copy failed: #{inspect(reason)}"
        print_crash_details_to_scrollback(state, details)
    end
  end

  defp show_temporary_crash_notice(state, crash, notice) do
    ref = make_ref()
    Process.send_after(self(), {:clear_crash_notice, ref}, 1_000)

    crash =
      crash
      |> Map.put(:notice, notice)
      |> Map.put(:notice_ref, ref)

    state
    |> Map.put(:crash, crash)
    |> render_crash()
  end

  defp print_crash_details_to_scrollback(%{terminal_state: %{inline: inline}} = state, details)
       when not is_nil(inline) do
    state =
      append_inline_history(
        state,
        details <> "\nPress q to quit, r to resume, R to hard restart."
      )

    {inline, payload} = Inline.take_pending_output(state.terminal_state.inline)
    terminal = Termite.Terminal.write(state.terminal_state.terminal, Inline.synchronize(payload))
    Breeze.InputRouter.TerminalCleanup.track_inline(state.terminal_state.terminal_cleanup, inline)

    state =
      state
      |> put_in([Access.key(:terminal_state), Access.key(:terminal)], terminal)
      |> put_in([Access.key(:terminal_state), Access.key(:inline)], inline)

    {:noreply, put_in(state.terminal_state.crash_scrollback?, true)}
  end

  defp print_crash_details_to_scrollback(state, details) do
    Breeze.InputRouter.TerminalCleanup.preserve_screen(
      state.terminal_state.terminal_cleanup,
      true
    )

    terminal =
      state.terminal_state.terminal
      |> Termite.Screen.disable_mouse()
      |> Termite.Screen.show_cursor()
      |> maybe_exit_alt_screen(state.terminal_state.alt_screen_active?)
      |> Termite.Terminal.write(
        "\r\n" <> details <> "\r\n\nPress q to quit, r to resume, R to hard restart.\r\n"
      )

    terminal_state = %{
      state.terminal_state
      | terminal: terminal,
        alt_screen_active?: false,
        crash_scrollback?: true
    }

    {:noreply, %{state | terminal_state: terminal_state}}
  end

  defp restore_terminal_after_crash_scrollback(
         %{terminal_state: %{crash_scrollback?: true, inline: inline}} = state
       )
       when not is_nil(inline) do
    state
    |> put_in([Access.key(:terminal_state), Access.key(:crash_scrollback?)], false)
    |> update_frame(last_payload: nil, last_lines: nil, last_overlays: [])
  end

  defp restore_terminal_after_crash_scrollback(
         %{terminal_state: %{crash_scrollback?: true}} = state
       ) do
    Breeze.InputRouter.TerminalCleanup.preserve_screen(
      state.terminal_state.terminal_cleanup,
      false
    )

    terminal =
      state.terminal_state.terminal
      |> maybe_enter_alt_screen(
        state.terminal_state.alt_screen?,
        state.terminal_state.alt_screen_active?
      )
      |> maybe_hide_cursor(state.terminal_state.hide_cursor?)
      |> Termite.Screen.clear_screen()

    state
    |> put_in([Access.key(:terminal_state), Access.key(:terminal)], terminal)
    |> put_in(
      [Access.key(:terminal_state), Access.key(:alt_screen_active?)],
      state.terminal_state.alt_screen?
    )
    |> put_in([Access.key(:terminal_state), Access.key(:crash_scrollback?)], false)
    |> update_frame(last_payload: nil, last_lines: nil, last_overlays: [])
  end

  defp restore_terminal_after_crash_scrollback(state), do: state

  defp maybe_enter_alt_screen(terminal, true, false), do: Termite.Screen.alt_screen(terminal)
  defp maybe_enter_alt_screen(terminal, _configured?, _active?), do: terminal

  defp maybe_hide_cursor(terminal, true), do: Termite.Screen.hide_cursor(terminal)
  defp maybe_hide_cursor(terminal, _), do: terminal

  defp reload_after_code_change(state) do
    state = prune_dead_children(state)

    case refresh_reload_state(state) do
      {:ok, state} ->
        maybe_render_base(state, :reload)

      {:restart, state} ->
        state
        |> prepare_root_restart()
        |> restart_root_clean(:reload)

      {:error, crash} ->
        enter_crash_state(state, crash)
    end
  end

  defp restart_root(state, cause) do
    state = prepare_root_restart(state)

    case capture_restart_state(state) do
      {:ok, runtime_state} ->
        case replace_runtime_state(state, runtime_state, cause) do
          {:ok, state} -> state
          {:error, _reason, state} -> restart_root_clean(state, cause)
        end

      :error ->
        restart_root_clean(state, cause)
    end
  end

  defp hard_restart_root(state) do
    state
    |> prepare_root_restart()
    |> restart_root_clean(:hard_restart)
  end

  defp prepare_root_restart(state) do
    state
    |> FrameDisplay.clear()
    |> restore_terminal_after_crash_scrollback()
    |> then(fn state ->
      put_in(
        state.terminal_state.terminal,
        apply_mouse_mode(state.terminal_state.terminal, state.terminal_state.mouse_mode)
      )
    end)
  end

  defp capture_restart_state(state) do
    case Breeze.Runtime.State.capture_server(state) do
      {:ok, %Breeze.Runtime.State{} = runtime_state} -> {:ok, runtime_state}
      _error -> :error
    end
  end

  defp restart_root_clean(state, cause) do
    shutdown_view_processes(state)

    case start_root_view(state) do
      {:ok, pid, focused, theme} ->
        state
        |> Map.put(:view_pid, pid)
        |> Map.put(:focused, focused)
        |> Map.put(:theme, theme)
        |> Map.put(:crash, nil)
        |> put_in([Access.key(:terminal_state), Access.key(:crash_scrollback?)], false)
        |> Map.put(:children, %{})
        |> update_frame(
          decorations: [],
          base_output: "",
          last_payload: nil,
          last_lines: nil,
          last_overlays: []
        )
        |> Input.reset_pipeline()
        |> maybe_render_base(cause)

      {:error, crash} ->
        enter_crash_state(state, crash)
    end
  end

  defp set_pointer(%{terminal_state: %{pointer: pointer}} = state, pointer), do: state

  defp set_pointer(state, pointer) do
    # OSC 22 uses a separate pointer shape for the alternate screen.
    shape =
      case pointer do
        :ew_resize -> "ew-resize"
        :ns_resize -> "ns-resize"
        _ -> ""
      end

    terminal = Termite.Terminal.write(state.terminal_state.terminal, "\e]22;#{shape}\e\\")
    %{state | terminal_state: %{state.terminal_state | terminal: terminal, pointer: pointer}}
  end

  defp apply_mouse_mode(terminal, false), do: Termite.Screen.disable_mouse(terminal)
  defp apply_mouse_mode(terminal, nil), do: Termite.Screen.disable_mouse(terminal)
  defp apply_mouse_mode(terminal, true), do: Termite.Screen.enable_mouse(terminal)

  defp apply_mouse_mode(terminal, opts) when is_list(opts),
    do: Termite.Screen.enable_mouse(terminal, opts)

  defp start_root_view(state, runtime_state \\ nil) do
    session = self()

    child_opts =
      [
        view: state.view,
        reload: Keyword.get(state.reload_opts || [], :sync),
        start_opts: state.start_opts || [],
        terminal: state.terminal_state.terminal,
        clipboard: state.terminal_state.clipboard.capabilities,
        theme: state.theme,
        process_flags: state.child_process_flags || [],
        server: self(),
        render_tree?: Breeze.Inspector.enabled?(state),
        global_keybindings: state.input.global_keybindings || [],
        invalidate: fn -> send(session, :child_invalidated) end
      ]
      |> maybe_put_runtime_state(runtime_state)

    case safe_call(fn ->
           Breeze.ChildViewSupervisor.start_child(
             state.child_view_supervisor,
             child_opts
           )
         end) do
      {:ok, {:ok, pid}} ->
        Process.monitor(pid)

        {focused, theme} =
          case safe_call(fn -> Breeze.ChildServer.metadata(pid) end) do
            {:ok, %{focused: focused, theme: child_theme}} -> {focused, child_theme}
            {:ok, %{focused: focused}} -> {focused, state.theme}
            _ -> {nil, state.theme}
          end

        {:ok, pid, focused, theme}

      {:ok, other} ->
        {:error,
         crash_info(
           :error,
           RuntimeError.exception("unexpected child start result: #{inspect(other)}"),
           []
         )}

      {:crash, crash} ->
        {:error, crash}
    end
  end

  defp maybe_put_runtime_state(opts, nil), do: opts

  defp maybe_put_runtime_state(opts, runtime_state),
    do: Keyword.put(opts, :runtime_state, runtime_state)

  defp shutdown_root_view(_supervisor, nil), do: :ok

  defp shutdown_root_view(supervisor, pid) do
    shutdown_view_process(supervisor, pid)
  end

  defp shutdown_view_processes(state) do
    state.children
    |> Map.values()
    |> Enum.map(&Map.get(&1, :pid))
    |> then(&[state.view_pid | &1])
    |> Enum.uniq()
    |> Enum.each(&shutdown_view_process(state.child_view_supervisor, &1))
  end

  defp shutdown_view_process(supervisor, pid) when is_pid(pid),
    do: Breeze.ChildViewSupervisor.terminate_child(supervisor, pid)

  defp shutdown_view_process(_supervisor, _pid), do: :ok

  defp refresh_reload_state(state) do
    case Keyword.get(state.reload_opts || [], :refresh_server_opts) do
      nil ->
        {:ok, state}

      refresh ->
        context = %{metadata: safe_root_metadata(state)}

        with {:ok, refreshed_opts} <- call_refresh_server_opts(refresh, context),
             {:ok, state} <- apply_refreshed_server_opts(state, refreshed_opts) do
          {:ok, state}
        else
          {:restart, state} -> {:restart, state}
          {:error, crash} -> {:error, crash}
        end
    end
  end

  defp call_refresh_server_opts({module, function, args}, context)
       when is_atom(module) and is_atom(function) and is_list(args) do
    callback_args =
      if function_exported?(module, function, length(args) + 1) do
        args ++ [context]
      else
        args
      end

    case safe_call(fn -> apply(module, function, callback_args) end) do
      {:ok, opts} when is_list(opts) ->
        {:ok, opts}

      {:ok, other} ->
        {:error,
         crash_info(
           :error,
           RuntimeError.exception(
             "refresh_server_opts must return a keyword list, got: #{inspect(other)}"
           ),
           []
         )}

      {:crash, crash} ->
        {:error, crash}
    end
  end

  defp apply_refreshed_server_opts(state, refreshed_opts) do
    refreshed_view = Keyword.get(refreshed_opts, :view, state.view)
    refreshed_start_opts = Keyword.get(refreshed_opts, :start_opts, state.start_opts)
    current_global_keybindings = state.input.global_keybindings

    if refreshed_view != state.view or refreshed_start_opts != state.start_opts do
      {:restart,
       state
       |> Map.put(:view, refreshed_view)
       |> Map.put(:start_opts, refreshed_start_opts)
       |> put_in(
         [Access.key(:terminal_state), Access.key(:mouse_mode)],
         Keyword.get(refreshed_opts, :mouse, state.terminal_state.mouse_mode)
       )
       |> update_input(
         global_keybindings:
           Keyword.get(refreshed_opts, :global_keybindings, current_global_keybindings)
       )}
    else
      global_keybindings =
        Keyword.get(refreshed_opts, :global_keybindings, current_global_keybindings)

      mouse_mode = Keyword.get(refreshed_opts, :mouse, state.terminal_state.mouse_mode)

      terminal =
        if mouse_mode == state.terminal_state.mouse_mode,
          do: state.terminal_state.terminal,
          else: apply_mouse_mode(state.terminal_state.terminal, mouse_mode)

      case update_live_global_keybindings(state, global_keybindings) do
        :ok ->
          {:ok,
           state
           |> update_input(global_keybindings: global_keybindings)
           |> put_in([Access.key(:terminal_state), Access.key(:mouse_mode)], mouse_mode)
           |> put_in([Access.key(:terminal_state), Access.key(:terminal)], terminal)}

        {:error, crash} ->
          {:error, crash}
      end
    end
  end

  defp update_live_global_keybindings(state, global_keybindings) do
    if is_pid(state.view_pid) and Process.alive?(state.view_pid) do
      case safe_call(fn ->
             Breeze.ChildServer.put_global_keybindings(state.view_pid, global_keybindings)
           end) do
        {:ok, :ok} ->
          :ok

        {:ok, other} ->
          {:error,
           crash_info(
             :error,
             RuntimeError.exception("unexpected child update result: #{inspect(other)}"),
             []
           )}

        {:crash, crash} ->
          {:error, crash}
      end
    else
      :ok
    end
  end

  defp cascade_live_child_theme_if_changed(
         %{theme: theme} = state,
         previous_theme,
         previous_apply_theme_defaults?
       ) do
    if theme == previous_theme and
         state.apply_theme_defaults? == previous_apply_theme_defaults? do
      state
    else
      Enum.each(state.children, fn
        {_id, %{pid: pid}} when is_pid(pid) ->
          if Process.alive?(pid) do
            safe_call(fn ->
              Breeze.ChildServer.put_theme(pid, theme,
                apply_theme_defaults?: state.apply_theme_defaults?,
                notify?: false
              )
            end)
          end

        _child ->
          :ok
      end)

      state
    end
  end

  defp prune_dead_children(state) do
    alive_children =
      state.children
      |> Enum.filter(fn {_id, child} -> is_pid(child.pid) and Process.alive?(child.pid) end)
      |> Map.new()

    %{state | children: alive_children}
  end

  defp maybe_start_reloader(%{reload_opts: nil} = state), do: state
  defp maybe_start_reloader(%{reload_opts: [sync: _]} = state), do: state

  defp maybe_start_reloader(state) do
    {:ok, pid} =
      Breeze.CodeReloader.start_link(Keyword.put(state.reload_opts, :server_pid, self()))

    %{state | reloader_pid: pid}
  end

  defp normalize_reload_opts(false), do: nil
  defp normalize_reload_opts(nil), do: nil

  defp normalize_reload_opts({module, function, args} = sync)
       when is_atom(module) and is_atom(function) and is_list(args), do: [sync: sync]

  defp normalize_reload_opts(true) do
    if reload_supported?(), do: [enabled?: true], else: nil
  end

  defp normalize_reload_opts(opts) when is_list(opts) do
    enabled? = Keyword.get(opts, :enabled?, true)
    force? = Keyword.get(opts, :force?, false)

    if enabled? and (force? or reload_supported?()) do
      opts
    else
      nil
    end
  end

  defp reload_supported? do
    Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) and Mix.env() == :dev
  end

  defp ensure_children(state, missing) do
    Enum.reduce(missing, {state, false}, fn {id, attrs}, {state, started?} ->
      view = fetch_live_attr!(attrs, :view)
      start_opts = child_start_opts(fetch_live_attr(attrs, :start_opts, []), view, state)
      assigns = fetch_live_attr(attrs, :assigns, %{}) |> Map.new()

      case Map.get(state.children, id) do
        %{pid: pid, view: ^view, start_opts: ^start_opts} = child when is_pid(pid) ->
          if Process.alive?(pid) do
            if Map.get(child, :assigns, %{}) == assigns do
              {state, started?}
            else
              :ok = Breeze.ChildServer.update_assigns(pid, assigns)
              child = %{child | assigns: assigns}
              {%{state | children: Map.put(state.children, id, child)}, true}
            end
          else
            ref = Map.get(child, :ref)
            if is_reference(ref), do: Process.demonitor(ref, [:flush])

            child = start_child!(attrs, state.terminal_state.terminal, state.theme, state)
            {%{state | children: Map.put(state.children, id, child)}, true}
          end

        %{pid: _pid, ref: _ref} = child ->
          shutdown_tracked_child(state.child_view_supervisor, child)

          child = start_child!(attrs, state.terminal_state.terminal, state.theme, state)
          {%{state | children: Map.put(state.children, id, child)}, true}

        nil ->
          child = start_child!(attrs, state.terminal_state.terminal, state.theme, state)
          {%{state | children: Map.put(state.children, id, child)}, true}
      end
    end)
  end

  defp reconcile_live_children(state, :disabled), do: state

  defp reconcile_live_children(state, seen) do
    seen = Map.new(seen)

    children =
      Enum.reduce(state.children, %{}, fn {id, child}, acc ->
        case Map.fetch(seen, id) do
          {:ok, attrs} ->
            child =
              child
              |> Map.put(:attrs, attrs)
              |> Map.put(:persistent, fetch_live_attr(attrs, :persistent, false))

            Map.put(acc, id, child)

          :error ->
            if Map.get(child, :persistent, false) do
              Map.put(acc, id, child)
            else
              shutdown_tracked_child(state.child_view_supervisor, child)
              acc
            end
        end
      end)

    %{state | children: children}
  end

  defp shutdown_tracked_child(supervisor, child) do
    shutdown_view_process(supervisor, Map.get(child, :pid))

    case Map.get(child, :ref) do
      ref when is_reference(ref) -> Process.demonitor(ref, [:flush])
      _ref -> :ok
    end
  end

  defp start_async_dispatch(state, key) do
    caller = self()
    ref = make_ref()

    Task.start(fn ->
      reply = dispatch_input_hierarchy(state, key)
      send(caller, {:event_reply, ref, reply})
    end)

    state
    |> update_input(pending_ref: ref, pending_started_at: System.monotonic_time(:millisecond))
    |> Debug.put_stat(:last_async_key, key)
    |> schedule_animation()
  end

  defp start_child!(attrs, terminal, theme, state) do
    view = fetch_live_attr!(attrs, :view)
    start_opts = child_start_opts(fetch_live_attr(attrs, :start_opts, []), view, state)
    assigns = fetch_live_attr(attrs, :assigns, %{}) |> Map.new()
    persistent = fetch_live_attr(attrs, :persistent, false)
    parent = self()
    child_id = fetch_live_attr!(attrs, :id)
    invalidate = fn -> send(parent, {:child_invalidated, child_id}) end

    {:ok, pid} =
      Breeze.ChildViewSupervisor.start_child(
        state.child_view_supervisor,
        view: view,
        start_opts: start_opts,
        assigns: assigns,
        reload: Keyword.get(state.reload_opts || [], :sync),
        server: self(),
        terminal: terminal,
        clipboard: state.terminal_state.clipboard.capabilities,
        theme: theme,
        apply_theme_defaults?: state.apply_theme_defaults?,
        process_flags: state.child_process_flags || [],
        render_tree?: Breeze.Inspector.enabled?(state),
        invalidate: invalidate
      )

    ref = Process.monitor(pid)

    %{
      pid: pid,
      ref: ref,
      view: view,
      start_opts: start_opts,
      assigns: assigns,
      attrs: attrs,
      persistent: persistent
    }
  end

  defp child_start_opts(start_opts, Breeze.Debug, state) do
    Keyword.put_new(start_opts, :stats, Debug.snapshot(state))
  end

  defp child_start_opts(start_opts, _view, _state), do: start_opts

  defp safe_root_metadata(state, fields \\ nil) do
    case safe_call(fn -> Breeze.ChildServer.metadata(state.view_pid, fields: fields) end) do
      {:ok, metadata} -> metadata
      {:crash, _crash} -> %{}
    end
  end

  defp schedule_input_flush(%{input: %{pending_ref: ref}} = state) when not is_nil(ref),
    do: state

  defp schedule_input_flush(state) do
    Input.schedule_flush(state, @flush_input_batch)
  end

  defp dispatch_input_hierarchy(state, key) do
    {_origin, reply} = dispatch_input_hierarchy_with_origin(state, key)
    reply
  end

  defp dispatch_input_hierarchy_with_origin(state, key) do
    state =
      case safe_root_metadata(state, [:focused]) do
        %{focused: focused} -> %{state | focused: focused}
        _metadata -> state
      end

    root_global_reply =
      if Breeze.InputCapture.printable_key?(key) or focused_implicit_captures_key?(state, key) do
        nil
      else
        case safe_call(fn ->
               Breeze.ChildServer.dispatch_global_keybindings(state.view_pid, key,
                 invalidate: false
               )
             end) do
          {:ok, {:noreply, _focused, false}} -> nil
          {:ok, reply} -> reply
          {:crash, crash} -> {:crash, crash}
        end
      end

    if root_global_reply do
      {:root, root_global_reply}
    else
      dispatch_focused_input_hierarchy(state, key)
    end
  end

  defp dispatch_focused_input_hierarchy(state, key) do
    child_reply =
      state
      |> focused_child_chain()
      |> Enum.reduce_while(nil, fn {child_id, %{pid: pid}}, _acc ->
        case safe_call(fn -> Breeze.ChildServer.dispatch_input(pid, key, invalidate: false) end) do
          {:ok, reply} ->
            reply = namespace_child_reply(reply, child_id)

            case reply do
              {:noreply, _focused, true} -> {:halt, reply}
              {:stop, _focused, _consumed} -> {:halt, reply}
              _ -> {:cont, nil}
            end

          {:crash, crash} ->
            {:halt, {:crash, crash}}
        end
      end)

    case child_reply do
      {:crash, _crash} = crash ->
        {:live_child, crash}

      nil ->
        case safe_call(fn ->
               if state.focused, do: Breeze.ChildServer.set_focus(state.view_pid, state.focused)

               Breeze.ChildServer.dispatch_input(state.view_pid, key,
                 skip_global: focused_implicit_captures_key?(state, key),
                 invalidate: false
               )
             end) do
          {:ok, reply} -> {:root, reply}
          {:crash, crash} -> {:root, {:crash, crash}}
        end

      reply ->
        {:live_child, reply}
    end
  end

  defp focused_child_chain(%{focused: nil}), do: []

  defp focused_child_chain(%{focused: focused, children: children}) do
    children
    |> Enum.filter(fn {id, _child} ->
      focused == id or String.starts_with?(focused, id <> "::")
    end)
    |> Enum.sort_by(fn {id, _child} -> String.length(id) end, :desc)
  end

  defp namespace_child_reply({:stop, focused}, child_id),
    do: {:stop, namespace_child_focus(focused, child_id)}

  defp namespace_child_reply({:stop, focused, consumed}, child_id),
    do: {:stop, namespace_child_focus(focused, child_id), consumed}

  defp namespace_child_reply({:noreply, focused}, child_id),
    do: {:noreply, namespace_child_focus(focused, child_id)}

  defp namespace_child_reply({:noreply, nil, true}, child_id),
    do: {:noreply, child_id, true}

  defp namespace_child_reply({:noreply, focused, consumed}, child_id),
    do: {:noreply, namespace_child_focus(focused, child_id), consumed}

  defp namespace_child_focus(nil, _child_id), do: nil
  defp namespace_child_focus(focused, child_id), do: child_id <> "::" <> focused

  defp strip_live_prefix(nil, _live_id), do: nil

  defp strip_live_prefix(id, live_id) do
    prefix = live_id <> "::"

    if String.starts_with?(id, prefix) do
      String.replace_prefix(id, prefix, "")
    end
  end

  defp live_id(nil, id), do: id
  defp live_id(prefix, id), do: prefix <> "::" <> id

  defp fetch_live_attr!(attrs, key) do
    Map.get(attrs, key) || Map.fetch!(attrs, Atom.to_string(key))
  end

  defp fetch_live_attr(attrs, key, default) do
    Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key), default)
  end
end
