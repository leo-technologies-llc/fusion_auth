defmodule FusionAuth.LogRedaction do
  @moduledoc """
  Reduces FusionAuth requests and responses to what is safe to write to a log.

  A `Tesla.Env` carries the API key or bearer token in its `__client__`, the
  request URL with its query string, response headers such as `Set-Cookie`,
  and the response body. `describe/1` keeps the method, the path, the query
  parameter names, the status and the response body, and replaces every
  credential with `#{inspect("[FILTERED]")}`. `redact/1` applies the same
  rules to any term, such as the reason of a transport error.
  """

  @filtered "[FILTERED]"
  @max_inspect_bytes 2_000

  @sensitive_fragments ~w(token password secret authorization apikey cookie trustid twofactorid changepasswordid verificationid recoverycode credential assertion)
  @sensitive_keys ~w(code email loginid username)
  @error_lists ~w(fieldErrors generalErrors)

  @secret_segment ~r{(/api/(?:two-factor/send|user/verify-email|user/change-password|user/verify-registration|passwordless/login)/)[^/?#]+}

  @doc """
  One-line, credential-free description of a request and its response.

      iex> env = %Tesla.Env{method: :delete, url: "http://fa/api/jwt/refresh?token=abc&userId=1", status: 404, body: ""}
      iex> FusionAuth.LogRedaction.describe(env)
      ~s(DELETE /api/jwt/refresh?token=[FILTERED]&userId=1 status=404 body="")
  """
  @spec describe(Tesla.Env.t()) :: String.t()
  def describe(%Tesla.Env{} = env) do
    method = env.method |> to_string() |> String.upcase()

    "#{method} #{target(env)} status=#{inspect(env.status)} body=#{bounded_inspect(redact(env.body))}"
  end

  @doc """
  A copy of `term` with every `Tesla.Env` described, every `Tesla.Client`
  dropped and every credential-named map or keyword value filtered.

      iex> FusionAuth.LogRedaction.redact(%{"refreshToken" => "abc", "userId" => "1"})
      %{"refreshToken" => "[FILTERED]", "userId" => "1"}
  """
  @spec redact(term()) :: term()
  def redact(term), do: redact(term, :default)

  @doc false
  @spec inspect_redacted(term()) :: String.t()
  def inspect_redacted(term), do: term |> redact() |> bounded_inspect()

  defp redact(%Tesla.Env{} = env, _mode), do: {:request, describe(env)}
  defp redact(%Tesla.Client{}, _mode), do: :redacted_client

  defp redact(%module{} = struct, mode),
    do: struct |> Map.from_struct() |> redact(mode) |> Map.put(:__struct__, module)

  defp redact(map, mode) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, redact_pair(key, value, mode)} end)

  defp redact(list, mode) when is_list(list) do
    Enum.map(list, fn
      {key, value} when is_atom(key) or is_binary(key) -> {key, redact_pair(key, value, mode)}
      item -> redact(item, mode)
    end)
  end

  defp redact(tuple, mode) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&redact(&1, mode)) |> List.to_tuple()

  defp redact(other, _mode), do: other

  defp redact_pair(key, value, mode) do
    cond do
      to_string(key) in @error_lists -> redact(value, :errors)
      mode == :errors and (is_list(value) or is_map(value)) -> redact(value, :errors)
      sensitive?(key, mode) -> @filtered
      true -> redact(value, mode)
    end
  end

  defp sensitive?(key, mode) do
    normalized = key |> to_string() |> String.downcase() |> String.replace(["_", "-", "."], "")

    Enum.any?(@sensitive_fragments, &String.contains?(normalized, &1)) or
      (mode == :default and normalized in @sensitive_keys)
  end

  defp target(%Tesla.Env{url: url, query: query}) do
    %URI{path: path, query: url_query} = URI.parse(url || "")

    pairs =
      split_query(url_query) ++
        Enum.map(query || [], fn {k, v} -> {to_string(k), to_string(v)} end)

    path = Regex.replace(@secret_segment, path || "", "\\1" <> @filtered)

    case pairs do
      [] -> path
      _ -> path <> "?" <> Enum.map_join(pairs, "&", &filter_param/1)
    end
  end

  defp split_query(nil), do: []
  defp split_query(""), do: []

  defp split_query(query) do
    query
    |> String.split("&", trim: true)
    |> Enum.map(fn pair ->
      case String.split(pair, "=", parts: 2) do
        [key, value] -> {key, value}
        [key] -> {key, nil}
      end
    end)
  end

  defp filter_param({key, value}) do
    name = URI.decode_www_form(key)

    cond do
      sensitive?(name, :default) -> "#{key}=#{@filtered}"
      is_nil(value) -> key
      true -> "#{key}=#{value}"
    end
  end

  defp bounded_inspect(term) do
    text = inspect(term, limit: 50, printable_limit: @max_inspect_bytes)

    if String.length(text) > @max_inspect_bytes,
      do: String.slice(text, 0, @max_inspect_bytes) <> "...[truncated]",
      else: text
  end
end
