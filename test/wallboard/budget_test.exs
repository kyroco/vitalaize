defmodule Wallboard.BudgetTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Wallboard.{Settings, Store}
  alias Wallboard.Sources.Budget
  alias WallboardWeb.BoardLive

  # Stands in for the :budget poller: answers the board's snapshot with
  # the facts it was given.
  defmodule FakePoller do
    use GenServer

    def start_link(facts), do: GenServer.start_link(__MODULE__, facts, name: :budget)

    @impl true
    def init(facts), do: {:ok, facts}

    @impl true
    def handle_call(:snapshot, _from, facts),
      do: {:reply, %{facts: facts, meta: %{fetched_at: nil, error: nil, interval: 60_000}}, facts}
  end

  setup do
    start_supervised!({Store, path: ":memory:"})
    :ok
  end

  defp settings(budget, alerts \\ %{}),
    do: Settings.merge(Settings.defaults(), %{budget: budget, alerts: alerts})

  # Noon on a local day, as a DateTime: the board counts days in local time.
  defp noon(%Date{} = day) do
    {:ok, naive} = NaiveDateTime.new(day, ~T[12:00:00])
    [utc | _] = :calendar.local_time_to_universal_time_dst(NaiveDateTime.to_erl(naive))
    utc |> NaiveDateTime.from_erl!() |> DateTime.from_naive!("Etc/UTC")
  end

  defp today, do: Wallboard.Archive.Trends.local_day(System.os_time(:second))

  defp put(id, tool, %DateTime{} = at, cost, tokens) do
    unix = DateTime.to_unix(at)

    :ok =
      Store.put_session(
        %{machine: "m", session_id: id, tool: tool, ended_at: unix},
        [
          %{
            machine: "m",
            session_id: id,
            request_id: id,
            at: unix,
            cost: cost,
            input_tokens: tokens,
            cache_read_tokens: 0,
            cache_write_tokens: 0,
            output_tokens: 0
          }
        ]
      )
  end

  # Records each alert instead of sending it, and answers that every channel
  # took it.
  defp recorder do
    test = self()

    fn text, what, channels, _settings ->
      send(test, {:sent, text, what, channels})
      channels
    end
  end

  # Records each alert and answers that no channel took it.
  defp failing do
    test = self()

    fn text, what, channels, _settings ->
      send(test, {:sent, text, what, channels})
      []
    end
  end

  test "Claude spend today over its limit is shown, and under it is not" do
    put("a", "claude", noon(today()), 162.4, 1000)

    assert [item] = Budget.over(settings(%{claude_dollars: 150}), noon(today()))
    assert item.key == :claude_dollars
    assert item.per == "day"
    assert item.total == 162.4
    assert Budget.describe(item) == "Claude spend today $162.40 of $150"

    assert Budget.alert_text(item) ==
             "VitalAIze: Claude spend today passed your $150 limit ($162.40 so far)."

    assert Budget.over(settings(%{claude_dollars: 200}), noon(today())) == []
  end

  test "a day ends at midnight in the timezone setting, not in the machine's own zone" do
    # 5:30 PM and 9 PM Eastern on January 15, which in Paris are 11:30 PM
    # that day and 3 AM the next.
    spent = ~U[2027-01-15 22:30:00Z]
    now = ~U[2027-01-16 02:00:00Z]
    put("a", "claude", spent, 162.4, 1)

    in_zone = fn zone ->
      Settings.merge(Settings.defaults(), %{budget: %{claude_dollars: 150}, timezone: zone})
    end

    assert [%{since: ~D[2027-01-15]}] = Budget.over(in_zone.("America/New_York"), now)
    assert Budget.over(in_zone.("Europe/Paris"), now) == []
  end

  test "what was spent shows to the cent, never as the limit it passed" do
    spent = fn total, limit ->
      Budget.describe(%{
        key: :claude_dollars,
        label: "Claude spend",
        per: "day",
        limit: limit,
        total: total
      })
    end

    assert spent.(1.4, 1) == "Claude spend today $1.40 of $1"
    # 1.1 * 100 is 110.00000000000001 in floating point; it must not read $1.11.
    assert spent.(1.1, 1) == "Claude spend today $1.10 of $1"
    # Rounded up, so a total a fraction of a cent past the limit still reads as past it.
    assert spent.(150.004, 150) == "Claude spend today $150.01 of $150"
    assert spent.(1_000.4, 1_000) == "Claude spend today $1,000.40 of $1,000"
    assert spent.(12.0, 10) == "Claude spend today $12.00 of $10"
  end

  test "a week counts from Monday, and a day only today" do
    monday = Date.beginning_of_week(today(), :monday)
    put("old", "claude", noon(Date.add(monday, -1)), 100.0, 1)
    put("mon", "claude", noon(monday), 5.0, 1)

    week = settings(%{claude_dollars: 4, claude_dollars_per: "week"})
    assert [%{total: 5.0, per: "week", since: ^monday}] = Budget.over(week, noon(today()))

    assert Budget.describe(hd(Budget.over(week, noon(today())))) ==
             "Claude spend this week $5.00 of $4"

    # The day before Monday is in last week, and in no day of this one.
    assert Budget.over(settings(%{claude_dollars: 6, claude_dollars_per: "week"}), noon(today())) ==
             []
  end

  test "Claude and Codex tokens are counted apart" do
    put("c", "claude", noon(today()), 1.0, 3_000)
    put("x", "codex", noon(today()), 0.0, 51_200_000)

    s = settings(%{claude_tokens: 5_000, codex_tokens: 50_000_000})
    assert [codex] = Budget.over(s, noon(today()))
    assert codex.key == :codex_tokens
    assert Budget.describe(codex) == "Codex tokens today 51,200,000 of 50,000,000"

    assert [_, _] =
             Budget.over(settings(%{claude_tokens: 2_000, codex_tokens: 1}), noon(today()))
  end

  test "each limit alerts once in its period and at its amount" do
    put("a", "claude", noon(today()), 162.0, 1)
    s = settings(%{claude_dollars: 150}, %{ntfy_topic: "t"})

    assert [_] = Budget.check(s, noon(today()), recorder())

    assert_received {:sent, "VitalAIze: Claude spend today passed" <> _, "budget, Claude spend",
                     [:ntfy]}

    # Polled again, or after a restart: the database remembers.
    assert [_] = Budget.check(s, noon(today()), recorder())
    refute_received {:sent, _, _, _}

    # Raised and still passed is new news; raised past the total is quiet.
    assert [_] =
             Budget.check(
               settings(%{claude_dollars: 160}, %{ntfy_topic: "t"}),
               noon(today()),
               recorder()
             )

    assert_received {:sent, _, _, _}

    assert [] =
             Budget.check(
               settings(%{claude_dollars: 170}, %{ntfy_topic: "t"}),
               noon(today()),
               recorder()
             )

    refute_received {:sent, _, _, _}

    # The same amount over a week is its own limit.
    week = settings(%{claude_dollars: 150, claude_dollars_per: "week"}, %{ntfy_topic: "t"})
    assert [_] = Budget.check(week, noon(today()), recorder())
    assert_received {:sent, "VitalAIze: Claude spend this week" <> _, _, _}

    # The next day starts fresh.
    tomorrow = Date.add(today(), 1)
    put("b", "claude", noon(tomorrow), 151.0, 1)
    assert [_] = Budget.check(s, noon(tomorrow), recorder())
    assert_received {:sent, _, _, _}
  end

  test "an alert no channel took is sent again at the next check, until one does" do
    put("a", "claude", noon(today()), 162.0, 1)
    s = settings(%{claude_dollars: 150}, %{ntfy_topic: "t"})

    # Every channel failed: not marked, so the next check tries again.
    assert [_] = Budget.check(s, noon(today()), failing())
    assert_received {:sent, _, _, [:ntfy]}
    assert [_] = Budget.check(s, noon(today()), failing())
    assert_received {:sent, _, _, [:ntfy]}

    # A channel works again: it goes, and then it is quiet.
    assert [_] = Budget.check(s, noon(today()), recorder())
    assert_received {:sent, "VitalAIze: Claude spend today passed" <> _, _, [:ntfy]}
    assert [_] = Budget.check(s, noon(today()), recorder())
    refute_received {:sent, _, _, _}
  end

  test "a limit passed with no channel set up alerts once a channel is set up" do
    put("a", "claude", noon(today()), 162.0, 1)

    # No channel: nothing can take it, so nothing is marked.
    assert [_] = Budget.check(settings(%{claude_dollars: 150}), noon(today()), recorder())
    assert_received {:sent, _, _, []}

    s = settings(%{claude_dollars: 150}, %{ntfy_topic: "t"})
    assert [_] = Budget.check(s, noon(today()), recorder())
    assert_received {:sent, _, _, [:ntfy]}
  end

  test "the real send counts a refused channel as not taken" do
    put("a", "claude", noon(today()), 162.0, 1)
    # Nothing listens on port 1, so the ntfy post fails at once.
    s = settings(%{claude_dollars: 150}, %{ntfy_topic: "t", ntfy_server: "http://127.0.0.1:1"})

    assert [_] = Budget.check(s, noon(today()), &Wallboard.Alerts.send_text_and_wait/4)
    assert [_] = Budget.check(s, noon(today()), recorder())
    assert_received {:sent, _, _, [:ntfy]}
  end

  test "budget alerts go only on the channels switched on for them" do
    alerts = %{slack_webhook: "https://hooks.slack.com/x", ntfy_topic: "t"}

    assert Budget.channels(settings(%{}, alerts)) == [:slack, :ntfy]
    assert Budget.channels(settings(%{by_slack: false}, alerts)) == [:ntfy]
    # Needs you alerts still use every channel that is set up.
    assert Wallboard.Alerts.channels(settings(%{by_slack: false}, alerts)) == [:slack, :ntfy]
    # A channel switched on but not set up sends nothing.
    assert Budget.channels(settings(%{by_pushover: true}, alerts)) == [:slack, :ntfy]
  end

  describe "on the board" do
    test "the poller hands the board the passed limits" do
      put("a", "claude", noon(today()), 162.0, 1)

      assert {:ok, facts, :memory} =
               Budget.poll(settings(%{claude_dollars: 150}), nil, :memory, noon(today()))

      assert [%{key: :claude_dollars}] = BoardLive.budget_over(facts)
    end

    test "the board takes up what the poller sends, and shows nothing before its first check" do
      assert BoardLive.budget_over(nil) == []

      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}
      facts = %{over: [%{key: :claude_dollars}]}

      assert {:noreply, socket} = BoardLive.handle_info({:source, :budget, facts, %{}}, socket)
      assert BoardLive.budget_over(socket.assigns.budget) == facts.over
    end

    test "a board opened while a limit is passed shows the strip at once" do
      item = %{key: :claude_dollars, label: "Claude spend", per: "day", limit: 150, total: 162.0}
      start_supervised!({FakePoller, %{over: [item]}})

      assert {:ok, socket} =
               BoardLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}})

      html =
        socket.assigns
        |> BoardLive.render()
        |> Phoenix.HTML.Safe.to_iodata()
        |> IO.iodata_to_binary()

      assert html =~ "Over budget"
      assert html =~ "Claude spend today $162.00 of $150"
    end

    test "a board opened with a limit set and the archive off says why none is checked" do
      start_supervised!({FakePoller, %{over: [], needs_archive: true}})

      assert {:ok, socket} =
               BoardLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}})

      html =
        socket.assigns
        |> BoardLive.render()
        |> Phoenix.HTML.Safe.to_iodata()
        |> IO.iodata_to_binary()

      assert html =~ "Budget limits are set, but the archive is off, so none is checked."
      refute html =~ "Over budget"
    end

    test "the strip names each passed limit, and is not there with none" do
      put("a", "claude", noon(today()), 162.0, 1)
      put("x", "codex", noon(today()), 0.0, 60_000)
      s = settings(%{claude_dollars: 150, codex_tokens: 50_000, codex_tokens_per: "week"})

      html = render_component(&BoardLive.budget_banner/1, over: Budget.over(s, noon(today())))
      assert html =~ "Over budget"
      assert html =~ "Claude spend today $162.00 of $150"
      assert html =~ "Codex tokens this week 60,000 of 50,000"

      refute render_component(&BoardLive.budget_banner/1, over: []) =~ "Over budget"
    end
  end

  test "with no limits, or the archive off, nothing shows and nothing is sent" do
    put("a", "claude", noon(today()), 1_000.0, 1_000_000_000)

    assert Budget.check(settings(%{}, %{ntfy_topic: "t"}), noon(today()), recorder()) == []

    off = Settings.merge(settings(%{claude_dollars: 1}), %{archive: %{enabled: false}})
    assert Budget.check(off, noon(today()), recorder()) == []
    refute_received {:sent, _, _, _}
  end

  test "a limit set with the archive off is named on the board" do
    off = fn budget -> Settings.merge(settings(budget), %{archive: %{enabled: false}}) end

    assert {:ok, facts, nil} = Budget.poll(off.(%{codex_tokens: 5}), nil, nil, noon(today()))
    assert facts == %{over: [], needs_archive: true}
    assert BoardLive.budget_needs_archive?(facts)

    # No limit, or the archive on: nothing to say.
    refute Budget.needs_archive?(off.(%{}))
    refute Budget.needs_archive?(settings(%{codex_tokens: 5}))
    refute BoardLive.budget_needs_archive?(nil)

    html = render_component(&BoardLive.budget_banner/1, over: [], needs_archive: true)
    assert html =~ "Budget limits are set, but the archive is off, so none is checked."
    refute html =~ "Over budget"

    refute render_component(&BoardLive.budget_banner/1, over: []) =~ "archive is off"
  end

  describe "the settings page" do
    defp page(values) do
      base = Settings.defaults()

      fields =
        for {_, fs} <- Settings.editable(), {path, _, _, _, _} <- fs, into: %{} do
          value = Settings.current(base, path, nil)

          raw =
            cond do
              is_list(value) -> Enum.join(value, "\n")
              is_nil(value) -> ""
              true -> to_string(value)
            end

          {Enum.join(path, "."), raw}
        end

      Settings.check(Map.merge(fields, values), base)
    end

    test "a limit takes a whole number written as people write amounts" do
      assert {:ok, over} =
               page(%{
                 "budget.claude_dollars" => "$1,500",
                 "budget.codex_tokens" => "50 000 000",
                 "budget.codex_tokens_per" => "week",
                 "budget.by_slack" => "false"
               })

      assert over.budget == %{
               claude_dollars: 1500,
               codex_tokens: 50_000_000,
               codex_tokens_per: "week",
               by_slack: false
             }
    end

    test "empty means no limit, and the defaults change nothing" do
      assert {:ok, over} = page(%{})
      refute Map.has_key?(over, :budget)
    end

    test "refuses a limit that is not a whole number above zero, and a period other than day or week" do
      assert {:error, errors} =
               page(%{
                 "budget.claude_dollars" => "12.50",
                 "budget.claude_tokens" => "0",
                 "budget.codex_tokens" => "lots",
                 "budget.claude_tokens_per" => "month"
               })

      assert Map.keys(errors) |> Enum.sort() ==
               ~w(budget.claude_dollars budget.claude_tokens budget.claude_tokens_per budget.codex_tokens)
    end
  end
end
