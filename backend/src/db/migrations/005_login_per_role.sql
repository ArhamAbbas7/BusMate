-- A sign-in name (the email column) may be a plain username such as "arham", and the same name may be
-- used once as a developer and once as an admin. The sign-in page says which one is signing in.
ALTER TABLE users DROP CONSTRAINT IF EXISTS users_email_key;
CREATE UNIQUE INDEX IF NOT EXISTS uq_users_login_role ON users (lower(email), role);
