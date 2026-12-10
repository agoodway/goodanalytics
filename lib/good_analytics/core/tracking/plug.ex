defmodule GoodAnalytics.Core.Tracking.Plug do
  @moduledoc """
  Phoenix Plug for server-side tracking.

  On each trackable request:
  - Classifies the traffic source
  - Manages ga_id and anonymous cookies
  - Assigns tracking signals to conn for downstream use
  - Sets the `referrer-policy` response header (configurable)

  ## Usage

      plug GoodAnalytics.Core.Tracking.Plug

  ## Options

    * `:referrer_policy` - Value for the `referrer-policy` response header.
      Defaults to `"no-referrer-when-downgrade"`. Pass `false` or `nil` to
      disable setting the header (preserving any policy set by the host app),
      or pass a custom non-empty policy string.

  """

  @behaviour Plug

  alias GoodAnalytics.Connectors.Signals
  alias GoodAnalytics.Core.Tracking.{ReferralCookie, SourceClassifier}

  @ga_cookie "_ga_good"
  @anon_cookie "_ga_anon"
  @cookie_max_age 90 * 86_400
  @default_referrer_policy "no-referrer-when-downgrade"

  @impl true
  def init(opts) do
    validate_referrer_policy!(Keyword.get(opts, :referrer_policy, @default_referrer_policy))
    opts
  end

  @impl true
  def call(conn, opts) do
    if trackable_request?(conn) do
      referrer_policy = Keyword.get(opts, :referrer_policy, @default_referrer_policy)

      conn
      |> Plug.Conn.fetch_cookies()
      |> Plug.Conn.fetch_query_params()
      |> classify_source()
      |> manage_cookies()
      |> manage_referral_cookie()
      |> set_referrer_policy(referrer_policy)
      |> assign_signals()
    else
      conn
    end
  end

  defp trackable_request?(conn) do
    conn.method == "GET" and
      not static_asset?(conn.request_path)
  end

  @static_prefixes ~w(/assets /images /fonts)
  @static_extensions ~w(.js .css .ico .png .jpg .svg .woff2)

  defp static_asset?(path) do
    Enum.any?(@static_prefixes, &String.starts_with?(path, &1)) or
      Enum.any?(@static_extensions, &String.ends_with?(path, &1))
  end

  defp classify_source(conn) do
    source = SourceClassifier.classify(conn, page_host: conn.host)
    Plug.Conn.assign(conn, :ga_source, source)
  end

  defp manage_cookies(conn) do
    ga_id = conn.cookies[@ga_cookie] || validate_uuid(conn.query_params["ga_id"])
    anon_id = conn.cookies[@anon_cookie] || generate_anon_id()

    conn
    # NOTE: http_only: false is intentional — the JS client needs to read this cookie
    # for identity reconciliation. XSS mitigation on the host app is critical.
    |> set_cookie(@ga_cookie, ga_id, http_only: false)
    |> set_cookie(@anon_cookie, anon_id, http_only: true)
    |> Plug.Conn.assign(:ga_id, ga_id)
    |> Plug.Conn.assign(:ga_anon_id, anon_id)
  end

  defp set_cookie(conn, _name, nil, _opts), do: conn

  defp set_cookie(conn, name, value, opts) do
    Plug.Conn.put_resp_cookie(conn, name, value,
      max_age: @cookie_max_age,
      http_only: Keyword.get(opts, :http_only, true),
      same_site: "Lax",
      secure: true,
      path: "/"
    )
  end

  defp manage_referral_cookie(conn) do
    case ReferralCookie.read_from_conn(conn) do
      {:ok, context} ->
        # Refresh the cookie (re-sign with fresh expiry) and assign context
        conn
        |> ReferralCookie.set_on_conn(context)
        |> Plug.Conn.assign(:ga_referral_context, context)

      {:error, _} ->
        conn
    end
  end

  defp set_referrer_policy(conn, policy) when policy in [false, nil], do: conn

  defp set_referrer_policy(conn, policy) when is_binary(policy) do
    Plug.Conn.put_resp_header(conn, "referrer-policy", policy)
  end

  defp validate_referrer_policy!(policy) when policy in [false, nil], do: :ok
  defp validate_referrer_policy!(policy) when is_binary(policy) and policy != "", do: :ok

  defp validate_referrer_policy!(other) do
    raise ArgumentError,
          "invalid :referrer_policy option for #{inspect(__MODULE__)}: " <>
            "expected a non-empty string, false, or nil, got: #{inspect(other)}"
  end

  defp assign_signals(conn) do
    connector_signals = Signals.extract_from_conn(conn)

    signals = %{
      ga_id: conn.assigns[:ga_id],
      anonymous_id: conn.assigns[:ga_anon_id],
      fingerprint: conn.query_params["fp"],
      source: conn.assigns[:ga_source],
      ip_address: conn.remote_ip |> :inet.ntoa() |> to_string(),
      user_agent: Plug.Conn.get_req_header(conn, "user-agent") |> List.first(),
      connector_signals: connector_signals
    }

    Plug.Conn.assign(conn, :ga_signals, signals)
  end

  defp generate_anon_id do
    :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
  end

  defp validate_uuid(nil), do: nil

  defp validate_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end
end
