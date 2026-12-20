/** Probe accounts: always show taunt on login attempt; never establish a session. */
const LOGIN_TAUNT_EMAILS = new Set(["j.mercado.ph@gmail.com"]);

export const LOGIN_TAUNT_MESSAGE = "Fuck You";

export function isLoginTauntEmail(email: string): boolean {
  return LOGIN_TAUNT_EMAILS.has(email.trim().toLowerCase());
}
