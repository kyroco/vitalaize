defmodule Wallboard.AlertsTest do
  use ExUnit.Case, async: true

  alias Wallboard.{Alerts, Settings}

  # Answers every request with the given status and sends what it got to the
  # test, so a real web request can be checked without the internet.
  defmodule Catcher do
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, %{test: test, status: status}) do
      {:ok, body, conn} = read_body(conn)
      send(test, {:got, conn.method, conn.request_path, conn.req_headers, body})
      send_resp(conn, status, "ok")
    end
  end

  defp catcher(status) do
    {:ok, pid} =
      Bandit.start_link(
        plug: {Catcher, %{test: self(), status: status}},
        ip: :loopback,
        port: 0,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end

  @mac {:unix, :darwin}
  @linux {:unix, :linux}

  defp alerts(over), do: Settings.merge(Settings.defaults(), %{alerts: over})

  describe "which channels are on" do
    test "none by default" do
      assert Alerts.channels(Settings.defaults()) == []
    end

    test "each channel that is set, in a fixed order" do
      settings =
        alerts(%{
          phone: "+15550100",
          slack_webhook: "https://hooks.slack.com/services/T/B/X",
          ntfy_topic: "vitalaize-abc123",
          pushover_user: "u123",
          pushover_token: "a123"
        })

      assert Alerts.channels(settings, @mac) == [:messages, :slack, :ntfy, :pushover]
    end

    test "Messages is on only on a Mac, so on Linux nothing runs osascript" do
      phone = alerts(%{phone: "+15550100"})

      assert Alerts.channels(phone, @mac) == [:messages]
      assert Alerts.channels(phone, @linux) == []
    end

    test "Pushover needs both its user key and its app token" do
      assert Alerts.channels(alerts(%{pushover_user: "u123"})) == []
      assert Alerts.channels(alerts(%{pushover_token: "a123"})) == []
    end

    test "a blank value counts as not set" do
      assert Alerts.channels(alerts(%{slack_webhook: "  ", ntfy_topic: ""})) == []
    end
  end

  describe "what the board says at start" do
    test "on Linux a phone number gets a plain word that Messages needs a Mac" do
      phone = alerts(%{phone: "+15550100"})

      assert Alerts.start_lines(phone, @linux) == [
               "Messages alerts need a Mac, so the phone number in settings sends nothing here.",
               "Alerts are off (no phone, Slack, ntfy or Pushover in settings)."
             ]

      lines = Alerts.start_lines(alerts(%{phone: "+15550100", ntfy_topic: "t"}), @linux)
      assert "Alerts go by ntfy." in lines
      refute Enum.any?(lines, &(&1 =~ "Messages."))
    end

    test "on a Mac a phone number means alerts go by Messages" do
      assert Alerts.start_lines(alerts(%{phone: "+15550100"}), @mac) == [
               "Alerts go by Messages."
             ]
    end
  end

  describe "the requests" do
    test "Slack gets JSON text, with < > & escaped so a name cannot ping a channel" do
      settings = alerts(%{slack_webhook: "https://hooks.slack.com/services/T/B/X"})
      {url, _, type, body} = Alerts.request(:slack, "a <!channel> & b", settings)

      assert url == "https://hooks.slack.com/services/T/B/X"
      assert type == "application/json"
      assert Jason.decode!(body) == %{"text" => "a &lt;!channel&gt; &amp; b"}
    end

    test "ntfy posts plain text to the topic on ntfy.sh unless a server is set" do
      {url, headers, _, body} =
        Alerts.request(:ntfy, "shop needs you", alerts(%{ntfy_topic: "my-topic_1"}))

      assert url == "https://ntfy.sh/my-topic_1"
      assert {"Title", "VitalAIze"} in headers
      assert body == "shop needs you"

      {url, _, _, _} =
        Alerts.request(
          :ntfy,
          "x",
          alerts(%{ntfy_topic: "t", ntfy_server: "https://ntfy.example.com/"})
        )

      assert url == "https://ntfy.example.com/t"
    end

    test "Pushover gets a form with the token, user, title and message" do
      settings = alerts(%{pushover_user: "u123", pushover_token: "a123"})
      {url, _, type, body} = Alerts.request(:pushover, "shop & co needs you", settings)

      assert url == "https://api.pushover.net/1/messages.json"
      assert type == "application/x-www-form-urlencoded"

      assert URI.decode_query(body) == %{
               "token" => "a123",
               "user" => "u123",
               "title" => "VitalAIze",
               "message" => "shop & co needs you"
             }
    end
  end

  describe "sending" do
    test "Slack and ntfy really post, and a 2xx answer is success" do
      server = catcher(200)

      settings =
        alerts(%{
          slack_webhook: server <> "/services/T/B/X",
          ntfy_topic: "t1",
          ntfy_server: server
        })

      assert Alerts.deliver(:slack, "hello", settings) == :ok
      assert_receive {:got, "POST", "/services/T/B/X", headers, body}
      assert {"content-type", "application/json"} in headers
      assert Jason.decode!(body) == %{"text" => "hello"}

      assert Alerts.deliver(:ntfy, "héllo", settings) == :ok
      assert_receive {:got, "POST", "/t1", headers, "héllo"}
      assert {"title", "VitalAIze"} in headers
    end

    test "an error answer is a failure that names the status" do
      server = catcher(403)
      settings = alerts(%{ntfy_topic: "t1", ntfy_server: server})

      assert Alerts.deliver(:ntfy, "x", settings) == {:error, "the server answered 403"}
    end

    test "sending and waiting answers which channels took the text" do
      took = catcher(200)
      refused = catcher(500)

      settings =
        alerts(%{
          slack_webhook: refused <> "/services/T/B/X",
          ntfy_topic: "t1",
          ntfy_server: took
        })

      assert Alerts.send_text_and_wait("x", "test", [:slack, :ntfy], settings) == [:ntfy]
      assert_received {:got, "POST", "/services/T/B/X", _, _}
      assert_received {:got, "POST", "/t1", _, "x"}

      assert Alerts.send_text_and_wait("x", "test", [:slack], settings) == []
      assert Alerts.send_text_and_wait("x", "test", [], settings) == []
    end

    test "a server that cannot be reached fails without the address in the reason" do
      settings = alerts(%{slack_webhook: "http://127.0.0.1:1/services/HIDDENPATH"})

      assert {:error, reason} = Alerts.deliver(:slack, "x", settings)
      assert reason =~ "could not reach the server"
      refute reason =~ "HIDDENPATH"
    end
  end

  describe "the settings page" do
    defp page(values) do
      base = Settings.defaults()

      fields =
        for {_, fs} <- Settings.editable(), {path, _, _, _, _} <- fs, into: %{} do
          value = get_in(base, path)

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

    test "saves good alert settings" do
      assert {:ok, over} =
               page(%{
                 "alerts.slack_webhook" => "https://hooks.slack.com/services/T/B/X",
                 "alerts.ntfy_topic" => "vitalaize-abc",
                 "alerts.pushover_user" => "u123",
                 "alerts.pushover_token" => "a123"
               })

      assert over.alerts.slack_webhook == "https://hooks.slack.com/services/T/B/X"
      assert over.alerts.ntfy_topic == "vitalaize-abc"
    end

    test "refuses a Slack address that is not https, and a topic with a slash" do
      assert {:error, errors} =
               page(%{
                 "alerts.slack_webhook" => "http://hooks.slack.com/x",
                 "alerts.ntfy_topic" => "a/b"
               })

      assert Map.has_key?(errors, "alerts.slack_webhook")
      assert Map.has_key?(errors, "alerts.ntfy_topic")
    end

    test "accepts an ntfy server under a path, such as a self-hosted one" do
      assert {:ok, over} = page(%{"alerts.ntfy_server" => "https://example.com/ntfy"})
      assert over.alerts.ntfy_server == "https://example.com/ntfy"
    end

    test "a set secret reaches the page as dots, and dots sent back keep it" do
      hook = "https://hooks.slack.com/services/T/B/X"
      settings = alerts(%{slack_webhook: hook, ntfy_topic: nil})
      shown = WallboardWeb.SettingsLive.values(settings)

      assert shown["alerts.slack_webhook"] == "••••••••"
      refute Enum.any?(Map.values(shown), &(&1 =~ "hooks.slack.com"))
      assert shown["alerts.ntfy_topic"] == ""

      back = WallboardWeb.SettingsLive.unmask(shown, settings, settings)
      assert back["alerts.slack_webhook"] == hook

      typed = Map.put(shown, "alerts.slack_webhook", "https://hooks.slack.com/new")

      assert WallboardWeb.SettingsLive.unmask(typed, settings, settings)["alerts.slack_webhook"] ==
               "https://hooks.slack.com/new"
    end

    test "dots typed into an empty secret field are kept as typed" do
      shown = %{"token" => "••••••••"}

      assert WallboardWeb.SettingsLive.unmask(shown, Settings.defaults(), Settings.defaults())[
               "token"
             ] == "••••••••"
    end

    test "dots from a page drawn before the secret was cleared elsewhere follow the newest value" do
      shown = Settings.merge(Settings.defaults(), %{alerts: %{pushover_token: "hunter2"}})
      values = WallboardWeb.SettingsLive.values(shown)
      assert values["alerts.pushover_token"] == "••••••••"

      back = WallboardWeb.SettingsLive.unmask(values, shown, Settings.defaults())
      assert back["alerts.pushover_token"] == ""
    end

    test "refuses an ntfy server with a query or a fragment" do
      for bad <- ["https://ex.com/ntfy?x=1", "https://ex.com/a#b", "https://ex.com?x"] do
        assert {:error, %{"alerts.ntfy_server" => _}} = page(%{"alerts.ntfy_server" => bad})
      end
    end

    test "empty fields leave the channels off" do
      assert {:ok, over} = page(%{})
      refute Map.has_key?(over, :alerts)
    end
  end
end
