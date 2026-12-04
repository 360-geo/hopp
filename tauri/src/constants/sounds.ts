import { soundUtils } from "../lib/sound_utils";

export const sounds = {
  ringing: soundUtils.createPlayer("ring1"),
  unavailable: soundUtils.createPlayer("rejected"),
  callAccepted: soundUtils.createPlayer("bubble-pop"),
  callRejected: soundUtils.createPlayer("call-rejected"),
  incomingCall: soundUtils.createPlayer("incoming-call"),
  /** Someone left the call you're still in. */
  participantLeft: soundUtils.createPlayer("participant-left"),
  /** Your call or ringing is over: you or they hung up, or you stopped calling. */
  callEnded: soundUtils.createPlayer("call-ended"),
};
