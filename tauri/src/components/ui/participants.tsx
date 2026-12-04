import { components } from "@/openapi";
import { ParticipantRow } from "./participant-row-wo-livekit";
import { ScrollArea } from "./scroll-area";
import { useState, useEffect } from "react";
import Fuse from "fuse.js";
import { Input } from "./input";
import { HiMagnifyingGlass } from "react-icons/hi2";
import { useAPI } from "@/services/query";
import useStore from "@/store/store";
import { format, isToday } from "date-fns";
import { Button } from "./button";
import { useJoinCall } from "@/lib/hooks";
import { HiPhoneArrowDownLeft } from "react-icons/hi2";

interface ParticipantsProps {
  teammates: components["schemas"]["BaseUser"][];
}

const fuseSearch = (teammates: components["schemas"]["BaseUser"][], searchQuery: string) => {
  const fuse = new Fuse(teammates, {
    keys: ["first_name", "last_name"],
    threshold: 0.3,
    shouldSort: true,
  });
  return fuse.search(searchQuery).map((result) => result.item);
};

export const Participants = ({ teammates }: ParticipantsProps) => {
  const [searchQuery, setSearchQuery] = useState("");

  const [filteredTeammates, setFilteredTeammates] = useState(teammates);

  const { useQuery } = useAPI();
  const { data: rooms } = useQuery("get", "/api/auth/rooms", undefined, {
    staleTime: 10_000,
  });

  useEffect(() => {
    if (searchQuery === "") {
      setFilteredTeammates(teammates);
      return;
    }
    const filteredTeammates = fuseSearch(teammates, searchQuery);
    setFilteredTeammates(filteredTeammates);
  }, [teammates, searchQuery]);

  const callsPresence = useStore((state) => state.callsPresence);
  const socketConnected = useStore((state) => state.socketConnected);
  const socketProblem = useStore((state) => state.socketProblem);
  const currentUser = useStore((state) => state.user);
  const inACall = useStore((state) => state.callTokens !== null);
  const joinOngoingCall = useJoinCall();
  // Our call on another device (the phone), which this computer can take over.
  const ownCallElsewhere = currentUser && !inACall ? callsPresence?.[currentUser.id] : undefined;
  const ownCallDescription = (() => {
    if (!ownCallElsewhere) return "";
    if (ownCallElsewhere.roomName) return `In ${ownCallElsewhere.roomName}`;
    const names = (ownCallElsewhere.peerIds ?? [])
      .map((id) => teammates.find((teammate) => teammate.id === id)?.first_name)
      .filter(Boolean);
    return names.length > 0 ? `With ${names.join(", ")}` : "In a call";
  })();
  const missedCalls = useStore((state) => state.missedCalls);
  const clearMissedCalls = useStore((state) => state.clearMissedCalls);
  // One row per caller, most recent first: "2 missed calls, last at 14:32".
  const missedCallers = Object.values(
    missedCalls.reduce<Record<string, { callerId: string; count: number; at: number }>>((byCaller, missed) => {
      const previous = byCaller[missed.callerId];
      byCaller[missed.callerId] = {
        callerId: missed.callerId,
        count: (previous?.count ?? 0) + 1,
        at: Math.max(previous?.at ?? 0, missed.at),
      };
      return byCaller;
    }, {}),
  )
    .sort((a, b) => b.at - a.at)
    .flatMap((missed) => {
      const caller = teammates.find((teammate) => teammate.id === missed.callerId);
      if (!caller) return [];
      const when = isToday(missed.at) ? format(missed.at, "HH:mm") : format(missed.at, "EEE HH:mm");
      const note = missed.count > 1 ? `${missed.count} missed calls, last at ${when}` : `Missed call at ${when}`;
      return [{ caller, note }];
    });
  // The same key for everyone in one call, so they're listed together.
  const callKey = (teammate: components["schemas"]["BaseUser"]) => {
    const presence = callsPresence?.[teammate.id];
    return presence?.roomName || [teammate.id, ...(presence?.peerIds ?? [])].sort().join(",");
  };
  const inCallTeammates = (filteredTeammates ?? [])
    .filter((teammate) => callsPresence?.[teammate.id])
    .sort((a, b) => callKey(a).localeCompare(callKey(b)));
  const notInCall = (filteredTeammates ?? []).filter((teammate) => !callsPresence?.[teammate.id]);
  const onlineTeammates = notInCall.filter((teammate) => teammate.is_active);
  const offlineTeammates = notInCall.filter((teammate) => !teammate.is_active);

  return (
    <div className="flex flex-col gap-2 w-full">
      <div className="relative" style={{ width: "99%" }}>
        <HiMagnifyingGlass className="absolute left-2 top-1/2 transform -translate-y-1/2 text-gray-500 dark:text-zinc-400 size-4" />
        <Input
          type="text"
          placeholder="Search teammates..."
          value={searchQuery}
          onChange={(e) => setSearchQuery(e.target.value)}
          className="pl-8 w-full focus-visible:ring-opacity-20 focus-visible:ring-2 focus-visible:ring-blue-300 dark:bg-zinc-900/40 dark:focus-visible:ring-blue-500/40"
        />
      </div>

      {!socketConnected && socketProblem && (
        <div
          role="status"
          className="rounded-md border border-red-200 bg-red-50 px-3 py-2 text-xs text-red-700 dark:border-red-900 dark:bg-red-950/40 dark:text-red-300"
          style={{ width: "99%" }}
        >
          <div className="font-medium">No connection to the Hopp server</div>
          <div>
            {socketProblem[0]?.toUpperCase() + socketProblem.slice(1)}. Reconnecting… Calls can't go through until then.
          </div>
        </div>
      )}

      {ownCallElsewhere && currentUser && (
        <div
          className="flex flex-row items-center justify-between gap-2 rounded-md border border-green-200 bg-green-50 px-3 py-2 text-xs text-green-800 dark:border-green-900 dark:bg-green-950/40 dark:text-green-300"
          style={{ width: "99%" }}
        >
          <div className="min-w-0">
            <div className="font-medium">You're in a call on another device</div>
            <div className="truncate">{ownCallDescription}</div>
          </div>
          <Button
            variant="gradient-white"
            onClick={() => joinOngoingCall(currentUser.id)}
            disabled={!socketConnected}
            className="px-3.5 w-auto h-7 flex flex-row items-center gap-1.5 text-slate-600 dark:text-zinc-200"
          >
            <HiPhoneArrowDownLeft className="size-3" />
            Take over
          </Button>
        </div>
      )}

      {missedCallers.length > 0 && (
        <div>
          <div className="flex flex-row items-center justify-between mb-2">
            <h3 className="muted text-xs text-red-600 dark:text-red-400 font-medium">
              Missed calls ({missedCallers.length})
            </h3>
            <button
              type="button"
              onClick={() => clearMissedCalls()}
              className="text-xs text-slate-500 hover:text-slate-700 dark:text-zinc-400 dark:hover:text-zinc-200 mr-4"
            >
              Clear
            </button>
          </div>
          <div className="flex flex-col gap-2">
            {missedCallers.map(({ caller, note }) => (
              <ParticipantRow key={`missed-${caller.id}`} user={caller} rooms={rooms || []} missedCallNote={note} />
            ))}
          </div>
        </div>
      )}

      {inCallTeammates.length > 0 && (
        <div>
          <h3 className="muted text-xs text-slate-500 dark:text-zinc-400 font-medium mb-2">
            In a call ({inCallTeammates.length})
          </h3>
          <div className="flex flex-col gap-2">
            {inCallTeammates.map((teammate) => (
              <ParticipantRow key={teammate.id} user={teammate} rooms={rooms || []} />
            ))}
          </div>
        </div>
      )}

      <div className="">
        <h3 className="muted text-xs text-slate-500 dark:text-zinc-400 font-medium mb-2">
          Online ({onlineTeammates.length})
        </h3>
        <div className="flex flex-col gap-2">
          {onlineTeammates.map((teammate) => (
            <ParticipantRow key={teammate.id} user={teammate} rooms={rooms || []} />
          ))}
        </div>
      </div>

      <div>
        <h3 className="muted text-xs text-slate-500 dark:text-zinc-400 font-medium my-2">
          Offline ({offlineTeammates.length})
        </h3>
        <ScrollArea className="max-h-full overflow-y-auto mb-4">
          <div className="flex flex-col gap-2">
            {offlineTeammates.map((teammate) => (
              <ParticipantRow key={teammate.id} user={teammate} rooms={rooms || []} />
            ))}
          </div>
        </ScrollArea>
      </div>
    </div>
  );
};
