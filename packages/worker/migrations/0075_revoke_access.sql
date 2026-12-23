-- Revoke access: daemon logins older than these times are refused until someone signs in
-- again. See src/routes/revoke-access.ts.
ALTER TABLE users ADD COLUMN daemons_revoked_at INTEGER;   -- every daemon signed in as this user
ALTER TABLE agents ADD COLUMN access_revoked_at INTEGER;   -- this agent, on any daemon
-- When the person signed in. Renewing a token copies it, so a renewed token is no newer than
-- its sign-in. NULL on tokens from before this migration: created_at is used instead.
ALTER TABLE user_cli_tokens ADD COLUMN signed_in_at INTEGER;
ALTER TABLE mobile_authorization_codes ADD COLUMN signed_in_at INTEGER;
-- When the sandbox got its credential. NULL counts as older than any revocation.
ALTER TABLE agents ADD COLUMN sandbox_token_at INTEGER;
