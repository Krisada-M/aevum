import { createServerClient } from '@supabase/ssr';
import { type NextRequest, NextResponse } from 'next/server';
import { env } from '@/lib/env';

const supabaseOrigin = new URL(env.NEXT_PUBLIC_SUPABASE_URL).origin;
const isDevelopment = process.env.NODE_ENV === 'development';

export async function updateSession(request: NextRequest) {
  const nonce = Buffer.from(crypto.randomUUID()).toString('base64');
  const devScripts = isDevelopment ? " 'unsafe-eval'" : '';
  const csp = [
    "default-src 'self'",
    `script-src 'self' 'nonce-${nonce}' 'strict-dynamic'${devScripts}`,
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' data:",
    "font-src 'self'",
    `connect-src 'self' ${supabaseOrigin}`,
    "worker-src 'self'",
  ].join('; ');
  function nextWithPolicy() {
    const headers = new Headers(request.headers);
    headers.set('Content-Security-Policy', csp);
    const response = NextResponse.next({ request: { headers } });
    response.headers.set('Content-Security-Policy', csp);

    return response;
  }
  let supabaseResponse = nextWithPolicy();

  const supabase = createServerClient(
    env.NEXT_PUBLIC_SUPABASE_URL,
    env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY,
    {
      cookies: {
        getAll() {
          return request.cookies.getAll();
        },
        setAll(cookiesToSet) {
          for (const { name, value } of cookiesToSet) request.cookies.set(name, value);
          supabaseResponse = nextWithPolicy();
          for (const { name, value, options } of cookiesToSet) {
            supabaseResponse.cookies.set(name, value, options);
          }
        },
      },
    },
  );

  // Use getUser() NOT getSession() — getSession() only reads cookies and can be spoofed
  const {
    data: { user },
  } = await supabase.auth.getUser();

  // Redirect unauthenticated users to /login for dashboard routes
  if (
    !user &&
    !request.nextUrl.pathname.startsWith('/login') &&
    !request.nextUrl.pathname.startsWith('/api') &&
    !request.nextUrl.pathname.startsWith('/_next')
  ) {
    const url = request.nextUrl.clone();
    url.pathname = '/login';
    return NextResponse.redirect(url);
  }

  // Per-user rate limiting (120 requests/minute)
  if (user) {
    // eslint-disable-next-line @typescript-eslint/no-unsafe-assignment -- supabase.rpc returns untyped data
    const { data: rateLimitCount } = await supabase.rpc('increment_user_rate_limit', {
      p_user_id: user.id,
    });
    const count = rateLimitCount as number | null;
    if (typeof count === 'number' && count > 120) {
      return NextResponse.json({ error: 'Too many requests' }, { status: 429 });
    }
  }

  return supabaseResponse;
}
