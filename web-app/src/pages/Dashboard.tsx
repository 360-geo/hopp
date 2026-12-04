import { useAPI } from "@/hooks/useQueryClients";
import { useHoppStore } from "@/store/store";
import { Button } from "@/components/ui/button";
import { HoppAvatar } from "@/components/ui/hopp-avatar";
import { useNavigate, useSearchParams } from "react-router";
import CopyButton from "@/components/ui/copy-button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { toast } from "react-hot-toast";
import { BACKEND_URLS } from "@/constants";
import { useEffect, useState, useCallback, useRef } from "react";
import { BsApple, BsPhone } from "react-icons/bs";
import { z } from "zod";
import CreatableSelect from "react-select/creatable";
import { AuthenticationDialog } from "@/components/AuthenticationDialog";
import { appTargetFrom, openApp } from "@/lib/open-app";
import { SubscriptionSuccessModal } from "@/components/SubscriptionSuccessModal";
import { usePostHog } from "posthog-js/react";
import PairingBuddy from "@/assets/PairingBuddy.webp";

// Create email validation schema using zod
const emailSchema = z.string().email("Invalid email format");

// Interface for email option type
interface EmailOption {
  value: string;
  label: string;
}

// The Mac app of the latest release (see .github/workflows/release.yml).
const MAC_DOWNLOAD_URL = "https://github.com/360-geo/hopp/releases/latest/download/Hopp.dmg";

export function Dashboard() {
  const navigate = useNavigate();
  const [searchParams] = useSearchParams();
  const [showAuthDialog, setShowAuthDialog] = useState(searchParams.get("show_app_token_banner") === "true");
  // A sign-in for the app ends here (see appHandoffPath).
  const appTarget = appTargetFrom(searchParams.get("client"));
  const openedApp = useRef(false);
  const [showSubscriptionSuccess, setShowSubscriptionSuccess] = useState(
    searchParams.get("subscription_success") === "true",
  );

  // Updated state for react-select
  const [emailOptions, setEmailOptions] = useState<EmailOption[]>([]);
  const [emailError, setEmailError] = useState<string | null>(null);
  const posthog = usePostHog();

  const { useQuery, useMutation } = useAPI();
  const authToken = useHoppStore((store) => store.authToken);

  const { data: teammates } = useQuery("get", "/api/auth/teammates", undefined, {
    queryHash: `teammates-${authToken}`,
    select: (data) => data,
  });

  const { data: inviteData } = useQuery("get", "/api/auth/get-invite-uuid", undefined, {
    queryHash: `invite-${authToken}`,
    select: (data) => data,
  });

  const { data: appAuthToken } = useQuery("get", "/api/auth/authenticate-app", undefined, {
    queryHash: `token-app-${authToken}`,
    select: (data) => data.token,
  });

  // Opens the app that asked to sign in as soon as its token is there. The
  // dialog stays, with its button, in case the app didn't open.
  useEffect(() => {
    if (!showAuthDialog || !appAuthToken || openedApp.current) return;
    openedApp.current = true;
    openApp(appAuthToken);
  }, [showAuthDialog, appAuthToken]);

  const { mutateAsync: inviteTeammates, isPending: isInviting } = useMutation("post", "/api/auth/send-team-invites");

  const inviteUrl = inviteData?.invite_uuid ? `${BACKEND_URLS.BASE}/invitation/${inviteData.invite_uuid}` : "";

  // Validate email format
  const validateEmail = (email: string): boolean => {
    try {
      emailSchema.parse(email);
      return true;
    } catch {
      return false;
    }
  };

  // Handle creation of new email option
  const handleCreateOption = (inputValue: string) => {
    setEmailError(null);

    // Validate email
    if (!validateEmail(inputValue)) {
      setEmailError("Invalid email format");
      return;
    }

    // Check for duplicates
    if (emailOptions.some((option) => option.value === inputValue)) {
      setEmailError("Email already added");
      return;
    }

    const newOption = { value: inputValue, label: inputValue };
    setEmailOptions([...emailOptions, newOption]);
  };

  // Handle invite users
  const handleInviteUsers = async () => {
    if (emailOptions.length === 0) {
      toast.error("Please add at least one email to invite");
      return;
    }

    posthog?.capture("invite_teammates_clicked", {
      method: "email_invites",
      invite_count: emailOptions.length,
    });

    try {
      const emails = emailOptions.map((option) => option.value);
      await inviteTeammates({
        body: {
          invitees: emails,
        },
      });

      toast.success(`Invitation sent to ${emails.length} email(s)`);
      setEmailOptions([]);
    } catch (error) {
      // TODO: https://github.com/openapi-ts/openapi-typescript/issues/2317
      toast.error("Limit reached, please try inviting your teammates again in a few hours");
      console.error(error);
    }
  };

  const onAuthenticationDialogOpenChange = useCallback(() => {
    setShowAuthDialog(false);
    // Remove `show_app_token_banner=true` from the URL
    const newSearchParams = new URLSearchParams(searchParams);
    newSearchParams.delete("show_app_token_banner");
    navigate(`?${newSearchParams.toString()}`, { replace: true });
  }, [searchParams, navigate]);

  const onSubscriptionSuccessOpenChange = useCallback(() => {
    setShowSubscriptionSuccess(false);
    // Remove `subscription_success=true` from the URL
    const newSearchParams = new URLSearchParams(searchParams);
    newSearchParams.delete("subscription_success");
    navigate(`?${newSearchParams.toString()}`, { replace: true });
  }, [searchParams, navigate]);

  return (
    <div className="flex flex-col w-full">
      <AuthenticationDialog
        open={showAuthDialog}
        onOpenChange={onAuthenticationDialogOpenChange}
        appAuthToken={appAuthToken}
        target={appTarget}
      />
      <SubscriptionSuccessModal open={showSubscriptionSuccess} onOpenChange={onSubscriptionSuccessOpenChange} />

      <h2 className="h2-section min-w-full">Dashboard</h2>

      <div className="flex flex-col lg:flex-row lg:flex-wrap gap-4">
        <div className="flex flex-col lg:w-1/2 gap-4">
          <section aria-labelledby="teammates">
            <div className="flex flex-col gap-4">
              {/* Container with max-width matching the grid */}
              <div className="flex flex-row items-center justify-between max-w-sm">
                <h3 className="h3-subsection">Teammates</h3>
              </div>
              {teammates?.length === 0 && (
                <div className="flex flex-col gap-2 items-center justify-center relative max-w-sm text-center">
                  <img alt="hopp-pairing-buddy" src={PairingBuddy} className="z-10 size-20" />
                  <span className="z-10 muted mx-1">
                    Great developers pair with Hopp. But not alone 👨‍💻 <br />
                    Be sure to invite your coding buddy
                  </span>
                </div>
              )}
              <div className="flex flex-col gap-4">
                <div className="grid gap-3 md:[grid-template-columns:repeat(2,minmax(0,180px))] lg:[grid-template-columns:repeat(4,minmax(0,180px))]">
                  {teammates &&
                    teammates.length > 0 &&
                    teammates.map((teammate) => (
                      <div
                        key={teammate.id}
                        className="flex items-center gap-2 w-full hover:bg-muted/50 p-2 rounded-lg transition-colors"
                      >
                        <HoppAvatar
                          src={teammate.avatar_url || undefined}
                          firstName={teammate.first_name}
                          lastName={teammate.last_name}
                        />
                        <span
                          className="font-medium truncate min-w-0"
                          title={`${teammate.first_name} ${teammate.last_name}`}
                        >
                          {teammate.first_name} {teammate.last_name.charAt(0)}.
                        </span>
                      </div>
                    ))}
                </div>
                {teammates && teammates?.length > 0 && (
                  <span className="muted ml-1">{teammates?.length || 0} team members</span>
                )}
              </div>
            </div>
          </section>

          <section aria-labelledby="team-invitation">
            <div className="flex flex-col gap-4">
              <div className="flex flex-row items-center gap-2">
                <h3 className="h3-subsection">Invite your teammates</h3>
              </div>
              <div className="space-y-2">
                <Label htmlFor="invite-url">Invite Link</Label>
                <p className="muted">
                  Share your team invite link to anyone via email, Slack, Microsoft Teams. <br />
                  Invitees will join your team as members.
                </p>
                <div className="flex items-center gap-2">
                  <Input id="invite-url" value={inviteUrl} disabled className="max-w-md" />
                  <CopyButton
                    onCopy={() => {
                      posthog?.capture("invite_link_copied", {
                        method: "copy_button",
                      });
                      navigator.clipboard.writeText(inviteUrl);
                      toast.success("Invitation link copied to clipboard");
                    }}
                  />
                </div>
                <p className="muted">*Share this link with people you trust 🔐</p>
              </div>

              {/* Email invitation section with React-Select Creatable */}
              <div className="mt-4 space-y-2">
                <Label htmlFor="email-invite">Invite by Email</Label>
                <p className="muted">Enter email addresses to send invitations directly to your teammates</p>
                <div className="flex flex-col gap-2 max-w-md">
                  <CreatableSelect
                    id="email-invite"
                    isMulti
                    placeholder="Type email addresses and press enter..."
                    options={[]}
                    value={emailOptions}
                    onChange={(newValue) => setEmailOptions(newValue as EmailOption[])}
                    onCreateOption={handleCreateOption}
                    formatCreateLabel={(inputValue) => `Add "${inputValue}"`}
                    classNamePrefix="react-select"
                    className="react-select-container"
                    components={{
                      DropdownIndicator: () => null,
                      IndicatorSeparator: () => null,
                    }}
                    styles={{
                      control: (base) => ({
                        ...base,
                        fontSize: "12px",
                      }),
                    }}
                  />
                  {emailError && <p className="text-red-500 text-xs mt-1">{emailError}</p>}
                </div>

                {/* Invite button */}
                <div className="mt-4">
                  <Button
                    onClick={handleInviteUsers}
                    disabled={emailOptions.length === 0 || isInviting}
                    className="mt-2"
                  >
                    {isInviting ? "Sending Invites..." : "Send Invitations"}
                  </Button>
                </div>
              </div>
            </div>
          </section>
        </div>

        <section aria-labelledby="download-app" className="w-full lg:w-[calc(50%-2rem)]">
          <div className="flex flex-col gap-4">
            <h2 className="h3-subsection">Download the app</h2>
            <p className="small">Hopp runs on Macs with Apple silicon, and on the iPhone.</p>

            <div className="flex flex-row items-center justify-center gap-6">
              <BsApple className="size-4 text-slate-600" />
              <div className="flex flex-col">
                <span className="font-normal">macOS</span>
                <span className="muted">Apple silicon, macOS 14 or later</span>
              </div>
              <Button variant="outline" className="ml-auto" asChild>
                <a href={MAC_DOWNLOAD_URL} download>
                  Download
                </a>
              </Button>
            </div>
            <div className="flex flex-row items-center justify-center gap-6">
              <BsPhone className="size-4 text-slate-600" />
              <div className="flex flex-col">
                <span className="font-normal">iPhone</span>
                <span className="muted">Through TestFlight: ask for an invite</span>
              </div>
            </div>
          </div>
        </section>
      </div>
    </div>
  );
}
