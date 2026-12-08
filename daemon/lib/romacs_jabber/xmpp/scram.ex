defmodule RomacsJabber.XMPP.SCRAM do
  @moduledoc """
  Pure RFC 5802 / RFC 7677 SASL SCRAM-SHA-512, SCRAM-SHA-256, SCRAM-SHA-1, and PLAIN helpers.
  """

  @type hash_alg :: :sha512 | :sha256 | :sha

  @enforce_keys [:alg, :username, :password, :client_nonce, :client_first_bare]
  defstruct [:alg, :username, :password, :client_nonce, :client_first_bare, :server_signature]

  @type t :: %__MODULE__{
          alg: hash_alg(),
          username: String.t(),
          password: String.t(),
          client_nonce: String.t(),
          client_first_bare: String.t(),
          server_signature: binary() | nil
        }

  @spec choose_mechanism([String.t()]) :: {:ok, String.t()} | {:error, :no_supported_mechanism}
  def choose_mechanism(mechanisms) do
    cond do
      "SCRAM-SHA-512" in mechanisms -> {:ok, "SCRAM-SHA-512"}
      "SCRAM-SHA-256" in mechanisms -> {:ok, "SCRAM-SHA-256"}
      "SCRAM-SHA-1" in mechanisms -> {:ok, "SCRAM-SHA-1"}
      "PLAIN" in mechanisms -> {:ok, "PLAIN"}
      true -> {:error, :no_supported_mechanism}
    end
  end

  @spec plain_initial(String.t(), String.t()) :: String.t()
  def plain_initial(username, password) do
    Base.encode64(<<0>> <> username <> <<0>> <> password)
  end

  @spec alg_for(String.t()) :: hash_alg()
  def alg_for("SCRAM-SHA-512"), do: :sha512
  def alg_for("SCRAM-SHA-256"), do: :sha256
  def alg_for("SCRAM-SHA-1"), do: :sha

  @spec client_first(hash_alg(), String.t(), String.t(), String.t() | nil) :: {String.t(), t()}
  def client_first(alg, username, password, nonce \\ nil) do
    nonce = nonce || generate_nonce()
    bare = "n=#{escape_username(username)},r=#{nonce}"
    gs2_header = "n,,"
    payload = Base.encode64(gs2_header <> bare)

    state = %__MODULE__{
      alg: alg,
      username: username,
      password: password,
      client_nonce: nonce,
      client_first_bare: bare
    }

    {payload, state}
  end

  @spec process_challenge(t(), String.t()) :: {:ok, String.t(), t()} | {:error, term()}
  def process_challenge(%__MODULE__{} = state, challenge_b64) do
    with {:ok, challenge} <- Base.decode64(String.trim(challenge_b64)),
         {:ok, %{r: server_nonce, s: salt, i: iterations}} <- parse_server_first(challenge),
         true <- String.starts_with?(server_nonce, state.client_nonce) do
      compute_client_final(state, challenge, server_nonce, salt, iterations)
    else
      false -> {:error, :nonce_mismatch}
      {:error, reason} -> {:error, reason}
      :error -> {:error, :invalid_base64}
    end
  end

  @spec verify_server_final(t(), String.t()) :: :ok | {:error, term()}
  def verify_server_final(%__MODULE__{server_signature: expected}, final_b64)
      when is_binary(expected) do
    with {:ok, raw} <- Base.decode64(String.trim(final_b64)),
         "v=" <> sig_b64 <- raw,
         {:ok, sig} <- Base.decode64(sig_b64),
         true <- byte_size(sig) == byte_size(expected),
         true <- :crypto.hash_equals(sig, expected) do
      :ok
    else
      _ -> {:error, :server_signature_mismatch}
    end
  end

  def verify_server_final(%__MODULE__{}, _final_b64), do: {:error, :unexpected_success}

  defp compute_client_final(state, server_first, server_nonce, salt, iterations) do
    salted = pbkdf2(state.alg, state.password, salt, iterations)
    client_key = hmac(state.alg, salted, "Client Key")
    stored_key = :crypto.hash(state.alg, client_key)
    server_key = hmac(state.alg, salted, "Server Key")

    gs2_b64 = Base.encode64("n,,")
    final_without_proof = "c=#{gs2_b64},r=#{server_nonce}"
    auth_message = "#{state.client_first_bare},#{server_first},#{final_without_proof}"

    client_sig = hmac(state.alg, stored_key, auth_message)
    proof = :crypto.exor(client_key, client_sig)
    server_sig = hmac(state.alg, server_key, auth_message)

    final_msg = "#{final_without_proof},p=#{Base.encode64(proof)}"
    {:ok, Base.encode64(final_msg), %{state | server_signature: server_sig}}
  end

  defp parse_server_first(raw) do
    parts =
      raw
      |> String.split(",")
      |> Enum.reduce(%{}, fn part, acc ->
        case String.split(part, "=", parts: 2) do
          [k, v] -> Map.put(acc, k, v)
          _ -> acc
        end
      end)

    with r when is_binary(r) <- Map.get(parts, "r"),
         s_b64 when is_binary(s_b64) <- Map.get(parts, "s"),
         {:ok, salt} <- Base.decode64(s_b64),
         i_str when is_binary(i_str) <- Map.get(parts, "i"),
         {iterations, ""} when iterations >= 1 <- Integer.parse(i_str) do
      {:ok, %{r: r, s: salt, i: iterations}}
    else
      _ -> {:error, :invalid_server_first}
    end
  end

  defp pbkdf2(alg, password, salt, iterations) do
    key_len =
      case alg do
        :sha512 -> 64
        :sha256 -> 32
        :sha -> 20
      end

    :crypto.pbkdf2_hmac(alg, password, salt, iterations, key_len)
  end

  defp hmac(alg, key, data), do: :crypto.mac(:hmac, alg, key, data)

  defp escape_username(u) do
    u
    |> String.replace("=", "=3D")
    |> String.replace(",", "=2C")
  end

  defp generate_nonce do
    :crypto.strong_rand_bytes(24) |> Base.encode64()
  end
end
