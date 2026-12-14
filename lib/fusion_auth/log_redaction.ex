defmodule FusionAuth.LogRedaction do
  @moduledoc """
  Reduces FusionAuth requests and responses to what is safe to write to a log.

  A `Tesla.Env` carries the API key or bearer token in its `__client__`, the
  request URL with its query string, response headers such as `Set-Cookie`,
  and the response body. `describe/1` keeps the method, the path, the query
  parameter names, the status and the response body, and replaces every
  credential with `#{inspect("[FILTERED]")}`. `redact/1` applies the same
  rules to any term, such as the reason of a transport error.

  A binary is decoded as JSON and redacted; one that is not JSON is logged by
  its size only. The `message` of a FusionAuth error is filtered, since it can
  quote the value it refuses; its `code` is kept.

  Neither `describe/1` nor `inspect_redacted/1` raises: a term they cannot
  walk is logged as `#{inspect("[unloggable]")}`.
  """

  @filtered "[FILTERED]"
  @unloggable "[unloggable]"
  @max_inspect_bytes 2_000

  @sensitive_fragments ~w(token password secret authorization apikey cookie trustid twofactorid changepasswordid verificationid credential assertion pendingidplinkid)
  @sensitive_suffixes ~w(code)
  @sensitive_keys ~w(email loginid username)
  @error_lists ~w(fieldErrors generalErrors)
  @error_messages ~w(message)

  @known_query_keys ~w(applicationId userId tenantId global methodId start end hardDelete reactivate kid ipAddress dryRun offset limit numberOfResults startRow sortFields name queryString)

  @secret_segment ~r{(/api/(?:two-factor/send|user/verify-email|user/change-password|user/verify-registration|passwordless/login)/)[^/?#]+}

  @doc """
  One-line, credential-free description of a request and its response.

      iex> env = %Tesla.Env{method: :delete, url: "http://fa/api/jwt/refresh?token=abc&userId=1", status: 404, body: ""}
      iex> FusionAuth.LogRedaction.describe(env)
      ~s(DELETE /api/jwt/refresh?token=[FILTERED]&userId=1 status=404 body="")
  """
  @spec describe(Tesla.Env.t()) :: String.t()
  def describe(env) do
    safely(fn -> do_describe(env) end)
  end

  @doc """
  A copy of decoded response data with every credential-named map or keyword
  value filtered, every `Tesla.Env` described and every `Tesla.Client`
  dropped.

      iex> FusionAuth.LogRedaction.redact(%{"refreshToken" => "abc", "userId" => "1"})
      %{"refreshToken" => "[FILTERED]", "userId" => "1"}
  """
  @spec redact(term()) :: term()
  def redact(term) do
    redact(term, :json)
  rescue
    _ -> @unloggable
  catch
    _, _ -> @unloggable
  end

  @doc false
  @spec inspect_redacted(term()) :: String.t()
  def inspect_redacted(term) do
    safely(fn -> term |> redact(:term) |> bounded_inspect() end)
  end

  defp safely(fun) do
    fun.()
  rescue
    _ -> @unloggable
  catch
    _, _ -> @unloggable
  end

  defp do_describe(%Tesla.Env{} = env) do
    method = env.method |> to_string() |> String.upcase()

    "#{method} #{target(env)} status=#{inspect(env.status)} body=#{bounded_inspect(redact_body(env.body))}"
  end

  defp redact_body(""), do: ""
  defp redact_body(body) when is_binary(body), do: redact_binary(body)
  defp redact_body(body), do: redact(body, :json)

  defp redact(%Tesla.Env{} = env, _mode), do: {:request, describe(env)}
  defp redact(%Tesla.Client{}, _mode), do: :redacted_client

  defp redact(%module{} = struct, mode) do
    fields = struct |> Map.from_struct() |> redact(mode)
    {module, fields}
  end

  defp redact(map, mode) when is_map(map),
    do:
      Map.new(map, fn {key, value} -> {redact_key(key, mode), redact_pair(key, value, mode)} end)

  defp redact(list, mode) when is_list(list), do: redact_list(list, mode)

  defp redact(tuple, mode) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> redact_list(mode) |> List.to_tuple()

  defp redact("", _mode), do: ""
  defp redact(binary, :json) when is_binary(binary), do: binary
  defp redact(binary, :errors) when is_binary(binary), do: binary
  defp redact(binary, :term) when is_binary(binary), do: redact_binary(binary)
  defp redact(bits, _mode) when is_bitstring(bits), do: "[bitstring #{bit_size(bits)} bits]"
  defp redact(other, _mode) when is_atom(other) or is_number(other), do: other
  defp redact(other, _mode) when is_pid(other) or is_reference(other) or is_port(other), do: other
  defp redact(_other, _mode), do: @unloggable

  defp redact_key(key, _mode) when is_atom(key) or is_number(key), do: key

  defp redact_key(key, :term) when is_binary(key),
    do: if(String.printable?(key), do: key, else: @unloggable)

  defp redact_key(key, _mode) when is_binary(key), do: key
  defp redact_key(key, mode), do: redact(key, mode)

  defp redact_list([], _mode), do: []

  defp redact_list([{key, value} | rest], mode) when is_atom(key) or is_binary(key),
    do: [{redact_key(key, mode), redact_pair(key, value, mode)} | redact_list(rest, mode)]

  defp redact_list([head | rest], mode), do: [redact(head, mode) | redact_list(rest, mode)]
  defp redact_list(improper_tail, mode), do: redact(improper_tail, mode)

  defp redact_pair(key, value, mode) do
    name = key_name(key)

    cond do
      name in @error_lists -> redact(value, :errors)
      mode == :errors and (is_list(value) or is_map(value)) -> redact(value, :errors)
      mode == :errors and name in @error_messages -> @filtered
      sensitive?(name, mode) -> @filtered
      true -> redact(value, mode)
    end
  end

  defp key_name(key) when is_atom(key), do: Atom.to_string(key)
  defp key_name(key) when is_binary(key), do: key
  defp key_name(_key), do: nil

  defp sensitive?(nil, _mode), do: false

  defp sensitive?(name, mode) do
    normalized = name |> String.downcase() |> String.replace(["_", "-", "."], "")

    Enum.any?(@sensitive_fragments, &String.contains?(normalized, &1)) or
      (mode != :errors and Enum.any?(@sensitive_suffixes, &String.ends_with?(normalized, &1))) or
      (mode != :errors and normalized in @sensitive_keys)
  end

  defp redact_binary(binary) do
    case Jason.decode(binary) do
      {:ok, decoded} when is_map(decoded) or is_list(decoded) -> {:json, redact(decoded, :json)}
      _ -> "[binary #{byte_size(binary)} bytes]"
    end
  end

  defp target(%Tesla.Env{url: url, query: query}) do
    %URI{path: path, query: url_query} = URI.parse(url || "")

    path = Regex.replace(@secret_segment, path || "", "\\1" <> @filtered)

    segments =
      split_query(url_query) ++
        Enum.map(query || [], fn {k, v} -> {to_string(k), query_value(v)} end)

    case filter_query(segments, false) do
      [] -> path
      kept -> path <> "?" <> Enum.join(kept, "&")
    end
  end

  defp query_value(value) when is_binary(value) or is_atom(value) or is_number(value),
    do: to_string(value)

  defp query_value(_value), do: @unloggable

  defp split_query(nil), do: []
  defp split_query(""), do: []

  defp split_query(query) do
    query
    |> String.split("&")
    |> Enum.map(fn pair ->
      case String.split(pair, "=", parts: 2) do
        [key, value] -> {key, value}
        [key] -> {key, nil}
      end
    end)
  end

  defp filter_query([], _filtering), do: []

  defp filter_query([{key, value} | rest], filtering) do
    name = URI.decode_www_form(key)

    cond do
      name in @known_query_keys ->
        [render(key, value) | filter_query(rest, false)]

      filtering ->
        filter_query(rest, true)

      sensitive?(name, :term) ->
        ["#{key}=#{@filtered}" | filter_query(rest, true)]

      true ->
        [render(key, value) | filter_query(rest, false)]
    end
  end

  defp render(key, nil), do: key
  defp render(key, value), do: "#{key}=#{value}"

  defp bounded_inspect(term) do
    text = inspect(term, limit: 50, printable_limit: @max_inspect_bytes)

    if String.length(text) > @max_inspect_bytes,
      do: String.slice(text, 0, @max_inspect_bytes) <> "...[truncated]",
      else: text
  end
end
