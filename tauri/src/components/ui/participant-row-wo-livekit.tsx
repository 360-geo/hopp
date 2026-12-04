import { components } from "@/openapi";
import clsx from "clsx";
import { Button } from "./button";
import { HiPhone, HiPhoneArrowDownLeft, HiPhoneArrowUpRight } from "react-icons/hi2";
import { socketService } from "@/services/socket";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import toast from "react-hot-toast";
import { sleep } from "@/lib/utils";
import { TRejectCallMessage, TCallRequestMessage, TInviteRequestMessage, TWebSocketMessage } from "@/payloads";
import useStore, { ParticipantRole } from "@/store/store";
import { sounds } from "@/constants/sounds";
import { usePostHog } from "posthog-js/react";
import { HoppAvatar } from "@/components/ui/hopp-avatar";
import { tauriUtils } from "@/windows/window-utils";
import { Tooltip, TooltipContent, TooltipProvider, TooltipTrigger } from "@/components/ui/tooltip";
import { useAPI } from "@/services/query";
import { endCallAndWait, useEndCall, useJoinCall } from "@/lib/hooks";

const TruncatedName = ({ text, className }: { text: string; className?: string }) => {
  const textRef = useRef<HTMLDivElement>(null);
  const [isTruncated, setIsTruncated] = useState(false);

  useEffect(() => {
    const checkTruncation = () => {
      const element = textRef.current;
      if (element) {
        setIsTruncated(element.scrollWidth > element.clientWidth);
      }
    };

    checkTruncation();
    window.addEventListener("resize", checkTruncation);
    return () => window.removeEventListener("resize", checkTruncation);
  }, [text]);

  const content = (
    <div ref={textRef} className={clsx("truncate cursor-default", className)}>
      {text}
    </div>
  );

  if (!isTruncated) return content;

  return (
    <TooltipProvider>
      <Tooltip delayDuration={100}>
        <TooltipTrigger asChild>{content}</TooltipTrigger>
        <TooltipContent side="top">
          <p>{text}</p>
        </TooltipContent>
      </Tooltip>
    </TooltipProvider>
  );
};

/** "Jan", "Jan & Kees", "Jan, Kees & Piet". */
const nameList = (names: string[]) =>
  names.length <= 1 ? (names[0] ?? "") : `${names.slice(0, -1).join(", ")} & ${names[names.length - 1]}`;

export const ParticipantRow = (props: {
  user: components["schemas"]["BaseUser"];
  rooms: components["schemas"]["Room"][];
  /** Shown in red instead of the status line, e.g. "Missed call at 14:32". */
  missedCallNote?: string;
}) => {
  const posthog = usePostHog();
  const inviting = useStore((state) => state.inviting);
  const isCalling = useStore((state) => state.calling === props.user.id);
  const isInviting = useStore((state) => state.inviting === props.user.id);
  const { setCalling, setInviting, callTokens, setCallTokens } = useStore((state) => state);
  const inACall = useStore((state) => state.callTokens !== null);
  const hasIncomingCall = useStore((state) => state.incomingCallCallerId !== null);
  const callsPresence = useStore((state) => state.callsPresence);
  const teammates = useStore((state) => state.teammates);
  const currentUser = useStore((state) => state.user);
  // Without the server, presence is unknown and calls can't go through.
  const socketConnected = useStore((state) => state.socketConnected);

  const userPresence = callsPresence?.[props.user.id];

  const callPeers = useMemo(() => {
    const ids = userPresence?.peerIds;
    if (!ids || ids.length === 0) return [];
    return ids
      .map((id) => {
        if (currentUser?.id === id) return currentUser;
        return teammates?.find((t) => t.id === id) ?? null;
      })
      .filter(Boolean);
  }, [userPresence?.peerIds, teammates, currentUser]);

  // "In a call with Jan", "In Watercooler with you & Kees": who is talking to whom.
  const statusText = useMemo(() => {
    if (!socketConnected) return "Unknown";
    if (!userPresence) {
      if (!props.user.is_active) return "Offline";
      return props.user.is_idle ? "Idle" : "Online";
    }
    const names = callPeers.map((peer) => (peer?.id === currentUser?.id ? "you" : (peer?.first_name ?? "")));
    const withWhom = names.length > 0 ? ` with ${nameList(names)}` : "";
    return userPresence.roomName ? `In ${userPresence.roomName}${withWhom}` : `In a call${withWhom}`;
  }, [socketConnected, userPresence, callPeers, currentUser?.id, props.user.is_active, props.user.is_idle]);

  const { useMutation } = useAPI();
  const { mutateAsync: getRoomTokens } = useMutation("get", "/api/auth/room/{id}", undefined);

  const targetRoom = useMemo(
    // TODO: Modify CallPresence to return the room id in order to handle name conflicts
    () => props.rooms.find((r) => r.name === userPresence?.roomName),
    [props.rooms, userPresence?.roomName],
  );
  const isJoiningRoom = useRef(false);
  const endCall = useEndCall();

  const joinRoom = useCallback(async () => {
    if (!targetRoom || isJoiningRoom.current) return;

    isJoiningRoom.current = true;
    try {
      posthog.capture("user_join_room", {
        user_id: props.user.id,
        user_name: props.user.first_name,
        room_id: targetRoom.id,
        room_name: targetRoom.name,
      });

      if (callTokens) {
        await endCallAndWait(endCall);
      }

      const tokens = await getRoomTokens({
        params: { path: { id: targetRoom.id } },
      });

      if (!tokens) {
        toast.error("Error joining room");
        return;
      }

      sounds.callAccepted.play();
      const { startMic, startCamera } = await tauriUtils.getCallStartPreferences();
      setCallTokens({
        ...tokens,
        isRoomCall: true,
        timeStarted: new Date(),
        hasAudioEnabled: startMic,
        hasCameraEnabled: startCamera,
        role: ParticipantRole.NONE,
        isRemoteControlEnabled: true,
        room: targetRoom,
        participants: [],
        isInitialisingCall: true,
        micLevel: 0,
      });

      try {
        await tauriUtils.callStarted(tokens.audioToken, tokens.videoToken);
      } catch {
        setCallTokens(null);
        toast.error("Failed to start call");
        return;
      }
      tauriUtils.showWindow("main");
    } catch (error: any) {
      if (error?.error === "trial-ended") {
        toast.error("Trial has expired, contact us if you want to extend it");
      } else {
        toast.error("Error joining room");
      }
    } finally {
      isJoiningRoom.current = false;
    }
  }, [targetRoom, callTokens, props.user, setCallTokens, endCall, getRoomTokens, posthog]);

  const callbackIdRef = useRef<string>(`call-response-${props.user.id}`);
  const callResolvedRef = useRef(false);
  const inviteIdRef = useRef("");

  const joinOngoingCall = useJoinCall();

  const joinCall = useCallback(async () => {
    if (inACall || hasIncomingCall) return;

    posthog.capture("user_join_call", {
      user_id: props.user.id,
      user_name: props.user.first_name,
    });

    await joinOngoingCall(props.user.id);
  }, [props.user, inACall, hasIncomingCall, joinOngoingCall, posthog]);

  const callUser = useCallback(() => {
    if (hasIncomingCall) return;
    if (!useStore.getState().socketConnected) {
      toast.error("No connection to the Hopp server, so the call can't go through.");
      return;
    }

    posthog.capture("user_call_request", {
      user_id: props.user.id,
      user_name: props.user.first_name,
    });
    // TODO: Send event even is user is offline
    // to avoid skipping calls that may the user is online
    // and we have bad caching
    if (!props.user.is_active) {
      console.log(`${props.user.first_name} is currently offline, playing failure sound`);

      setCalling(null);
      const playThreeTimes = async () => {
        for (let i = 0; i < 3; i++) {
          sounds.unavailable.play();
          if (i < 2) await sleep(1000);
        }
      };

      playThreeTimes();
      toast.remove();
      toast.error(`${props.user.first_name} is currently offline`);
      return;
    }

    callResolvedRef.current = false;
    setCalling(props.user.id);

    // The ringback starts once the server says their apps ring (call_ringing).
    const sent = socketService.send({
      type: "call_request",
      payload: {
        callee_id: props.user.id,
      },
    } as TCallRequestMessage);
    if (!sent) {
      callResolvedRef.current = true;
      setCalling(null);
      toast.error("No connection to the Hopp server, so the call can't go through.");
      return;
    }
    toast.success(`Calling ${props.user.first_name}...`);
  }, [props.user, hasIncomingCall]);

  const inviteUser = useCallback(() => {
    posthog.capture("user_invite_request", {
      user_id: props.user.id,
      user_name: props.user.first_name,
    });

    if (!props.user.is_active) {
      console.log(`${props.user.first_name} is currently offline, cannot invite`);
      toast.error(`${props.user.first_name} is currently offline`);
      return;
    }

    sounds.ringing.play();
    inviteIdRef.current = crypto.randomUUID();
    setInviting(props.user.id);
    toast.success(`Inviting ${props.user.first_name}...`);
    socketService.send({
      type: "invite_request",
      payload: {
        invitee_id: props.user.id,
        invite_id: inviteIdRef.current,
      },
    } as TInviteRequestMessage);
  }, [props.user, setInviting, posthog]);

  // Add a useEffect to listen for call responses
  // that will unsubscribe from the socket when the component unmounts
  useEffect(() => {
    // Add listener for call response
    socketService.on(callbackIdRef.current, async (data: TWebSocketMessage) => {
      // The store, not this render's isCalling: the server's first answer can
      // come before React has rendered the call.
      if (useStore.getState().calling !== props.user.id) return;

      switch (data.type) {
        case "call_ringing":
          if (data.payload.callee_id === props.user.id) sounds.ringing.play();
          break;
        case "call_reject": {
          const { payload } = data as TRejectCallMessage;
          if (payload.reject_reason == "in-call") {
            toast.error(`${props.user.first_name} is already in a call`, {
              duration: 2500,
            });
          } else if (payload.reject_reason === "trial-ended") {
            toast.error(`Trial has expired, contact us if you want to extend it`, {
              duration: 2500,
            });
          } else if (payload.reject_reason === "already-calling") {
            toast.error(`Already calling ${props.user.first_name}, please wait`, {
              duration: 2500,
            });
          } else {
            toast.error(`${props.user.first_name} rejected your call`, {
              duration: 2500,
            });
          }
          callResolvedRef.current = true;
          setCalling(null);
          sounds.ringing.stop();
          sounds.unavailable.play();
          break;
        }
        case "callee_offline":
          toast.error(`${props.user.first_name} appears to be offline`, {
            duration: 2500,
          });
          callResolvedRef.current = true;
          setCalling(null);
          sounds.ringing.stop();
          sounds.unavailable.play();
          break;
        case "call_accept":
          toast.success(`${props.user.first_name} accepted your call`, {
            duration: 1500,
          });
          break;
        case "call_tokens": {
          callResolvedRef.current = true;
          setCalling(null);
          sounds.ringing.stop();
          tauriUtils.showWindow("main");
          const { startMic, startCamera } = await tauriUtils.getCallStartPreferences();
          setCallTokens({
            ...data.payload,
            connectingTo: props.user.id,
            timeStarted: new Date(),
            hasAudioEnabled: startMic,
            hasCameraEnabled: startCamera,
            role: ParticipantRole.NONE,
            isRemoteControlEnabled: true,
            participants: [],
            isInitialisingCall: true,
            micLevel: 0,
          });
          try {
            await tauriUtils.callStarted(data.payload.audioToken, data.payload.videoToken);
          } catch {
            setCallTokens(null);
          }
          break;
        }
      }
    });

    const timeoutId =
      isCalling ?
        setTimeout(
          () => {
            callResolvedRef.current = true;
            sounds.ringing.stop();
            setCalling(null);
            socketService.send({
              type: "call_end",
              payload: { participant_id: props.user.id },
            });
            sounds.unavailable.play();
            toast.error(`${props.user.first_name} didn't answer`, { duration: 1500 });
          },
          // 5 secs more from auto-reject from callee's timeout
          65_000,
        )
      : undefined;

    return () => {
      if (!isCalling) return;
      console.debug("Unsubscribing from call response for user:", props.user.id);
      if (callbackIdRef.current) {
        socketService.removeHandler(callbackIdRef.current);
      }
      sounds.ringing.stop();
      setCalling(null);
      if (!callResolvedRef.current) {
        socketService.send({
          type: "call_end",
          payload: { participant_id: props.user.id },
        });
      }
      if (timeoutId) clearTimeout(timeoutId);
    };
  }, [isCalling]);

  // The connection dropped while calling: the answer can't reach us, so stop.
  useEffect(() => {
    if (socketConnected || !isCalling) return;
    callResolvedRef.current = true;
    sounds.ringing.stop();
    sounds.unavailable.play();
    setCalling(null);
    toast.error("Lost the connection to the Hopp server, so the call didn't go through.");
  }, [socketConnected, isCalling, setCalling]);

  // Listen for invite responses (invite_accept / invite_reject / callee_offline)
  const inviteCallbackIdRef = useRef<string>(`invite-response-${props.user.id}`);

  const cancelInvite = useCallback(() => {
    if (inviteIdRef.current) {
      socketService.send({
        type: "invite_cancel",
        payload: { invitee_id: props.user.id, invite_id: inviteIdRef.current },
      });
    }
    sounds.ringing.stop();
    setInviting(null);
  }, [props.user.id, setInviting]);

  useEffect(() => {
    socketService.on(inviteCallbackIdRef.current, async (data: TWebSocketMessage) => {
      if (!isInviting) return;

      switch (data.type) {
        case "invite_accept":
          if (data.payload.invitee_id !== props.user.id || data.payload.invite_id !== inviteIdRef.current) return;
          setInviting(null);
          sounds.ringing.stop();
          toast.success(`${props.user.first_name} accepted your invite`, { duration: 1500 });
          break;
        case "invite_reject":
          if (data.payload.invitee_id !== props.user.id || data.payload.invite_id !== inviteIdRef.current) return;
          setInviting(null);
          sounds.ringing.stop();
          sounds.unavailable.play();
          if (data.payload.reject_reason === "in-call") {
            toast.error(`${props.user.first_name} is already in a call`, { duration: 2500 });
          } else {
            toast.error(`${props.user.first_name} declined your invite`, { duration: 2500 });
          }
          break;
        case "callee_offline":
          if (data.payload.callee_id !== props.user.id) return;
          setInviting(null);
          sounds.ringing.stop();
          sounds.unavailable.play();
          toast.error(`${props.user.first_name} appears to be offline`, { duration: 2500 });
          break;
        case "error":
          setInviting(null);
          sounds.ringing.stop();
          toast.error(data.payload.error, { duration: 2500 });
          break;
      }
    });

    const timeoutId =
      isInviting ?
        setTimeout(() => {
          cancelInvite();
          sounds.unavailable.play();
          toast.error(`${props.user.first_name} didn't respond`, { duration: 1500 });
        }, 65_000)
      : undefined;

    return () => {
      if (!isInviting) return;
      if (inviteCallbackIdRef.current) {
        socketService.removeHandler(inviteCallbackIdRef.current);
      }
      sounds.ringing.stop();
      setInviting(null);
      if (timeoutId) clearTimeout(timeoutId);
    };
  }, [isInviting, cancelInvite, props.user.first_name, props.user.id, setInviting]);

  return (
    <div className="grid grid-cols-[max-content_minmax(0,1fr)_max-content] gap-2 w-full items-center">
      <HoppAvatar
        src={props.user.avatar_url || undefined}
        firstName={props.user.first_name}
        lastName={props.user.last_name}
        status={
          !socketConnected || !props.user.is_active ? "offline"
          : props.user.is_idle ?
            "idle"
          : "online"
        }
        callPeers={callPeers.map((p) => ({
          avatarUrl: p?.avatar_url || undefined,
          firstName: p?.first_name ?? "",
          lastName: p?.last_name ?? "",
        }))}
      />

      <div className="flex flex-col justify-center h-10 overflow-hidden">
        <TruncatedName text={`${props.user.first_name} ${props.user.last_name}`} className="medium" />

        {props.missedCallNote ?
          <div className="truncate text-xs text-red-600 dark:text-red-400" title={props.missedCallNote}>
            {props.missedCallNote}
          </div>
        : <div className="muted truncate text-xs text-slate-500 dark:text-zinc-400" title={statusText}>
            {statusText}
          </div>
        }
      </div>

      <div className="mr-4">
        {userPresence?.roomName && !inACall ?
          <Button
            variant="gradient-white"
            onClick={joinRoom}
            disabled={!targetRoom || isJoiningRoom.current}
            className="px-3.5 w-auto h-7 flex flex-row items-center gap-1.5 text-slate-600 dark:text-zinc-200"
          >
            <HiPhoneArrowDownLeft className="size-3" />
            Join
          </Button>
        : userPresence && !userPresence.roomName && !inACall ?
          <Button
            variant="gradient-white"
            onClick={joinCall}
            disabled={hasIncomingCall}
            className="px-3.5 w-auto h-7 flex flex-row items-center gap-1.5 text-slate-600 dark:text-zinc-200"
          >
            <HiPhoneArrowDownLeft className="size-3" />
            Join
          </Button>
        : inACall && !userPresence ?
          <Button
            variant="gradient-white"
            onClick={() => {
              if (isInviting) {
                cancelInvite();
              } else {
                inviteUser();
              }
            }}
            disabled={
              hasIncomingCall ||
              !props.user.is_active ||
              (inviting !== null && !isInviting) ||
              (!socketConnected && !isInviting)
            }
            className={clsx(
              "px-3.5 w-auto h-7 flex flex-row items-center gap-1.5",
              !isInviting && "text-slate-600 dark:text-zinc-200",
              isInviting && "text-red-500 dark:text-red-400",
            )}
          >
            {isInviting ?
              <>
                <HiPhoneArrowUpRight className="size-3 animate-oscillate" />
                Cancel
              </>
            : <>
                <HiPhone className="size-3" />
                Invite
              </>
            }
          </Button>
        : <Button
            variant="gradient-white"
            onClick={() => {
              if (isCalling) {
                callResolvedRef.current = true;
                sounds.ringing.stop();
                sounds.callEnded.play();
                setCalling(null);
                socketService.send({
                  type: "call_end",
                  payload: { participant_id: props.user.id },
                });
              } else {
                callUser();
              }
            }}
            disabled={inACall || hasIncomingCall || (!isCalling && (!socketConnected || !props.user.is_active))}
            className={clsx(
              "px-3.5 w-auto h-7 flex flex-row items-center gap-1.5",
              !isCalling && "text-slate-600 dark:text-zinc-200",
              isCalling && "text-red-500 dark:text-red-400",
            )}
          >
            {isCalling ?
              <>
                <HiPhoneArrowUpRight className="size-3 animate-oscillate" />
                End
              </>
            : <>
                <HiPhone className="size-3" />
                Call
              </>
            }
          </Button>
        }
      </div>
    </div>
  );
};
