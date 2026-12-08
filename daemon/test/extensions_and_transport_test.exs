defmodule RomacsJabber.ExtensionsAndTransportTest do
  use ExUnit.Case, async: true

  alias RomacsJabber.{Protocol, Store}
  alias RomacsJabber.Account.{Session, State}
  alias RomacsJabber.Services.SafeHttp
  alias RomacsJabber.XMPP.{Caps, CryptoPipeline, NS, SCRAM, Socks5, StanzaBuild, StanzaParse, StreamManagement, Transport, XData, XML}
  alias RomacsJabber.XMPP.Ext.{Avatars, Blocking, Bookmarks, Disco, FormsServices, Info, Mam, Messages, Muc, Presence, Roster}

  describe "SCRAM & Socks5 & Transport" do
    test "SCRAM prefers SHA-512 > SHA-256 > SHA-1 > PLAIN" do
      assert {:ok, "SCRAM-SHA-512"} == SCRAM.choose_mechanism(["PLAIN", "SCRAM-SHA-256", "SCRAM-SHA-512"])
      {first_b64, st} = SCRAM.client_first(:sha512, "alice", "secret", "nonce123")
      assert Base.decode64!(first_b64) == "n,,n=alice,r=nonce123"
      assert st.alg == :sha512
    end

    test "Socks5 encodes domain connect request and rejects >255 byte hosts" do
      assert {:ok, <<5, 1, 0, 3, 11, "example.org", 5222::16>>} = Socks5.encode_connect_request("example.org", 5222)
      assert {:error, :host_too_long} = Socks5.encode_connect_request(String.duplicate("a", 256), 5222)
    end

    test "Transport bypasses SRV lookup when proxy is configured" do
      targets = Transport.resolve_targets("example.org", %{proxy: %{type: "socks5", host: "127.0.0.1", port: 9050}})
      assert targets == [%{host: "example.org", port: 5222, mode: :starttls}]
    end
  end

  describe "StreamManagement (XEP-0198)" do
    test "tracks outbound stanzas, enforces capacity backpressure, validates acks, handles wraparound, and replays unacked" do
      sm = StreamManagement.new() |> StreamManagement.enable("sm-1")
      {:ok, sm} = StreamManagement.track_out(sm, "<m1/>")
      {:ok, sm} = StreamManagement.track_out(sm, "<m2/>")
      {:ok, sm} = StreamManagement.track_out(sm, "<m3/>")
      assert sm.out_h == 3
      assert sm.unacked_count == 3

      assert {:error, :invalid_handled} = StreamManagement.ack(sm, 4)
      assert {:ok, sm2} = StreamManagement.ack(sm, 1)
      assert sm2.unacked_count == 2

      assert {:ok, sm3, ["<m2/>", "<m3/>"]} = StreamManagement.resume(sm2, 1)
      assert sm3.resumed == true

      # Capacity backpressure refuses to evict unacked stanzas
      full = %{sm3 | unacked_count: StreamManagement.max_unacked()}
      assert {:error, :queue_full} = StreamManagement.track_out(full, "<overflow/>")

      # Wraparound near 2^32
      near_max = %StreamManagement{enabled: true, sm_id: "sm-2", out_h: 1, last_acked_h: 4_294_967_295, unacked: :queue.from_list([{0, "<a/>"}, {1, "<b/>"}]), unacked_count: 2}
      assert {:ok, wrapped} = StreamManagement.ack(near_max, 0)
      assert wrapped.unacked_count == 1
    end
  end

  describe "Entity Capabilities (XEP-0115)" do
    test "matches XEP-0115 section 5.2 verification string test vector" do
      identities = [%{category: "client", type: "pc", lang: "", name: "Exodus 0.9.1"}]

      features = [
        "http://jabber.org/protocol/caps",
        "http://jabber.org/protocol/disco#info",
        "http://jabber.org/protocol/disco#items",
        "http://jabber.org/protocol/muc"
      ]

      assert Caps.compute_ver(identities, features) == "QgayPKawpkPSDYmwT/WM94uAlu0="
    end

    test "Protocol.capabilities automatically includes extension RPC methods" do
      caps = Protocol.capabilities()
      assert "muc.config_get" in caps
      assert "ahc.execute" in caps
      assert "threads.list" in caps
      assert "info.ping" in caps
      assert "avatar.publish" in caps
    end
  end

  describe "XData (XEP-0004)" do
    test "parses forms, normalizes values, and builds submit XML" do
      xml_str = """
      <x xmlns='jabber:x:data' type='form'>
        <title>Room Config</title>
        <instructions>Configure room</instructions>
        <field var='FORM_TYPE' type='hidden'><value>http://jabber.org/protocol/muc#roomconfig</value></field>
        <field var='muc#roomconfig_roomname' type='text-single' label='Name'><value>Dev</value><required/></field>
        <field var='muc#roomconfig_publicroom' type='boolean' label='Public'><value>true</value></field>
        <field var='muc#roomconfig_whois' type='list-single' label='Whois'>
          <value>moderators</value>
          <option label='Moderators'><value>moderators</value></option>
          <option label='Anyone'><value>anyone</value></option>
        </field>
      </x>
      """

      {:ok, node} = Saxy.SimpleForm.parse_string(xml_str)
      form = XData.parse(node)
      assert form.title == "Room Config"
      assert form.instructions == ["Configure room"]
      assert length(form.fields) == 4
      pub = Enum.find(form.fields, &(&1.var == "muc#roomconfig_publicroom"))
      assert pub.values == ["1"]

      submit = XData.build_submit([%{"var" => "muc#roomconfig_roomname", "values" => ["New Name"]}])
      assert XML.attr(submit, "type") == "submit"
      assert XML.encode(submit) =~ "New Name"
    end
  end

  describe "CryptoPipeline (XEP-0380 EME seam)" do
    test "tags incoming EME and untagged encrypted stanzas without failing" do
      xml_str = """
      <message from='alice@example.org/p' to='bob@example.org' type='chat' id='e1'>
        <encryption xmlns='urn:xmpp:eme:0' namespace='eu.siacs.conversations.axolotl' name='OMEMO'/>
        <body>I sent you an OMEMO encrypted message</body>
      </message>
      """

      {:ok, node} = Saxy.SimpleForm.parse_string(xml_str)
      parsed = StanzaParse.message(node, "bob@example.org")
      enriched = CryptoPipeline.decrypt(node, parsed, State.new("bob@example.org"))
      assert enriched.encryption == %{namespace: "eu.siacs.conversations.axolotl", name: "OMEMO"}
    end
  end

  describe "MUC state edge cases & extensions" do
    test "Prosody bare-room unavailable presence does not mark us departed" do
      st =
        State.new("me@example.org")
        |> State.ensure_room("dev@conference.example.org", "me", "secret")

      # Self join
      join_p = %{bare_jid: "dev@conference.example.org", resource: "me", type: "available", show: "online", status: nil, muc: %{self: true, statuses: ["110"], role: "moderator", affiliation: "owner", jid: "me@example.org/r", nick: nil}}
      {st, room} = State.apply_muc_presence(st, join_p)
      assert room.joined == true

      # Prosody bare-room unavailable presence for an absent affiliated member (resource == nil)
      absent_p = %{bare_jid: "dev@conference.example.org", resource: nil, type: "unavailable", show: "offline", status: nil, muc: %{self: false, statuses: [], role: "none", affiliation: "member", jid: "absent@example.org", nick: nil}}
      {st, room2} = State.apply_muc_presence(st, absent_p)
      assert room2.joined == true
      assert Map.has_key?(room2.participants, "me")

      # Nick change (303)
      nick_p = %{bare_jid: "dev@conference.example.org", resource: "me", type: "unavailable", show: "offline", status: nil, muc: %{self: true, statuses: ["110", "303"], role: "moderator", affiliation: "owner", jid: "me@example.org/r", nick: "me2"}}
      {st, room3} = State.apply_muc_presence(st, nick_p)
      assert room3.nick == "me2"
      assert Map.has_key?(room3.participants, "me2")

      # Explicit leave clears remembered password
      st_left = State.leave_room(st, "dev@conference.example.org")
      refute Map.has_key?(st_left.muc.passwords, "dev@conference.example.org")
    end

    test "MUC private messages preserve full occupant JID" do
      rooms = %{"dev@conference.example.org" => %{jid: "dev@conference.example.org", nick: "me", joined: true, participants: %{}}}
      pm_xml = "<message from='dev@conference.example.org/alice' to='me@example.org/r' type='chat' id='pm1'><body>secret psst</body></message>"
      {:ok, node} = Saxy.SimpleForm.parse_string(pm_xml)
      m = StanzaParse.message(node, "me@example.org", rooms)
      assert m.is_muc_pm == true
      assert m.peer == "dev@conference.example.org/alice"
      assert m.sender_nick == "alice"
    end

    test "Ext.Messages handles XEP-0301 RTT new, edit, erase, and cancel" do
      st = State.new("me@example.org")

      {:ok, n1} = Saxy.SimpleForm.parse_string("<message from='alice@example.org/r' to='me@example.org' type='chat'><rtt xmlns='urn:xmpp:rtt:0' seq='10' event='new'><t>hel</t></rtt></message>")
      p1 = StanzaParse.message(n1, "me@example.org")
      {:handled, st, [{:publish, "rtt.updated", ev1}]} = Messages.handle_message(n1, p1, st)
      assert ev1.text == "hel"

      {:ok, n2} = Saxy.SimpleForm.parse_string("<message from='alice@example.org/r' to='me@example.org' type='chat'><rtt xmlns='urn:xmpp:rtt:0' seq='11' event='edit'><t>lo!</t><e n='1'/></rtt></message>")
      p2 = StanzaParse.message(n2, "me@example.org")
      {:handled, st, [{:publish, "rtt.updated", ev2}]} = Messages.handle_message(n2, p2, st)
      assert ev2.text == "hello"

      {:ok, n3} = Saxy.SimpleForm.parse_string("<message from='alice@example.org/r' to='me@example.org' type='chat'><rtt xmlns='urn:xmpp:rtt:0' seq='12' event='cancel'/></message>")
      p3 = StanzaParse.message(n3, "me@example.org")
      {:handled, _st, [{:publish, "rtt.updated", ev3}]} = Messages.handle_message(n3, p3, st)
      assert ev3.text == nil
    end

    test "Ext.Info responds to ping, version, time, and last activity IQs" do
      st = State.new("me@example.org")

      for {tag, ns} <- [{"ping", NS.ping()}, {"query", NS.version()}, {"time", NS.time()}, {"query", NS.last_activity()}] do
        iq = StanzaBuild.iq("get", "iq1", "me@example.org", [XML.elem(tag, [{"xmlns", ns}])])
        {:handled, ^st, [{:send_stanza, reply}]} = Info.handle_iq(iq, st)
        assert XML.attr(reply, "type") == "result"
      end
    end

    test "Ext.Disco advertises aggregated features from all extensions" do
      st = State.new("me@example.org")
      iq = StanzaBuild.disco_info_get("d1", "me@example.org")
      {:handled, ^st, [{:send_stanza, reply}]} = Disco.handle_iq(iq, st)
      info = StanzaParse.disco_info(reply)
      assert NS.ping() in info.features
      assert NS.time() in info.features
      assert NS.rtt() in info.features
      assert NS.xdata() in info.features
      assert NS.muc() in info.features
      # Obsolete incoming XEP-0146 RC and unimplemented Jingle are not advertised
      refute NS.commands() in info.features
      refute NS.jingle() in info.features
    end

    test "Ext.FormsServices ignores obsolete incoming XEP-0146 remote control IQs" do
      st = State.new("me@example.org")
      iq = XML.elem("iq", [{"type", "set"}, {"id", "rc1"}, {"from", "me@example.org/x"}], [
        XML.elem("command", [{"xmlns", NS.commands()}, {"node", "http://jabber.org/protocol/rc#set-status"}])
      ])

      assert :pass == FormsServices.handle_iq(iq, st)
    end

    test "Security boundaries reject forged carbons, roster/block pushes, traversal avatar IDs, and unsafe URLs" do
      st = State.new("me@example.org")

      # S01: PEP avatar path traversal ID must be rejected
      bad_av_xml = """
      <message from='mallory@example.org' to='me@example.org/r'>
        <event xmlns='http://jabber.org/protocol/pubsub#event'>
          <items node='urn:xmpp:avatar:metadata'>
            <item id='../../etc/cron'><metadata xmlns='urn:xmpp:avatar:metadata'><info id='../../etc/cron' type='image/png'/></metadata></item>
          </items>
        </event>
      </message>
      """
      {:ok, bad_av} = Saxy.SimpleForm.parse_string(bad_av_xml)
      assert {:handled, ^st, []} = Avatars.handle_message(bad_av, StanzaParse.message(bad_av, "me@example.org"), st)

      # S02: Forged carbon from third party is dropped
      forged_carb = """
      <message from='mallory@example.org' to='me@example.org/r'>
        <received xmlns='urn:xmpp:carbons:2'>
          <forwarded xmlns='urn:xmpp:forward:0'>
            <message from='alice@example.org/r' to='me@example.org' type='chat' id='f1'><body>spoofed</body></message>
          </forwarded>
        </received>
      </message>
      """
      {:ok, fc_node} = Saxy.SimpleForm.parse_string(forged_carb)
      assert nil == StanzaParse.message(fc_node, "me@example.org")

      # S02: Forged roster & blocking pushes from third party are ignored
      forged_ros = XML.elem("iq", [{"type", "set"}, {"id", "r1"}, {"from", "mallory@example.org"}], [
        XML.elem("query", [{"xmlns", NS.roster()}], [XML.elem("item", [{"jid", "evil@example.org"}])])
      ])
      assert :pass == Roster.handle_iq(forged_ros, st)

      forged_blk = XML.elem("iq", [{"type", "set"}, {"id", "b1"}, {"from", "mallory@example.org"}], [
        XML.elem("block", [{"xmlns", NS.blocking()}], [XML.elem("item", [{"jid", "friend@example.org"}])])
      ])
      assert :pass == Blocking.handle_iq(forged_blk, st)

      # S02: Unsolicited MAM result without active query is dropped
      unsolicited_mam = """
      <message from='me@example.org' to='me@example.org/r'>
        <result xmlns='urn:xmpp:mam:2' queryid='unknown-qid' id='srv-1'>
          <forwarded xmlns='urn:xmpp:forward:0'>
            <message from='alice@example.org' to='me@example.org' type='chat' id='m1'><body>forged mam</body></message>
          </forwarded>
        </result>
      </message>
      """
      {:ok, mam_node} = Saxy.SimpleForm.parse_string(unsolicited_mam)
      mam_parsed = StanzaParse.message(mam_node, "me@example.org")
      assert {:handled, ^st, []} = Messages.handle_message(mam_node, mam_parsed, st)

      # S17: SafeHttp blocks loopback, private, link-local, CGNAT, ULA, and IPv4-mapped IPv6
      refute SafeHttp.public_ip?({127, 0, 0, 1})
      refute SafeHttp.public_ip?({10, 0, 0, 1})
      refute SafeHttp.public_ip?({172, 16, 0, 1})
      refute SafeHttp.public_ip?({192, 168, 1, 1})
      refute SafeHttp.public_ip?({169, 254, 169, 254})
      refute SafeHttp.public_ip?({100, 64, 0, 1})
      refute SafeHttp.public_ip?({0, 0, 0, 0, 0, 0, 0, 1})
      refute SafeHttp.public_ip?({0xFC00, 0, 0, 0, 0, 0, 0, 1})
      refute SafeHttp.public_ip?({0xFE80, 0, 0, 0, 0, 0, 0, 1})
      refute SafeHttp.public_ip?({0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001})
      assert SafeHttp.public_ip?({93, 184, 216, 34})

      # S19: Upload slot rejects http:// and strips non-allowlisted headers & newlines
      bad_slot = XML.elem("iq", [{"type", "result"}], [
        XML.elem("slot", [{"xmlns", NS.http_upload()}], [
          XML.elem("put", [{"url", "http://upload.example.org/a"}], []),
          XML.elem("get", [{"url", "https://upload.example.org/a"}], [])
        ])
      ])
      assert {:error, :insecure_upload_url} == StanzaParse.upload_slot(bad_slot)

      good_slot = XML.elem("iq", [{"type", "result"}], [
        XML.elem("slot", [{"xmlns", NS.http_upload()}], [
          XML.elem("put", [{"url", "https://upload.example.org/a"}], [
            XML.elem("header", [{"name", "Authorization"}], ["Bearer tok\r\nX-Bad: 1"]),
            XML.elem("header", [{"name", "Host"}], ["evil.example.org"])
          ]),
          XML.elem("get", [{"url", "https://upload.example.org/a"}], [])
        ])
      ])
      assert {:ok, %{headers: [{"Authorization", "Bearer tokX-Bad: 1"}]}} = StanzaParse.upload_slot(good_slot)

      # S15: vCard patch preserves PHOTO, ADR, MIDDLE, and unknown tags
      existing_vc = XML.elem("vCard", [{"xmlns", NS.vcard()}], [
        XML.elem("FN", [], ["Alice"]),
        XML.elem("NICKNAME", [], ["oldnick"]),
        XML.elem("N", [], [XML.elem("FAMILY", [], ["Smith"]), XML.elem("MIDDLE", [], ["Marie"])]),
        XML.elem("PHOTO", [], [XML.elem("TYPE", [], ["image/png"]), XML.elem("BINVAL", [], ["AAAA"])]),
        XML.elem("ADR", [], [XML.elem("CTRY", [], ["GR"])]),
        XML.elem("X-CUSTOM", [], ["keepme"])
      ])
      patched = Info.patch_vcard(existing_vc, %{"nickname" => "newnick"})
      encoded = XML.encode(patched)
      assert encoded =~ "<NICKNAME>newnick</NICKNAME>"
      assert encoded =~ "<PHOTO>"
      assert encoded =~ "<ADR>"
      assert encoded =~ "<MIDDLE>Marie</MIDDLE>"
      assert encoded =~ "<X-CUSTOM>keepme</X-CUSTOM>"
    end

    test "Ext.Blocking handles block/unblock server push IQs" do
      st = State.new("me@example.org")
      blk_iq = XML.elem("iq", [{"type", "set"}, {"id", "b1"}], [
        XML.elem("block", [{"xmlns", NS.blocking()}], [XML.elem("item", [{"jid", "spam@example.org"}])])
      ])

      {:handled, st2, _} = Blocking.handle_iq(blk_iq, st)
      assert "spam@example.org" in st2.blocking.blocked

      unblk_iq = XML.elem("iq", [{"type", "set"}, {"id", "b2"}], [
        XML.elem("unblock", [{"xmlns", NS.blocking()}], [XML.elem("item", [{"jid", "spam@example.org"}])])
      ])

      {:handled, st3, _} = Blocking.handle_iq(unblk_iq, st2)
      refute "spam@example.org" in st3.blocking.blocked
    end

    test "Ext.Bookmarks parses PEP push updates and retractions" do
      st = State.new("me@example.org")

      ev_xml = """
      <message from='me@example.org' to='me@example.org/r'>
        <event xmlns='http://jabber.org/protocol/pubsub#event'>
          <items node='urn:xmpp:bookmarks:1'>
            <item id='dev@conference.example.org'>
              <conference xmlns='urn:xmpp:bookmarks:1' name='Dev' autojoin='true'><nick>me</nick></conference>
            </item>
          </items>
        </event>
      </message>
      """

      {:ok, node} = Saxy.SimpleForm.parse_string(ev_xml)
      parsed = StanzaParse.message(node, "me@example.org")
      {:handled, st2, _} = Bookmarks.handle_message(node, parsed, st)
      assert [%{jid: "dev@conference.example.org", name: "Dev", autojoin: true, nick: "me"}] = st2.bookmarks.items
    end

    test "Account.Session lifecycle and Mam/Presence state updates work on real State structs" do
      acc = "lifecycle-#{System.unique_integer([:positive])}@example.org"
      {:ok, pid} = Session.start_link(%{jid: acc, password: "secret"})
      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

      Session.on_connecting(acc)
      snap1 = Session.snapshot(acc)
      assert snap1.connection.status == :connecting

      Session.on_sm_state(acc, true, false)
      snap2 = Session.snapshot(acc)
      assert snap2.connection.sm_enabled == true

      Session.on_resumed(acc)
      snap3 = Session.snapshot(acc)
      assert snap3.connection.status == :connected
      assert snap3.connection.sm_resumed == true

      Session.on_disconnected(acc, "test_drop", true)
      snap4 = Session.snapshot(acc)
      assert snap4.connection.status == :disconnected
      assert snap4.connection.error == "test_drop"

      # Pure state helpers on struct
      st =
        State.new(acc)
        |> State.put_roster_items([%{jid: "bob@example.org", name: "Bob", subscription: "both", ask: nil, groups: ["Dev"]}])
        |> State.put_pending_subscription("carol@example.org", %{from: "carol@example.org"})
        |> State.delete_pending_subscription("carol@example.org")
        |> State.apply_contact_presence(%{bare_jid: "bob@example.org", resource: "r1", type: "available", show: "online", status: "hi", priority: 5})

      assert State.best_presence(st, "bob@example.org").show == "online"

      {:reply, {:ok, %{ok: true}}, st2, _} = Presence.handle_rpc("presence.set", %{"show" => "away", "status" => "brb"}, self(), st)
      assert st2.presence.show == "away"

      {st3, _effs} = Mam.start_sync(st2, nil, 20, 2)
      assert st3.mam.syncing == true
      [qid] = Map.keys(st3.mam.queries)
      st4 = Mam.bump_fetched(st3, qid)
      assert st4.mam.queries[qid].fetched == 1
    end

    test "Ext.Avatars ignores MUC occupant presences and Ext.Muc coalesces pre-join bursts" do
      room = "big@conference.example.org"
      st = State.new("me@example.org") |> State.ensure_room(room, "me")

      # MUC occupant presence with vCard photo hash must NOT trigger avatar fetch on bare room JID
      occ = %{bare_jid: room, resource: "other", type: "available", show: "online", status: nil, avatar_hash: "abc123", muc: %{self: false, statuses: [], role: "participant", affiliation: "none", jid: nil, nick: nil}}
      assert :pass == Avatars.handle_presence(nil, occ, st)

      # Pre-join occupant presence should update state without publishing muc.state yet
      {:handled, st1, effs1} = Muc.handle_presence(nil, occ, st)
      assert effs1 == []
      assert Map.has_key?(st1.muc.rooms[room].participants, "other")

      # Self presence (110) immediately publishes the full muc.state
      self_p = %{bare_jid: room, resource: "me", type: "available", show: "online", status: nil, muc: %{self: true, statuses: ["110"], role: "participant", affiliation: "member", jid: "me@example.org/r", nick: nil}}
      {:handled, st2, effs2} = Muc.handle_presence(nil, self_p, st1)
      assert Enum.any?(effs2, &match?({:publish, "muc.state", %{room: ^room, joined: true}}, &1))

      # Post-join occupant presence schedules a debounced flush rather than spamming
      occ2 = %{occ | resource: "later"}
      {:handled, _st3, effs3} = Muc.handle_presence(nil, occ2, st2)
      assert [{:schedule, {:muc_state_flush, ^room}, _ms}] = effs3
    end
  end

  describe "Store Threads, Atomic Reactions & Importer" do
    test "persists XEP-0201 thread hierarchy, titles, and filters messages by thread" do
      acc = "thr-acc@example.org"
      peer = "room@conference.example.org"

      {:inserted, _} =
        Store.insert_message(%{
          account: acc,
          peer: peer,
          type: "groupchat",
          direction: "in",
          sender_nick: "alice",
          stanza_id: "tm1",
          body: "Thread root message",
          thread_id: "t-root",
          timestamp: 1_700_002_000
        })

      {:inserted, _} =
        Store.insert_message(%{
          account: acc,
          peer: peer,
          type: "groupchat",
          direction: "out",
          sender_nick: "me",
          stanza_id: "tm2",
          body: "Child thread reply",
          thread_id: "t-child",
          thread_parent_id: "t-root",
          timestamp: 1_700_002_010
        })

      t = Store.set_thread_title(acc, peer, "t-root", "Architecture Discussion")
      assert t.title == "Architecture Discussion"
      assert t.message_count == 1
      assert t.root_preview == "Thread root message"

      threads = Store.list_threads(acc, peer)
      assert length(threads) == 2
      child = Enum.find(threads, &(&1.thread_id == "t-child"))
      assert child.parent_id == "t-root"

      only_root = Store.list_messages(acc, peer, nil, 50, "t-root")
      assert Enum.map(only_root.messages, & &1.stanza_id) == ["tm1"]
    end

    test "rejects stale out-of-order reaction snapshots" do
      acc = "react-acc@example.org"
      peer = "bob@example.org"

      {:inserted, _} =
        Store.insert_message(%{
          account: acc,
          peer: peer,
          type: "chat",
          direction: "out",
          stanza_id: "rs1",
          body: "hello",
          timestamp: 1_700_003_000
        })

      assert {:ok, updated} = Store.set_reactions(acc, peer, "rs1", peer, ["🔥"], 200)
      assert [%{emoji: "🔥"}] = updated.reactions
      assert :stale == Store.set_reactions(acc, peer, "rs1", peer, ["👎"], 150)
    end

    test "composite (timestamp, id) paging includes backfilled older messages with higher row IDs" do
      acc = "page-acc@example.org"
      peer = "friend@example.org"

      {:inserted, m_new} = Store.insert_message(%{account: acc, peer: peer, type: "chat", direction: "in", stanza_id: "p-new", body: "newest", timestamp: 2000})
      # Backfill an older message AFTER inserting the newer one (higher row id, earlier timestamp)
      {:inserted, m_old} = Store.insert_message(%{account: acc, peer: peer, type: "chat", direction: "in", stanza_id: "p-old", body: "older backfill", timestamp: 1000})
      assert m_old.id > m_new.id

      page1 = Store.list_messages(acc, peer, nil, 1)
      assert Enum.map(page1.messages, & &1.stanza_id) == ["p-new"]
      assert page1.has_more == true

      page2 = Store.list_messages(acc, peer, m_new.id, 10)
      assert Enum.map(page2.messages, & &1.stanza_id) == ["p-old"]
    end

    test "imports upstream emacs-jabber singular message schema preserving metadata and deduping rows without wire IDs" do
      tmp = Path.join(System.tmp_dir!(), "rj-import-#{System.unique_integer([:positive])}.db")
      on_exit(fn -> File.rm_rf!(tmp) end)

      {:ok, conn} = Exqlite.Sqlite3.open(tmp)

      :ok =
        Exqlite.Sqlite3.execute(conn, """
        CREATE TABLE message (
          id INTEGER PRIMARY KEY,
          stanza_id TEXT,
          server_id TEXT,
          account TEXT NOT NULL,
          peer TEXT NOT NULL,
          resource TEXT,
          occupant_id TEXT,
          direction TEXT NOT NULL,
          type TEXT,
          body TEXT,
          timestamp INTEGER NOT NULL,
          edited INTEGER DEFAULT 0,
          retracted INTEGER NOT NULL DEFAULT 0,
          retracted_by TEXT,
          retraction_reason TEXT,
          thread_id TEXT,
          thread_parent_id TEXT,
          origin_id TEXT
        )
        """)

      :ok =
        Exqlite.Sqlite3.execute(conn, """
        INSERT INTO message (id, stanza_id, account, peer, resource, direction, type, body, timestamp, edited, retracted)
        VALUES
          (1, 'imp-1', 'imp@example.org', 'friend@example.org', 'alice', 'in', 'chat', 'Edited history', 1700004000, 1, 0),
          (2, NULL, 'imp@example.org', 'friend@example.org', 'alice', 'in', 'chat', 'No wire id message', 1700004010, 0, 0),
          (3, NULL, 'imp@example.org', 'friend@example.org', 'alice', 'in', 'chat', 'No wire id message', 1700004010, 0, 0),
          (4, 'imp-3', 'imp@example.org', 'friend@example.org', 'alice', 'in', 'chat', 'Gone', 1700004020, 0, 1)
        """)

      Exqlite.Sqlite3.close(conn)

      assert {:ok, %{inserted: 4, skipped: 0}} = Store.import_emacs_jabber(tmp)
      assert {:ok, %{inserted: 0, skipped: 4}} = Store.import_emacs_jabber(tmp)

      res = Store.list_messages("imp@example.org", "friend@example.org")
      assert length(res.messages) == 4
      assert Enum.at(res.messages, 0).edited == true
      assert Enum.at(res.messages, 1).body == "No wire id message"
      assert Enum.at(res.messages, 2).body == "No wire id message"
      assert Enum.at(res.messages, 3).retracted == true
    end
  end

  describe "Sol Round 2 hardening regressions" do
    test "SCRAM.verify_server_final rejects unexpected shapes cleanly" do
      {_first, scram} = RomacsJabber.XMPP.SCRAM.client_first(:sha256, "alice", "secret")
      assert {:error, :unexpected_success} = RomacsJabber.XMPP.SCRAM.verify_server_final(scram, "not-a-challenge")
    end

    test "Ext.Blocking rejects non-string jid instead of unblocking all" do
      s = %{State.new("me@example.org") | connection: %{status: :connected, sm_enabled: false, sm_resumed: false, csi_supported: false, error: nil}}
      assert {:reply, {:error, :invalid_params}, _, []} = Blocking.handle_rpc("blocking.unblock", %{"jid" => 123}, self(), s)
      assert {:reply, {:error, :invalid_params}, _, []} = Blocking.handle_rpc("blocking.unblock", %{"jid" => ["a"]}, self(), s)
      assert {:noreply, _, [{:send_iq, _, _, _}]} = Blocking.handle_rpc("blocking.unblock", %{}, self(), s)
    end

    test "Ext.Bookmarks serializes concurrent XEP-0049 private XML saves" do
      s = %{
        State.new("me@example.org")
        | connection: %{status: :connected, sm_enabled: false, sm_resumed: false, csi_supported: false, error: nil},
          bookmarks: %{items: [], backend: :private, private_busy: false, private_stale: false, private_queue: []}
      }

      assert {:noreply, s1, [{:send_iq, _, _, {:cb_with_err, cb1}, _}]} =
               Bookmarks.handle_rpc("bookmarks.set", %{"jid" => "r1@conf.example.org", "name" => "R1"}, {self(), make_ref()}, s)

      # Second concurrent write queues instead of overwriting the first in flight
      {:noreply, s2, []} =
        Bookmarks.handle_rpc("bookmarks.set", %{"jid" => "r2@conf.example.org", "name" => "R2"}, {self(), make_ref()}, s1)

      assert length(s2.bookmarks.private_queue) == 1
      # Completing first write drains second and includes BOTH bookmarks
      {s3, effs3} = cb1.(s2, {:ok, XML.elem("iq", [{"type", "result"}])})
      assert Enum.any?(effs3, fn
               {:send_iq, _, iq, _, _} -> String.contains?(XML.encode(iq), "r1@conf.example.org") and String.contains?(XML.encode(iq), "r2@conf.example.org")
               _ -> false
             end)
      assert s3.bookmarks.private_queue == []
    end

    test "Ext.Info vcard.set aborts on non-item-not-found GET error without sending SET" do
      s = %{State.new("me@example.org") | connection: %{status: :connected, sm_enabled: false, sm_resumed: false, csi_supported: false, error: nil}}
      {:noreply, s1, [{:send_iq, _, _, {:cb_iq, cb_get}, _}]} =
        Info.handle_rpc("vcard.set", %{"vcard" => %{"full_name" => "Alice"}}, {self(), make_ref()}, s)

      {_s2, effs_err} = cb_get.(s1, {:error, "remote-server-timeout"})
      refute Enum.any?(effs_err, &match?({:send_iq, _, _, _, _}, &1))
      assert Enum.any?(effs_err, &match?({:reply, _, {:error, "remote-server-timeout"}}, &1))

      not_found_iq =
        XML.elem("iq", [{"type", "error"}], [
          XML.elem("error", [{"type", "cancel"}], [XML.elem("item-not-found", [{"xmlns", NS.stanzas()}])])
        ])

      {_s3, effs_notfound} = cb_get.(s1, {:error_iq, not_found_iq, "item-not-found"})
      assert Enum.any?(effs_notfound, &match?({:send_iq, _, _, _, _}, &1))
    end

    test "Ext.Muc ignores delayed unavailable echo for left room" do
      s = State.new("me@example.org") |> State.ensure_room("room@conf.example.org", "me") |> State.leave_room("room@conf.example.org")
      echo = %{bare_jid: "room@conf.example.org", resource: "me", type: "unavailable", show: "offline", status: nil, muc: %{self: true, statuses: ["110"]}}
      assert {:handled, s2, []} = Muc.handle_presence(XML.elem("presence", []), echo, s)
      refute Map.has_key?(s2.muc.rooms, "room@conf.example.org")
    end

    test "Store.Messages requires matching occupant_id when stored and verified room server_id on moderation" do
      acc = "occ@example.org"
      room = "r@conf.example.org"

      # Legacy/unverified server_id must NOT be accepted for moderation until authoritative backfill verifies it
      {:inserted, _} =
        Store.insert_message(%{
          account: acc, peer: room, type: "groupchat", direction: "in",
          sender_nick: "bob", occupant_id: "occ-real", server_id: "unverified-legacy", origin_id: "orig-1",
          body: "hello", timestamp: 1_700_005_000
        })

      assert :not_found = Store.apply_retract(acc, room, "unverified-legacy", room, "spam", moderate: true)

      # Authoritative verified room echo repairs the unverified legacy server_id
      {:duplicate, _} =
        Store.insert_message(%{
          account: acc, peer: room, type: "groupchat", direction: "in",
          sender_nick: "bob", occupant_id: "occ-real", server_id: "srv-1", server_id_verified: true, origin_id: "orig-1",
          body: "hello", timestamp: 1_700_005_000
        })

      assert {:error, :sender_mismatch} = Store.apply_edit(acc, room, "srv-1", "spoof", sender_nick: "bob", occupant_id: nil)
      assert {:error, :sender_mismatch} = Store.apply_edit(acc, room, "srv-1", "spoof", sender_nick: "bob", occupant_id: "occ-other")
      assert {:ok, edited} = Store.apply_edit(acc, room, "srv-1", "legit", sender_nick: "bob", occupant_id: "occ-real")
      assert edited.body == "legit"

      # Moderation must match verified server_id, not client origin_id
      assert :not_found = Store.apply_retract(acc, room, "orig-1", room, "spam", moderate: true)
      assert {:ok, mod} = Store.apply_retract(acc, room, "srv-1", room, "spam", moderate: true)
      assert mod.retracted == true
    end

    test "Manager.configure rejects malformed proxy instead of falling back to direct TCP" do
      assert {:error, :invalid_proxy} =
               RomacsJabber.Account.Manager.configure([%{"jid" => "badproxy@example.org", "proxy" => %{"host" => "127.0.0.1", "port" => "bad"}}])
      assert {:error, :invalid_proxy} =
               RomacsJabber.Account.Manager.configure([%{"jid" => "badproxy2@example.org", "proxy" => false}])
    end

    test "SafeHttp enforces max_bytes on non-200 responses via pinned IP fetch" do
      {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(lsock)

      server =
        Task.async(fn ->
          {:ok, sock} = :gen_tcp.accept(lsock, 2_000)
          {:ok, _req} = :gen_tcp.recv(sock, 0, 2_000)
          big = String.duplicate("A", 2048)
          :ok = :gen_tcp.send(sock, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: #{byte_size(big)}\r\n\r\n" <> big)
          :gen_tcp.close(sock)
          :gen_tcp.close(lsock)
        end)

      uri = URI.parse("http://127.0.0.1:#{port}/err")
      deadline = System.monotonic_time(:millisecond) + 3_000
      assert {:error, {:body_too_large, 256}} = SafeHttp.fetch_pinned(uri, {127, 0, 0, 1}, 256, deadline)
      Task.await(server, 2_000)
    end

    test "SafeHttp rejects IPv6 special/NAT64 ranges and truncated Content-Length bodies" do
      refute SafeHttp.public_ip?({0x0064, 0xFF9B, 0, 0, 0, 0, 0x7F00, 1})
      refute SafeHttp.public_ip?({0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1})
      refute SafeHttp.public_ip?({0x2002, 0x7F00, 0x0001, 0, 0, 0, 0, 1})
      assert SafeHttp.public_ip?({0x2606, 0x4700, 0x4700, 0, 0, 0, 0, 0x1111})

      {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(lsock)

      server =
        Task.async(fn ->
          {:ok, sock} = :gen_tcp.accept(lsock, 2_000)
          {:ok, _req} = :gen_tcp.recv(sock, 0, 2_000)
          :ok = :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nshort")
          :gen_tcp.close(sock)
          :gen_tcp.close(lsock)
        end)

      uri = URI.parse("http://127.0.0.1:#{port}/trunc")
      deadline = System.monotonic_time(:millisecond) + 3_000
      assert {:error, :unexpected_eof} = SafeHttp.fetch_pinned(uri, {127, 0, 0, 1}, 1024, deadline)
      Task.await(server, 2_000)
    end

    test "Ext.Info checks structured item-not-found XML condition and serializes overlapping saves" do
      s = %{State.new("me@example.org") | connection: %{status: :connected, sm_enabled: false, sm_resumed: false, csi_supported: false, error: nil}}
      {:noreply, s1, [{:send_iq, _, _, {:cb_iq, cb1}, _}]} =
        Info.handle_rpc("vcard.set", %{"vcard" => %{"full_name" => "One"}}, {self(), make_ref()}, s)

      {:noreply, s2, []} =
        Info.handle_rpc("vcard.set", %{"vcard" => %{"nickname" => "Two"}}, {self(), make_ref()}, s1)

      bad_iq =
        XML.elem("iq", [{"type", "error"}], [
          XML.elem("error", [{"type", "modify"}], [
            XML.elem("bad-request", [{"xmlns", NS.stanzas()}]),
            XML.elem("text", [{"xmlns", NS.stanzas()}], ["item-not-found in prose"])
          ])
        ])

      {s3, effs3} = cb1.(s2, {:error_iq, bad_iq, "bad-request: item-not-found in prose"})
      assert Enum.any?(effs3, &match?({:reply, _, {:error, _}}, &1))
      assert Enum.any?(effs3, fn
               {:send_iq, _, iq, {:cb_iq, _}, _} -> XML.attr(iq, "type") == "get"
               _ -> false
             end)
      assert s3.extensions[:vcard_write].busy == true
    end

    test "Ext.Bookmarks marks stale on empty-queue timeout and refreshes before next write" do
      s = %{
        State.new("me@example.org")
        | connection: %{status: :connected, sm_enabled: false, sm_resumed: false, csi_supported: false, error: nil},
          bookmarks: %{items: [], backend: :private, private_busy: false, private_stale: false, private_queue: []}
      }

      {:noreply, s1, [{:send_iq, _, _, {:cb_with_err, cb1}, _}]} =
        Bookmarks.handle_rpc("bookmarks.set", %{"jid" => "r1@conf.example.org"}, {self(), make_ref()}, s)

      # Timeout with empty queue sets private_stale: true and clears busy
      {s_after_to, _} = cb1.(s1, {:error, :timeout})
      assert s_after_to.bookmarks.private_busy == false
      assert s_after_to.bookmarks.private_stale == true

      # Next bookmark write MUST issue a GET refresh first rather than overwriting with stale list
      {:noreply, s_next, effs_next} =
        Bookmarks.handle_rpc("bookmarks.set", %{"jid" => "r2@conf.example.org"}, {self(), make_ref()}, s_after_to)

      assert Enum.any?(effs_next, fn
               {:send_iq, _, iq, _, _} -> XML.attr(iq, "type") == "get"
               _ -> false
             end)
      assert length(s_next.bookmarks.private_queue) == 1

      # On disconnect, failing first SET settles queued callers and resets private_busy
      {:noreply, s2, []} =
        Bookmarks.handle_rpc("bookmarks.set", %{"jid" => "r2@conf.example.org"}, {self(), make_ref()}, s1)

      s2_disc = %{s2 | connection: %{s2.connection | status: :disconnected}}
      {s_disc, effs_disc} = cb1.(s2_disc, {:error, "disconnected"})
      assert s_disc.bookmarks.private_busy == false
      assert s_disc.bookmarks.private_queue == []
      refute Enum.any?(effs_disc, &match?({:send_iq, _, _, _, _}, &1))
      assert Enum.count(effs_disc, &match?({:reply, _, {:error, "disconnected"}}, &1)) == 2
    end

    test "Ext.Muc ignores queued available presence after explicit leave and StanzaParse rejects occupant by" do
      s = State.new("me@example.org") |> State.ensure_room("room@conf.example.org", "me") |> State.leave_room("room@conf.example.org")
      avail = %{bare_jid: "room@conf.example.org", resource: "bob", type: nil, show: "online", status: nil, muc: %{self: false, statuses: []}}
      assert {:handled, s2, []} = Muc.handle_presence(XML.elem("presence", []), avail, s)
      refute Map.has_key?(s2.muc.rooms, "room@conf.example.org")

      # Room moderation must reject occupant full JID `room@conf/evil` and accept ONLY exact bare room JID
      spoof_msg =
        XML.elem("message", [{"from", "room@conf.example.org/bob"}, {"type", "groupchat"}, {"id", "c1"}], [
          XML.elem("stanza-id", [{"xmlns", NS.sid()}, {"by", "room@conf.example.org/evil"}, {"id", "spoof-occ-sid"}]),
          XML.elem("stanza-id", [{"xmlns", NS.sid()}, {"by", "room@conf.example.org"}, {"id", "real-room-sid"}]),
          XML.elem("body", [], ["hi"])
        ])

      parsed = RomacsJabber.XMPP.StanzaParse.message(spoof_msg, "me@example.org", %{})
      assert parsed.server_id == "real-room-sid"
      assert parsed.server_id_verified == true

      occ_only =
        XML.elem("message", [{"from", "room@conf.example.org/bob"}, {"type", "groupchat"}, {"id", "c2"}], [
          XML.elem("stanza-id", [{"xmlns", NS.sid()}, {"by", "room@conf.example.org/evil"}, {"id", "spoof-occ-sid"}]),
          XML.elem("body", [], ["hi"])
        ])

      parsed2 = RomacsJabber.XMPP.StanzaParse.message(occ_only, "me@example.org", %{})
      assert parsed2.server_id == nil
      assert parsed2.server_id_verified == false

      s_conn = %{State.new("me@example.org") | connection: %{status: :connected, sm_enabled: false, sm_resumed: false, csi_supported: false, error: nil}}
      {:ok, prep} = RomacsJabber.XMPP.Ext.Messages.prepare_send(%{"peer" => "alice@example.org/phone", "body" => "hi"}, s_conn)
      assert XML.attr(prep.stanza, "to") == "alice@example.org/phone"
      assert prep.record.peer == "alice@example.org"
    end

    test "Ext.Messages scopes RTT ordering by rtt_session so reopened composers succeed" do
      s = %{State.new("me@example.org") | connection: %{status: :connected, sm_enabled: false, sm_resumed: false, csi_supported: false, error: nil}}
      {:reply, {:ok, %{ok: true}}, s1, [_]} =
        RomacsJabber.XMPP.Ext.Messages.handle_rpc("rtt.send", %{"peer" => "alice@example.org", "event" => "cancel", "rtt_session" => 1, "seq" => 5}, self(), s)

      # Stale reset in same session is dropped
      {:reply, {:ok, %{dropped: true}}, s2, []} =
        RomacsJabber.XMPP.Ext.Messages.handle_rpc("rtt.send", %{"peer" => "alice@example.org", "event" => "reset", "rtt_session" => 1, "seq" => 4, "text" => "stale"}, self(), s1)

      # Fresh reopened composer with rtt_session=2 and seq=1 succeeds
      {:reply, {:ok, %{ok: true}}, s3, [_]} =
        RomacsJabber.XMPP.Ext.Messages.handle_rpc("rtt.send", %{"peer" => "alice@example.org", "event" => "reset", "rtt_session" => 2, "seq" => 1, "text" => "new"}, self(), s2)

      # Restarted client connection (_client_id changes) with rtt_session=1, seq=1 succeeds
      {:reply, {:ok, %{ok: true}}, s4, [_]} =
        RomacsJabber.XMPP.Ext.Messages.handle_rpc("rtt.send", %{"_client_id" => "client-2", "peer" => "alice@example.org", "event" => "reset", "rtt_session" => 1, "seq" => 1, "text" => "after restart"}, self(), s3)

      # Switching back to an open composer (different token) succeeds with higher seq
      {:reply, {:ok, %{ok: true}}, s5, [_]} =
        RomacsJabber.XMPP.Ext.Messages.handle_rpc("rtt.send", %{"_client_id" => "client-2", "_client_seq" => 10, "peer" => "alice@example.org", "event" => "reset", "rtt_session" => 2, "seq" => 1, "text" => "thread composer"}, self(), s4)

      # Delayed earlier frame (_client_seq=9) from main composer (rtt_session=1) is dropped and does not reclaim active
      {:reply, {:ok, %{dropped: true}}, s6, []} =
        RomacsJabber.XMPP.Ext.Messages.handle_rpc("rtt.send", %{"_client_id" => "client-2", "_client_seq" => 9, "peer" => "alice@example.org", "event" => "reset", "rtt_session" => 1, "seq" => 2, "text" => "delayed main"}, self(), s5)
      assert s6.extensions[:out_rtt_seq]["alice@example.org"].active == {"client-2", "2"}

      # Suppressed cancel from inactive composer (rtt_session=1) does NOT advance client_seqs to block active composer
      {:reply, {:ok, %{ok: true}}, s7, []} =
        RomacsJabber.XMPP.Ext.Messages.handle_rpc("rtt.send", %{"_client_id" => "client-2", "_client_seq" => 12, "peer" => "alice@example.org", "event" => "cancel", "rtt_session" => 1, "seq" => 3}, self(), s6)
      {:reply, {:ok, %{ok: true}}, _s8, [_]} =
        RomacsJabber.XMPP.Ext.Messages.handle_rpc("rtt.send", %{"_client_id" => "client-2", "_client_seq" => 11, "peer" => "alice@example.org", "event" => "reset", "rtt_session" => 2, "seq" => 2, "text" => "still active"}, self(), s7)
    end

    test "Store.Messages corrects older author row on client-ID collision and keeps distinct verified room IDs" do
      {:ok, conn} = Exqlite.Sqlite3.open(":memory:")
      RomacsJabber.Store.Schema.migrate!(conn)

      {:inserted, alice1} =
        RomacsJabber.Store.Messages.insert(conn, %{
          account: "me@example.org", peer: "room@conf.example.org", type: "groupchat",
          direction: "in", sender_nick: "alice", occupant_id: "occ-alice",
          stanza_id: "dup-1", server_id: "srv-a1", server_id_verified: true,
          body: "alice first", timestamp: 1_700_000_010
        })

      {:inserted, bob1} =
        RomacsJabber.Store.Messages.insert(conn, %{
          account: "me@example.org", peer: "room@conf.example.org", type: "groupchat",
          direction: "in", sender_nick: "bob", occupant_id: "occ-bob",
          stanza_id: "dup-1", server_id: "srv-b1", server_id_verified: true,
          body: "bob first", timestamp: 1_700_000_011
        })

      # Even with 25 newer rows sharing the same client stanza_id, Alice's correction still finds Alice's row
      for i <- 1..25 do
        {:inserted, _} =
          RomacsJabber.Store.Messages.insert(conn, %{
            account: "me@example.org", peer: "room@conf.example.org", type: "groupchat",
            direction: "in", sender_nick: "bob", occupant_id: "occ-bob",
            stanza_id: "dup-1", server_id: "srv-b-#{i}", server_id_verified: true,
            body: "bob msg #{i}", timestamp: 1_700_000_020 + i
          })
      end

      {:ok, edited} =
        RomacsJabber.Store.Messages.apply_edit(conn, "me@example.org", "room@conf.example.org", "dup-1", "alice edited",
          sender_nick: "alice", occupant_id: "occ-alice")
      assert edited.id == alice1.id
      assert edited.body == "alice edited"
      assert RomacsJabber.Store.Messages.fetch(conn, bob1.id).body == "bob first"

      # Distinct verified room ID from same author reusing client stanza_id must be inserted, not discarded
      {:inserted, alice2} =
        RomacsJabber.Store.Messages.insert(conn, %{
          account: "me@example.org", peer: "room@conf.example.org", type: "groupchat",
          direction: "in", sender_nick: "alice", occupant_id: "occ-alice",
          stanza_id: "dup-1", server_id: "srv-a2", server_id_verified: true,
          body: "alice second", timestamp: 1_700_000_012
        })
      assert alice2.id != alice1.id
      Exqlite.Sqlite3.close(conn)
    end

    test "Bookmarks.on_connect keeps private_stale true until authoritative read completes" do
      s = %{State.new("me@example.org") | bookmarks: %{items: [%{jid: "r@conf.example.org", autojoin: true}], backend: :private, private_busy: false, private_stale: false, private_queue: []}}
      {s_conn, _effs} = RomacsJabber.XMPP.Ext.Bookmarks.on_connect(s)
      assert s_conn.bookmarks.private_stale == true

      # A write arriving before on_connect discovery finishes must issue a GET refresh first, never a blind SET
      s_ready = %{s_conn | connection: %{s_conn.connection | status: :connected}}
      {:noreply, _s2, [{:send_iq, _id, iq, _, _}]} =
        RomacsJabber.XMPP.Ext.Bookmarks.handle_rpc("bookmarks.set", %{"jid" => "new@conf.example.org"}, self(), s_ready)
      assert XML.attr(iq, "type") == "get"
    end

    test "Store.Messages does not backfill verified server_id onto another occupant's colliding client stanza_id" do
      {:ok, conn} = Exqlite.Sqlite3.open(":memory:")
      RomacsJabber.Store.Schema.migrate!(conn)

      {:inserted, alice_row} =
        RomacsJabber.Store.Messages.insert(conn, %{
          account: "me@example.org", peer: "room@conf.example.org", type: "groupchat",
          direction: "in", sender_nick: "alice", stanza_id: "shared-id-1",
          body: "alice msg", timestamp: 1_700_000_001
        })

      {:inserted, bob_row} =
        RomacsJabber.Store.Messages.insert(conn, %{
          account: "me@example.org", peer: "room@conf.example.org", type: "groupchat",
          direction: "in", sender_nick: "bob", occupant_id: "occ-bob",
          stanza_id: "shared-id-1", server_id: "srv-bob-1", server_id_verified: true,
          body: "bob msg", timestamp: 1_700_000_002
        })

      assert bob_row.id != alice_row.id
      # Moderating Bob's verified server_id must retract Bob, never Alice
      {:ok, retracted} = RomacsJabber.Store.Messages.apply_retract(conn, "me@example.org", "room@conf.example.org", "srv-bob-1", "mod", "spam", server_id_only: true)
      assert retracted.id == bob_row.id
      assert RomacsJabber.Store.Messages.fetch(conn, alice_row.id).retracted == false
      Exqlite.Sqlite3.close(conn)
    end

    test "Connection drops expired bounded send_stanza without touching the socket" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, server} = :gen_tcp.accept(listen, 1_000)

      state = %RomacsJabber.Account.Connection{
        account: "expired@example.org",
        phase: :ready,
        socket: {:tcp, client},
        sm: RomacsJabber.XMPP.StreamManagement.new()
      }

      past_deadline = System.monotonic_time(:millisecond) - 50
      {:noreply, next} = RomacsJabber.Account.Connection.handle_cast({:send_stanza, "<iq id='x' type='set'/>", past_deadline, nil}, state)
      assert next.phase == :ready
      assert {:error, :timeout} = :gen_tcp.recv(server, 0, 100)
      :gen_tcp.close(client)
      :gen_tcp.close(server)
      :gen_tcp.close(listen)
    end

    test "Ext.Avatars updates expected hash on cache hit so superseded in-flight fetch cannot overwrite" do
      hash_a = String.duplicate("a", 40)
      hash_b = String.duplicate("b", 40)
      s = %{State.new("me@example.org") | avatars: %{"bob@example.org" => %{hash: hash_a, path: "/tmp/a.png"}}}
      # First B is advertised (sets expected = B), then A is re-advertised (cache hit must reset expected = A)
      s1 = %{s | extensions: %{avatar_expected: %{"bob@example.org" => hash_b}}}
      pres_a = %{bare_jid: "bob@example.org", avatar_hash: hash_a, muc: nil}
      assert {:handled, s2, []} = RomacsJabber.XMPP.Ext.Avatars.handle_presence(XML.elem("presence", []), pres_a, s1)
      assert s2.extensions[:avatar_expected]["bob@example.org"] == hash_a
    end
  end
end
