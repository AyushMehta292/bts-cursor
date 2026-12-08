import { redirect } from "next/navigation";

export default function Home() {
  // Middleware normally redirects / to /clips (if signed in) or /login (if not).
  // This fallback handles edge cases where middleware fails (Supabase timeout, etc.)
  // by redirecting to /login where the user can re-authenticate.
  redirect("/login");
}
