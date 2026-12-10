defmodule GoodAnalytics.Core.Tracking.PlugTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias GoodAnalytics.Core.Tracking.Plug, as: TrackingPlug

  describe "call/2" do
    test "skips non-trackable requests (static assets)" do
      conn = conn(:get, "/assets/app.js")
      result = TrackingPlug.call(conn, TrackingPlug.init([]))
      refute Map.has_key?(result.assigns, :ga_signals)
    end

    test "skips non-GET requests" do
      conn = conn(:post, "/api/data")
      result = TrackingPlug.call(conn, TrackingPlug.init([]))
      refute Map.has_key?(result.assigns, :ga_signals)
    end

    test "sets referrer-policy header on trackable requests" do
      conn =
        conn(:get, "/pricing")
        |> Plug.Conn.fetch_cookies()
        |> Plug.Conn.fetch_query_params()

      result = TrackingPlug.call(conn, TrackingPlug.init([]))

      assert Plug.Conn.get_resp_header(result, "referrer-policy") == [
               "no-referrer-when-downgrade"
             ]
    end

    test "skips referrer-policy header when referrer_policy: false" do
      conn =
        conn(:get, "/pricing")
        |> Plug.Conn.fetch_cookies()
        |> Plug.Conn.fetch_query_params()

      result = TrackingPlug.call(conn, TrackingPlug.init(referrer_policy: false))

      assert Plug.Conn.get_resp_header(result, "referrer-policy") == []
      assert Map.has_key?(result.assigns, :ga_signals)
      assert Map.has_key?(result.assigns, :ga_source)
      assert is_binary(result.assigns[:ga_anon_id])
    end

    test "preserves host referrer-policy header when referrer_policy: false" do
      conn =
        conn(:get, "/pricing")
        |> Plug.Conn.put_resp_header("referrer-policy", "same-origin")
        |> Plug.Conn.fetch_cookies()
        |> Plug.Conn.fetch_query_params()

      result = TrackingPlug.call(conn, TrackingPlug.init(referrer_policy: false))

      assert Plug.Conn.get_resp_header(result, "referrer-policy") == ["same-origin"]
    end

    test "skips referrer-policy header when referrer_policy: nil" do
      conn =
        conn(:get, "/pricing")
        |> Plug.Conn.put_resp_header("referrer-policy", "strict-origin")
        |> Plug.Conn.fetch_cookies()
        |> Plug.Conn.fetch_query_params()

      result = TrackingPlug.call(conn, TrackingPlug.init(referrer_policy: nil))

      assert Plug.Conn.get_resp_header(result, "referrer-policy") == ["strict-origin"]
    end

    test "sets custom referrer-policy header when a policy string is provided" do
      conn =
        conn(:get, "/pricing")
        |> Plug.Conn.fetch_cookies()
        |> Plug.Conn.fetch_query_params()

      result =
        TrackingPlug.call(
          conn,
          TrackingPlug.init(referrer_policy: "strict-origin-when-cross-origin")
        )

      assert Plug.Conn.get_resp_header(result, "referrer-policy") == [
               "strict-origin-when-cross-origin"
             ]
    end

    test "assigns ga_signals on trackable requests" do
      conn =
        conn(:get, "/pricing")
        |> Plug.Conn.fetch_cookies()
        |> Plug.Conn.fetch_query_params()

      result = TrackingPlug.call(conn, TrackingPlug.init([]))
      assert Map.has_key?(result.assigns, :ga_signals)
      assert Map.has_key?(result.assigns, :ga_source)
    end

    test "a referer on the request host (www vs apex) is internal navigation" do
      conn =
        conn(:get, "/pricing")
        |> Map.put(:host, "www.site.test")
        |> Plug.Conn.put_req_header("referer", "https://site.test/")
        |> Plug.Conn.fetch_cookies()
        |> Plug.Conn.fetch_query_params()

      result = TrackingPlug.call(conn, TrackingPlug.init([]))
      assert result.assigns.ga_source == nil
    end

    test "generates anonymous ID when no cookie present" do
      conn =
        conn(:get, "/pricing")
        |> Plug.Conn.fetch_cookies()
        |> Plug.Conn.fetch_query_params()

      result = TrackingPlug.call(conn, TrackingPlug.init([]))
      assert is_binary(result.assigns[:ga_anon_id])
    end

    test "reads ga_id from query params" do
      valid_uuid = Uniq.UUID.uuid7()

      conn =
        conn(:get, "/pricing?ga_id=#{valid_uuid}")
        |> Plug.Conn.fetch_cookies()
        |> Plug.Conn.fetch_query_params()

      result = TrackingPlug.call(conn, TrackingPlug.init([]))
      assert result.assigns[:ga_id] == valid_uuid
    end

    test "rejects invalid ga_id from query params" do
      conn =
        conn(:get, "/pricing?ga_id=not-a-uuid")
        |> Plug.Conn.fetch_cookies()
        |> Plug.Conn.fetch_query_params()

      result = TrackingPlug.call(conn, TrackingPlug.init([]))
      assert is_nil(result.assigns[:ga_id])
    end
  end

  describe "init/1" do
    test "passes through opts" do
      assert TrackingPlug.init(foo: :bar) == [foo: :bar]
    end

    test "accepts false, nil, and non-empty strings for :referrer_policy" do
      assert TrackingPlug.init(referrer_policy: false) == [referrer_policy: false]
      assert TrackingPlug.init(referrer_policy: nil) == [referrer_policy: nil]
      assert TrackingPlug.init(referrer_policy: "same-origin") == [referrer_policy: "same-origin"]
    end

    test "raises on invalid :referrer_policy values" do
      for invalid <- ["", true, :strict, 123] do
        assert_raise ArgumentError, ~r/invalid :referrer_policy/, fn ->
          TrackingPlug.init(referrer_policy: invalid)
        end
      end
    end
  end
end
