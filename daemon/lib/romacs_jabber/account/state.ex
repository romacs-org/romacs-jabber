defmodule RomacsJabber.Account.State do
  @moduledoc """
  Pure in-memory domain state for one XMPP account, grouped into cohesive
  sub-maps (connection, presence, roster, MUC, discovery, bookmarks, blocking,
  MAM, avatars, typing/RTT, and extension-private state).
  """

  alias RomacsJabber.JID

  defstruct [
    :account,
    :jid,
    :full_jid,
    config: %{},
    connection: %{
      status: :disconnected,
      sm_enabled: false,
      sm_resumed: false,
      csi_supported: false,
      error: nil
    },
    presence: %{
      show: "online",
      status: nil,
      priority: 0,
      contacts: %{}
    },
    roster: %{
      items: %{},
      pending_subscriptions: %{}
    },
    muc: %{
      rooms: %{},
      passwords: %{},
      left: MapSet.new()
    },
    bookmarks: %{
      items: [],
      backend: :unknown,
      private_busy: false,
      private_stale: false,
      private_queue: []
    },
    discovery: %{
      upload_service: nil,
      muc_service: nil,
      search_service: nil,
      server_features: MapSet.new(),
      caps_cache: %{},
      entity_caps: %{}
    },
    blocking: %{
      blocked: [],
      synced: false
    },
    mam: %{
      syncing: false,
      queries: %{}
    },
    typing: %{},
    rtt: %{},
    avatars: %{},
    extensions: %{}
  ]

  @type t :: %__MODULE__{}

  @spec new(String.t(), map()) :: t()
  def new(account, config \\ %{}) do
    parsed =
      case JID.parse(config[:jid] || account) do
        {:ok, j} -> j
        _ -> %JID{local: nil, domain: account, resource: nil}
      end

    %__MODULE__{account: JID.bare(account), jid: parsed, config: config}
  end

  # Roster helpers

  @spec put_roster_items(t(), [map()]) :: t()
  def put_roster_items(state, items) do
    updated =
      Enum.reduce(items, state.roster.items, fn item, acc ->
        if item.subscription == "remove" do
          Map.delete(acc, item.jid)
        else
          Map.put(acc, item.jid, item)
        end
      end)

    %{state | roster: %{state.roster | items: updated}}
  end

  @spec put_pending_subscription(t(), String.t(), map()) :: t()
  def put_pending_subscription(state, jid, info) do
    pending = Map.put(state.roster.pending_subscriptions, jid, info)
    %{state | roster: %{state.roster | pending_subscriptions: pending}}
  end

  @spec delete_pending_subscription(t(), String.t()) :: t()
  def delete_pending_subscription(state, jid) do
    pending = Map.delete(state.roster.pending_subscriptions, jid)
    %{state | roster: %{state.roster | pending_subscriptions: pending}}
  end

  # Presence helpers

  @spec apply_contact_presence(t(), map()) :: t()
  def apply_contact_presence(state, %{bare_jid: bare, resource: res, type: type} = p) do
    resources = Map.get(state.presence.contacts, bare, %{})

    next_resources =
      if type in ["unavailable", "error"] do
        Map.delete(resources, res || "")
      else
        Map.put(resources, res || "", %{
          resource: res,
          show: p.show,
          status: p.status,
          priority: p.priority,
          caps: p[:caps],
          avatar_hash: p[:avatar_hash]
        })
      end

    contacts =
      if map_size(next_resources) == 0 do
        Map.delete(state.presence.contacts, bare)
      else
        Map.put(state.presence.contacts, bare, next_resources)
      end

    %{state | presence: %{state.presence | contacts: contacts}}
  end

  @spec best_presence(t(), String.t()) :: %{show: String.t(), status: String.t() | nil}
  def best_presence(state, bare_jid) do
    case Map.get(state.presence.contacts, bare_jid) do
      nil ->
        %{show: "offline", status: nil}

      resources when map_size(resources) == 0 ->
        %{show: "offline", status: nil}

      resources ->
        best =
          resources
          |> Map.values()
          |> Enum.max_by(fn r -> {r.priority, show_rank(r.show)} end)

        %{show: best.show, status: best.status}
    end
  end

  @spec connected_resources(t(), String.t()) :: [String.t()]
  def connected_resources(state, bare_jid) do
    state.presence.contacts
    |> Map.get(bare_jid, %{})
    |> Map.keys()
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&"#{bare_jid}/#{&1}")
    |> Enum.sort()
  end

  # MUC helpers

  @spec ensure_room(t(), String.t(), String.t(), String.t() | nil) :: t()
  def ensure_room(state, room_jid, nick, password \\ nil) do
    room =
      Map.get(state.muc.rooms, room_jid, %{
        jid: room_jid,
        nick: nick,
        joined: false,
        subject: nil,
        participants: %{}
      })
      |> Map.put(:nick, nick)

    passwords =
      if is_binary(password) and password != "" do
        Map.put(state.muc.passwords, room_jid, password)
      else
        state.muc.passwords
      end

    %{
      state
      | muc: %{
          state.muc
          | rooms: Map.put(state.muc.rooms, room_jid, room),
            passwords: passwords,
            left: MapSet.delete(state.muc.left, room_jid)
        }
    }
  end

  @spec set_room_subject(t(), String.t(), String.t()) :: t()
  def set_room_subject(state, room_jid, subject) do
    case Map.get(state.muc.rooms, room_jid) do
      nil -> state
      room -> %{state | muc: %{state.muc | rooms: Map.put(state.muc.rooms, room_jid, %{room | subject: subject})}}
    end
  end

  @spec leave_room(t(), String.t()) :: t()
  def leave_room(state, room_jid) do
    %{
      state
      | muc: %{
          state.muc
          | rooms: Map.delete(state.muc.rooms, room_jid),
            passwords: Map.delete(state.muc.passwords, room_jid),
            left: MapSet.put(state.muc.left, room_jid)
        }
    }
  end

  @spec room_occupant?(t(), String.t()) :: boolean()
  def room_occupant?(state, full_jid) do
    bare = JID.bare(full_jid)
    res = JID.resource(full_jid)
    is_binary(res) and res != "" and Map.has_key?(state.muc.rooms, bare)
  end

  @spec apply_muc_presence(t(), map()) :: {t(), map()}
  def apply_muc_presence(state, %{bare_jid: room_jid, resource: nick, type: type, muc: muc} = p) do
    room =
      Map.get(state.muc.rooms, room_jid, %{
        jid: room_jid,
        nick: nick,
        joined: false,
        subject: nil,
        participants: %{}
      })

    statuses = (muc && muc.statuses) || []
    # Prosody sends unavailable presence from the BARE room JID (nick == nil) for
    # absent affiliated members; that must never be treated as our own departure.
    has_nick? = is_binary(nick) and nick != ""
    is_self = has_nick? and ((muc && muc.self) || nick == room.nick)
    nick_change? = type == "unavailable" and "303" in statuses and is_binary(muc && muc.nick)

    updated =
      cond do
        not has_nick? ->
          room

        nick_change? ->
          new_nick = muc.nick
          existing = Map.get(room.participants, nick, %{})
          parts = room.participants |> Map.delete(nick) |> Map.put(new_nick, Map.put(existing, :nick, new_nick))
          %{room | nick: if(is_self, do: new_nick, else: room.nick), participants: parts}

        type == "unavailable" and is_self ->
          %{room | joined: false, participants: %{}}

        type == "unavailable" ->
          %{room | participants: Map.delete(room.participants, nick)}

        true ->
          part = %{
            nick: nick,
            jid: muc && muc.jid,
            affiliation: (muc && muc.affiliation) || "none",
            role: (muc && muc.role) || "participant",
            show: p.show,
            status: p.status
          }

          %{
            room
            | joined: room.joined or is_self,
              nick: if(is_self, do: nick, else: room.nick),
              participants: Map.put(room.participants, nick, part)
          }
      end

    {%{state | muc: %{state.muc | rooms: Map.put(state.muc.rooms, room_jid, updated)}}, updated}
  end

  # Typing & RTT

  @spec set_typing(t(), String.t(), String.t() | nil, String.t()) :: t()
  def set_typing(state, peer, nick, chatstate) do
    typing =
      if chatstate == "composing" do
        Map.put(state.typing, peer, %{nick: nick, at: System.system_time(:second)})
      else
        Map.delete(state.typing, peer)
      end

    %{state | typing: typing}
  end

  # Views for JSON-RPC

  @spec status_summary(t()) :: map()
  def status_summary(state) do
    %{
      account: state.account,
      state: Atom.to_string(state.connection.status),
      full_jid: state.full_jid,
      show: state.presence.show,
      status: state.presence.status,
      priority: state.presence.priority,
      sm_enabled: state.connection.sm_enabled,
      sm_resumed: state.connection.sm_resumed,
      mam_syncing: state.mam.syncing,
      upload_service: state.discovery.upload_service,
      muc_service: state.discovery.muc_service,
      search_service: state.discovery.search_service,
      error: state.connection.error
    }
  end

  @spec contacts_view(t()) :: [map()]
  def contacts_view(state) do
    state.roster.items
    |> Map.values()
    |> Enum.map(fn item ->
      pres = best_presence(state, item.jid)
      resources = state.presence.contacts |> Map.get(item.jid, %{}) |> Map.values()
      avatar = Map.get(state.avatars, item.jid)

      %{
        account: state.account,
        jid: item.jid,
        name: item.name,
        subscription: item.subscription,
        ask: item.ask,
        groups: item.groups,
        show: pres.show,
        status: pres.status,
        resources: resources,
        avatar_hash: avatar && avatar.hash,
        avatar_path: avatar && avatar.path
      }
    end)
    |> Enum.sort_by(fn c -> {-show_rank(c.show), String.downcase(c.name || c.jid)} end)
  end

  @spec rooms_view(t()) :: [map()]
  def rooms_view(state) do
    bm_names =
      state.bookmarks.items
      |> Enum.filter(&(is_binary(&1.name) and &1.name != ""))
      |> Map.new(&{&1.jid, &1.name})

    state.muc.rooms
    |> Map.values()
    |> Enum.map(fn r ->
      %{
        account: state.account,
        jid: r.jid,
        name: Map.get(bm_names, r.jid),
        nick: r.nick,
        joined: r.joined,
        subject: r.subject,
        participant_count: map_size(r.participants),
        participants: Map.values(r.participants)
      }
    end)
    |> Enum.sort_by(fn r -> String.downcase(r.name || r.jid) end)
  end

  defp show_rank("chat"), do: 5
  defp show_rank("online"), do: 4
  defp show_rank("away"), do: 3
  defp show_rank("dnd"), do: 2
  defp show_rank("xa"), do: 1
  defp show_rank(_), do: 0
end
