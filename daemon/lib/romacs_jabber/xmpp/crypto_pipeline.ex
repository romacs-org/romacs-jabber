defmodule RomacsJabber.XMPP.CryptoPipeline do
  @moduledoc """
  XEP-0380 Explicit Message Encryption (EME) parser and pluggable encryption
  codec seam.  Encryption codecs (e.g. future OMEMO XEP-0384 or OpenPGP
  XEP-0373) implement this behaviour without modifying Account.Session or chat UI.
  """

  alias RomacsJabber.XMPP.{NS, XML}

  @callback namespace() :: String.t()
  @callback encrypt_outgoing(map(), map()) :: {:ok, XML.node_t()} | {:error, term()}
  @callback decrypt_incoming(XML.node_t(), map(), map()) :: {:ok, map()} | {:error, term()}

  @known_names %{
    "eu.siacs.conversations.axolotl" => "OMEMO",
    "urn:xmpp:omemo:2" => "OMEMO 2",
    "urn:xmpp:openpgp:0" => "OpenPGP",
    "jabber:x:encrypted" => "Legacy PGP",
    "urn:xmpp:otr:0" => "OTR"
  }

  @spec parse_eme(XML.node_t()) :: map() | nil
  def parse_eme(stanza) do
    case XML.child(stanza, "encryption", NS.eme()) do
      nil ->
        detect_untagged_encryption(stanza)

      el ->
        ns = XML.attr(el, "namespace")
        name = XML.attr(el, "name") || Map.get(@known_names, ns, ns)
        if is_binary(ns), do: %{namespace: ns, name: name}, else: nil
    end
  end

  @spec decrypt(XML.node_t(), map(), map(), [module()]) :: map()
  def decrypt(stanza, parsed, state, codecs \\ []) do
    case parse_eme(stanza) do
      nil ->
        parsed

      %{namespace: ns} = eme ->
        case Enum.find(codecs, &(&1.namespace() == ns)) do
          nil ->
            Map.put(parsed, :encryption, eme)

          codec ->
            case codec.decrypt_incoming(stanza, parsed, state) do
              {:ok, decrypted} -> Map.put(decrypted, :encryption, eme)
              {:error, reason} -> parsed |> Map.put(:encryption, Map.put(eme, :error, inspect(reason)))
            end
        end
    end
  end

  defp detect_untagged_encryption(stanza) do
    cond do
      XML.child(stanza, "encrypted", "eu.siacs.conversations.axolotl") != nil ->
        %{namespace: "eu.siacs.conversations.axolotl", name: "OMEMO"}

      XML.child(stanza, "encrypted", "urn:xmpp:omemo:2") != nil ->
        %{namespace: "urn:xmpp:omemo:2", name: "OMEMO 2"}

      XML.child(stanza, "openpgp", "urn:xmpp:openpgp:0") != nil ->
        %{namespace: "urn:xmpp:openpgp:0", name: "OpenPGP"}

      XML.child(stanza, "x", "jabber:x:encrypted") != nil ->
        %{namespace: "jabber:x:encrypted", name: "Legacy PGP"}

      true ->
        nil
    end
  end
end
