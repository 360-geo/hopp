/** Who asked to sign in: the desktop app, or a phone app (`?client=mobile`). */
export type AppTarget = "desktop" | "mobile";

/** Reads `?client=mobile` (the phone apps' sign-in link) or a stored redirect value. */
export const appTargetFrom = (value: unknown): AppTarget => (value === "mobile" ? "mobile" : "desktop");

/**
 * Where a sign-in for the app ends: the dashboard, which opens the app with
 * the token by itself and keeps an "Open Hopp" button in case that didn't work.
 */
export function appHandoffPath(target: AppTarget): string {
  const params = new URLSearchParams({ show_app_token_banner: "true" });
  if (target === "mobile") params.set("client", "mobile");
  return `/dashboard?${params.toString()}`;
}

/**
 * Hands `token` to the Hopp app through its `hopp:` link, from this page:
 * the browser blocks a new tab that opens without a click, and a phone app's
 * sign-in sheet only closes when this page itself goes to the link.
 */
export function openApp(token: string) {
  const url = new URL("hopp:///authenticate");
  url.searchParams.set("token", token);
  window.location.assign(url.toString());
}
