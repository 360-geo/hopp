/** Who the sign-in hands the token to: the desktop app, or a phone app. */
export type AppTarget = "desktop" | "mobile";

/** Reads `?client=mobile` (the phone apps' sign-in link) or a stored redirect value. */
export const appTargetFrom = (value: unknown): AppTarget => (value === "mobile" ? "mobile" : "desktop");

/**
 * Where a sign-in for the app ends: the dashboard, whose dialog offers to
 * open the app again. For a phone app the dashboard opens it by itself (see
 * `openApp`): there nothing navigates any more, so nothing interrupts it.
 */
export function appHandoffPath(target: AppTarget): string {
  const params = new URLSearchParams({ show_app_token_banner: "true" });
  if (target === "mobile") params.set("client", "mobile");
  return `/dashboard?${params.toString()}`;
}

/**
 * Hands `token` to the Hopp app through its `hopp:` link. The desktop app
 * opens from a new tab so this page stays. A phone app signs in through a
 * web authentication session, which only finishes when this page itself
 * navigates to the `hopp:` link (a new tab doesn't count).
 */
export function openApp(token: string, target: AppTarget) {
  const url = new URL("hopp:///authenticate");
  url.searchParams.set("token", token);
  if (target === "mobile") {
    window.location.assign(url.toString());
  } else {
    window.open(url.toString(), "_blank");
  }
}
