defmodule Api2Core.Licensing do
  @moduledoc """
  Verifies signed license tokens and validates license claims.

  Token format:
    base64url(payload_json) <> "." <> base64url(ed25519_signature)

  The signature is computed over the first segment (the encoded payload bytes).
  """

  @default_issuer "api2-licensing"
  @default_audience "api2"

  @type status :: :ok | :invalid

  @spec verify() :: {:ok, map()} | {:error, map()}
  def verify do
    with {:ok, token} <- fetch_license_token(),
         {:ok, public_key} <- fetch_public_key(),
         {:ok, claims, signing_input, signature} <- decode_token(token),
         :ok <- verify_signature(public_key, signing_input, signature),
         :ok <- validate_claims(claims) do
      {:ok, claims}
    end
  end

  @spec status() :: %{status: status(), reason: String.t() | nil, claims: map() | nil}
  def status do
    case verify() do
      {:ok, claims} -> %{status: :ok, reason: nil, claims: claims}
      {:error, %{reason: reason}} -> %{status: :invalid, reason: reason, claims: nil}
    end
  end

  defp fetch_license_token do
    case System.get_env("API2_LICENSE_KEY") do
      nil -> {:error, %{reason: "missing_license_key"}}
      "" -> {:error, %{reason: "missing_license_key"}}
      token -> {:ok, token}
    end
  end

  defp fetch_public_key do
    case System.get_env("API2_LICENSE_PUBLIC_KEY_BASE64") do
      nil -> {:error, %{reason: "missing_public_key"}}
      "" -> {:error, %{reason: "missing_public_key"}}
      key -> parse_public_key(key)
    end
  end

  defp parse_public_key(b64) do
    {:ok, Base.decode64!(String.trim(b64))}
  rescue
    _ -> {:error, %{reason: "invalid_public_key"}}
  end

  defp decode_token(token) do
    case String.split(token, ".", parts: 2) do
      [encoded_payload, encoded_signature] ->
        with {:ok, payload} <- url_decode(encoded_payload),
             {:ok, signature} <- url_decode(encoded_signature),
             {:ok, claims} <- Jason.decode(payload) do
          {:ok, claims, encoded_payload, signature}
        else
          _ -> {:error, %{reason: "invalid_token_format"}}
        end

      _ ->
        {:error, %{reason: "invalid_token_format"}}
    end
  end

  defp verify_signature(public_key, signing_input, signature) do
    case :crypto.verify(:eddsa, :none, signing_input, signature, [public_key, :ed25519]) do
      true -> :ok
      false -> {:error, %{reason: "invalid_signature"}}
    end
  rescue
    _ -> {:error, %{reason: "invalid_signature"}}
  end

  defp validate_claims(claims) when is_map(claims) do
    now = DateTime.utc_now() |> DateTime.to_unix()
    skew = read_int_env("API2_LICENSE_CLOCK_SKEW_SECONDS", 60)

    with :ok <- validate_string(claims, "iss", System.get_env("API2_LICENSE_ISSUER", @default_issuer)),
         :ok <- validate_string(claims, "aud", System.get_env("API2_LICENSE_AUDIENCE", @default_audience)),
         :ok <- validate_time_not_before(claims, now, skew),
         :ok <- validate_time_expiry(claims, now, skew),
         :ok <- validate_subject(claims),
         :ok <- validate_installation(claims) do
      :ok
    end
  end

  defp validate_claims(_), do: {:error, %{reason: "invalid_claims"}}

  defp validate_string(claims, key, expected) do
    case Map.get(claims, key) do
      ^expected -> :ok
      _ -> {:error, %{reason: "invalid_#{key}"}}
    end
  end

  defp validate_subject(claims) do
    case Map.get(claims, "sub") do
      value when is_binary(value) and byte_size(value) > 0 -> :ok
      _ -> {:error, %{reason: "invalid_sub"}}
    end
  end

  defp validate_installation(claims) do
    configured = System.get_env("API2_INSTALLATION_ID")

    case {Map.get(claims, "installation_id"), configured} do
      {nil, _} -> :ok
      {license_value, nil} when is_binary(license_value) -> :ok
      {license_value, configured_value} when is_binary(license_value) and is_binary(configured_value) ->
        if license_value == configured_value, do: :ok, else: {:error, %{reason: "installation_mismatch"}}

      _ ->
        {:error, %{reason: "invalid_installation"}}
    end
  end

  defp validate_time_not_before(claims, now, skew) do
    case Map.get(claims, "nbf") do
      nbf when is_integer(nbf) and nbf <= now + skew -> :ok
      nbf when is_integer(nbf) -> {:error, %{reason: "license_not_active"}}
      nil -> :ok
      _ -> {:error, %{reason: "invalid_nbf"}}
    end
  end

  defp validate_time_expiry(claims, now, skew) do
    case Map.get(claims, "exp") do
      exp when is_integer(exp) and exp >= now - skew -> :ok
      exp when is_integer(exp) -> {:error, %{reason: "license_expired"}}
      _ -> {:error, %{reason: "invalid_exp"}}
    end
  end

  defp read_int_env(name, default) do
    case System.get_env(name) do
      nil -> default
      "" -> default
      val ->
        case Integer.parse(val) do
          {int, ""} -> int
          _ -> default
        end
    end
  end

  defp url_decode(value) do
    Base.url_decode64(value, padding: false)
  rescue
    _ -> :error
  end
end
