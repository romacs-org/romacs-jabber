defmodule RomacsJabber.Account.State do
  @moduledoc """
  Pure in-memory domain state for one XMPP account: roster, presence,
  MUC rooms, bookmarks, blocking list, and typing indicators.
  """

  defstruct [
    :account,
    :full_jid,
    status_state: :disconnected,
    show: "online",
    status_text: nil,
    priority: 0,
    error: nil,
    sm_enabled: false,
    sm_resumed: false,
    mam_syncing: false,
    csi_supported: false,
    upload_service: nil,
    muc_service: nil,
    roster: %{},
    presences: %{},
    rooms: %{},
    bookmarks: [],
    blocked: [],
    pending_subscriptions: %{},
    typing: %{}
  ]

  @type t :: %__MODULE__{}

  @spec new(String.t()) :: t()
  def new(account), do: %__MODULE__{account: account}

  @spec put_roster_items(t(), [map()]) :: t()
  def put_roster_items(state, items) do
    roster =
      Enum.reduce(items, state.roster, fn item, acc ->
        if item.subscription == "remove" do
          Map.delete(acc, item.jid)
        else
          Map.put(acc, item.jid, item)
        end
      end)

    %{state | roster: roster}
  end

  @spec apply_presence(t(), map()) :: t()
  def apply_presence(state, %{type: "subscribe", bare_jid: jid} = p) do
    pending = Map.put(state.pending_subscriptions, jid, %{jid: jid, status: p.status})
    %{state | pending_subscriptions: pending}
  end

  def apply_presence(state, %{type: type}) when type in ["subscribed", "unsubscribe", "unsubscribed"] do
    state
  end

  def apply_presence(state, %{muc: muc} = p) when not is_nil(muc) do
    apply_muc_presence(state, p)
  end

  def apply_presence(state, %{bare_jid: bare, resource: res, type: type} = p) do
    if Map.has_key?(state.rooms, bare) do
      apply_muc_presence(state, p)
    else
      resources = Map.get(state.presences, bare, %{})

      next_resources =
        if type in ["unavailable", "error"] do
          Map.delete(resources, res || "")
        else
          Map.put(resources, res || "", %{
            resource: res,
            show: p.show,
            status: p.status,
            priority: p.priority
          })
        end

      presences =
        if map_size(next_resources) == 0 do
          Map.delete(state.presences, bare)
        else
          Map.put(state.presences, bare, next_resources)
        end

      %{state | presences: presences}
    end
  end

  @spec ensure_room(t(), String.t(), String.t()) :: t()
  def ensure_room(state, room_jid, nick) do
    room =
      Map.get(state.rooms, room_jid, %{
        jid: room_jid,
        nick: nick,
        joined: false,
        subject: nil,
        participants: %{}
      })
      |> Map.put(:nick, nick)

    %{state | rooms: Map.put(state.rooms, room_jid, room)}
  end

  @spec set_room_subject(t(), String.t(), String.t()) :: t()
  def set_room_subject(state, room_jid, subject) do
    case Map.get(state.rooms, room_jid) do
      nil -> state
      room -> %{state | rooms: Map.put(state.rooms, room_jid, %{room | subject: subject})}
    end
  end

  @spec leave_room(t(), String.t()) :: t()
  def leave_room(state, room_jid) do
    %{state | rooms: Map.delete(state.rooms, room_jid)}
  end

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

  @spec best_presence(t(), String.t()) :: %{show: String.t(), status: String.t() | nil}
  def best_presence(state, bare_jid) do
    case Map.get(state.presences, bare_jid) do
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

  @spec status_summary(t()) :: map()
  def status_summary(state) do
    %{
      account: state.account,
      state: Atom.to_string(state.status_state),
      full_jid: state.full_jid,
      show: state.show,
      status: state.status_text,
      sm_enabled: state.sm_enabled,
      sm_resumed: state.sm_resumed,
      mam_syncing: state.mam_syncing,
      upload_service: state.upload_service,
      error: state.error
    }
  end

  @spec contacts_view(t()) :: [map()]
  def contacts_view(state) do
    state.roster
    |> Map.values()
    |> Enum.map(fn item ->
      pres = best_presence(state, item.jid)
      resources = state.presences |> Map.get(item.jid, %{}) |> Map.values()

      %{
        account: state.account,
        jid: item.jid,
        name: item.name,
        subscription: item.subscription,
        ask: item.ask,
        groups: item.groups,
        show: pres.show,
        status: pres.status,
        resources: resources
      }
    end)
    |> Enum.sort_by(fn c -> {-show_rank(c.show), String.downcase(c.name || c.jid)} end)
  end

  @spec rooms_view(t()) :: [map()]
  def rooms_view(state) do
    bm_names =
      state.bookmarks
      |> Enum.filter(&(is_binary(&1.name) and &1.name != ""))
      |> Map.new(&{&1.jid, &1.name})

    state.rooms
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

  defp apply_muc_presence(state, %{bare_jid: room_jid, resource: nick, type: type, muc: muc} = p) do
    room =
      Map.get(state.rooms, room_jid, %{
        jid: room_jid,
        nick: nick,
        joined: false,
        subject: nil,
        participants: %{}
      })

    is_self = (muc && muc.self) || (nick != nil and nick == room.nick)

    updated =
      cond do
        type == "unavailable" and is_self ->
          %{room | joined: false, participants: %{}}

        type == "unavailable" and is_binary(nick) ->
          %{room | participants: Map.delete(room.participants, nick)}

        is_binary(nick) ->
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

        true ->
          room
      end

    %{state | rooms: Map.put(state.rooms, room_jid, updated)}
  end

  defp show_rank("chat"), do: 5
  defp show_rank("online"), do: 4
  defp show_rank("away"), do: 3
  defp show_rank("dnd"), do: 2
  defp show_rank("xa"), do: 1
  defp show_rank(_), do: 0
end
