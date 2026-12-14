defmodule FusionAuth.LogRedactionReviewTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FusionAuth.{JWT, Login, LogRedaction, Users}

  @base_url "http://fusionauth.test"
  @api_key "api-key-6f1d2c9e8b7a4f3e"
  @tenant_id "4b8e1a2c-tenant"
  @refresh_token "Zq9Xw2Lr7Pm4Tn8Vb6Hc1Jd5Kf3Gs0Ya-refresh-token"
  @unloggable "[unloggable]"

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

  describe "the redactor never raises" do
    test "on a map with a non-string key" do
      assert is_binary(LogRedaction.inspect_redacted(%{{:a, 1} => "x"}))
    end

    test "on an improper list" do
      assert is_binary(LogRedaction.inspect_redacted([:a | :b]))
    end

    test "on a nested keyword query" do
      assert is_binary(LogRedaction.describe(%Tesla.Env{query: [user: [name: "x"]]}))
    end

    test "FusionAuth.result/1 still answers its error tuples on those shapes" do
      env = %Tesla.Env{
        method: :get,
        url: "http://fa/api/user",
        query: [user: [name: "x"]],
        status: 500
      }

      capture_log(fn ->
        assert {:error, %{}, %{{:a, 1} => "x"}} = FusionAuth.result({:error, %{{:a, 1} => "x"}})
        assert {:error, %{}, [:a | :b]} = FusionAuth.result({:error, [:a | :b]})
        assert {:error, nil, ^env} = FusionAuth.result({:ok, env})
      end)
    end

    test "on a term it cannot walk it logs a placeholder, never the raw term" do
      env = %Tesla.Env{
        method: :get,
        url: {:not, "a url", "raw-secret-value"},
        status: 500,
        body: ""
      }

      log = capture_log(fn -> assert {:error, "", ^env} = FusionAuth.result({:ok, env}) end)

      refute log =~ "raw-secret-value"
      assert log =~ @unloggable
    end

    test "over a broad sample of random terms" do
      :rand.seed(:exsss, {20_474, 1, 1})

      for _ <- 1..2_000 do
        term = random_term(4)
        assert is_binary(LogRedaction.inspect_redacted(term)), "raised on #{inspect(term)}"

        env = %Tesla.Env{
          method: random_term(1),
          url: Enum.random(["http://fa/api/user?loginId=a&b", "", nil, random_term(1)]),
          query: random_term(2),
          status: random_term(1),
          body: term
        }

        assert is_binary(LogRedaction.describe(env)), "raised on #{inspect(env)}"
      end
    end
  end

  describe "an unencoded & in a credential value" do
    for {url, secrets} <- [
          {"/api/user?loginId=Summer&Winter2026!", ["Summer", "Winter2026!"]},
          {"/api/user?email=tom&jerry@x.gov", ["tom", "jerry@x.gov"]}
        ] do
      test "does not leak the rest of the value from #{url}" do
        env = %Tesla.Env{method: :get, url: @base_url <> unquote(url), status: 404, body: ""}

        line = LogRedaction.describe(env)

        for secret <- unquote(secrets), do: refute(line =~ secret, line)
        assert line =~ "GET /api/user?"
        assert line =~ "status=404"
      end
    end

    test "keeps a known parameter that follows the filtered value" do
      env = %Tesla.Env{
        method: :get,
        url: "http://fa/api/x?loginId=Summer&Winter2026!&applicationId=app-1",
        status: 404,
        body: ""
      }

      line = LogRedaction.describe(env)

      refute line =~ "Winter2026!"
      assert line =~ "applicationId=app-1"
    end

    for {name, call, path, param} <- [
          {"get_user_by_login_id", &Users.get_user_by_login_id/2, "/api/user", "loginId"},
          {"get_user_by_email", &Users.get_user_by_email/2, "/api/user", "email"},
          {"get_user_by_username", &Users.get_user_by_username/2, "/api/user", "username"},
          {"resend_verification_email", &Users.resend_verification_email/2,
           "/api/user/verify-email", "email"}
        ] do
      test "Users.#{name} encodes the value into the URL", %{client: client} do
        test_pid = self()

        Tesla.Mock.mock(fn env ->
          send(test_pid, {:url, env.url})
          %{env | status: 200, body: %{}}
        end)

        unquote(call).(client, "Summer&Winter2026!+tom@x.gov")

        assert_received {:url, url}

        assert url ==
                 @base_url <>
                   unquote(path) <>
                   "?" <> unquote(param) <> "=Summer%26Winter2026%21%2Btom%40x.gov"
      end
    end
  end

  describe "binaries" do
    test "an undecoded JSON body is decoded and redacted" do
      env = %Tesla.Env{
        method: :post,
        url: "http://fa/api/jwt/refresh",
        status: 400,
        body: ~s({"refreshToken":"rt-SECRET","token":"jwt-SECRET","userId":"u-1"})
      }

      line = LogRedaction.describe(env)

      refute line =~ "SECRET"
      assert line =~ "u-1"
    end

    test "a JSON binary inside an error term is decoded and redacted" do
      line = LogRedaction.inspect_redacted({:closed, ~s({"refreshToken":"rt-SECRET"})})

      refute line =~ "SECRET"
      assert line =~ ":closed"
    end

    test "a binary that is not JSON is logged by its size only" do
      line = LogRedaction.inspect_redacted({:error, "refreshToken=rt-SECRET&x=1"})

      refute line =~ "SECRET"
      assert line =~ "[binary 26 bytes]"
    end

    test "the data of a JSON decode error is not logged" do
      log =
        capture_log(fn ->
          FusionAuth.result(
            {:error, %Jason.DecodeError{data: ~s(refreshToken=rt-SECRET), position: 0}}
          )
        end)

      refute log =~ "SECRET"
      assert log =~ "Jason.DecodeError"
    end
  end

  test "error messages that can echo a value are filtered, their codes are kept" do
    body = %{
      "fieldErrors" => %{
        "user.email" => [
          %{
            "code" => "[duplicate]user.email",
            "message" => "A User with email = jane.doe@agency.gov already exists."
          }
        ]
      },
      "generalErrors" => [
        %{"code" => "[LoginPreventedException]", "message" => "jane.doe@agency.gov is locked"}
      ]
    }

    line =
      LogRedaction.describe(%Tesla.Env{
        method: :post,
        url: "http://fa/api/user",
        status: 400,
        body: body
      })

    refute line =~ "jane.doe"
    assert line =~ "[duplicate]user.email"
    assert line =~ "[LoginPreventedException]"
  end

  test "keys ending in code and pending IdP link ids are filtered" do
    term = %{
      "oneTimeCode" => "otc-secret-1",
      "user_code" => "uc-secret-22",
      "device_code" => "dc-secret-333",
      "pendingIdPLinkId" => "pl-secret-4444",
      "applicationId" => "app-1"
    }

    line =
      LogRedaction.describe(%Tesla.Env{
        method: :post,
        url: "http://fa/api/x",
        status: 400,
        body: term
      })

    refute line =~ "secret"
    assert line =~ "app-1"
  end

  describe "refresh tokens stay out of request URLs" do
    test "Login.logout_user sends the refresh token in a JSON body", %{client: client} do
      test_pid = self()

      Tesla.Mock.mock(fn env ->
        send(test_pid, {:request, env})
        %{env | status: 200, body: ""}
      end)

      Login.logout_user(client, @refresh_token, true)

      assert_received {:request, %Tesla.Env{method: :post, url: url, body: body}}
      assert url == @base_url <> "/api/logout"
      assert Jason.decode!(body) == %{"refreshToken" => @refresh_token, "global" => true}
    end

    test "JWT.issue_jwt_by_application_id sends the refresh token as the refresh_token cookie", %{
      client: client
    } do
      test_pid = self()

      Tesla.Mock.mock(fn env ->
        send(test_pid, {:request, env})
        %{env | status: 200, body: %{}}
      end)

      JWT.issue_jwt_by_application_id(client, "access-jwt", "app-1", @refresh_token)

      assert_received {:request, %Tesla.Env{method: :get, url: url, headers: headers}}
      assert url == @base_url <> "/api/jwt/issue?applicationId=app-1"
      assert {"cookie", "refresh_token=" <> @refresh_token} in headers
    end

    test "JWT.issue_jwt_by_application_id sends no cookie without a refresh token", %{
      client: client
    } do
      test_pid = self()

      Tesla.Mock.mock(fn env ->
        send(test_pid, {:request, env})
        %{env | status: 200, body: %{}}
      end)

      JWT.issue_jwt_by_application_id(client, "access-jwt", "app-1", nil)

      assert_received {:request, %Tesla.Env{url: url, headers: headers}}
      assert url == @base_url <> "/api/jwt/issue?applicationId=app-1"
      refute List.keymember?(headers, "cookie", 0)
    end
  end

  defp random_term(0), do: random_leaf()

  defp random_term(depth) do
    case :rand.uniform(9) do
      1 ->
        Map.new(1..:rand.uniform(3), fn _ -> {random_term(depth - 1), random_term(depth - 1)} end)

      2 ->
        Enum.map(1..:rand.uniform(3), fn _ -> random_term(depth - 1) end)

      3 ->
        [random_term(depth - 1) | random_leaf()]

      4 ->
        List.to_tuple(Enum.map(1..:rand.uniform(3), fn _ -> random_term(depth - 1) end))

      5 ->
        [{Enum.random([:token, :user, "refreshToken", "x"]), random_term(depth - 1)}]

      6 ->
        %Tesla.Env{
          url: random_term(depth - 1),
          query: random_term(depth - 1),
          body: random_term(depth - 1)
        }

      7 ->
        %{"fieldErrors" => random_term(depth - 1), "generalErrors" => random_term(depth - 1)}

      _ ->
        random_leaf()
    end
  end

  defp random_leaf do
    Enum.random([
      nil,
      true,
      :atom,
      -1,
      3.14,
      "plain",
      ~s({"token":"t"}),
      ~s([1,{"a":"b"}]),
      <<0xFF, 0xFE, 0x00>>,
      <<1::3>>,
      self(),
      make_ref(),
      fn -> :ok end,
      %Tesla.Client{},
      URI.parse("http://x/y?token=1"),
      {:a, 1},
      [],
      %{}
    ])
  end
end
