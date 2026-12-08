defmodule RomacsJabber.StoreProtocolTest do
  use ExUnit.Case

  alias RomacsJabber.{Protocol, SocketServer, Store}

  setup do
    tmp = Path.join(System.tmp_dir!(), "rj-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    db = Path.join(tmp, "test.db")
    sock = Path.join(tmp, "jabber.sock")
    on_exit(fn -> File.rm_rf!(tmp) end)
    %{db: db, sock: sock}
  end

  test "Store handles insert, dedup, edit, reactions, retract, receipts, unread, and FTS5 search" do
    acc = "alice@example.org"
    peer = "bob@example.org"

    {:inserted, m1} =
      Store.insert_message(
        %{
          account: acc,
          peer: peer,
          type: "chat",
          direction: "in",
          sender_nick: "bob",
          stanza_id: "s1",
          origin_id: "o1",
          body: "Elixir BEAM handles XMPP effortlessly",
          timestamp: 1_700_000_001
        },
        count_unread: true
      )

    assert m1.body == "Elixir BEAM handles XMPP effortlessly"
    assert Store.unread_summary().total >= 1

    # Dedup by origin_id and backfill server_id
    {:duplicate, m1_dup} =
      Store.insert_message(%{
        account: acc,
        peer: peer,
        type: "chat",
        direction: "in",
        origin_id: "o1",
        server_id: "mam-100",
        body: "Elixir BEAM handles XMPP effortlessly",
        timestamp: 1_700_000_001
      })

    assert m1_dup.id == m1.id
    assert m1_dup.server_id == "mam-100"

    # Edit (XEP-0308)
    {:ok, edited} = Store.apply_edit(acc, peer, "o1", "Elixir BEAM handles XMPP blazingly fast")
    assert edited.edited == true
    assert edited.body == "Elixir BEAM handles XMPP blazingly fast"

    # Reactions (XEP-0444)
    {:ok, reacted} = Store.set_reactions(acc, peer, "mam-100", "alice", ["🔥", "👍"])
    assert length(reacted.reactions) == 2

    # Receipt & Displayed
    {:ok, deliv} = Store.mark_delivered(acc, peer, "s1")
    assert is_integer(deliv.delivered_at)
    {:ok, disp} = Store.mark_displayed(acc, peer, "s1")
    assert is_integer(disp.displayed_at)

    # FTS5 search finds updated body
    hits = Store.search_messages("blazingly", %{account: acc, peer: peer})
    assert Enum.any?(hits, &(&1.id == m1.id))

    # Retract hides from search
    {:ok, retracted} = Store.apply_retract(acc, peer, "s1", "bob", "typo")
    assert retracted.retracted == true
    assert Store.search_messages("blazingly", %{account: acc, peer: peer}) == []

    # Mark read clears unread
    Store.mark_read(acc, peer)
    refute Enum.any?(Store.unread_summary().conversations, &(&1.account == acc and &1.peer == peer))
  end

  test "Store unread_summary includes conversation type and sorts stably by account, peer" do
    acc = "u-sort@example.org"
    dm = "dm@example.org"
    room_no_mention = "alpha@conference.example.org"
    room_mention = "zeta@conference.example.org"

    for i <- 1..3 do
      {:inserted, _} =
        Store.insert_message(
          %{
            account: acc,
            peer: dm,
            type: "chat",
            direction: "in",
            sender_nick: "dm",
            stanza_id: "dm-#{i}",
            body: "hello #{i}",
            timestamp: 1_700_001_000 + i
          },
          count_unread: true
        )
    end

    {:inserted, _} =
      Store.insert_message(
        %{
          account: acc,
          peer: room_no_mention,
          type: "groupchat",
          direction: "in",
          sender_nick: "alice",
          server_id: "rnm-1",
          body: "hi room",
          timestamp: 1_700_001_010
        },
        count_unread: true
      )

    {:inserted, _} =
      Store.insert_message(
        %{
          account: acc,
          peer: room_mention,
          type: "groupchat",
          direction: "in",
          sender_nick: "bob",
          server_id: "rm-1",
          body: "ping you",
          timestamp: 1_700_001_020
        },
        count_unread: true,
        mention: true
      )

    convs =
      Store.unread_summary().conversations
      |> Enum.filter(&(&1.account == acc))

    assert Enum.map(convs, &{&1.peer, &1.type, &1.mentions, &1.count}) == [
             {room_no_mention, "groupchat", 0, 1},
             {dm, "chat", 0, 3},
             {room_mention, "groupchat", 1, 1}
           ]

    Store.mark_read(acc, dm)
    Store.mark_read(acc, room_no_mention)
    Store.mark_read(acc, room_mention)
  end

  test "Protocol validates frames and SocketServer serves hello + RPC without closing on bad JSON", %{sock: sock_path} do
    start_supervised!({SocketServer, socket_path: sock_path})

    {:ok, client} =
      :gen_tcp.connect({:local, String.to_charlist(sock_path)}, 0, [:binary, {:packet, :line}, active: false], 2_000)

    # First line is hello
    {:ok, hello_line} = :gen_tcp.recv(client, 0, 2_000)
    hello = :json.decode(hello_line)
    assert hello["hello"] == "romacs-jabber"
    assert hello["version"] == [1, 0]
    assert is_list(hello["capabilities"])
    assert is_binary(hello["db"])

    # Bad JSON returns error and keeps socket open
    :ok = :gen_tcp.send(client, "not json\n")
    {:ok, err_line} = :gen_tcp.recv(client, 0, 2_000)
    err = :json.decode(err_line)
    assert err["error"]["data"]["kind"] == "parse_error"

    # Valid RPC still works on the same socket
    req = :json.encode(%{"jsonrpc" => "2.0", "id" => 7, "method" => "accounts.status", "params" => %{}})
    :ok = :gen_tcp.send(client, [req, "\n"])
    {:ok, resp_line} = :gen_tcp.recv(client, 0, 2_000)
    resp = :json.decode(resp_line)
    assert resp["id"] == 7
    assert is_list(resp["result"]["accounts"])

    :gen_tcp.close(client)
    assert {:error, -32600, "frame_too_large", _, nil} = Protocol.decode_request(String.duplicate("x", 1_048_577))
  end
end
