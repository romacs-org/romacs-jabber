defmodule RomacsJabber.XmppCoreTest do
  use ExUnit.Case, async: true

  alias RomacsJabber.JID
  alias RomacsJabber.XMPP.{NS, SCRAM, StanzaBuild, StanzaParse, StreamParser, XML}

  describe "JID" do
    test "parses bare, full, and domain JIDs" do
      assert {:ok, j} = JID.parse("Alice@Chat.Example.org/Romacs")
      assert JID.bare(j) == "alice@chat.example.org"
      assert JID.full(j) == "alice@chat.example.org/Romacs"
      assert JID.domain(j) == "chat.example.org"
      assert JID.resource(j) == "Romacs"

      assert {:ok, d} = JID.parse("conference.chat.example.org")
      assert JID.bare(d) == "conference.chat.example.org"
      assert d.local == nil
      assert d.resource == nil

      assert {:error, :invalid_jid} = JID.parse("")
      assert {:error, :invalid_jid} = JID.parse("@domain.org")
    end
  end

  describe "StreamParser" do
    test "parses XMPP stream across arbitrary byte splits" do
      stream =
        "<?xml version='1.0'?>" <>
          "<stream:stream from='chat.example.org' id='abc' xmlns='jabber:client' xmlns:stream='http://etherx.jabber.org/streams' version='1.0'>" <>
          "<stream:features><starttls xmlns='urn:ietf:params:xml:ns:xmpp-tls'><required/></starttls></stream:features>" <>
          "<message from='alice@example.org/pc' to='bob@example.org' type='chat' id='m1'><body>Hello &amp; world!</body></message>" <>
          "</stream:stream>"

      # Feed 7 bytes at a time to stress chunk boundaries
      {events, _parser} =
        stream
        |> :binary.bin_to_list()
        |> Enum.chunk_every(7)
        |> Enum.map(&:binary.list_to_bin/1)
        |> Enum.reduce({[], StreamParser.new()}, fn chunk, {acc, p} ->
          {:ok, evs, next_p} = StreamParser.feed(p, chunk)
          {acc ++ evs, next_p}
        end)

      assert [{:stream_start, "stream:stream", _}, {:stanza, feat}, {:stanza, msg}, :stream_end] = events
      assert StanzaParse.stream_features(feat).starttls_required == true
      parsed = StanzaParse.message(msg, "bob@example.org")
      assert parsed.kind == :body
      assert parsed.body == "Hello & world!"
      assert parsed.peer == "alice@example.org"
      assert parsed.direction == "in"
    end
  end

  describe "SCRAM" do
    test "SCRAM-SHA-1 RFC 5802 vector" do
      {first_b64, st} = SCRAM.client_first(:sha, "user", "pencil", "fyko+d2lbbFgONRv9qkxdawL")
      assert Base.decode64!(first_b64) == "n,,n=user,r=fyko+d2lbbFgONRv9qkxdawL"

      server_first = "r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,s=QSXCR+Q6sek8bf92,i=4096"
      assert {:ok, final_b64, st2} = SCRAM.process_challenge(st, Base.encode64(server_first))

      assert Base.decode64!(final_b64) ==
               "c=biws,r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,p=v0X8v3Bz2T0CJGbJQyF0X+HI4Ts="

      server_final = Base.encode64("v=rmF9pqV8S7suAoZWja4dJRkFsKQ=")
      assert :ok == SCRAM.verify_server_final(st2, server_final)
      assert {:error, :server_signature_mismatch} == SCRAM.verify_server_final(st2, Base.encode64("v=AAAA"))
    end

    test "prefers SCRAM-SHA-256 over SHA-1 and PLAIN" do
      assert {:ok, "SCRAM-SHA-256"} == SCRAM.choose_mechanism(["PLAIN", "SCRAM-SHA-1", "SCRAM-SHA-256"])
      assert {:ok, "SCRAM-SHA-1"} == SCRAM.choose_mechanism(["PLAIN", "SCRAM-SHA-1"])
      assert {:ok, "PLAIN"} == SCRAM.choose_mechanism(["PLAIN"])
    end
  end

  describe "StanzaBuild and StanzaParse" do
    test "round-trips messages, replies, edits, reactions, retractions, and carbons" do
      msg_xml =
        StanzaBuild.message(%{
          id: "m42",
          to: "alice@example.org",
          type: "chat",
          body: "hello",
          reply_to_id: "m41",
          reply_to_jid: "alice@example.org",
          oob_url: "https://example.org/pic.png"
        })

      {:ok, parsed_xml} = Saxy.SimpleForm.parse_string(XML.encode(msg_xml))
      # Simulate incoming copy from alice
      {tag, attrs, kids} = parsed_xml
      incoming = {tag, [{"from", "alice@example.org/phone"}, {"to", "bob@example.org"} | Enum.reject(attrs, &(elem(&1, 0) == "to"))], kids}
      m = StanzaParse.message(incoming, "bob@example.org")
      assert m.kind == :body
      assert m.body == "hello"
      assert m.origin_id == "m42"
      assert m.reply_to_id == "m41"
      assert m.receipt_request == true
      assert [%{url: "https://example.org/pic.png"}] = m.oob

      # Retraction with fallback body still classifies as :retract
      ret = StanzaBuild.retract_message("alice@example.org", "chat", "m42")
      {rtag, rattrs, rkids} = ret
      ret_in = {rtag, [{"from", "alice@example.org/pc"} | rattrs], rkids}
      rm = StanzaParse.message(ret_in, "bob@example.org")
      assert rm.kind == :retract
      assert rm.retract_id == "m42"

      # Reactions
      react = StanzaBuild.reaction_message("alice@example.org", "chat", "m42", ["👍", "🔥"])
      {rt, ra, rk} = react
      rcm = StanzaParse.message({rt, [{"from", "alice@example.org/pc"} | ra], rk}, "bob@example.org")
      assert rcm.kind == :reactions
      assert rcm.reactions == %{target_id: "m42", emojis: ["👍", "🔥"]}
    end

    test "parses MAM forwarded result" do
      mam_xml = """
      <message to='bob@example.org'>
        <result xmlns='#{NS.mam()}' queryid='q1' id='srv-99'>
          <forwarded xmlns='#{NS.forward()}'>
            <delay xmlns='#{NS.delay()}' stamp='2026-12-07T06:00:00Z'/>
            <message xmlns='jabber:client' from='alice@example.org/m' to='bob@example.org' type='chat' id='orig-1'>
              <body>archived text</body>
            </message>
          </forwarded>
        </result>
      </message>
      """

      {:ok, node} = Saxy.SimpleForm.parse_string(mam_xml)
      m = StanzaParse.message(node, "bob@example.org")
      assert m.is_mam == true
      assert m.mam_query_id == "q1"
      assert m.server_id == "srv-99"
      assert m.body == "archived text"
      assert m.timestamp == 1_796_623_200
    end
  end
end
