defmodule RomacsJabber.XMPP.Ext.Avatars do
  @moduledoc """
  XEP-0084 User Avatar (PEP) and XEP-0153 vCard-Based Avatars:
  hash tracking, bounded local disk cache, PEP/vCard retrieval, and publishing.
  """

  use RomacsJabber.XMPP.Extension

  alias RomacsJabber.{JID, Store}
  alias RomacsJabber.Account.Effect
  alias RomacsJabber.XMPP.{NS, StanzaBuild, XML}
  alias RomacsJabber.XMPP.Ext.Presence

  @max_avatar_bytes 512_000
  @sha1_hex_re ~r/\A[0-9a-f]{40}\z/

  @impl true
  def name, do: :avatars

  @impl true
  def disco_features(_state), do: [NS.avatar_metadata() <> "+notify"]

  @impl true
  def rpc_methods, do: ["avatar.get", "avatar.fetch", "avatar.publish"]

  @impl true
  def handle_presence(_stanza, %{bare_jid: bare, avatar_hash: hash} = p, state)
      when is_binary(hash) and hash != "" do
    norm_hash = String.downcase(String.trim(hash))

    cond do
      not valid_sha1?(norm_hash) ->
        :pass

      # Never treat MUC occupant presences as bare-room vCard avatars.
      p[:muc] != nil or Map.has_key?(state.muc.rooms, bare) ->
        :pass

      # Always update latest advertised hash first so superseded in-flight fetches cannot win.
      match?(%{hash: ^norm_hash}, Map.get(state.avatars, bare)) ->
        {:handled, put_expected_avatar(state, bare, norm_hash), []}

      true ->
        state = put_expected_avatar(state, bare, norm_hash)

        case Store.get_avatar(norm_hash) do
          %{path: path} = cached ->
            if File.exists?(path) do
              Store.put_jid_avatar(state.account, bare, norm_hash, "vcard")
              s2 = %{state | avatars: Map.put(state.avatars, bare, %{hash: norm_hash, path: path, content_type: cached.content_type})}
              {:handled, s2, [Effect.publish("avatar.updated", %{account: s2.account, jid: bare, hash: norm_hash, path: path})]}
            else
              fetch_vcard_avatar(state, bare, norm_hash)
            end

          nil ->
            fetch_vcard_avatar(state, bare, norm_hash)
        end
    end
  end

  def handle_presence(_stanza, _parsed, _state), do: :pass

  @impl true
  def handle_message(stanza, %{kind: :pubsub_event, from: from}, state) do
    items_el = stanza |> XML.child("event", NS.pubsub_event()) |> XML.child("items")

    if XML.attr(items_el, "node") == NS.avatar_metadata() do
      bare = JID.bare(from)
      item = XML.child(items_el, "item")
      info = item && item |> XML.child("metadata", NS.avatar_metadata()) |> XML.child("info")
      raw_hash = (info && XML.attr(info, "id")) || (item && XML.attr(item, "id"))
      hash = if is_binary(raw_hash), do: String.downcase(String.trim(raw_hash)), else: ""
      ct = info && XML.attr(info, "type")

      if valid_sha1?(hash) do
        handle_pep_avatar_hash(state, bare, hash, ct)
      else
        {:handled, state, []}
      end
    else
      :pass
    end
  end

  def handle_message(_stanza, _parsed, _state), do: :pass

  @impl true
  def handle_rpc("avatar.get", %{"jid" => jid}, _from, state) do
    bare = JID.bare(jid)
    av = Store.get_jid_avatar(state.account, bare)
    {:reply, {:ok, %{avatar: av}}, state, []}
  end

  def handle_rpc("avatar.fetch", %{"jid" => jid}, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      bare = JID.bare(jid)
      id = StanzaBuild.generate_id("avvc")
      req = StanzaBuild.iq("get", id, bare, [XML.elem("vCard", [{"xmlns", NS.vcard()}])])

      cb = fn s, res ->
        case res do
          {:ok, iq} ->
            case extract_and_store_vcard_photo(s, bare, iq) do
              {:ok, s2, av} ->
                {s2, [Effect.publish("avatar.updated", Map.put(av, :account, s2.account)), Effect.reply(from, {:ok, %{avatar: av}})]}

              :none ->
                {s, [Effect.reply(from, {:ok, %{avatar: nil}})]}
            end

          {:error, reason} ->
            {s, [Effect.reply(from, {:error, reason})]}
        end
      end

      {:noreply, state, [Effect.send_iq(id, req, {:cb_with_err, cb})]}
    end
  end

  def handle_rpc("avatar.publish", %{"path" => path} = p, from, state) do
    if state.connection.status != :connected do
      {:reply, {:error, :not_connected}, state, []}
    else
      case prepare_publish(path, p["content_type"]) do
        {:ok, prep} ->
          publish_avatar_chain(state, prep, from)

        {:error, reason} ->
          {:reply, {:error, reason}, state, []}
      end
    end
  end

  defp prepare_publish(path, content_type) do
    expanded = Path.expand(path)

    with {:ok, bytes} <- File.read(expanded),
         true <- byte_size(bytes) <= @max_avatar_bytes do
      ct = content_type || guess_image_type(expanded)
      hash = sha1_hex(bytes)
      {:ok, %{bytes: bytes, size: byte_size(bytes), ct: ct, hash: hash, b64: Base.encode64(bytes)}}
    else
      false -> {:error, "Avatar exceeds #{@max_avatar_bytes} bytes"}
      {:error, reason} -> {:error, "Cannot read avatar: #{inspect(reason)}"}
    end
  end

  defp publish_avatar_chain(state, prep, from) do
    id_data = StanzaBuild.generate_id("avd")
    id_meta = StanzaBuild.generate_id("avm")
    data_iq = build_avatar_data_iq(id_data, prep.hash, prep.b64)
    meta_iq = build_avatar_meta_iq(id_meta, prep.hash, prep.ct, prep.size)

    cb = fn s, res ->
      case res do
        {:ok, _} ->
          {s, [Effect.send_iq(id_meta, meta_iq, {:cb_with_err, &finish_avatar_publish(&1, &2, prep, from)})]}

        {:error, reason} ->
          {s, [Effect.reply(from, {:error, reason})]}
      end
    end

    {:noreply, state, [Effect.send_iq(id_data, data_iq, {:cb_with_err, cb})]}
  end

  defp finish_avatar_publish(state, {:error, reason}, _prep, from) do
    {state, [Effect.reply(from, {:error, reason})]}
  end

  defp finish_avatar_publish(state, {:ok, _}, prep, from) do
    case write_avatar_file(prep.hash, prep.ct, prep.bytes) do
      {:ok, cached_path} ->
        Store.put_avatar(%{hash: prep.hash, content_type: prep.ct, path: cached_path, bytes: prep.size})
        Store.put_jid_avatar(state.account, state.account, prep.hash, "pep")
        s2 = %{state | avatars: Map.put(state.avatars, state.account, %{hash: prep.hash, path: cached_path, content_type: prep.ct})}

        {s2,
         [
           Effect.send_stanza(Presence.build_own_presence(s2)),
           Effect.reply(from, {:ok, %{hash: prep.hash, path: cached_path, bytes: prep.size}})
         ]}

      {:error, reason} ->
        {state, [Effect.reply(from, {:error, "Failed to cache avatar: #{inspect(reason)}"})]}
    end
  end

  defp build_avatar_data_iq(id, hash, b64) do
    StanzaBuild.iq("set", id, nil, [
      XML.elem("pubsub", [{"xmlns", NS.pubsub()}], [
        XML.elem("publish", [{"node", NS.avatar_data()}], [
          XML.elem("item", [{"id", hash}], [XML.elem("data", [{"xmlns", NS.avatar_data()}], [b64])])
        ])
      ])
    ])
  end

  defp build_avatar_meta_iq(id, hash, ct, size) do
    StanzaBuild.iq("set", id, nil, [
      XML.elem("pubsub", [{"xmlns", NS.pubsub()}], [
        XML.elem("publish", [{"node", NS.avatar_metadata()}], [
          XML.elem("item", [{"id", hash}], [
            XML.elem("metadata", [{"xmlns", NS.avatar_metadata()}], [
              XML.elem("info", [{"id", hash}, {"type", ct}, {"bytes", Integer.to_string(size)}])
            ])
          ])
        ])
      ])
    ])
  end

  defp handle_pep_avatar_hash(state, bare, hash, ct) do
    state = put_expected_avatar(state, bare, hash)

    case Store.get_avatar(hash) do
      %{path: path} ->
        if File.exists?(path) do
          Store.put_jid_avatar(state.account, bare, hash, "pep")
          s2 = %{state | avatars: Map.put(state.avatars, bare, %{hash: hash, path: path, content_type: ct})}
          {:handled, s2, [Effect.publish("avatar.updated", %{account: s2.account, jid: bare, hash: hash, path: path})]}
        else
          fetch_pep_avatar(state, bare, hash, ct)
        end

      nil ->
        fetch_pep_avatar(state, bare, hash, ct)
    end
  end

  defp fetch_pep_avatar(state, bare, hash, ct) do
    id = StanzaBuild.generate_id("avget")

    req =
      StanzaBuild.iq("get", id, bare, [
        XML.elem("pubsub", [{"xmlns", NS.pubsub()}], [
          XML.elem("items", [{"node", NS.avatar_data()}], [XML.elem("item", [{"id", hash}])])
        ])
      ])

    cb = fn s, iq ->
      data_b64 =
        iq
        |> XML.child("pubsub", NS.pubsub())
        |> XML.child("items")
        |> XML.child("item")
        |> XML.child_text("data")

      with true <- is_binary(data_b64),
           true <- expected_avatar_matches?(s, bare, hash),
           {:ok, bytes} <- Base.decode64(String.replace(data_b64, ~r/\s+/, "")),
           true <- byte_size(bytes) <= @max_avatar_bytes,
           computed <- sha1_hex(bytes),
           true <- computed == hash,
           {:ok, path} <- write_avatar_file(computed, ct || "image/png", bytes) do
        Store.put_avatar(%{hash: computed, content_type: ct || "image/png", path: path, bytes: byte_size(bytes)})
        Store.put_jid_avatar(s.account, bare, computed, "pep")
        s2 = %{s | avatars: Map.put(s.avatars, bare, %{hash: computed, path: path, content_type: ct})}
        {s2, [Effect.publish("avatar.updated", %{account: s2.account, jid: bare, hash: computed, path: path})]}
      else
        _ -> {s, []}
      end
    end

    {:handled, state, [Effect.send_iq(id, req, {:cb, cb})]}
  end

  defp fetch_vcard_avatar(state, bare, expected_hash) do
    id = StanzaBuild.generate_id("avvc")
    req = StanzaBuild.iq("get", id, bare, [XML.elem("vCard", [{"xmlns", NS.vcard()}])])

    cb = fn s, iq ->
      if expected_avatar_matches?(s, bare, expected_hash) do
        case extract_and_store_vcard_photo(s, bare, iq, expected_hash) do
          {:ok, s2, av} -> {s2, [Effect.publish("avatar.updated", Map.put(av, :account, s2.account))]}
          :none -> {s, []}
        end
      else
        {s, []}
      end
    end

    {:handled, state, [Effect.send_iq(id, req, {:cb, cb})]}
  end

  defp put_expected_avatar(state, bare, hash) do
    expected = Map.get(state.extensions, :avatar_expected, %{})
    %{state | extensions: Map.put(state.extensions, :avatar_expected, Map.put(expected, bare, hash))}
  end

  defp expected_avatar_matches?(state, bare, hash) do
    case Map.get(Map.get(state.extensions, :avatar_expected, %{}), bare) do
      nil -> true
      latest -> latest == hash
    end
  end

  defp extract_and_store_vcard_photo(state, bare, iq, expected_hash \\ nil) do
    photo = iq |> XML.child("vCard", NS.vcard()) |> XML.child("PHOTO")
    b64 = photo && XML.child_text(photo, "BINVAL")
    ct = (photo && XML.child_text(photo, "TYPE")) || "image/png"

    with true <- is_binary(b64) and b64 != "",
         {:ok, bytes} <- Base.decode64(String.replace(b64, ~r/\s+/, "")),
         true <- byte_size(bytes) <= @max_avatar_bytes,
         hash <- sha1_hex(bytes),
         true <- is_nil(expected_hash) or hash == expected_hash,
         {:ok, path} <- write_avatar_file(hash, ct, bytes) do
      Store.put_avatar(%{hash: hash, content_type: ct, path: path, bytes: byte_size(bytes)})
      Store.put_jid_avatar(state.account, bare, hash, "vcard")
      av = %{jid: bare, hash: hash, path: path, content_type: ct}
      {:ok, %{state | avatars: Map.put(state.avatars, bare, av)}, av}
    else
      _ -> :none
    end
  end

  defp valid_sha1?(h), do: is_binary(h) and Regex.match?(@sha1_hex_re, h)
  defp sha1_hex(bytes), do: :crypto.hash(:sha, bytes) |> Base.encode16(case: :lower)

  defp write_avatar_file(hash, ct, bytes) do
    if valid_sha1?(hash) do
      dir =
        Path.join([
          System.get_env("XDG_CACHE_HOME") || Path.expand("~/.cache"),
          "romacs-jabber",
          "avatars"
        ])

      with :ok <- File.mkdir_p(dir),
           path <- Path.join(dir, "#{hash}#{ext_for_type(ct)}"),
           :ok <- File.write(path, bytes) do
        {:ok, path}
      end
    else
      {:error, :invalid_hash}
    end
  end

  defp ext_for_type("image/jpeg"), do: ".jpg"
  defp ext_for_type("image/gif"), do: ".gif"
  defp ext_for_type("image/webp"), do: ".webp"
  defp ext_for_type(_), do: ".png"

  defp guess_image_type(path) do
    case path |> Path.extname() |> String.downcase() do
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".gif" -> "image/gif"
      ".webp" -> "image/webp"
      _ -> "image/png"
    end
  end
end
