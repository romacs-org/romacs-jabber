defmodule RomacsJabber.JID do
  @moduledoc """
  Pure RFC 7622 JID representation and helpers.
  """

  @enforce_keys [:domain]
  defstruct [:local, :domain, :resource]

  @type t :: %__MODULE__{
          local: String.t() | nil,
          domain: String.t(),
          resource: String.t() | nil
        }

  @spec parse(String.t() | t()) :: {:ok, t()} | {:error, :invalid_jid}
  def parse(%__MODULE__{} = jid), do: {:ok, jid}

  def parse(str) when is_binary(str) do
    str = String.trim(str)

    if str == "" do
      {:error, :invalid_jid}
    else
      {bare_part, resource} = split_resource(str)
      {local, domain} = split_local(bare_part)
      build(local, domain, resource)
    end
  end

  def parse(_), do: {:error, :invalid_jid}

  @spec parse!(String.t()) :: t()
  def parse!(str) do
    case parse(str) do
      {:ok, jid} -> jid
      {:error, _} -> raise ArgumentError, "invalid JID: #{inspect(str)}"
    end
  end

  @spec bare(String.t() | t()) :: String.t()
  def bare(%__MODULE__{local: nil, domain: d}), do: d
  def bare(%__MODULE__{local: l, domain: d}), do: "#{l}@#{d}"

  def bare(str) when is_binary(str) do
    case parse(str) do
      {:ok, jid} -> bare(jid)
      {:error, _} -> str
    end
  end

  @spec full(t()) :: String.t()
  def full(%__MODULE__{resource: nil} = jid), do: bare(jid)
  def full(%__MODULE__{resource: r} = jid), do: "#{bare(jid)}/#{r}"

  @spec domain(String.t() | t()) :: String.t() | nil
  def domain(%__MODULE__{domain: d}), do: d

  def domain(str) when is_binary(str) do
    case parse(str) do
      {:ok, %__MODULE__{domain: d}} -> d
      {:error, _} -> nil
    end
  end

  @spec resource(String.t() | t()) :: String.t() | nil
  def resource(%__MODULE__{resource: r}), do: r

  def resource(str) when is_binary(str) do
    case parse(str) do
      {:ok, %__MODULE__{resource: r}} -> r
      {:error, _} -> nil
    end
  end

  @spec local(String.t() | t()) :: String.t() | nil
  def local(%__MODULE__{local: l}), do: l

  def local(str) when is_binary(str) do
    case parse(str) do
      {:ok, %__MODULE__{local: l}} -> l
      {:error, _} -> nil
    end
  end

  @spec equal_bare?(String.t() | t(), String.t() | t()) :: boolean()
  def equal_bare?(a, b), do: bare(a) == bare(b)

  defp split_resource(str) do
    case String.split(str, "/", parts: 2) do
      [bare, ""] -> {bare, nil}
      [bare, res] -> {bare, res}
      [bare] -> {bare, nil}
    end
  end

  defp split_local(bare) do
    case String.split(bare, "@", parts: 2) do
      [local, domain] -> {local, domain}
      [domain] -> {nil, domain}
    end
  end

  defp build("", _domain, _res), do: {:error, :invalid_jid}
  defp build(_local, "", _res), do: {:error, :invalid_jid}

  defp build(local, domain, resource) do
    if String.contains?(domain, ["@", " ", "\t", "\n"]) do
      {:error, :invalid_jid}
    else
      {:ok,
       %__MODULE__{
         local: local && String.downcase(local),
         domain: String.downcase(String.trim_trailing(domain, ".")),
         resource: resource
       }}
    end
  end
end
