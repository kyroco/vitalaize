defmodule Wallboard.Settings.Watch do
  @moduledoc """
  Takes up saved settings while the board or the collector runs.

  The VitalAIze app and `vitalaize setup` are programs of their own: they
  write settings.json (see `Wallboard.Settings`) and cannot reach into the
  one that is running. So the running one looks at that file and at the
  settings file every two seconds and, when either has changed, loads the
  settings again. Everything that reads its settings as it goes then uses
  the new ones, with no restart. The few settings that are only read at
  the start (the ports, the role, whether other devices need approval)
  wait for the restart that whoever saved them asks for (see
  `Wallboard.Setup`): loading again keeps them as they are in use
  (`Wallboard.Settings.reload!/0`). So whatever happens to the files, a
  board that is running keeps asking other devices for approval until it
  stops.

  A file that cannot be read changes nothing: the settings in use stay
  until the file is fixed.

  So do they when the settings are no longer where they were at the start:
  the settings file is gone or another one is found, or the saved settings
  would now be looked for somewhere else (the folder the board was started
  in was removed, say). A settings file made where a board started without
  one was looking is not another one: it is taken up. Loading then would
  fall back to the defaults. The earlier settings stay until the files are
  back or VitalAIze is restarted.
  """

  use GenServer
  require Logger

  alias Wallboard.Settings

  @every_ms 2_000

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    state = %{
      every_ms: Keyword.get(opts, :every_ms, @every_ms),
      listener: opts[:listener],
      opts: opts,
      place: place(),
      moved?: false
    }

    Process.send_after(self(), :look, state.every_ms)
    {:ok, Map.put(state, :stamp, stamp(state.place))}
  end

  @impl true
  def handle_info(:look, state) do
    place = place()

    state =
      if same_place?(place, state.place) do
        stamp = stamp(place)
        if stamp != state.stamp, do: reload(state)
        %{state | place: place, stamp: stamp, moved?: false}
      else
        # The stamp stays, so a save made meanwhile is taken up once the
        # settings are back where they were.
        unless state.moved?, do: moved(state)
        %{state | moved?: true}
      end

    Process.send_after(self(), :look, state.every_ms)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Where the settings are: the settings file in use (nil with none) and
  # the file the saved settings are in.
  defp place do
    {Settings.path(), Settings.saved_path()}
  rescue
    # Looking must never stop the board or the collector.
    _ -> :unknown
  end

  # A settings file made where a board with none was looking is the one it
  # would have used, as long as the saved settings stay where they were.
  defp same_place?({_file, saved}, {nil, saved}), do: true
  defp same_place?(place, place), do: true
  defp same_place?(_place, _was), do: false

  # Which files are there now, so a settings file fixed after a load that
  # failed is taken up too.
  defp stamp({file, saved}), do: {file_stamp(file), file_stamp(saved)}
  defp stamp(_unknown), do: :unknown

  # Saving replaces the file with a new one, so its number on disk changes
  # even when its size and time do not.
  defp file_stamp(nil), do: nil

  defp file_stamp(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} -> {stat.inode, stat.mtime, stat.size}
      {:error, reason} -> reason
    end
  rescue
    _ -> :unknown
  end

  defp moved(state) do
    Logger.warning(
      "The settings are no longer where they were when VitalAIze started, so the " <>
        "earlier ones stay. Put them back, or restart VitalAIze to use the ones there now."
    )

    if state.listener, do: send(state.listener, {:settings, :moved})
  end

  defp reload(state) do
    {before, read, now} = Settings.reload!()
    taken = Wallboard.Setup.plan(before, now).changed
    paths = Enum.map(taken, & &1.path)
    waiting = Enum.reject(Wallboard.Setup.plan(before, read).changed, &(&1.path in paths))

    # Names only: a value may be a password or a key.
    if taken != [],
      do: Logger.info("Saved settings taken up: #{Enum.map_join(taken, ", ", & &1.label)}")

    if waiting != [],
      do:
        Logger.info(
          "Only read at the start, so as they were until VitalAIze starts again: " <>
            Enum.map_join(waiting, ", ", & &1.label)
        )

    # A repository added by hand, in the app or with `vitalaize setup`,
    # takes its ask out of the mailbox, and open boards are told now, not
    # at the next round.
    if [:github, :repos] in paths, do: Wallboard.RepoPrompts.refresh()

    # A New Relic key typed in, replaced, removed, or a new 1Password
    # address: the key is read again, with no restart.
    if Enum.any?(paths, &(&1 in [[:new_relic, :api_key], [:new_relic, :api_key_ref]])),
      do: reload_new_relic_key(now, state)

    # The same for the Linear key.
    if Enum.any?(paths, &(&1 in [[:linear, :api_key], [:linear, :api_key_ref]])),
      do: reload_linear_key(now, state)

    if state.listener, do: send(state.listener, {:settings, :reloaded})
  rescue
    e ->
      # Our own messages name the file and what is wrong with it. Any other
      # error may quote a line of the settings file, which can hold a
      # password, so only its kind is logged.
      why = if is_struct(e, ArgumentError), do: Exception.message(e), else: inspect(e.__struct__)
      Logger.warning("The settings could not be read, so the earlier ones stay. #{why}")

      if state.listener, do: send(state.listener, {:settings, :unreadable})
  end

  # Only where the board reads it: a board with the New Relic page on (that
  # one is only read at the start, so it is as the board started). In the
  # background, since 1Password may wait for a person to approve.
  defp reload_new_relic_key(settings, state) do
    if settings.role != :collector and settings.new_relic.enabled do
      load = Keyword.get(state.opts, :load_key, &Wallboard.Secrets.load_new_relic/1)
      Task.Supervisor.start_child(Wallboard.TaskSupervisor, fn -> load.(settings) end)
    end
  end

  # Only where the board reads it, and in the background, as above.
  defp reload_linear_key(settings, state) do
    if settings.role != :collector do
      load = Keyword.get(state.opts, :load_linear_key, &Wallboard.Secrets.load_linear/1)
      Task.Supervisor.start_child(Wallboard.TaskSupervisor, fn -> load.(settings) end)
    end
  end
end
