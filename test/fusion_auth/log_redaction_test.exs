defmodule FusionAuth.LogRedactionTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FusionAuth.JWT

  doctest FusionAuth.LogRedaction

  @base_url "http://fusionauth.test"
  @api_key "api-key-6f1d2c9e8b7a4f3e"
  @tenant_id "4b8e1a2c-tenant"
  @refresh_token "Zq9Xw2Lr7Pm4Tn8Vb6Hc1Jd5Kf3Gs0Ya-refresh+token/value=="
  @access_token "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhY2Nlc3MifQ.c2lnbmF0dXJlLXNlY3JldA"
  @password "Pa55w0rd-correct-horse-battery"
  @cookie_value "cookie-borne-access-token-value"

  setup do
    previous_tesla = Application.get_env(:fusion_auth, :tesla)
    Application.put_env(:fusion_auth, :tesla, adapter: Tesla.Mock)
    previous_level = Logger.level()
    Logger.configure(level: :warning)

    on_exit(fn ->
      Logger.configure(level: previous_level)

      case previous_tesla do
        nil -> Application.delete_env(:fusion_auth, :tesla)
        value -> Application.put_env(:fusion_auth, :tesla, value)
      end
    end)

    %{client: FusionAuth.client(@base_url, @api_key, @tenant_id)}
  end

  describe "a failed revoke of a single refresh token" do
    for status <- [400, 500] do
      test "logs method, path and status but never the token on a #{status}", %{client: client} do
        status = unquote(status)

        Tesla.Mock.mock(fn %{method: :delete} = env ->
          %{env | status: status, body: %{"generalErrors" => [%{"code" => "[Failure]"}]}}
        end)

        log =
          capture_log(fn ->
            assert {:error, _, _} = JWT.revoke_refresh_token(client, @refresh_token)
          end)

        refute_leaks(log, [@refresh_token, URI.encode_www_form(@refresh_token), @api_key])
        assert log =~ "DELETE"
        assert log =~ "/api/jwt/refresh"
        assert log =~ "#{status}"
        assert log =~ "[Failure]"
      end
    end

    test "sends the token in a JSON body, not the URL", %{client: client} do
      test_pid = self()

      Tesla.Mock.mock(fn env ->
        send(test_pid, {:request, env})
        %Tesla.Env{status: 200, body: ""}
      end)

      assert {:ok, "", _env} = JWT.revoke_refresh_token(client, @refresh_token)

      assert_received {:request,
                       %Tesla.Env{
                         method: :delete,
                         url: url,
                         query: query,
                         body: body,
                         headers: headers
                       }}

      assert url == @base_url <> "/api/jwt/refresh"
      assert query == []
      assert Jason.decode!(body) == %{"token" => @refresh_token}
      assert {"content-type", "application/json"} in headers
    end
  end

  describe "FusionAuth.result/1 log lines" do
    test "redact credentials in the query, response body, headers and client" do
      env = %Tesla.Env{
        method: :get,
        url:
          @base_url <>
            "/api/jwt/issue?applicationId=app-1&refreshToken=#{URI.encode_www_form(@refresh_token)}&code=one-time-code-123",
        status: 401,
        headers: [
          {"set-cookie", "access_token=#{@cookie_value}; Path=/"},
          {"authorization", "Bearer " <> @access_token}
        ],
        body: %{
          "token" => @access_token,
          "refreshToken" => @refresh_token,
          "refresh_token" => @refresh_token,
          "access_token" => @access_token,
          "id_token" => @access_token,
          "password" => @password,
          "currentPassword" => @password,
          "client_secret" => "client-secret-value-0123",
          "user" => %{"twoFactorTrustId" => "trust-id-secret-9876"},
          "fieldErrors" => %{"user.email" => [%{"code" => "[blank]user.email"}]}
        },
        __client__: FusionAuth.client(@base_url, @api_key, @tenant_id)
      }

      log = capture_log(fn -> assert {:error, _, ^env} = FusionAuth.result({:ok, env}) end)

      refute_leaks(log, [
        @refresh_token,
        URI.encode_www_form(@refresh_token),
        @access_token,
        @password,
        @api_key,
        @cookie_value,
        "one-time-code-123",
        "client-secret-value-0123",
        "trust-id-secret-9876"
      ])

      assert log =~ "GET"
      assert log =~ "/api/jwt/issue"
      assert log =~ "applicationId=app-1"
      assert log =~ "401"
      assert log =~ "[blank]user.email"
    end

    test "redact credential path segments and keep the rest of the path" do
      env = %Tesla.Env{
        method: :post,
        url: @base_url <> "/api/two-factor/send/q7Rk2Wm9Zx4Lp8Vn?methodId=m1",
        status: 404,
        body: ""
      }

      log = capture_log(fn -> FusionAuth.result({:ok, env}) end)

      refute_leaks(log, ["q7Rk2Wm9Zx4Lp8Vn"])
      assert log =~ "POST /api/two-factor/send/[FILTERED]?methodId=m1 status=404"
    end

    test "redact a Tesla.Env carried in a transport error" do
      env = %Tesla.Env{
        method: :delete,
        url: @base_url <> "/api/jwt/refresh?token=#{URI.encode_www_form(@refresh_token)}",
        __client__: FusionAuth.client(@base_url, @api_key, @tenant_id)
      }

      log = capture_log(fn -> FusionAuth.result({:error, {:closed, env}}) end)

      assert log =~ "FusionAuth request resulted in an error."
      assert log =~ "/api/jwt/refresh"
      assert log =~ ":closed"
      refute_leaks(log, [@refresh_token, URI.encode_www_form(@refresh_token), @api_key])
    end
  end

  defp refute_leaks(log, secrets) do
    for secret <- secrets, slice <- slices(secret) do
      refute log =~ slice, "log contains #{inspect(slice)} from a credential:\n#{log}"
    end
  end

  defp slices(secret) when byte_size(secret) <= 8, do: [secret]

  defp slices(secret) do
    for offset <- 0..(byte_size(secret) - 8), do: binary_part(secret, offset, 8)
  end
end
