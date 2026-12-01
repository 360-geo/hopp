import { components } from "@/openapi";
import { ParticipantRow } from "./participant-row-wo-livekit";
import { ScrollArea } from "./scroll-area";
import { useState, useEffect } from "react";
import Fuse from "fuse.js";
import { Input } from "./input";
import { HiMagnifyingGlass } from "react-icons/hi2";
import { useAPI } from "@/services/query";
import useStore from "@/store/store";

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
