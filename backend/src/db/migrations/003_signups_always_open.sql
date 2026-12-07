-- Signups are open all the time (not only in the twice-a-month windows).
-- Outside a window, a new passenger joins the cohort that started most recently.
-- The developer can switch this back off in Developer console -> Settings; this runs only once.
UPDATE platform_config SET value = 'true', updated_at = now() WHERE key = 'force_signup_window';
