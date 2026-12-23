import { useState, useEffect } from 'react'
import { onAuthStateChanged } from 'firebase/auth'
import type { User } from 'firebase/auth'
import { api } from '../lib/api'
import { auth, signInWithGoogle, signInWithGitHub } from '../lib/firebase'
import { Button } from '@/components/ui/button'
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from '@/components/ui/card'

const redirectUri = new URLSearchParams(window.location.search).get('redirect_uri') ?? ''

// Validate that redirectUri targets localhost with a safe port range (1024–65535).
// This prevents rogue local services on reserved ports from intercepting the flow.
const portMatch = redirectUri.match(/^http:\/\/(localhost|127\.0\.0\.1):(\d{1,5})(\/|$)/)
const isSafe = !!portMatch && parseInt(portMatch[2]) >= 1024 && parseInt(portMatch[2]) <= 65535

// POST tokens to the daemon's local callback server rather than encoding them in
// the URL (which would expose them in browser history and proxy access logs).
async function sendTokens(user: User): Promise<void> {
  const idToken = await user.getIdToken()
  const res = await fetch(redirectUri, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ id_token: idToken, refresh_token: user.refreshToken, email: user.email ?? '', firebase_api_key: import.meta.env.VITE_FIREBASE_API_KEY }),
  })
  if (!res.ok) throw new Error(`Daemon returned ${res.status}`)
}

export default function CLIAuth() {
  // null = loading, User = logged in, false = not logged in
  const [user, setUser] = useState<User | null | false>(null)
  const [error, setError] = useState('')
  const [sent, setSent] = useState(false)
  const [revoked, setRevoked] = useState(false)

  useEffect(() => {
    if (!isSafe) return
    return onAuthStateChanged(auth, (u) => {
      if (u) {
        // Already logged in — send tokens to daemon via POST, no interaction needed. Unless
        // access was revoked since: the server then refuses daemons this older sign-in.
        api.daemonLogin().catch(() => ({ sign_in_again: false }))
          .then(async ({ sign_in_again }) => {
            if (sign_in_again) { setRevoked(true); setUser(false) }
            else { await sendTokens(u); setSent(true) }
          })
          .catch((e) => {
            setError(e instanceof Error ? e.message : 'Failed to authenticate')
            setUser(false)
          })
      } else {
        setUser(false)
      }
    })
  }, [])

  async function handleSignIn(provider: 'google' | 'github') {
    setError('')
    setUser(null) // back to loading spinner while popup is open
    try {
      if (provider === 'google') {
        await signInWithGoogle()
      } else {
        await signInWithGitHub()
      }
      // onAuthStateChanged sends the tokens, but it doesn't fire when the same user signs in again.
      if (revoked && auth.currentUser) {
        await auth.currentUser.getIdToken(true)
        await sendTokens(auth.currentUser)
        setSent(true)
      }
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Sign-in failed')
      setUser(false)
    }
  }

  if (sent) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-slate-50 px-4">
        <Card className="w-full max-w-[380px]">
          <CardHeader>
            <CardTitle>Authenticated</CardTitle>
            <CardDescription>
              You can close this window and return to the terminal.
            </CardDescription>
          </CardHeader>
        </Card>
      </div>
    )
  }

  if (!redirectUri || !isSafe) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-slate-50 px-4">
        <Card className="w-full max-w-[380px]">
          <CardHeader>
            <CardTitle>Invalid request</CardTitle>
            <CardDescription>
              This page is only accessible from the <code>tsq</code> CLI tool.
            </CardDescription>
          </CardHeader>
        </Card>
      </div>
    )
  }

  // Loading: either waiting for Firebase to restore session, or redirecting.
  if (user === null) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-slate-50 px-4">
        <Card className="w-full max-w-[380px]">
          <CardHeader>
            <CardTitle>Connecting…</CardTitle>
            <CardDescription>Checking authentication status</CardDescription>
          </CardHeader>
        </Card>
      </div>
    )
  }

  return (
    <div className="min-h-screen flex items-center justify-center bg-slate-50 px-4">
      <Card className="w-full max-w-[380px]">
        <CardHeader className="space-y-1">
          <CardTitle className="text-2xl font-bold">Sign in to CLI</CardTitle>
          <CardDescription>
            {revoked ? 'Access for your daemons was revoked. Sign in again to connect this machine.' : 'Authenticating the TaskSquad daemon on your machine'}
          </CardDescription>
        </CardHeader>
        <CardContent className="space-y-3">
          <Button
            variant="outline"
            className="w-full flex items-center gap-2"
            onClick={() => handleSignIn('google')}
          >
            <svg viewBox="0 0 24 24" className="w-4 h-4 shrink-0" aria-hidden="true">
              <path d="M22.56 12.25c0-.78-.07-1.53-.2-2.25H12v4.26h5.92c-.26 1.37-1.04 2.53-2.21 3.31v2.77h3.57c2.08-1.92 3.28-4.74 3.28-8.09z" fill="#4285F4"/>
              <path d="M12 23c2.97 0 5.46-.98 7.28-2.66l-3.57-2.77c-.98.66-2.23 1.06-3.71 1.06-2.86 0-5.29-1.93-6.16-4.53H2.18v2.84C3.99 20.53 7.7 23 12 23z" fill="#34A853"/>
              <path d="M5.84 14.09c-.22-.66-.35-1.36-.35-2.09s.13-1.43.35-2.09V7.07H2.18C1.43 8.55 1 10.22 1 12s.43 3.45 1.18 4.93l3.66-2.84z" fill="#FBBC05"/>
              <path d="M12 5.38c1.62 0 3.06.56 4.21 1.64l3.15-3.15C17.45 2.09 14.97 1 12 1 7.7 1 3.99 3.47 2.18 7.07l3.66 2.84c.87-2.6 3.3-4.53 6.16-4.53z" fill="#EA4335"/>
            </svg>
            Continue with Google
          </Button>

          <Button
            variant="outline"
            className="w-full flex items-center gap-2"
            onClick={() => handleSignIn('github')}
          >
            <svg viewBox="0 0 24 24" className="w-4 h-4 shrink-0" aria-hidden="true" fill="currentColor">
              <path d="M12 2C6.477 2 2 6.484 2 12.017c0 4.425 2.865 8.18 6.839 9.504.5.092.682-.217.682-.483 0-.237-.008-.868-.013-1.703-2.782.605-3.369-1.343-3.369-1.343-.454-1.158-1.11-1.466-1.11-1.466-.908-.62.069-.608.069-.608 1.003.07 1.531 1.032 1.531 1.032.892 1.53 2.341 1.088 2.91.832.092-.647.35-1.088.636-1.338-2.22-.253-4.555-1.113-4.555-4.951 0-1.093.39-1.988 1.029-2.688-.103-.253-.446-1.272.098-2.65 0 0 .84-.27 2.75 1.026A9.564 9.564 0 0112 6.844c.85.004 1.705.115 2.504.337 1.909-1.296 2.747-1.027 2.747-1.027.546 1.379.202 2.398.1 2.651.64.7 1.028 1.595 1.028 2.688 0 3.848-2.339 4.695-4.566 4.943.359.309.678.92.678 1.855 0 1.338-.012 2.419-.012 2.747 0 .268.18.58.688.482A10.019 10.019 0 0022 12.017C22 6.484 17.522 2 12 2z"/>
            </svg>
            Continue with GitHub
          </Button>

          {error && <p className="text-sm text-red-500">{error}</p>}

          <p className="text-xs text-center text-muted-foreground pt-1">
            Credentials will be sent to your local <code>tsq</code> process only.
          </p>
        </CardContent>
      </Card>
    </div>
  )
}
