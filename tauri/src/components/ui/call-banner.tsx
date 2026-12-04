// import { Avatar, AvatarFallback, AvatarImage } from "@radix-ui/react-avatar";
import toast from "react-hot-toast";
import { HiMiniPhoneArrowDownLeft, HiMiniPhoneXMark } from "react-icons/hi2";
import { Button } from "./button";
import useStore, { ParticipantRole } from "@/store/store";
import { useEffect, useMemo, useRef } from "react";
import { socketService } from "@/services/socket";
import { TWebSocketMessage } from "@/payloads";
import { sounds } from "@/constants/sounds";
import { HoppAvatar } from "./hopp-avatar";
import { tauriUtils } from "@/windows/window-utils";
import throttle from "lodash/throttle";
import { recordMissedCall } from "@/lib/missed-calls";

const ACTION_THROTTLE_MS = 6000;

export const CallBanner = ({ callerId, toastId }: { callerId: string; toastId: string }) => {
  let caller = useStore((state) => state?.teammates?.find((user) => user.id === callerId));

  if (!caller) {
    // Set default caller if not found
    caller = {
      id: callerId,
      first_name: "",
      last_name: "",
      avatar_url: null,
      email: "",
      team_name: "",
      is_admin: false,
    };
  }

  const { setCallTokens, setIncomingCallCallerId, clearMissedCalls } = useStore();
  // Set once this app answered, so the server's "handled" for it doesn't
  // close the banner that waits for the tokens.
  const answeredHere = useRef(false);
  const socketConnected = useStore((state) => state.socketConnected);

  const handleReject = useMemo(
    () =>
      throttle(
        () => {
          sounds.incomingCall.stop();
          socketService.send({
            type: "call_reject",
            payload: {
              caller_id: callerId,
            },
          });
          toast.dismiss(toastId);
          setIncomingCallCallerId(null);
        },
        ACTION_THROTTLE_MS,
        { leading: true, trailing: false },
      ),
    [callerId, toastId, setIncomingCallCallerId],
  );

  const handleAnswer = useMemo(
    () =>
      throttle(
        () => {
          answeredHere.current = true;
          sounds.incomingCall.stop();
          clearMissedCalls(callerId);

          // Add a websocket listener for getting the call tokens
          // If this will not be resolved in 5 seconds we make
          // the assumption that the back-end failed to send the call tokens
          // and we reject the call with an error banner
          // We have a generic listener for call_tokens_callback
          // that will be used to store the tokens and handle the call setup
          // for users that are not with a call-banner (the callers)
          let tokensReceived = false;

          const handleCallTokens = async (data: TWebSocketMessage) => {
            if (data.type === "call_tokens") {
              console.log("Received call_tokens", data);
              tokensReceived = true;
              const { startMic, startCamera } = await tauriUtils.getCallStartPreferences();
              setCallTokens({
                ...data.payload,
                connectingTo: callerId,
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

              toast.dismiss(toastId);
              setIncomingCallCallerId(null);
            }
          };

          socketService.on("call_tokens_callback", handleCallTokens);

          socketService.send({
            type: "call_accept",
            payload: {
              caller_id: callerId,
            },
          } as TWebSocketMessage);

          // Wait 5 seconds for tokens, otherwise show error and reject
          setTimeout(() => {
            if (!tokensReceived) {
              toast.error("Failed to establish call. Please try again.", {
                duration: 4_000,
              });
              handleReject();
            }
            // Clean up the socket listener after timeout regardless of success/failure
            socketService.removeHandler("call_tokens_callback");
          }, 5000);
        },
        ACTION_THROTTLE_MS,
        { leading: true, trailing: false },
      ),
    [callerId, toastId, setCallTokens, setIncomingCallCallerId, clearMissedCalls, handleReject],
  );

  useEffect(() => {
    sounds.incomingCall.play();

    // Auto-reject call after 60 seconds: nobody answered, so it's a missed call.
    const timeoutId = setTimeout(() => {
      recordMissedCall(callerId);
      handleReject();
    }, 60_000);

    return () => {
      sounds.incomingCall.stop();
      clearTimeout(timeoutId);
    };
  }, [callerId, toastId]);

  // Without the server we can't answer (or hear that the caller gave up): a missed call.
  useEffect(() => {
    if (socketConnected || answeredHere.current) return;
    sounds.incomingCall.stop();
    toast.dismiss(toastId);
    setIncomingCallCallerId(null);
    recordMissedCall(callerId);
  }, [socketConnected, callerId, toastId, setIncomingCallCallerId]);

  // Answered or declined on another of our apps (the phone): stop ringing here.
  useEffect(() => {
    const handlerId = `call-banner-handled-${callerId}`;
    socketService.on(handlerId, (data: TWebSocketMessage) => {
      if (data.type !== "incoming_call_handled" || data.payload.caller_id !== callerId) return;
      if (answeredHere.current) return;
      sounds.incomingCall.stop();
      toast.dismiss(toastId);
      setIncomingCallCallerId(null);
    });
    return () => socketService.removeHandler(handlerId);
  }, [callerId, toastId, setIncomingCallCallerId]);

  useEffect(() => {
    return () => {
      handleReject.cancel();
      handleAnswer.cancel();
    };
  }, [handleReject, handleAnswer]);

  return (
    <div className="flex flex-col items-start justify-center gap-2">
      <div className="flex flex-row gap-2">
        <HoppAvatar src={caller.avatar_url ?? undefined} firstName={caller.first_name} lastName={caller.last_name} />
        <div className="flex flex-col items-start justify-start">
          <span className="text-sm font-medium">
            {caller.first_name} {caller.last_name}
          </span>
          <span className="text-xs text-muted-foreground">Calling you...</span>
        </div>
      </div>
      <div className="flex flex-row gap-1">
        <Button
          variant="ghost"
          size="sm"
          onClick={handleReject}
          className="hover:bg-red-100 dark:hover:bg-red-950 flex flex-row gap-2"
        >
          <HiMiniPhoneXMark className="size-4" /> Not now
        </Button>
        <Button
          variant="outline"
          size="sm"
          onClick={handleAnswer}
          className="btn-gradient-white hover:scale-[1.025] transition-all duration-200 flex flex-row gap-2 px-4 hover:text-green-700 dark:hover:text-green-400"
        >
          <HiMiniPhoneArrowDownLeft className="size-4 min-w-4 min-h-4" /> Answer
        </Button>
      </div>
    </div>
  );
};
